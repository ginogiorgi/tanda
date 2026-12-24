-- Dos carreras entre `tick()` y el poke de un cliente, avisadas por mail el 22/11 y el 9/12 (`tick_error`):
--
--  1) `deadlock detected` (paso bot_intents): `tick()` insertaba la respuesta del bot y recién después tomaba
--     la fila del penal (por la FK); `resolve_penalty` lo hace al revés. Quien perdía quedaba 1 s frenado y
--     se deshacía. Ahora `tick()` toma primero el penal, con `skip locked`.
--  2) `too_early` (paso resolve_penalty): el penal pasaba a segunda chance mientras `tick()` esperaba el
--     lock del torneo. Es una llegada tarde sin consecuencias → ya no se registra como error.
--
-- De paso, una vieja que no avisaba: un intent que aparecía entre el insert y el update (alguien abandonó)
-- quedaba como respondido sin respuesta, y `resolve_penalty` le ponía una al azar.
--
-- No cambia tiempos ni reglas de juego. Pruebas: `supabase/tests/tick_races.test.ts`.

create or replace function public.tick()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  r record;
  v_pens uuid[];
begin
  -- Bots: materializar las respuestas vencidas. En su propio bloque: un error acá no frena el resto.
  begin
    -- Primero la fila del penal, después las respuestas: el mismo orden que `resolve_penalty`. Si otro ya
    -- lo está resolviendo se saltea, porque él materializa a sus bots.
    select array_agg(d.id) into v_pens from (
      select pe.id from public.penalties pe
      where pe.status in ('open', 'second_chance')
        and pe.id in (
          select bi.penalty_id from public.bot_intents bi
          where not bi.materialized and bi.scheduled_answer_at <= now()
        )
      order by pe.id
      for key share of pe skip locked
    ) d;

    if v_pens is not null then
      insert into public.penalty_answers
          (penalty_id, participant_id, option_index, selected_at, is_correct, is_random, phase)
      select bi.penalty_id, bi.participant_id, bi.chosen_option, bi.scheduled_answer_at,
             (bi.chosen_option = q.correct_index), false, bi.phase
      from public.bot_intents bi
      join public.penalties pe on pe.id = bi.penalty_id
      join public.questions q on q.id = pe.question_id
      where bi.penalty_id = any (v_pens)
        and not bi.materialized and bi.scheduled_answer_at <= now()
      on conflict (penalty_id, participant_id, phase) do nothing;

      -- Solo las que quedaron guardadas: una que apareció recién (alguien abandonó) va en la próxima vuelta.
      update public.bot_intents bi
        set materialized = true
        where bi.penalty_id = any (v_pens)
          and not bi.materialized and bi.scheduled_answer_at <= now()
          and exists (
            select 1 from public.penalty_answers a
            where a.penalty_id = bi.penalty_id and a.participant_id = bi.participant_id and a.phase = bi.phase
          );
    end if;
  exception when others then
    raise warning 'tick bot_intents failed: %', sqlerrm;
    perform public.ops_log('tick_error', null, jsonb_build_object('step', 'bot_intents', 'error', sqlerrm));
  end;

  -- Techos por vuelta (C4): ~500 matches → ~500 penales venciendo juntos. Orden estable (deadline, id)
  -- → los advisory locks de ronda se toman siempre en el mismo orden.
  for r in
    select id from public.penalties
    where status in ('open', 'second_chance')
      and deadline is not null
      and deadline <= now()
    order by deadline, id
    limit 1000
  loop
    begin perform public.resolve_penalty(r.id);
    exception when others then
      -- `too_early` acá es que un cliente lo pasó a segunda chance mientras esperábamos el turno: no es error.
      if sqlerrm <> 'too_early' then
        raise warning 'tick resolve_penalty(%) failed: %', r.id, sqlerrm;
        perform public.ops_log('tick_error', null, jsonb_build_object('step', 'resolve_penalty', 'penalty', r.id, 'error', sqlerrm));
      end if;
    end;
  end loop;

  -- Watchdog (Feedback 4 #20): torneo con partidos humanos en curso, sin penal abierto y sin tiempo
  -- muerto pendiente = estado muerto (ningún camino lo destraba). Gracia: un hueco entre penales desde
  -- el último deadline, para no pisar una transición legítima. Se destraba y queda registrado.
  for r in
    select t.id from public.tournaments t
    where t.status = 'in_progress'
      and t.round_deadline is null
      and exists (
        select 1 from public.matches m
        where m.tournament_id = t.id and not m.is_bot_only and m.status in ('in_progress', 'sudden_death')
      )
      and not exists (
        select 1 from public.penalties pe join public.matches m on m.id = pe.match_id
        where m.tournament_id = t.id and pe.status in ('open', 'second_chance')
      )
      and coalesce(
        (select max(pe.deadline) from public.penalties pe join public.matches m on m.id = pe.match_id
          where m.tournament_id = t.id),
        t.created_at
      ) < now() - make_interval(secs => (public.game_timing()->>'betweenPenalsS')::float8)
    limit 100
  loop
    begin
      update public.tournaments set round_deadline = now()
        where id = r.id and status = 'in_progress' and round_deadline is null;
      perform public.ops_log('round_stall_healed', r.id, jsonb_build_object('healed_at', now()), 0);
    exception when others then
      raise warning 'tick watchdog(%) failed: %', r.id, sqlerrm;
    end;
  end loop;

  -- Tiempo muerto entre rondas vencido → abrir la próxima ronda (backstop del poke del cliente).
  for r in
    select id from public.tournaments
    where status = 'in_progress' and round_deadline is not null and round_deadline <= now()
    order by id
    limit 500
  loop
    begin perform public.open_next_round(r.id);
    exception when others then
      raise warning 'tick open_next_round(%) failed: %', r.id, sqlerrm;
      perform public.ops_log('tick_error', r.id, jsonb_build_object('step', 'open_next_round', 'error', sqlerrm));
    end;
  end loop;

  for r in
    select id from public.rooms where status = 'lobby' and starts_at <= now() limit 500
  loop
    begin perform public.start_tournament(r.id);
    exception when others then
      raise warning 'tick start_tournament(%) failed: %', r.id, sqlerrm;
      perform public.ops_log('tick_error', null, jsonb_build_object('step', 'start_tournament', 'room', r.id, 'error', sqlerrm));
    end;
  end loop;

  for r in
    select t.id from public.tournaments t
    where t.status = 'in_progress'
      and t.round_deadline is null
      and not exists (
        select 1 from public.matches m
        where m.tournament_id = t.id and m.status in ('in_progress', 'sudden_death')
      )
    limit 500
  loop
    begin perform public.advance_tournament(r.id);
    exception when others then
      raise warning 'tick advance_tournament(%) failed: %', r.id, sqlerrm;
      perform public.ops_log('tick_error', r.id, jsonb_build_object('step', 'advance_tournament', 'error', sqlerrm));
    end;
  end loop;
end;
$function$;
