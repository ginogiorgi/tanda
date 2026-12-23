# TANDA
Real-time multiplayer World Cup trivia; each question = a penalty. "Multinational app" quality, own identity "B · Programa de partido". Product/rules `docs/BRIEF.md`, architecture+contracts `SPEC.md`, current state `TODO.md`.

## Work protocol (resumable)
- Session start shows `TODO.md` › `## Now`; how to run/deploy: same file.
- After a change: `~/.claude/bin/check` green (only failures are printed) + build, rewrite `## Now` if state changed, descriptive commit.
- Before any big architecture change: stop, ask Gino.
- Worktrees (tandas): rebase on `origin/main` + full tests before merge (Gino 15/11).

## Stack
Next.js App Router + strict TS · Supabase (Postgres/Auth/Realtime/RLS/pg_cron; authoritative logic in plpgsql RPC, no Edge Functions in v1) · Vercel · Tailwind · CSS animations (no Framer Motion) · Vitest · pnpm.

## Cmds (keep names)
`pnpm dev` · `build` · `lint` · `typecheck` (tsc --noEmit) · `test` (Vitest, game+tournament engine) · `test:db` (Vitest vs local Postgres; `pnpm db:start && pnpm db:reset` first) · `test:e2e` (Playwright + axe on public pages, system Chrome)

## Brand (Tanda 2.0 "B · Programa de partido")
- Paper `--bg #EDE9DF`, ink `--ink/--fg #141414`, print red `--brand #D7261E` (small text: `brand-ink`), blue `--blue #1F3FA8`. Tokens in `app/globals.css`; ALWAYS token classes (`bg-bg`, `text-fg`, `border-ink`, `bg-brand`…), never loose hex nor Tailwind `white/black`.
- Fonts: Big Shoulders (`font-display`: headlines/scoreboards/buttons, uppercase) + Instrument Sans (`font-sans`, reading). `font-mono` = same sans w/ tabular figures.
- Language: hard ink borders (`border-2 border-ink`), small radii (4–6px), offset shadow no blur (`shadow-card`/`shadow-pop`, button "prints" on press), dot-pattern bg. No gold gradients, glows, glassmorphism.
- Primitives `components/ui/*` + `components/brand/Wordmark`: reuse before inventing styles.
- Dev visual kit `/dev/kit` (404 in prod): review UI changes there.
- Icons/crests: `scripts/brand/build_icons.py`, `scripts/crests/build_crests.py` w/ `assets/fonts/BigShouldersDisplay-Black.ttf` (OFL).

## Screens, nav, layouts (feedback 14/11; see `docs/DESIGN-RULES.md`)
- Screen map `lib/nav/routes.ts` (title, parent, group). Every new page goes there (`routes.test.ts` enforces); "back" drawn by `components/ui/ScreenHeader`.
- Single layout (feedback 2/3/4): page scrolls the DOCUMENT, never a panel. Footer on menu/site screens (mounted by layouts `(app)`/`(auth)`/`(site)`, 404 and error, in flow: at bottom w/o scroll if content fits, scrolling if not), never in game `(game)`. Heavy subtrees (Canvas) at fixed tree position. Screens `<Page width="form|content|wide">`; game in `<GameStage>` (one viewport, `absolute` layers inside). No `fixed`/`sticky` except `data-layer` bg|overlay|header (lint + `e2e/_layout.ts`). Route groups `app/(app)`, `app/(game)`, `(auth)`, `(site)`.
- Navigation ONLY via `useNav()` (`lib/nav/useNav.ts`); `useRouter` lint-banned outside `lib/nav`.
- Server session ONLY via `getSession()` (`lib/supabase/session.ts`, local `getClaims`); `auth.getUser()` lint-banned. Vercel functions in `gru1` (`vercel.json`) = DB region (sa-east-1).

## Conventions (Pyrux)
- TS strict: never `any`, `as any`, `@ts-ignore`.
- Tailwind only, never inline CSS. Animations in CSS (keyframes in `globals.css` / transforms), not `useEffect`; respect `prefers-reduced-motion`.
- Mobile-first.
- `"use client"` only w/ real interactivity. `page.tsx` = Server Component composing directly; no `*PageClient.tsx`.
- UI in rioplatense ES; identifiers + code in EN.

## Non-negotiable gotchas
- Timing + evaluation ONLY server-side. Client never decides results.
- `correct_index` NEVER reaches client (neither SELECT nor Broadcast) until penalty is `resolved`.
- RLS on all tables. Game writes only via `SECURITY DEFINER` RPCs validating membership + time window.
- Engine (`lib/engine/`) = pure deterministic TS (seeded randomness) → testable offline. It is the rule source and runs guest mode (client-side, §8.4). Authoritative multiplayer path runs in PLPGSQL (`SECURITY DEFINER` RPC), NOT Edge Functions (scalability, SPEC §1.2/§1.3): SQL = faithful ports of the engine, verified by parity vs TS (mulberry32 RNG bit-perfect). v1 has no Edge Functions.
- Game timings single source: `TIMING` (`lib/engine/timing.ts`) ↔ `public.game_timing()` (parity in `supabase/tests/timing.test.ts`); lobby wait per mode (`game_modes.lobby_seconds` ↔ `FORMATS[m].lobbyS`, 30 s). No `interval 'N seconds'` in new migrations (`pnpm db:check-migrations` rejects).
- Penalty resolves only at 10s (never earlier, even if both answered; feedback 3). Then: play w/o card (`TIMING.revealS`) → card `resultCardS` → next penalty (`betweenPenalsS` = sum). Client pokes via `fire()` (`lib/supabase/fire.ts`): `supabase.rpc()` is lazy, `void supabase.rpc(...)` sends NOTHING (lint). Answer NOT changeable: first tap fixed (F10/10.11; `select_option` rejects w/ `already_answered`); speed measured by server `selected_at` of that single selection. Client freezes counter at tap instant.
- Penalty resolution idempotent (lock `FOR UPDATE SKIP LOCKED` on penalty row), only when `now()≥deadline`; triggered by client poke or `pg_cron` `tick()`.
- Disconnect ≠ abandon: disconnect → random answer until reconnect (no bot); Abandonar button → bot w/ its nation's difficulty. No auto-abandon.
- Bot-vs-bot simulated instantly; only matches w/ ≥1 human run realtime, w/ shared round clock syncing all humans.
- 3D only in 2 places: avatar creator + penalty scene (pitch/goal/keeper/kicker/ball). Rest 2D. R3F code-split; character = CC0 GLB by Quaternius (`public/models/avatar/`, built by `scripts/avatar/build-glb.mts`; Gino's decision, Tanda 2.0), NO 3D fallback: while GLB loads, neutral placeholder (`Scene3DSkeleton`); on failure, error w/ retry (`useGlbReady` decides before mounting canvas); instance born posed (never T-pose). Penalty scene = own geometry. Animation by own rig (`lib/avatar/rig.ts`, keyframe clips) + deterministic play (`lib/penal/shot.ts`); review at `/dev/penal`. Player avatar IS the penalty kicker/keeper. See SPEC §8.2.
- Assets (Gino 18/11): club/national crests may resemble real ones (shape, colors, stripes, initials), not exact copies (Tanda makes no money). Still BANNED: FIFA/World Cup 2026 logo, font, mascot, any emblem; only palette + feel.
- No secrets in client (`service_role`/`SUPABASE_SECRET_KEY` server/CI only).
