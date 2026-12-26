import { act, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { BracketSnapshot, BracketTeam } from "@/lib/bracket/bracket";
import type { ScoreLivePayload } from "@/lib/realtime/score";
import { CROSSINGS_MIN_MS } from "@/lib/tournament/flow";

/**
 * Gino, 25/12: jugando solo contra bots, al quedar afuera el server simula lo que falta en un segundo.
 * "Ver cómo sigue" mostraba el cuadro un instante y te devolvía solo al resumen. Ahora del cuadro se sale
 * únicamente tocando "Volver", y se puede volver a entrar aunque el torneo ya haya terminado.
 */

let snapshot: BracketSnapshot;
let active: unknown = null;

vi.mock("@/lib/supabase/client", () => ({
  createClient: () => {
    const channel = { on: () => channel, subscribe: () => channel };
    const answer = (name: string): unknown => {
      if (name === "get_bracket") return snapshot;
      if (name === "get_active_match") return active;
      if (name === "get_match_penals") return [];
      return null;
    };
    return {
      auth: { getSession: async () => ({ data: { session: null } }) },
      realtime: { setAuth: async () => undefined },
      channel: () => channel,
      removeChannel: async () => undefined,
      rpc: (name: string) => Promise.resolve({ data: answer(name), error: null }),
    };
  },
}));
vi.mock("@/lib/nav/useNav", () => ({ useNav: () => ({ push: vi.fn(), leave: vi.fn() }) }));
vi.mock("next/navigation", () => ({ usePathname: () => "/partido" }));
vi.mock("@/components/penal/PenalLive", () => ({ PenalLive: () => <div data-testid="penal" /> }));
vi.mock("@/components/penal/usePreload3D", () => ({ usePreload3D: () => undefined }));

const { TournamentLive } = await import("./TournamentLive");

const team = (id: string, code: string, extra: Partial<BracketTeam> = {}): BracketTeam => ({
  participant_id: id,
  user_id: id === "me" ? "u1" : null,
  is_bot: id !== "me",
  team_id: id,
  team_code: code,
  team_name: code,
  team_short: code,
  flag: null,
  crest: null,
  kit_primary: "#ffffff",
  kit_secondary: null,
  kit_tertiary: null,
  kit_pattern: null,
  accent: null,
  group_letter: "A",
  placement: null,
  eliminated_phase: null,
  ...extra,
});

function semi(id: string, slot: number, home: BracketTeam, away: BracketTeam, done: boolean): ScoreLivePayload {
  return {
    match_id: id,
    phase: "semis",
    group_letter: null,
    bracket_slot: slot,
    status: done ? "finished" : "in_progress",
    home_score: done ? 4 : 1,
    away_score: done ? 2 : 1,
    winner_participant_id: done ? home.participant_id : null,
    home,
    away,
    server_now: "2026-12-25T00:00:00Z",
  };
}

/** Perdí la semi contra ARG; la otra semi (BRA-URU) sigue o, si `over`, ya terminó todo el torneo. */
function bracket(over: boolean): BracketSnapshot {
  const me = team("me", "ECU", { eliminated_phase: "semis" });
  const [arg, bra, uru] = [team("arg", "ARG", over ? { placement: 1 } : {}), team("bra", "BRA"), team("uru", "URU")];
  return {
    tournament_id: "t",
    mode_id: "worldcup",
    format: { qualifiers_per_zone: 2, best_thirds: 8, knockout_start: "round_of_32", third_place: true, tiebreak: "gd_h2h" },
    my_participant_id: "me",
    current_phase: over ? "finished" : "semis",
    round_deadline: null,
    champion_participant_id: over ? "arg" : null,
    participants: [me, arg, bra, uru],
    matches: [semi("s1", 0, arg, me, true), semi("s2", 1, bra, uru, over)],
  };
}

/** De a 1 s: los timers que agenda un render recién existen cuando `act` termina. */
const waitS = async (seconds: number) => {
  for (let i = 0; i < seconds; i++) await act(() => vi.advanceTimersByTimeAsync(1000));
};
const viewNow = () => screen.queryByTestId("tournament-view")?.dataset.view;

beforeEach(() => {
  vi.useFakeTimers();
  active = null;
  snapshot = bracket(false);
});
afterEach(() => vi.useRealTimers());

async function toSummary() {
  render(<TournamentLive tournamentId="t" isGuest={false} />);
  await waitS(CROSSINGS_MIN_MS / 1000 + 2);
  expect(screen.getByText(/^Eliminado en /)).toBeInTheDocument();
}

describe("TournamentLive: mirar el torneo después de quedar afuera", () => {
  it("el torneo termina mientras miro → sigo en el cuadro hasta tocar Volver", async () => {
    await toSummary();
    fireEvent.click(screen.getByRole("button", { name: "Ver cómo sigue" }));
    expect(viewNow()).toBe("spectator");
    expect(screen.getByTestId("spectator-banner")).toHaveTextContent(/^Estás mirando · quedaste afuera en/);

    snapshot = bracket(true); // los bots terminaron: la próxima foto ya viene con campeón
    await waitS(30);
    expect(viewNow()).toBe("spectator");
    expect(screen.getByTestId("spectator-banner")).toHaveTextContent(/^Terminó el torneo · quedaste afuera en/);
    expect(screen.getByText("🏆")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: /Volver/ }));
    expect(screen.getByText(/^Eliminado en /)).toBeInTheDocument();
  });

  it("con el torneo ya terminado el resumen ofrece ver cómo terminó", async () => {
    snapshot = bracket(true);
    await toSummary();
    fireEvent.click(screen.getByRole("button", { name: "Ver cómo terminó" }));
    expect(viewNow()).toBe("spectator");
  });

  it("gané y falta mi próximo partido → el aviso habla de mi oponente, no de todos", async () => {
    snapshot = bracket(false);
    snapshot.participants[0]!.eliminated_phase = null;
    active = { tournament_id: "t", match_id: "s1", phase: "semis", home_score: 4, away_score: 2, penal: null };
    render(<TournamentLive tournamentId="t" isGuest={false} />);
    await waitS(3);
    active = null;
    await waitS(15);
    expect(viewNow()).toBe("bracket");
    expect(screen.getByText("Esperando a tu oponente…")).toBeInTheDocument();
    expect(screen.queryByText(/que todos terminen/)).toBeNull();
  });
});
