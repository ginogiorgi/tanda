-- Reloj por partido: cada partido abre su próximo penal `betweenPenalsS` después del anterior, sin esperar a los
-- demás. Todos se esperan recién al final de la fecha (o fase). Antes una segunda chance en cualquier partido
-- frenaba a toda la sala (hueco típico de 9 s en vez de 4 con 20 personas).
-- Un torneo que esté en juego al aplicarla sigue: su `round_deadline` pendiente se abre como siempre.

alter table public.matches add column next_penal_at timestamptz;
comment on column public.matches.next_penal_at is
  'Cuándo abre el próximo penal de este partido. Null con un penal abierto, sin empezar o terminado.';
create index matches_next_penal_idx on public.matches (next_penal_at) where next_penal_at is not null;

-- Con `p_match`, la categoría que no se repite es la del penal anterior de ESE partido (la última del torneo
-- ahora suele ser de otro partido).
drop function public.take_tournament_question(uuid, public.difficulty, bigint);
create function public.take_tournament_question(
  p_tournament uuid, p_difficulty public.difficulty, p_seed bigint, p_match uuid default null)
returns uuid
language plpgsql security definer set search_path to ''
as $$
declare
  v_question uuid; v_order public.difficulty[]; v_diff public.difficulty; v_mode text; v_pool text[];
  v_blocked text[]; v_seen_blocked text[]; v_last_cat text; v_humans uuid[];
begin
  select mode_id into v_mode from public.tournaments where id = p_tournament;
  -- Ranked: bancos de todos los modos jugables + el banco propio de fútbol del mundo.
  v_pool := case when v_mode = 'ranked'
    then array(select gm.id from public.game_modes gm where gm.active) || array['ranked']
    else array[v_mode] end;

  -- Humanos del torneo (invitados incluidos: son usuarios anónimos reales).
  select coalesce(array_agg(distinct p.user_id), '{}') into v_humans
    from public.participants p where p.tournament_id = p_tournament and p.user_id is not null;

  -- Parientes de lo que ya salió en el torneo + de lo que ya vieron sus humanos + categoría de la última.
  select coalesce(array_agg(distinct r.key), '{}') into v_blocked
    from public.tournament_questions tq
    join public.questions q on q.id = tq.question_id
    cross join lateral unnest(q.related) as r(key)
    where tq.tournament_id = p_tournament;
  select coalesce(array_agg(distinct r.key), '{}') into v_seen_blocked
    from public.user_seen_questions s
    join public.questions q on q.id = s.question_id
    cross join lateral unnest(q.related) as r(key)
    where s.user_id = any(v_humans);
  if p_match is null then
    select q.category into v_last_cat
      from public.tournament_questions tq join public.questions q on q.id = tq.question_id
      where tq.tournament_id = p_tournament
      order by tq.taken_at desc limit 1;
  else
    select q.category into v_last_cat
      from public.penalties pe join public.questions q on q.id = pe.question_id
      where pe.match_id = p_match
      order by pe.idx desc limit 1;
  end if;

  v_order := case p_difficulty
    when 'easy'      then array['easy','medium','hard','very_hard']::public.difficulty[]
    when 'medium'    then array['medium','easy','hard','very_hard']::public.difficulty[]
    when 'hard'      then array['hard','very_hard','medium','easy']::public.difficulty[]
    when 'very_hard' then array['very_hard','hard','medium','easy']::public.difficulty[]
  end;

  -- 1) Nunca vista por nadie de la sala ni tomada en el torneo.
  foreach v_diff in array v_order loop
    select q.id into v_question
    from public.questions q
    where not q.retired and q.mode_id = any(v_pool) and q.difficulty = v_diff
      and not exists (select 1 from public.tournament_questions tq
                      where tq.tournament_id = p_tournament and tq.question_id = q.id)
      and not exists (select 1 from public.user_seen_questions s
                      where s.user_id = any(v_humans) and s.question_id = q.id)
    order by coalesce(q.source_key = any(v_blocked), false),
             coalesce(q.source_key = any(v_seen_blocked), false),
             (q.category is not distinct from v_last_cat),
             md5(p_seed::text || ':' || q.id::text)
    limit 1;
    exit when v_question is not null;
  end loop;

  -- 2) Banco agotado para esta sala: la que vieron hace más tiempo (sin repetir en el torneo).
  if v_question is null then
    select q.id into v_question
    from public.questions q
    left join lateral (
      select max(s.seen_at) as last_seen from public.user_seen_questions s
       where s.user_id = any(v_humans) and s.question_id = q.id
    ) seen on true
    where not q.retired and q.mode_id = any(v_pool) and q.difficulty = any(v_order)
      and not exists (select 1 from public.tournament_questions tq
                      where tq.tournament_id = p_tournament and tq.question_id = q.id)
    order by seen.last_seen nulls first, array_position(v_order, q.difficulty), md5(p_seed::text || ':' || q.id::text)
    limit 1;
  end if;

  -- 3) Torneo que agotó todo el banco: cualquiera de la dificultad.
  if v_question is null then
    select q.id into v_question from public.questions q
    where not q.retired and q.mode_id = any(v_pool) and q.difficulty = p_difficulty
    order by md5(p_seed::text || ':' || q.id::text)
    limit 1;
  end if;

  if v_question is null then
    raise exception 'no_questions_available' using detail = v_mode || ':' || p_difficulty::text;
  end if;

  insert into public.tournament_questions (tournament_id, question_id) values (p_tournament, v_question)
    on conflict do nothing;
  return v_question;
end;
$$;
revoke all on function public.take_tournament_question(uuid, public.difficulty, bigint, uuid) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.assign_round_question(p_match uuid, p_idx integer)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_tournament uuid; v_phase public.match_phase; v_slot int; v_seed bigint;
  v_q uuid; v_diff public.difficulty;
begin
  select m.tournament_id, m.phase, m.bracket_slot, t.seed
    into v_tournament, v_phase, v_slot, v_seed
    from public.matches m join public.tournaments t on t.id = m.tournament_id
    where m.id = p_match;

  select pe.question_id into v_q
    from public.penalties pe join public.matches m2 on m2.id = pe.match_id
    where m2.tournament_id = v_tournament and m2.phase = v_phase
      and (v_phase <> 'group' or m2.bracket_slot is not distinct from v_slot)
      and pe.idx = p_idx and pe.question_id is not null
      -- Solo si abre en este mismo instante: un partido adelantado ya vio la respuesta y se la podría pasar a otro.
      and pe.status = 'open' and pe.started_at = now()
    limit 1;
  if v_q is not null then return v_q; end if;

  v_diff := public.match_penalty_difficulty(p_match, p_idx);  -- ranked: por nivel
  v_q := public.take_tournament_question(
    v_tournament, v_diff,
    (coalesce(v_seed, 0) # public.engine_hash32(v_phase::text || ':' || coalesce(v_slot, 0) || ':' || p_idx)) & 4294967295,
    p_match
  );
  return v_q;
end;
$function$;

CREATE OR REPLACE FUNCTION public.progress_match(p_match uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_phase public.match_phase; v_kind text; v_home uuid; v_away uuid; v_status public.match_status;
  v_scored boolean[]; st record; v_idx int; v_kicker uuid; v_keeper uuid;
  v_q uuid; v_diff public.difficulty; v_pen uuid;
begin
  select phase, home_participant_id, away_participant_id, status
    into v_phase, v_home, v_away, v_status
    from public.matches where id = p_match;
  if v_home is null or v_away is null then raise exception 'match_incomplete'; end if;
  if v_status = 'finished' then return 'finished'; end if;
  v_kind := case when v_phase = 'group' then 'group' else 'elimination' end;

  select coalesce(array_agg((resolution->>'scored')::boolean order by idx), '{}')
    into v_scored
    from public.penalties where match_id = p_match and status = 'resolved';

  select * into st from public.engine_advance_match(v_kind, v_scored);

  if st.status = 'finished' then
    update public.matches
      set status = 'finished', next_penal_at = null,
          winner_participant_id = case st.winner when 'home' then v_home when 'away' then v_away else null end
      where id = p_match;
    return 'finished';
  end if;

  v_idx := st.next_index;
  if st.next_kicker = 'home' then v_kicker := v_home; v_keeper := v_away;
  else v_kicker := v_away; v_keeper := v_home; end if;

  select id into v_pen from public.penalties where match_id = p_match and idx = v_idx;
  if v_pen is null then
    v_q := public.assign_round_question(p_match, v_idx);
    v_diff := public.match_penalty_difficulty(p_match, v_idx);  -- ranked: por nivel
    insert into public.penalties
        (match_id, idx, kicker_participant_id, keeper_participant_id, question_id, difficulty, status)
      values (p_match, v_idx, v_kicker, v_keeper, v_q, v_diff, 'pending')
      returning id into v_pen;
  end if;

  update public.matches
    set next_penal_at = null,
        status = case when st.status = 'sudden_death' then 'sudden_death'::public.match_status
                      else 'in_progress'::public.match_status end
    where id = p_match and status <> 'finished';

  perform public.open_penalty_internal(v_pen);
  return st.status;
end;
$function$;

CREATE OR REPLACE FUNCTION public.resolve_round(p_tournament uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r record;
begin
  -- Reentrante si viene de resolve_penalty (ya lo tiene); protege a cualquier otro llamador.
  perform pg_advisory_xact_lock(public.engine_hash32('tanda_round:' || p_tournament::text));

  -- Cada partido humano sin penal abierto ni próximo agendado sigue a su ritmo, sin esperar a los demás.
  for r in
    update public.matches m
      set next_penal_at = now() + make_interval(secs => (public.game_timing()->>'betweenPenalsS')::float8)
      where m.tournament_id = p_tournament and not m.is_bot_only
        and m.status in ('in_progress', 'sudden_death') and m.next_penal_at is null
        and not exists (select 1 from public.penalties pe
                        where pe.match_id = m.id and pe.status in ('open', 'second_chance'))
      returning m.id, m.next_penal_at
  loop
    perform realtime.send(
      jsonb_build_object('match_id', r.id, 'open_at', r.next_penal_at, 'server_now', now()),
      'penal:next', 'match:' || r.id::text, true
    );
  end loop;

  if exists (
    select 1 from public.matches m
    where m.tournament_id = p_tournament and not m.is_bot_only
      and m.status in ('in_progress', 'sudden_death')
  ) then
    return;  -- la fecha sigue: la barrera es recién cuando terminan todos sus partidos
  end if;

  update public.tournaments set round_deadline = now() + make_interval(secs => (public.game_timing()->>'betweenMatchesS')::float8)
    where id = p_tournament and status = 'in_progress';
  perform public.notify_round_next(p_tournament);
end;
$function$;

CREATE OR REPLACE FUNCTION public.open_next_round(p_tournament uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare uid uuid := (select auth.uid()); v_rd timestamptz; r record;
begin
  if uid is not null and not public.is_tournament_member(p_tournament) then
    raise exception 'not_participant';
  end if;

  perform pg_advisory_xact_lock(public.engine_hash32('tanda_round:' || p_tournament::text));

  -- Partidos a los que ya les toca el próximo penal.
  for r in
    select m.id from public.matches m join public.tournaments t on t.id = m.tournament_id
    where m.tournament_id = p_tournament and t.status = 'in_progress' and not m.is_bot_only
      and m.status in ('in_progress', 'sudden_death') and m.next_penal_at <= now()
    order by m.id
  loop
    perform public.progress_match(r.id);
    perform public.emit_score_live(r.id);
  end loop;

  select round_deadline into v_rd from public.tournaments
    where id = p_tournament and status = 'in_progress';
  if v_rd is null then return; end if;       -- no hay tiempo muerto en curso
  if now() < v_rd then return; end if;       -- el tiempo muerto no terminó

  if exists (
    select 1 from public.penalties pe join public.matches m on m.id = pe.match_id
    where m.tournament_id = p_tournament and not m.is_bot_only
      and pe.status in ('open', 'second_chance')
  ) then
    return;  -- defensivo: ya hay ronda abierta
  end if;

  -- Si quedan matches humanos en curso → abrir su próximo penal (dentro de la jornada). Si no,
  -- saltear (la frontera de jornada la cruza advance_tournament, que SÍ simula los bot-only nuevos).
  if exists (
    select 1 from public.matches m
    where m.tournament_id = p_tournament and not m.is_bot_only
      and m.status in ('in_progress', 'sudden_death')
  ) then
    perform public.open_round_penals(p_tournament);
  end if;

  -- Si no quedó ningún penal humano abierto (cruce de jornada/fase o todos terminaron) → avanzar.
  if not exists (
    select 1 from public.penalties pe join public.matches m on m.id = pe.match_id
    where m.tournament_id = p_tournament and not m.is_bot_only
      and pe.status in ('open', 'second_chance')
  ) then
    perform public.advance_tournament(p_tournament);
  end if;

  -- Limpiar SOLO el deadline ya vencido. `advance_tournament` pudo fijar un lead-in futuro (4s de
  -- la pausa de grupos o 2s del reveal del bracket) en esta misma transacción; el early-return de
  -- arriba garantiza que el deadline que nos habilitó está vencido (<= now()), así que esto nunca
  -- pisa un lead-in legítimo, y la pausa de T11 "pega".
  update public.tournaments set round_deadline = null
    where id = p_tournament and status = 'in_progress' and round_deadline <= now();
end;
$function$;

CREATE OR REPLACE FUNCTION public.tick()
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

  -- Watchdog (Feedback 4 #20): partido humano en curso, sin penal abierto y sin próximo agendado = estado
  -- muerto (ningún camino lo destraba). Gracia: un hueco entre penales desde su último deadline. Se destraba
  -- y queda registrado.
  for r in
    select m.tournament_id as id, array_agg(m.id) as match_ids
    from public.matches m join public.tournaments t on t.id = m.tournament_id
    where t.status = 'in_progress' and t.round_deadline is null
      and not m.is_bot_only and m.status in ('in_progress', 'sudden_death') and m.next_penal_at is null
      and not exists (select 1 from public.penalties pe
                      where pe.match_id = m.id and pe.status in ('open', 'second_chance'))
      and coalesce((select max(pe.deadline) from public.penalties pe where pe.match_id = m.id), t.created_at)
          < now() - make_interval(secs => (public.game_timing()->>'betweenPenalsS')::float8)
    group by m.tournament_id
    order by m.tournament_id
    limit 100
  loop
    begin
      -- Primero el lock de ronda y después los partidos: mismo orden que resolve_penalty, sin abrazo mortal.
      perform pg_advisory_xact_lock(public.engine_hash32('tanda_round:' || r.id::text));
      update public.matches m set next_penal_at = now()
        where m.id = any (r.match_ids) and m.status in ('in_progress', 'sudden_death') and m.next_penal_at is null
          and not exists (select 1 from public.penalties pe
                          where pe.match_id = m.id and pe.status in ('open', 'second_chance'));
      if found then
        perform public.ops_log('round_stall_healed', r.id, jsonb_build_object('healed_at', now()), 0);
      end if;
    exception when others then
      raise warning 'tick watchdog(%) failed: %', r.id, sqlerrm;
    end;
  end loop;

  -- Le toca el próximo penal a algún partido, o venció el tiempo muerto entre fechas (backstop del poke del cliente).
  for r in
    select id from public.tournaments
    where status = 'in_progress' and round_deadline is not null and round_deadline <= now()
    union
    select m.tournament_id from public.matches m join public.tournaments t on t.id = m.tournament_id
    where m.next_penal_at <= now() and m.status in ('in_progress', 'sudden_death')
      and not m.is_bot_only and t.status = 'in_progress'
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

-- Abandonar en ranked: igual que antes, y limpia el próximo penal agendado.
create or replace function public.ranked_forfeit(p_match uuid, p_part uuid)
returns void
language plpgsql security definer set search_path to ''
as $$
declare v_t uuid; v_status public.match_status; v_home uuid; v_away uuid;
begin
  perform 1 from public.penalties where match_id = p_match and status <> 'resolved' for update;
  select tournament_id, status, home_participant_id, away_participant_id
    into v_t, v_status, v_home, v_away
    from public.matches where id = p_match for update;

  update public.participants set abandoned = true where id = p_part;
  if v_status = 'finished' then return; end if;

  update public.penalties
    set status = 'resolved',
        resolution = jsonb_build_object('winner', 'keeper', 'scored', false, 'reason', 'forfeit',
                                        'variant', 0, 'phase', 'first', 'won_by_speed', false)
    where match_id = p_match and status <> 'resolved';

  update public.matches
    set status = 'finished', next_penal_at = null,
        winner_participant_id = case when v_home = p_part then v_away else v_home end
    where id = p_match;

  perform public.emit_score_live(p_match);
  perform public.advance_ko_round(v_t);  -- corona → tournaments.finished → trigger → settle
end;
$$;
