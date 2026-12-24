// Fase 5 — `take_tournament_question` evita las parientes directas de lo que ya salió en el torneo (la misma
// pregunta reescrita o una que regala la respuesta de otra) y prefiere una categoría distinta de la última.
import { afterAll, describe, expect, it } from "vitest";
import { randomUUID } from "node:crypto";
import type { PoolClient } from "pg";
import { closePool, withRollback } from "./_db";

afterAll(closePool);

async function tournament(c: PoolClient, mode: string): Promise<string> {
  const room = randomUUID();
  await c.query(
    `insert into public.rooms (id, code, status, starts_at, mode_id) values ($1, $2, 'in_progress', now(), $3)`,
    [room, `T${room.slice(0, 5).toUpperCase()}`, mode],
  );
  const { rows } = await c.query<{ id: string }>(
    `insert into public.tournaments (room_id, seed, mode_id) values ($1, 4242, $2) returning id`,
    [room, mode],
  );
  return rows[0]!.id;
}

describe("take_tournament_question: variedad", () => {
  for (const mode of ["worldcup", "arg"]) {
    it(`${mode}: no junta parientes ni repite categoría consecutiva`, async () => {
      await withRollback(async (c) => {
        const t = await tournament(c, mode);
        const taken: { key: string; related: string[]; category: string }[] = [];
        for (let i = 0; i < 40; i++) {
          const diff = (["easy", "medium", "hard"] as const)[i % 3];
          const { rows } = await c.query<{ key: string; related: string[]; category: string }>(
            `with t as (select public.take_tournament_question($1, $2::public.difficulty, $3) as id)
             select q.source_key as key, q.related, q.category from t join public.questions q on q.id = t.id`,
            [t, diff, 1000 + i],
          );
          taken.push(rows[0]!);
        }
        const keys = new Set(taken.map((x) => x.key));
        expect(keys.size).toBe(40);
        expect(taken.flatMap((x) => x.related).filter((k) => keys.has(k))).toEqual([]);
        for (let i = 1; i < taken.length; i++) expect(taken[i]!.category).not.toBe(taken[i - 1]!.category);
      });
    });
  }

  it("bloquea solo a las parientes directas, no a las parientes de las parientes", async () => {
    await withRollback(async (c) => {
      // Cadena A~B~C sola en el banco: después de A tiene que salir C, y B queda para el final.
      await c.query("update public.questions set retired = true where mode_id = 'worldcup'");
      await c.query(
        `insert into public.questions (mode_id, source_key, category, difficulty, prompt, options, correct_index, related)
         values ('worldcup', 't-a', 'x', 'easy', 'A', '["1","2","3"]', 0, '{t-b}'),
                ('worldcup', 't-b', 'y', 'easy', 'B', '["1","2","3"]', 0, '{t-a,t-c}'),
                ('worldcup', 't-c', 'x', 'easy', 'C', '["1","2","3"]', 0, '{t-b}')`,
      );
      const t = await tournament(c, "worldcup");
      await c.query(
        "insert into public.tournament_questions (tournament_id, question_id) select $1, id from public.questions where source_key = 't-a'",
        [t],
      );
      const take = async () =>
        (
          await c.query<{ key: string }>(
            `with t as (select public.take_tournament_question($1, 'easy', 7) as id)
             select q.source_key as key from t join public.questions q on q.id = t.id`,
            [t],
          )
        ).rows[0]!.key;
      expect(await take()).toBe("t-c");
      expect(await take()).toBe("t-b");
    });
  });
});
