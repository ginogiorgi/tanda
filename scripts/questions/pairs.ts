/**
 * Relaciones entre preguntas: el mismo hecho escrito distinto, la misma plantilla o una que regala la
 * respuesta de la otra. Las usan `questions:check` (reporte) y `build-seed` (columna `questions.related`,
 * con la que el sorteo evita juntarlas en un torneo).
 *
 * Van de a pares y NO en grupos: encadenando pares (A~B, B~C…) un solo "tema" llegó a juntar 274 de las
 * 998 del Mundial, y al salir una el sorteo dejaba afuera a las otras 273.
 */
import { z } from "zod";
import { questionSchema } from "../../lib/catalog/schema";

export type Question = z.infer<typeof questionSchema>;

const STOP = new Set(
  (
    "el la los las un una unos unas de del al a en y o que qué cual cuál cuales cuáles quien quién " +
    "como cómo cuanto cuánto cuantos cuántos cuantas cuántas por para con se su sus es fue fueron " +
    "ser lo le les mundial copa selección seleccion equipo club partido historia año"
  ).split(" "),
);

function tokens(s: string): Set<string> {
  return new Set(
    s
      .toLowerCase()
      .normalize("NFD")
      .replace(/[̀-ͯ]/g, "")
      .replace(/[^a-z0-9 ]/g, " ")
      .split(/\s+/)
      .filter((t) => t.length > 1 && !STOP.has(t)),
  );
}

function jaccard(a: Set<string>, b: Set<string>): number {
  if (a.size === 0 && b.size === 0) return 1;
  let inter = 0;
  for (const t of a) if (b.has(t)) inter++;
  return inter / (a.size + b.size - inter);
}

const norm = (s: string) => s.trim().toLowerCase().normalize("NFD").replace(/[̀-ͯ]/g, "");

export interface Pair {
  a: Question;
  b: Question;
  score: number;
  why: "enunciado" | "misma respuesta" | "filtra la respuesta" | "mismo año y respuesta";
}

/** ¿El enunciado `prompt` nombra la respuesta correcta `answer`? (palabra completa, sin tildes). */
function names(prompt: string, answer: string): boolean {
  const a = norm(answer);
  if (a.length < 4 || /^\d+$/.test(a)) return false;
  return new RegExp(`(^|[^a-z0-9])${a.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}([^a-z0-9]|$)`).test(norm(prompt));
}

/** Números del enunciado (años, cantidades): si difieren, es otro dato aunque la plantilla sea igual. */
function numbers(t: Set<string>): string {
  return [...t].filter((x) => /^\d+$/.test(x)).sort().join(",");
}

const YEAR = /^(19[3-9]\d|20\d\d)$/;

/** Ganar/perder un título es el mismo hecho → un solo token. */
const TITLE = new Set(
  "campeon campeona campeones gano gana ganar ganaron ganador consagro final finales titulo subcampeon subcampeona perdio vencio levanto".split(
    " ",
  ),
);

/** Respuestas que son una cantidad: que dos preguntas de 2022 den "Dos" no las hace parientes. */
const COUNT = /\d|^(un|uno|una|dos|tres|cuatro|cinco|seis|siete|ocho|nueve|diez|once|doce|trece|catorce|quince|dieci\w+|veint\w+|ningun\w*)( |$)/;

const HOST_Q = /organiz|sede|se jugo|se juega|en que pais/;

/** "¿Qué selección ganó el Mundial 1962 en Chile?" regala "¿Qué país organizó el Mundial 1962?". */
function hostLeak(a: Question, b: Question): boolean {
  if (!HOST_Q.test(norm(b.prompt))) return false;
  const host = norm(b.options[b.answer]!);
  return new RegExp(`(^|[^a-z0-9])en ${host.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}([^a-z0-9]|$)`).test(norm(a.prompt));
}

/**
 * ¿Hablan del mismo hecho aunque se parezcan poco? Comparten un año y ≥ 10% del resto del texto
 * (sin años ni las palabras de las respuestas, que justamente son lo que se filtra).
 */
function sameEvent(a: Question, b: Question, ta: Set<string>, tb: Set<string>): boolean {
  const ya = [...ta].filter((t) => YEAR.test(t));
  if (!ya.some((y) => tb.has(y))) return false;
  if (hostLeak(a, b) || hostLeak(b, a)) return true;
  const skip = new Set([...tokens(a.options[a.answer]!), ...tokens(b.options[b.answer]!)]);
  // Ganar/perder un título es el mismo hecho ("perdió la final ante Francia" ↔ "¿quién fue campeón?").
  const rest = (t: Set<string>) =>
    new Set([...t].filter((x) => !YEAR.test(x) && !skip.has(x)).map((x) => (TITLE.has(x) ? "·titulo" : x)));
  return jaccard(rest(ta), rest(tb)) >= 0.1;
}

export function nearDuplicates(qs: Question[]): Pair[] {
  const tk = qs.map((q) => tokens(q.prompt));
  const nums = tk.map(numbers);
  const ans = qs.map((q) => norm(q.options[q.answer]!));
  const years = tk.map((t) => [...t].filter((x) => YEAR.test(x)));
  const out: Pair[] = [];
  for (let i = 0; i < qs.length; i++) {
    for (let j = i + 1; j < qs.length; j++) {
      const s = jaccard(tk[i]!, tk[j]!);
      const sameFacts = nums[i] === nums[j] || ans[i] === ans[j];
      if (s >= 0.6 && sameFacts) out.push({ a: qs[i]!, b: qs[j]!, score: s, why: "enunciado" });
      else if (s >= 0.4 && ans[i] === ans[j]) out.push({ a: qs[i]!, b: qs[j]!, score: s, why: "misma respuesta" });
      // Filtración: dos preguntas sobre el mismo hecho donde una nombra la respuesta de la otra
      // (si salen en el mismo partido, una regala la otra).
      // Con poco texto en común (< 0.3) cuenta igual si comparten año y algo de contexto aparte de la
      // respuesta ("¿Qué DT llevó a Estudiantes a ganar la Copa de la Liga 2024?" regala "¿Qué club
      // ganó la Copa de la Liga 2024?").
      // Orden medido: `sameEvent` corta enseguida sin año compartido; `names` arma una RegExp por
      // llamada → ponerlo primero triplica el tiempo (0,54 s → 1,45 s).
      else if (
        (s >= 0.3 || sameEvent(qs[i]!, qs[j]!, tk[i]!, tk[j]!)) &&
        (names(qs[j]!.prompt, qs[i]!.options[qs[i]!.answer]!) || names(qs[i]!.prompt, qs[j]!.options[qs[j]!.answer]!))
      )
        out.push({ a: qs[i]!, b: qs[j]!, score: s, why: "filtra la respuesta" });
      // Misma respuesta y mismo año con otra redacción ("goleador en Atenas 2004" ↔ "goleador de Argentina
      // campeona olímpica 2004"): puede ser el mismo hecho o dos hechos; juntas en un torneo suenan repetidas.
      else if (ans[i] === ans[j] && !COUNT.test(ans[i]!) && years[i]!.some((y) => years[j]!.includes(y)))
        out.push({ a: qs[i]!, b: qs[j]!, score: s, why: "mismo año y respuesta" });
    }
  }
  return out.sort((x, y) => y.score - x.score);
}

/** Filtraciones lejanas: mismo año y una nombra la respuesta de la otra, sin estar relacionadas. */
export function farLeaks(qs: Question[], related: Map<string, string[]>): [Question, Question][] {
  const years = qs.map((q) => [...tokens(q.prompt)].filter((t) => YEAR.test(t)));
  const out: [Question, Question][] = [];
  for (let i = 0; i < qs.length; i++) {
    for (let j = 0; j < qs.length; j++) {
      if (i === j || !years[i]!.some((y) => years[j]!.includes(y))) continue;
      if (related.get(qs[i]!.key)?.includes(qs[j]!.key)) continue;
      if (names(qs[i]!.prompt, qs[j]!.options[qs[j]!.answer]!)) out.push([qs[i]!, qs[j]!]);
    }
  }
  return out;
}

/** Vecinas directas de cada pregunta (simétrico, ordenado). */
export function relatedOf(pairs: Pair[]): Map<string, string[]> {
  const out = new Map<string, string[]>();
  const add = (k: string, v: string) => out.set(k, [...(out.get(k) ?? []), v]);
  for (const { a, b } of pairs) {
    add(a.key, b.key);
    add(b.key, a.key);
  }
  for (const v of out.values()) v.sort();
  return out;
}
