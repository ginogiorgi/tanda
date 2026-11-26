"use client";

import Link from "next/link";
import { useState } from "react";
import { useNav } from "@/lib/nav/useNav";
import { browserClient } from "@/lib/supabase/lazy";
import { Button, buttonVariants } from "@/components/ui/Button";

/**
 * Partido en curso visto desde afuera del juego (Home y Jugar). Volver, o SALIR: el torneo sigue para los
 * demás y tu lugar lo toma un bot (en ranked, perdés el partido). Confirma en dos toques, como Abandonar.
 * Antes no había forma de salir sin entrar al penal, y entrar a otro modo te dejaba en dos partidos.
 */
export function ActiveMatchActions({ compact = false }: { compact?: boolean }) {
  const nav = useNav();
  const [confirming, setConfirming] = useState(false);
  const [leaving, setLeaving] = useState(false);
  const [failed, setFailed] = useState(false);

  async function onLeave() {
    if (!confirming) {
      setConfirming(true);
      return;
    }
    setLeaving(true);
    setFailed(false);
    const { error } = await (await browserClient()).rpc("abandon_active");
    if (error) {
      setLeaving(false);
      setConfirming(false);
      setFailed(true);
      return;
    }
    nav.refresh();
  }

  return (
    <div className="flex w-full flex-col items-stretch gap-2" data-testid="active-match">
      <Link
        href="/partido"
        className={buttonVariants({ variant: "primary", size: "lg", className: compact ? undefined : "h-14 text-2xl" })}
      >
        Volver al partido
      </Link>
      <Button variant="outline" size="lg" onClick={() => void onLeave()} disabled={leaving}>
        {leaving ? "Saliendo…" : confirming ? "¿Seguro? Tocá de nuevo para salir" : "Salir del partido"}
      </Button>
      {confirming && !leaving && (
        <p className="text-center text-xs text-fg-muted">Tu lugar lo toma un bot. En ranked, perdés el partido.</p>
      )}
      {failed && (
        <p role="alert" className="text-center text-sm font-semibold text-brand-ink">
          No pudimos sacarte. Probá de nuevo.
        </p>
      )}
    </div>
  );
}
