# Vanguard (`bots/barisuraz/vanguard`)

Clean-room 3v3 Capture the Flag bot for Soldat Reloaded (Gather rules), built in Odin (`package bot`) for deterministic WASM32 execution.

## Architecture

- **Dynamic Compute Bank & Causal Tick Pipeline (`bot/bot.odin`)**: Maintains a deterministic virtual bank (`2,400 M` cap, `+40 M`/tick) clamped against `lib.instructions_left()` with a `6 M` post-command reserve and per-soldier fuel guards. Executes causally each tick: threat/projectile tracking -> role assignment -> dynamic field refresh -> priority-sorted `combat_pre_positioning` -> `nav_plan_move` -> `combat_decide_action`, rolling unused steps from warm-started teammates into deep replans.
- **24-Map Segment-Tested Dijkstra & Climb Reserve (`bot/nav_field.odin`)**: Precomputes polygon AABBs, body-fit passability, `NO_FLOOR` height scans, symmetric segment-tested 8-direction edge tables (eliminating thin-wall leaks and respecting `Only_Flaggers`/`Not_Flaggers`/`Hurts_Flaggers`/`Deadly`/`Lava`), per-field jet-climb fuel reserve tables (`climbs[]`), and midfield-side standoff perches.
- **Two-Phase Grab-and-Escape Forward Rollouts (`bot/nav_plan.odin`)**: Uses `lib.Sim` + `lib.Sim_Snap` receding-horizon rollouts (`H = 80`) with field-steered `Pilot_*` macros, fuel-free `Jump_Side -> Roll_Back` backflips, phased doorway delays, hover-jet cycles, and focused `Step C` snapshot mutations. On `.Breaker` flag grabs, rollouts continue past the pole along `FIELD_OWN_BASE_FLAGGER` so runners brake into zero-overshoot reverse escapes instead of slamming into enemy spawn walls.
- **CTF Macro & Team Tactics (`bot/strategy.odin`)**: All-Desert Eagles + USSOCOM Gather loadouts; role-sticky `Carrier`, `Breaker`, `Hunter`, `Retriever`, `Blocker`, and `Escort` coordination; velocity-led enemy carrier tracking on `FIELD_DYN_0`; 2v1 contested loose-flag retrievals; safe forward-only medikit detours; and forward-only dying `Flag_Throw` relays.
- **Spread-Cancelled Ensemble Ballistics & Frag Solver (`bot/combat.odin`, `bot/grenades.odin`)**: Exact deterministic spread, movement-inaccuracy, bink, and post-integration aim rounding inversion; 6-hypothesis target trajectory prediction (`lib.Sim` exact `H0` + friction-accurate kinematic branches) with curved ballistic integration; anti-overkill `incoming_damage`/`claimed_damage` sharing; loose-flag re-grab/return-denial target priority; standing rifle-butt execution & crouch immunity; and out-of-duel bounce-simulated frag grenades with a 95 px friendly veto.

## Verified Benchmarks

- **Precheck & WASM Build**: `node tools/check.mjs --dir bots/barisuraz/vanguard` -> `ok` (0 problems); `build/vanguard.wasm` = **543 KB** (`< 4 MB`).
- **PR CI Smoke (`tools/smoke.mjs`, 24 x 3-min metered WASM matches)**:
  - `starter`: **4-0-0** (`40:0`) | `stock-aimbot`: **4-0-0** (`32:0`) | `fr-nav`: **4-0-0** (`35:0`)
  - `flagrun-v2`: `1-1-2` (`7:7`) | `flagrun-v2-mid`: `1-2-1` (`3:3`) | `flagrun-v2-max`: `0-1-3` (`2:8`)
  - Metered compute: `mean 31.0 M / 40 M`, `peak 133.9 M`, `mapLoad 409.3 M / 10,000 M`, **0 overruns**, **0 traps**.
- **Metered WASM Quick Gauntlet (`runner/gauntlet.mjs --quick`, 36 x 10-min matches)**:
  - Provisional League: **Master** (`0` overruns, `0` traps across all 36 matches)
  - `starter`: **6-0-0** (`60:0`) | `stock-aimbot`: **6-0-0** (`60:0`) | `fr-nav`: **6-0-0** (`60:0`)
  - `flagrun-v2`: **5-1-0** (`34:16`) | `flagrun-v2-mid`: `2-1-3` (`19:15`) | `flagrun-v2-max`: **3-1-2** (`28:27`)
- **Full 24-Map Native Benchmark vs `house/flagrun-v2-max` (48 x 10-min matches, seed 1, both sides)**:
  - Dev (6 maps): `4-3-5`, caps `59:66`, kills `2,243:2,176` (`+67`)
  - Validation (6 maps): `3-1-8`, caps `66:82`, kills `1,795:1,589` (`+206`, out-killed on 12/12 matches)
  - Unseen Pool 12 (12 maps): `4-5-15`, caps `77:93`, kills `3,793:3,725` (`+68`)
  - Combined (48 matches): `11W-9D-28L`, caps `202:241`, kills `7,831:7,490` (`+341`)
