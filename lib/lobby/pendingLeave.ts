/**
 * Salida de sala en vuelo. "Salir" navega YA y el `leave_room` corre en paralelo (`useNav().leave`); si el
 * jugador toca un modo antes de que llegue, `quick_play` lo devolvía a la MISMA sala y el `leave_room`
 * aterrizaba después → sala cancelada y "Armando torneo…" para siempre (bug de entrar y salir rápido).
 * Las RPC de matchmaking esperan esta promesa antes de salir.
 */
let pending: Promise<unknown> = Promise.resolve();

export function trackLeave(p: PromiseLike<unknown>): Promise<unknown> {
  const tracked = Promise.resolve(p).catch(() => undefined);
  pending = tracked;
  return tracked;
}

export function settledLeave(): Promise<unknown> {
  return pending;
}
