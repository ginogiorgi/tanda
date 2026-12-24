// Reloj por partido: dentro de una fecha cada partido abre su próximo penal `betweenPenalsS` después del
// anterior, sin esperar a los demás. Todos se esperan recién al final de la fecha. Antes, una segunda chance
// en cualquier partido frenaba a toda la sala.
import { afterAll, describe, expect, it } from "vitest";
import type { PoolClient } from "pg";
import { TIMING } from "@/lib/engine/timing";
import { closePool, withRollback } from "./_db";
import { startRealTournament } from "./_fixtures";

afterAll(closePool);

interface Row {
  id: string;
  status: string;
  gap: number | null;
  penalty: string | null;
  pen_status: string | null;
  idx: number | null;
  question: string | null;
}

/** Partidos humanos de la fecha en juego con su último penal. */
async function matches(c: PoolClient, t: string): Promise<Row[]> {
  const { rows } = await c.query<Row>(
    `select m.id, m.status, extract(epoch from m.next_penal_at - now())::float8 gap,
            pe.id penalty, pe.status pen_status, pe.idx, pe.question_id question
       from public.matches m
       left join lateral (select * from public.penalties p where p.match_id = m.id order by p.idx desc limit 1) pe on true
      where m.tournament_id = $1 and not m.is_bot_only and pe.id is not null
      order by m.id`,
    [t],
  );
  return rows;
}

const deadlineOf = async (c: PoolClient, t: string) =>
  (await c.query<{ s: number | null }>("select extract(epoch from round_deadline - now())::float8 s from public.tournaments where id = $1", [t]))
    .rows[0]!.s;

/** Los dos lados aciertan (`ok`) o los dos fallan (→ segunda chance) y se vence el penal. */
async function close(c: PoolClient, penalty: string, ok: boolean): Promise<void> {
  await c.query("delete from public.bot_intents where penalty_id = $1", [penalty]);
  await c.query(
    `insert into public.penalty_answers (penalty_id, participant_id, option_index, selected_at, is_correct, is_random, phase)
     select pe.id, p.pid, case when $2 then q.correct_index else (q.correct_index + 1) % 3 end, now(), $2, false, 'first'
       from public.penalties pe join public.questions q on q.id = pe.question_id
       cross join lateral (values (pe.kicker_participant_id), (pe.keeper_participant_id)) p(pid)
      where pe.id = $1`,
    [penalty, ok],
  );
  await c.query("update public.penalties set deadline = now() - interval '1 second' where id = $1", [penalty]);
  await c.query("select public.resolve_penalty($1)", [penalty]);
}

/** Torneo con 3 humanos y la primera fecha abierta. */
async function opened(c: PoolClient): Promise<{ t: string; ms: Row[] }> {
  const { tournamentId: t } = await startRealTournament(c, 3);
  await c.query("update public.tournaments set round_deadline = now() - interval '1 second' where id = $1", [t]);
  await c.query("select public.open_next_round($1)", [t]);
  return { t, ms: await matches(c, t) };
}

const due = (c: PoolClient, match: string) =>
  c.query("update public.matches set next_penal_at = now() where id = $1", [match]);

describe("reloj por partido", () => {
  it("una segunda chance en un partido no frena a los demás", async () => {
    await withRollback(async (c) => {
      const { t, ms } = await opened(c);
      expect(ms.length).toBeGreaterThanOrEqual(2);
      const [slow, fast] = ms as [Row, Row];
      await close(c, slow.penalty!, false);
      await close(c, fast.penalty!, true);

      let now = await matches(c, t);
      expect(now.find((m) => m.id === slow.id)).toMatchObject({ pen_status: "second_chance", gap: null });
      expect(now.find((m) => m.id === fast.id)!.gap).toBe(TIMING.betweenPenalsS);
      expect(await deadlineOf(c, t)).toBeNull(); // la fecha sigue

      await due(c, fast.id);
      await c.query("select public.open_next_round($1)", [t]);
      now = await matches(c, t);
      expect(now.find((m) => m.id === fast.id)).toMatchObject({ idx: fast.idx! + 1, pen_status: "open", gap: null });
      expect(now.find((m) => m.id === slow.id)).toMatchObject({ idx: slow.idx, pen_status: "second_chance" });
    });
  });

  it("no abre antes de tiempo aunque un cliente lo pida", async () => {
    await withRollback(async (c) => {
      const { t, ms } = await opened(c);
      await close(c, ms[0]!.penalty!, true);
      await c.query("select public.open_next_round($1)", [t]);
      expect((await matches(c, t)).find((m) => m.id === ms[0]!.id)!.idx).toBe(ms[0]!.idx);
    });
  });

  it("la pregunta se comparte solo entre partidos que abren juntos", async () => {
    await withRollback(async (c) => {
      const { t, ms } = await opened(c);
      expect(new Set(ms.map((m) => m.question)).size).toBe(1);
      for (const m of ms) await close(c, m.penalty!, true);

      // El primero se adelanta; su penal 2 ya no abre "en este instante" cuando les toca a los otros.
      await due(c, ms[0]!.id);
      await c.query("select public.open_next_round($1)", [t]);
      await c.query("update public.penalties set started_at = now() - interval '3 seconds' where match_id = $1 and status = 'open'", [ms[0]!.id]);
      for (const m of ms.slice(1)) await due(c, m.id);
      await c.query("select public.open_next_round($1)", [t]);

      const now = await matches(c, t);
      expect(now.every((m) => m.idx === ms[0]!.idx! + 1)).toBe(true);
      const ahead = now.find((m) => m.id === ms[0]!.id)!.question;
      const rest = new Set(now.filter((m) => m.id !== ms[0]!.id).map((m) => m.question));
      expect(rest.size).toBe(1);
      expect(rest.has(ahead)).toBe(false);
    });
  });

  it("dos penales seguidos de un partido no repiten categoría aunque otro partido saque preguntas en el medio", async () => {
    await withRollback(async (c) => {
      const { t, ms } = await opened(c);
      const pair = ms.slice(0, 2).map((m) => m.id);
      for (let i = 0; i < 8; i++) {
        const id = pair[i % 2]!;
        const m = (await matches(c, t)).find((x) => x.id === id)!;
        if (m.status === "finished") continue;
        await close(c, m.penalty!, true);
        await c.query("update public.penalties set started_at = started_at - interval '3 seconds' where status = 'open'");
        await due(c, id);
        await c.query("select public.open_next_round($1)", [t]);
      }
      const { rows } = await c.query<{ match_id: string; category: string }>(
        `select pe.match_id, q.category from public.penalties pe join public.questions q on q.id = pe.question_id
          where pe.match_id = any($1) order by pe.match_id, pe.idx`,
        [pair],
      );
      expect(rows.length).toBeGreaterThan(6);
      for (let i = 1; i < rows.length; i++) {
        if (rows[i]!.match_id === rows[i - 1]!.match_id) expect(rows[i]!.category).not.toBe(rows[i - 1]!.category);
      }
    });
  });

  it("la fecha termina recién cuando terminaron todos sus partidos", async () => {
    await withRollback(async (c) => {
      const { t, ms } = await opened(c);
      const [first, ...others] = ms as [Row, ...Row[]];
      // El primero juega su tanda entera mientras los demás siguen en el penal 1.
      for (let i = 0; i < 60; i++) {
        const m = (await matches(c, t)).find((x) => x.id === first.id)!;
        if (m.status === "finished") break;
        if (m.pen_status === "resolved") {
          await due(c, m.id);
          await c.query("select public.open_next_round($1)", [t]);
        } else {
          await c.query("update public.penalties set deadline = now() - interval '1 second' where id = $1", [m.penalty]);
          await c.query("select public.resolve_penalty($1)", [m.penalty]);
        }
      }
      const now = await matches(c, t);
      expect(now.find((x) => x.id === first.id)).toMatchObject({ status: "finished", gap: null });
      for (const o of others) expect(now.find((x) => x.id === o.id)).toMatchObject({ idx: o.idx, pen_status: "open" });
      expect(await deadlineOf(c, t)).toBeNull();

      // Terminan los otros → ahí sí, un solo arranque para todos.
      for (let i = 0; i < 200 && (await deadlineOf(c, t)) === null; i++) {
        await c.query(
          `update public.penalties pe set deadline = now() - interval '1 second' from public.matches m
            where m.id = pe.match_id and m.tournament_id = $1 and pe.status in ('open', 'second_chance')`,
          [t],
        );
        await c.query("update public.matches set next_penal_at = now() where tournament_id = $1 and next_penal_at is not null", [t]);
        await c.query("select public.tick()");
      }
      expect(await deadlineOf(c, t)).toBe(TIMING.betweenMatchesS);
      expect((await matches(c, t)).every((m) => m.status === "finished")).toBe(true);
    });
  });
});
