// Bugs que llegaron por mail (22/11 y 9/12): `tick_error` con `deadlock detected` (paso bot_intents) y con
// `too_early` (paso resolve_penalty). Los dos son carreras entre `tick()` y el poke de un cliente.
//
// Como `round_race.test.ts`, necesita dos conexiones que vean commits reales → commitea su fixture, la
// borra al final y pausa el cron `tanda-tick` local mientras corre.
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { closePool, getPool } from "./_db";
import { startRealTournament } from "./_fixtures";

interface Fixture {
  roomId: string;
  tournamentId: string;
  users: string[];
  penalty: string;
}

async function setCron(active: boolean): Promise<void> {
  await getPool().query(
    "select cron.alter_job(jobid, active => $1) from cron.job where jobname = 'tanda-tick'",
    [active],
  );
}

/** Torneo real commiteado con la jornada 1 abierta y un penal humano para la carrera. */
async function committedPenalty(): Promise<Fixture> {
  const c = await getPool().connect();
  try {
    await c.query("begin");
    const t = await startRealTournament(c, 2);
    await c.query(
      "update public.tournaments set round_deadline = now() - interval '1 second' where id = $1",
      [t.tournamentId],
    );
    await c.query("select public.open_next_round($1)", [t.tournamentId]);
    const { rows } = await c.query<{ id: string }>(
      `select pe.id from public.penalties pe join public.matches m on m.id = pe.match_id
        where m.tournament_id = $1 and not m.is_bot_only and pe.status = 'open' order by pe.id limit 1`,
      [t.tournamentId],
    );
    // Las respuestas de los bots las pone cada test.
    await c.query(
      `delete from public.bot_intents where penalty_id in
        (select pe.id from public.penalties pe join public.matches m on m.id = pe.match_id where m.tournament_id = $1)`,
      [t.tournamentId],
    );
    await c.query("commit");
    return { ...t, penalty: rows[0]!.id };
  } catch (e) {
    await c.query("rollback").catch(() => {});
    throw e;
  } finally {
    c.release();
  }
}

async function cleanup(t: Fixture): Promise<void> {
  await getPool().query("delete from public.rooms where id = $1", [t.roomId]);
  await getPool().query("delete from auth.users where id = any($1::uuid[])", [t.users]);
}

const pause = (ms: number) => new Promise((r) => setTimeout(r, ms));

/** Corre `tick()` en su propia transacción y devuelve los `tick_error` que dejó y los penales con un bot
 * dado por respondido sin respuesta guardada. No commitea nada. */
async function startTick(): Promise<{
  done: Promise<{ errors: unknown[]; lost: string[] }>;
}> {
  const c = await getPool().connect();
  await c.query("begin");
  // ops_log junta los repetidos de un minuto: sin esto, un error viejo taparía el de este test.
  await c.query("delete from public.ops_events where kind = 'tick_error'");
  const done = (async () => {
    try {
      await c.query("select public.tick()");
      const { rows } = await c.query<{ detail: unknown }>(
        "select detail from public.ops_events where kind = 'tick_error'",
      );
      const lost = await c.query<{ penalty_id: string }>(
        `select bi.penalty_id from public.bot_intents bi
          where bi.materialized and not exists (
            select 1 from public.penalty_answers a
             where a.penalty_id = bi.penalty_id and a.participant_id = bi.participant_id and a.phase = bi.phase)`,
      );
      return { errors: rows.map((r) => r.detail), lost: lost.rows.map((r) => r.penalty_id) };
    } finally {
      await c.query("rollback").catch(() => {});
      c.release();
    }
  })();
  return { done };
}

describe("tick() contra el poke de un cliente", () => {
  beforeAll(() => setCron(false));
  afterAll(async () => {
    await setCron(true);
    await closePool();
  });

  it("no se bloquea con quien está resolviendo el penal de un bot (deadlock)", async () => {
    const t = await committedPenalty();
    const client = await getPool().connect();
    try {
      await client.query(
        `insert into public.bot_intents (penalty_id, participant_id, phase, scheduled_answer_at, will_be_correct, chosen_option)
         select id, keeper_participant_id, 'first', now() - interval '1 second', false, 0
           from public.penalties where id = $1`,
        [t.penalty],
      );
      // El cliente está adentro de `resolve_penalty`: ya tomó la fila del penal…
      await client.query("begin");
      await client.query("select 1 from public.penalties where id = $1 for update", [t.penalty]);
      const { done } = await startTick();
      await pause(300);
      // …y ahora materializa la respuesta del bot, igual que `resolve_penalty`.
      await client.query("select public.materialize_bot_intents($1, true)", [t.penalty]);
      await client.query("commit");

      const { errors } = await done;
      expect(errors).toEqual([]);
      const { rows } = await getPool().query(
        "select 1 from public.penalty_answers where penalty_id = $1",
        [t.penalty],
      );
      expect(rows).toHaveLength(1);
    } finally {
      await client.query("rollback").catch(() => {});
      client.release();
      await cleanup(t);
    }
  });

  it("sigue materializando al bot cuando nadie tiene tomado el penal", async () => {
    const t = await committedPenalty();
    const c = await getPool().connect();
    try {
      await c.query("begin");
      await c.query(
        `insert into public.bot_intents (penalty_id, participant_id, phase, scheduled_answer_at, will_be_correct, chosen_option)
         select id, keeper_participant_id, 'first', now() - interval '1 second', false, 0
           from public.penalties where id = $1`,
        [t.penalty],
      );
      await c.query("select public.tick()");
      const { rows } = await c.query<{ materialized: boolean; answers: number }>(
        `select bi.materialized,
                (select count(*)::int from public.penalty_answers a where a.penalty_id = bi.penalty_id) answers
           from public.bot_intents bi where bi.penalty_id = $1`,
        [t.penalty],
      );
      expect(rows).toEqual([{ materialized: true, answers: 1 }]);
    } finally {
      await c.query("rollback").catch(() => {});
      c.release();
      await cleanup(t);
    }
  });

  it("no pierde la respuesta que aparece mientras guarda las demás", async () => {
    const t = await committedPenalty();
    const client = await getPool().connect();
    const intent = (role: "keeper" | "kicker") =>
      getPool().query(
        `insert into public.bot_intents (penalty_id, participant_id, phase, scheduled_answer_at, will_be_correct, chosen_option)
         select id, ${role}_participant_id, 'first', now() - interval '1 second', false, 0
           from public.penalties where id = $1`,
        [t.penalty],
      );
    try {
      await intent("keeper");
      // Una respuesta sin commitear con la misma clave deja a tick() esperando en su insert…
      await client.query("begin");
      await client.query(
        `insert into public.penalty_answers
           (penalty_id, participant_id, option_index, selected_at, is_correct, is_random, phase)
         select id, keeper_participant_id, 0, now(), false, false, 'first' from public.penalties where id = $1`,
        [t.penalty],
      );
      const { done } = await startTick();
      await pause(300);
      // …y ahí alguien abandona: su reemplazo entra con la respuesta ya vencida.
      await intent("kicker");
      await client.query("rollback");

      const { errors, lost } = await done;
      expect(errors).toEqual([]);
      expect(lost).not.toContain(t.penalty);
    } finally {
      await client.query("rollback").catch(() => {});
      client.release();
      await cleanup(t);
    }
  });

  it("llegar tarde a un penal que pasó a segunda chance no es un error (too_early)", async () => {
    const t = await committedPenalty();
    const client = await getPool().connect();
    try {
      // Los dos erraron y el tiempo venció → al resolver, pasa a segunda chance con deadline nuevo.
      await client.query(
        `insert into public.penalty_answers
           (penalty_id, participant_id, option_index, selected_at, is_correct, is_random, phase)
         select pe.id, p.pid, (q.correct_index + 1) % 3, now(), false, false, 'first'
           from public.penalties pe join public.questions q on q.id = pe.question_id
           cross join lateral (values (pe.kicker_participant_id), (pe.keeper_participant_id)) p(pid)
          where pe.id = $1`,
        [t.penalty],
      );
      await client.query(
        "update public.penalties set deadline = now() - interval '1 second' where id = $1",
        [t.penalty],
      );
      await client.query("begin");
      await client.query("select public.resolve_penalty($1)", [t.penalty]);
      const { done } = await startTick();
      await pause(300);
      await client.query("commit");

      const { errors } = await done;
      expect(errors).toEqual([]);
      const { rows } = await getPool().query<{ status: string }>(
        "select status from public.penalties where id = $1",
        [t.penalty],
      );
      expect(rows[0]!.status).toBe("second_chance");
    } finally {
      await client.query("rollback").catch(() => {});
      client.release();
      await cleanup(t);
    }
  });
});
