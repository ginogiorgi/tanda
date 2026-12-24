/**
 * Validador editorial del banco de preguntas (Fase 5). Complementa `catalog:check` (schema):
 *
 *   pnpm questions:check            → reporte por modo; exit 1 si hay casi-duplicados
 *   pnpm questions:check --report   → igual, pero nunca falla (para revisar un banco en curso)
 *
 * Los pares se buscan en TODOS los bancos juntos: la ranked los mezcla, así que una
 * pregunta repetida entre `arg` y `ranked` se siente repetida igual que dentro de un banco.
 *
 * Detecta:
 *  · Casi-duplicados: Jaccard de tokens normalizados del enunciado ≥ 0.6 (con los mismos números o la
 *    misma respuesta: "Balón de Oro 2006" vs "2010" es otra pregunta), o misma respuesta correcta con
 *    enunciados parecidos (≥ 0.4). Son las preguntas que un jugador siente "repetidas".
 *  · Filtraciones: dos preguntas sobre el mismo hecho donde el enunciado de una nombra la respuesta
 *    de la otra ("¿Qué club ganó X?" + "¿Qué DT ganó X con Estudiantes?").
 *    Con poco texto en común también cuenta si comparten año y ≥10% del contexto (`sameEvent`).
 *  · Misma respuesta (que no sea una cantidad) y mismo año: el sorteo no las junta en un torneo. Las
 *    nuevas hay que mirarlas a mano con `--same-year`: algunas son el mismo hecho con otra redacción.
 *  · Posibles filtraciones lejanas (informativo): una nombra la respuesta de la otra y comparten año
 *    pero casi nada más ("Argentina jugó en 2022" vs "¿quién ganó 2022?"): pistas débiles, no
 *    cuentan como relacionadas; se listan con `--leaks` para revisarlas a mano.
 *  · Balance de categorías (alerta si una supera el 25% del banco).
 *  · Posición de la correcta (alerta si alguna posición se aleja >5 pp del tercio).
 *  · Pirámide de dificultad (easy ≥ medium ≥ hard ≥ very_hard).
 */
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { z } from "zod";
import { DIFFICULTIES, QUESTION_BANKS, questionSchema } from "../../lib/catalog/schema";
import { farLeaks, nearDuplicates, relatedOf } from "./pairs";

const root = join(import.meta.dirname, "..", "..");
const reportOnly = process.argv.includes("--report");
const listLeaks = process.argv.includes("--leaks");
const listSameYear = process.argv.includes("--same-year");
const pairsOut = process.argv.includes("--pairs") ? process.argv[process.argv.indexOf("--pairs") + 1] : undefined;
const allPairs: { a: string; b: string; why: string }[] = [];

const pct = (n: number, d: number) => `${((100 * n) / d).toFixed(1)}%`;

// Pares ya revisados a mano (misma plantilla, distinto dato): no se vuelven a reportar.
const reviewed = new Set(
  (JSON.parse(readFileSync(join(root, "data/questions/reviewed-pairs.json"), "utf8")) as { pairs: [string, string][] }).pairs.map(
    ([a, b]) => `${a}|${b}`,
  ),
);

let failed = false;
const banks = QUESTION_BANKS.filter((mode) => existsSync(join(root, `data/questions/${mode}.json`))).map((mode) => {
  const rawText = readFileSync(join(root, `data/questions/${mode}.json`), "utf8");
  const raw: unknown = JSON.parse(rawText);
  return { mode, qs: z.array(questionSchema).parse(raw) };
});
const all = banks.flatMap((b) => b.qs);
const pairs = nearDuplicates(all);
for (const d of pairs) allPairs.push({ a: d.a.key, b: d.b.key, why: d.why });

const related = relatedOf(pairs);

for (const { mode, qs } of banks) {
  console.log(`\n━━ ${mode}: ${qs.length} preguntas`);

  const cats = new Map<string, number>();
  for (const q of qs) cats.set(q.category, (cats.get(q.category) ?? 0) + 1);
  const catLine = [...cats.entries()].sort((a, b) => b[1] - a[1]);
  console.log("categorías:", catLine.map(([c, n]) => `${c} ${pct(n, qs.length)}`).join(" · "));
  for (const [c, n] of catLine) if (n / qs.length > 0.25) console.log(`  ⚠ ${c} supera el 25% (${pct(n, qs.length)})`);

  const pos = [0, 0, 0];
  for (const q of qs) pos[q.answer]!++;
  console.log("posición correcta:", pos.map((n, i) => `${"ABC"[i]} ${pct(n, qs.length)}`).join(" · "));
  for (const n of pos) if (Math.abs(n / qs.length - 1 / 3) > 0.05) console.log("  ⚠ posición desbalanceada");

  const diff = DIFFICULTIES.map((d) => qs.filter((q) => q.difficulty === d).length);
  console.log("dificultad:", DIFFICULTIES.map((d, i) => `${d} ${diff[i]}`).join(" · "));
  if (diff.some((n, i) => i > 0 && n > diff[i - 1]!)) console.log("  ⚠ la pirámide de dificultad no baja");

  const n = qs.map((q) => related.get(q.key)?.length ?? 0).filter((x) => x > 0);
  console.log(`relacionadas: ${n.length} preguntas (la que más, ${Math.max(0, ...n)})`);
  const leaks = farLeaks(qs, related);
  console.log(`posibles filtraciones (mismo año, sin relación directa): ${leaks.length}${listLeaks ? "" : " · ver con --leaks"}`);
  if (listLeaks) {
    for (const [a, b] of leaks) console.log(`  ${a.key} nombra la respuesta de ${b.key} (${b.options[b.answer]})\n    · ${a.prompt}\n    · ${b.prompt}`);
  }
}

const dups = pairs.filter(
  (d) =>
    (d.why === "enunciado" || d.why === "misma respuesta") &&
    !reviewed.has(`${d.a.key}|${d.b.key}`) && !reviewed.has(`${d.b.key}|${d.a.key}`),
);
console.log(`\n━━ entre todos los bancos\ncasi-duplicados: ${dups.length}`);
for (const d of dups.slice(0, 60)) {
  console.log(`  ${d.a.key} ~ ${d.b.key} (${d.why} ${d.score.toFixed(2)})\n    · ${d.a.prompt}\n    · ${d.b.prompt}`);
}
if (dups.length > 60) console.log(`  … y ${dups.length - 60} más`);
if (dups.length > 0) failed = true;

const sameYear = pairs.filter((d) => d.why === "mismo año y respuesta");
console.log(`mismo año y misma respuesta (nunca juntas en un torneo): ${sameYear.length}${listSameYear ? "" : " · ver con --same-year"}`);
if (listSameYear) for (const d of sameYear) console.log(`  ${d.a.key} ~ ${d.b.key}\n    · ${d.a.prompt}\n    · ${d.b.prompt}`);

if (pairsOut) writeFileSync(pairsOut, JSON.stringify(allPairs));

if (failed && !reportOnly) {
  console.error("\n✗ hay casi-duplicados (revisar arriba)");
  process.exit(1);
}
console.log("\n✓ questions:check");
