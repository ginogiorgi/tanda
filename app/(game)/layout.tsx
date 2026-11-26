/**
 * Layout de JUEGO (sala, cola ranked, partido). Feedback 2 (P4): la pantalla de juego es un
 * `GameStage` de un viewport (escena, tarjeta y HUD `absolute` adentro). Sin footer (feedback 4 #10: metía
 * scroll en pleno partido en el celu). Nada `fixed`, nada de paneles con scroll propio: si una vista es más alta (bracket), scrollea
 * el documento.
 */
export default function GameLayout({ children }: { children: React.ReactNode }) {
  // Sin padding de área segura acá: sumaba alto al viewport del stage → scroll y franja de papel abajo.
  // Lo que se toca va dentro del stage con su propio margen (`bottom-[max(4%,env(safe-area-inset-bottom))]`).
  return <main className="flex w-full flex-1 flex-col">{children}</main>;
}
