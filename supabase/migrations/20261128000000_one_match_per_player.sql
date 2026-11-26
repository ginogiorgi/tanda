-- Lanzamiento · una sola partida por jugador (feedback del Gladiador, 25/11).
--
-- Bugs que arregla:
--  1) `quick_play` "reanudaba" CUALQUIER torneo `in_progress` donde estuvieras, aunque ya te hubieran
--     eliminado, y te mandaba a `/sala/CODE`; ahí `join_room` chequeaba "ya arrancó" ANTES de ver si eras
--     miembro → rebote a `/jugar?aviso=already_started` ("Esa partida ya arrancó") y quedabas trabado en
--     el menú. Ahora: miembro primero (la página de sala te manda a `/partido`), y "reanudar" solo cuenta
--     un torneo donde seguís vivo.
--  2) Podías quedar anotado en una sala de cada modo (y además en la cola ranked): al arrancar las dos,
--     el partido se rompía. Ahora el último modo que tocás gana: entrar a una sala te saca de las otras
--     salas en espera y de la cola ranked (y encolarte en ranked te saca de las salas en espera).
--  3) `leave_room` competía con `start_tournament` (sin lock). Ahora toma el lock del torneo y solo
--     saca al jugador si el torneo sigue `pending`.
--  4) Nuevo `abandon_active()`: "Salir del partido" desde Jugar/Home con un torneo ya arrancado (cualquier
--     modo). Mismo efecto que Abandonar: tu lugar lo toma un bot (ranked: perdés el partido).

-- ───────────── helpers internos (no expuestos) ─────────────

/** Torneo donde el jugador sigue vivo (arrancando o en curso). */
create or replace function public.player_alive_room(p_uid uuid)
returns table (room_id uuid, tournament_id uuid, code text, mode_id text)
language sql stable security definer set search_path to ''
as $$
  select r.id, t.id, r.code, t.mode_id
    from public.participants p
    join public.tournaments t on t.id = p.tournament_id
    join public.rooms r on r.id = t.room_id
    where p.user_id = p_uid and p.is_bot = false
      and p.placement is null and p.eliminated_phase is null
      and (r.status = 'starting' or (r.status = 'in_progress' and t.status = 'in_progress'))
    order by t.created_at desc
    limit 1;
$$;

/** Saca al jugador de una sala en espera (lock del torneo: no compite con start_tournament). */
create or replace function public.lobby_leave_internal(p_uid uuid, p_room uuid)
returns void
language plpgsql security definer set search_path to ''
as $$
declare v_tournament uuid;
begin
  select t.id into v_tournament
    from public.tournaments t join public.rooms r on r.id = t.room_id
    where t.room_id = p_room and t.status = 'pending' and r.status = 'lobby'
    for update of t;
  if v_tournament is null then return; end if;  -- ya arrancó o se canceló → no se sale así

  delete from public.participants
    where tournament_id = v_tournament and user_id = p_uid and is_bot = false;

  if not exists (select 1 from public.participants where tournament_id = v_tournament and is_bot = false) then
    update public.rooms set status = 'cancelled' where id = p_room and status = 'lobby';
  end if;
end;
$$;

/** El último modo que tocás gana: fuera de las otras salas en espera (y de la cola ranked). */
create or replace function public.release_other_lobbies(p_uid uuid, p_keep uuid, p_drop_queue boolean)
returns void
language plpgsql security definer set search_path to ''
as $$
declare r record;
begin
  for r in
    select distinct t.room_id
      from public.participants p
      join public.tournaments t on t.id = p.tournament_id
      join public.rooms rm on rm.id = t.room_id
      where p.user_id = p_uid and p.is_bot = false
        and rm.status = 'lobby' and t.status = 'pending'
        and t.room_id is distinct from p_keep
  loop
    perform public.lobby_leave_internal(p_uid, r.room_id);
  end loop;
  if p_drop_queue then
    delete from public.ranked_queue where user_id = p_uid;
  end if;
end;
$$;

revoke all on function public.player_alive_room(uuid) from public, anon, authenticated;
revoke all on function public.lobby_leave_internal(uuid, uuid) from public, anon, authenticated;
revoke all on function public.release_other_lobbies(uuid, uuid, boolean) from public, anon, authenticated;

-- ───────────── salas ─────────────

create or replace function public.create_room(p_mode text default 'worldcup')
returns table (room_id uuid, tournament_id uuid, code text)
language plpgsql security definer set search_path to ''
as $$
declare
  uid uuid := (select auth.uid());
  v_room uuid; v_tournament uuid; v_code text;
begin
  if uid is null then raise exception 'unauthenticated'; end if;
  if not exists (select 1 from public.game_modes gm where gm.id = p_mode and gm.active) then
    raise exception 'invalid_mode';
  end if;
  perform public.enforce_rate_limit('create_room', 10, interval '1 minute');

  -- En un torneo vivo → ese (la página de sala te lleva a /partido).
  select a.room_id, a.tournament_id, a.code into v_room, v_tournament, v_code
    from public.player_alive_room(uid) a;
  if v_room is not null then
    return query select v_room, v_tournament, v_code;
    return;
  end if;
  perform public.release_other_lobbies(uid, null, true);

  v_code := public.gen_room_code();
  insert into public.rooms (code, host_id, status, starts_at, mode_id)
    values (v_code, uid, 'lobby', now() + make_interval(secs => (select gm.lobby_seconds from public.game_modes gm where gm.id = p_mode)), p_mode)
    returning id into v_room;
  insert into public.tournaments (room_id, status, current_phase, seed, mode_id)
    values (v_room, 'pending', 'groups', (random() * 9.2e18)::bigint, p_mode)
    returning id into v_tournament;
  insert into public.participants (tournament_id, user_id, is_bot)
    values (v_tournament, uid, false);
  return query select v_room, v_tournament, v_code;
end;
$$;

create or replace function public.quick_play(p_mode text default 'worldcup')
returns table (room_id uuid, tournament_id uuid, code text)
language plpgsql security definer set search_path to ''
as $$
declare
  uid uuid := (select auth.uid());
  v_room uuid; v_tournament uuid; v_code text; v_size int;
begin
  if uid is null then raise exception 'unauthenticated'; end if;
  select gm.room_size into v_size from public.game_modes gm where gm.id = p_mode and gm.active;
  if v_size is null then raise exception 'invalid_mode'; end if;
  perform public.enforce_rate_limit('quick_play', 20, interval '1 minute');

  -- 1) Reanudar: torneo donde seguís vivo (cualquier modo) → la sala te lleva a /partido.
  select a.room_id, a.tournament_id, a.code into v_room, v_tournament, v_code
    from public.player_alive_room(uid) a;
  if v_room is not null then
    return query select v_room, v_tournament, v_code;
    return;
  end if;

  -- 2) Tu sala en espera DE ESTE MODO sigue valiendo; las de otros modos y la cola ranked, no.
  select r.id, t.id, r.code into v_room, v_tournament, v_code
    from public.participants p
    join public.tournaments t on t.id = p.tournament_id
    join public.rooms r on r.id = t.room_id
    where p.user_id = uid and p.is_bot = false
      and r.status = 'lobby' and t.status = 'pending' and r.mode_id = p_mode and r.starts_at > now()
    order by r.created_at desc
    limit 1;
  perform public.release_other_lobbies(uid, v_room, true);
  if v_room is not null then
    return query select v_room, v_tournament, v_code;
    return;
  end if;

  -- 3) Lobby abierto DEL MODO con más humanos y cupo (FOR UPDATE SKIP LOCKED).
  select r.id, t.id, r.code into v_room, v_tournament, v_code
    from public.rooms r
    join public.tournaments t on t.room_id = r.id
    where r.status = 'lobby' and r.mode_id = p_mode and r.starts_at > now()
      and (select count(*) from public.participants pp where pp.tournament_id = t.id) < v_size
    order by
      (select count(*) from public.participants pp where pp.tournament_id = t.id and pp.is_bot = false) desc,
      r.created_at asc
    limit 1
    for update of r skip locked;
  if v_room is not null then
    if (select count(*) from public.participants pp where pp.tournament_id = v_tournament) < v_size then
      insert into public.participants (tournament_id, user_id, is_bot) values (v_tournament, uid, false);
    end if;
    return query select v_room, v_tournament, v_code;
    return;
  end if;

  -- 4) Serializar solo la creación (por modo) y volver a buscar antes de crear.
  perform pg_advisory_xact_lock(hashtext('tanda_quick_play_create:' || p_mode));

  select r.id, t.id, r.code into v_room, v_tournament, v_code
    from public.rooms r
    join public.tournaments t on t.room_id = r.id
    where r.status = 'lobby' and r.mode_id = p_mode and r.starts_at > now()
      and (select count(*) from public.participants pp where pp.tournament_id = t.id) < v_size
    order by
      (select count(*) from public.participants pp where pp.tournament_id = t.id and pp.is_bot = false) desc,
      r.created_at asc
    limit 1;
  if v_room is not null then
    if (select count(*) from public.participants pp where pp.tournament_id = v_tournament) < v_size then
      insert into public.participants (tournament_id, user_id, is_bot) values (v_tournament, uid, false);
    end if;
    return query select v_room, v_tournament, v_code;
    return;
  end if;

  return query select * from public.create_room(p_mode);
end;
$$;

create or replace function public.join_room(p_code text)
returns table (room_id uuid, tournament_id uuid, code text)
language plpgsql security definer set search_path to ''
as $$
declare
  uid uuid := (select auth.uid());
  v_room uuid; v_tournament uuid; v_status public.room_status; v_starts_at timestamptz;
  v_count int; v_size int;
begin
  if uid is null then raise exception 'unauthenticated'; end if;

  select r.id, t.id, r.status, r.starts_at, gm.room_size
    into v_room, v_tournament, v_status, v_starts_at, v_size
    from public.rooms r
    join public.tournaments t on t.room_id = r.id
    join public.game_modes gm on gm.id = r.mode_id
    where r.code = upper(trim(p_code));

  if v_room is null then raise exception 'room_not_found'; end if;

  -- Miembro (refresh, volver a la sala, sala que ya arrancó) → idempotente, ANTES de mirar el estado.
  if exists (select 1 from public.participants pj where pj.tournament_id = v_tournament and pj.user_id = uid and pj.is_bot = false) then
    return query select v_room, v_tournament, upper(trim(p_code));
    return;
  end if;

  if v_status = 'cancelled' then raise exception 'room_cancelled'; end if;
  if v_status <> 'lobby' then raise exception 'already_started'; end if;
  if v_starts_at <= now() then raise exception 'room_closed'; end if;
  if exists (select 1 from public.player_alive_room(uid)) then raise exception 'in_match'; end if;

  -- Lock de la sala: dos joins simultáneos no pasan el cupo.
  perform 1 from public.rooms r where r.id = v_room for update;
  select count(*) into v_count from public.participants pp where pp.tournament_id = v_tournament;
  if v_count >= v_size then raise exception 'room_full'; end if;

  perform public.release_other_lobbies(uid, v_room, true);
  insert into public.participants (tournament_id, user_id, is_bot) values (v_tournament, uid, false);

  -- Sala llena → arranca ya (sin esperar el countdown).
  if v_count + 1 >= v_size then
    perform public.start_tournament(v_room);
  end if;

  return query select v_room, v_tournament, upper(trim(p_code));
end;
$$;

create or replace function public.leave_room(p_code text)
returns void
language plpgsql security definer set search_path to ''
as $$
declare uid uuid := (select auth.uid()); v_room uuid;
begin
  if uid is null then raise exception 'unauthenticated'; end if;
  select r.id into v_room from public.rooms r where r.code = upper(trim(p_code));
  if v_room is null then return; end if;  -- idempotente
  perform public.lobby_leave_internal(uid, v_room);
end;
$$;

-- ───────────── ranked: encolarte te saca de las salas en espera ─────────────

create or replace function public.ranked_enqueue()
returns jsonb
language plpgsql security definer set search_path to ''
as $$
declare uid uuid := (select auth.uid()); v_busy uuid; v_mode text; v_p public.ranked_players;
begin
  if uid is null then raise exception 'unauthenticated'; end if;
  perform public.enforce_rate_limit('ranked_enqueue', 20, interval '1 minute');

  -- Vivo en otro torneo → no se encola (ranked en curso = ya estás emparejado).
  select a.tournament_id, a.mode_id into v_busy, v_mode from public.player_alive_room(uid) a;
  if v_busy is not null then
    if v_mode = 'ranked' then
      return jsonb_build_object('status', 'matched', 'tournament_id', v_busy);
    end if;
    return jsonb_build_object('status', 'busy', 'tournament_id', v_busy, 'mode_id', v_mode);
  end if;
  perform public.release_other_lobbies(uid, null, false);

  v_p := public.ranked_ensure_player(uid);
  insert into public.ranked_queue (user_id, rating) values (uid, v_p.rating)
    on conflict (user_id) do update set last_seen = now(), rating = excluded.rating;
  return public.ranked_poll();
end;
$$;

-- ───────────── "Salir del partido" desde afuera del juego ─────────────

create or replace function public.abandon_active()
returns void
language plpgsql security definer set search_path to ''
as $$
declare uid uuid := (select auth.uid()); v_tournament uuid; v_match uuid;
begin
  if uid is null then raise exception 'unauthenticated'; end if;
  select a.tournament_id into v_tournament from public.player_alive_room(uid) a;
  if v_tournament is null then return; end if;  -- nada que abandonar → idempotente

  -- `abandon` resuelve por partido: el tuyo más reciente de ese torneo (en ranked hay uno solo).
  select m.id into v_match
    from public.matches m
    join public.participants p on p.tournament_id = m.tournament_id and p.user_id = uid and p.is_bot = false
    where m.tournament_id = v_tournament
      and (m.home_participant_id = p.id or m.away_participant_id = p.id)
    order by (m.status = 'finished'), m.created_at desc
    limit 1;
  if v_match is null then
    -- Torneo armándose, sin partidos todavía: tu lugar lo toma un bot igual.
    update public.participants set is_bot = true, abandoned = true
      where tournament_id = v_tournament and user_id = uid and is_bot = false;
    return;
  end if;
  perform public.abandon(v_match);
end;
$$;
revoke all on function public.abandon_active() from public, anon;
grant execute on function public.abandon_active() to authenticated;
