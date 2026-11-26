-- Lanzamiento · bancos de preguntas (revisión del 25/11).
--  · `retired`: las preguntas que salen de `data/questions/*.json` no se borran (los penales jugados las
--    referencian, FK sin cascade): quedan retiradas y el sorteo las ignora. Las marca el seed generado.
--  · Banco `ranked` (fútbol del mundo: Champions, Copa América, Eurocopa, ligas de Europa…): lo sortea
--    SOLO la ranked, mezclado con los bancos de los modos activos.
--  · El índice del sorteo pasa a ser parcial sobre las vigentes.

alter table public.questions add column if not exists retired boolean not null default false;
comment on column public.questions.retired is
  'true = salió del banco (data/questions). No se sortea; se conserva por los penales que la referencian.';

drop index if exists public.questions_mode_difficulty_idx;
create index if not exists questions_live_mode_difficulty_idx
  on public.questions (mode_id, difficulty) where not retired;

create or replace function public.take_tournament_question(p_tournament uuid, p_difficulty public.difficulty, p_seed bigint)
returns uuid
language plpgsql security definer set search_path to ''
as $$
declare
  v_question uuid; v_order public.difficulty[]; v_diff public.difficulty; v_mode text; v_pool text[];
  v_topics text[]; v_seen_topics text[]; v_last_cat text; v_humans uuid[];
begin
  select mode_id into v_mode from public.tournaments where id = p_tournament;
  -- Ranked: bancos de todos los modos jugables + el banco propio de fútbol del mundo.
  v_pool := case when v_mode = 'ranked'
    then array(select gm.id from public.game_modes gm where gm.active) || array['ranked']
    else array[v_mode] end;

  -- Humanos del torneo (invitados incluidos: son usuarios anónimos reales).
  select coalesce(array_agg(distinct p.user_id), '{}') into v_humans
    from public.participants p where p.tournament_id = p_tournament and p.user_id is not null;

  -- Temas ya usados en el torneo + temas que ya vieron sus humanos + categoría de la última.
  select coalesce(array_agg(distinct q.topic) filter (where q.topic is not null), '{}')
    into v_topics
    from public.tournament_questions tq join public.questions q on q.id = tq.question_id
    where tq.tournament_id = p_tournament;
  select coalesce(array_agg(distinct q.topic) filter (where q.topic is not null), '{}')
    into v_seen_topics
    from public.user_seen_questions s join public.questions q on q.id = s.question_id
    where s.user_id = any(v_humans);
  select q.category into v_last_cat
    from public.tournament_questions tq join public.questions q on q.id = tq.question_id
    where tq.tournament_id = p_tournament
    order by tq.taken_at desc limit 1;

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
    order by (q.topic is not null and q.topic = any(v_topics)),
             (q.topic is not null and q.topic = any(v_seen_topics)),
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
revoke all on function public.take_tournament_question(uuid, public.difficulty, bigint) from public, anon, authenticated;
