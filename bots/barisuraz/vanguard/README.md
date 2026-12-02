# Vanguard (`bots/barisuraz/vanguard`)

Clean-room 3v3 Capture the Flag bot for Soldat Reloaded (Gather rules), built in Odin (`package bot`) for deterministic WASM32 execution.

## Architecture

- **Dynamic Compute Bank & Fair Rollover Pipeline (`bot/bot.odin`)**: Maintains a deterministic virtual bank (`2,400 M` cap, `+40 M`/tick) clamped against `lib.instructions_left()` with a `6 M` post-command reserve and per-soldier fuel guards. Executes causally each tick (`combat_pre_positioning` -> `nav_plan_move` -> `combat_decide_action`) with runner-first priority, local-blast-gated pole-camper caps (`380` steps), and exact `future_planned` rollover so unused steps flow to active runners without starving teammates.
- **24-Map Segment-Tested Dijkstra & Climb Reserve (`bot/nav_field.odin`)**: Precomputes polygon AABBs, body-fit passability, `NO_FLOOR` height scans, symmetric segment-tested 8-direction edge tables (eliminating thin-wall leaks and respecting `Only_Flaggers`/`Not_Flaggers`/`Hurts_Flaggers`/`Deadly`/`Lava`), per-field jet-climb fuel reserve tables (`climbs[]`), and midfield-side standoff perches.
- **Continuous Per-Tick Trajectory Optimizer & Bellman Q-Slack Gradients (`bot/nav_plan.odin`)**:
  - **Wall-Exact Bellman Q-Slack Gradients**: `field_descent_dir` traverses `edges_normal`/`edges_flag` with two-pass Q-slack weighting (`q_k = v_cost + edge_cost`, `w_k = max(0, best_q + 1.15 - q_k)`), eliminating thin-floor/ceiling gradient leaks and flat-ground upward air bias.
  - **Physics-Complete Motion Primitives**: Fuel-free `Jump_Side -> Roll_Back` backflips, low-ceiling `.Skim_Backflip` / `.Pilot_Skim` (`frame >= 6`, `~2.5 px` head rise), true vertical `move_jump` (`.Vault_Jump`, `.Power_Climb`, frames `1..14`), hover-jet cycles, and two-phase `.Breaker` grab-and-escape rollouts along `FIELD_OWN_BASE_FLAGGER`.
  - **Continuous Refinement**: Every alive soldier refines its `H = 80/64/40` plan each tick via shifted-plan `Step A`, adaptive `Step B` (11/12-seed cold vs 2-seed warm with local-blast hazard gating), and `Step C` fine-grained `6..32t` checkpoint-local segment mutations with phase-safe plan-tail splicing.
- **CTF Macro & Team Tactics (`bot/strategy.odin`)**: All-Desert Eagles + USSOCOM Gather loadouts; role-sticky `Carrier`, `Breaker`, `Hunter`, `Retriever`, `Blocker`, and `Escort` coordination; velocity-led enemy carrier tracking on `FIELD_DYN_0`; 2v1 contested loose-flag retrievals; safe forward-only medikit detours; and forward-only dying `Flag_Throw` relays.
- **Spread-Cancelled Ensemble Ballistics & Frag Solver (`bot/combat.odin`, `bot/grenades.odin`)**: Exact deterministic spread, movement-inaccuracy, bink, and post-integration aim rounding inversion; 6-hypothesis target trajectory prediction (`lib.Sim` exact `H0` + friction-accurate kinematic branches) with curved ballistic integration; anti-overkill `incoming_damage`/`claimed_damage` sharing; loose-flag re-grab/return-denial target priority; standing rifle-butt execution & crouch immunity; and out-of-duel bounce-simulated frag grenades with a 95 px friendly veto.

## Verified Benchmarks (v13)

- **Precheck & WASM Build**: `node tools/check.mjs --dir bots/barisuraz/vanguard` -> `ok` (0 problems); `build/vanguard.wasm` = **550 KB** (`< 4 MB`).
- **PR CI Smoke (`tools/smoke.mjs`, 24 x 3-min metered WASM matches)**:
  - `starter`: **4-0-0** (`40:0`) | `stock-aimbot`: **4-0-0** (`34:0`) | `fr-nav`: **4-0-0** (`37:0`)
  - `flagrun-v2`: **1-3-0** (`4:1`) | `flagrun-v2-mid`: **3-1-0** (`6:2`) | `flagrun-v2-max`: `0-2-2` (`4:10`)
  - Metered compute: `mean 35.4 M / 40 M`, `peak 108.2 M`, `mapLoad 409.3 M / 10,000 M`, **0 overruns**, **0 traps**.
- **Metered WASM Gate 1 vs `flagrun-v2-max` (4 maps, seed 1, alpha)**:
  - `2W-2L` (`31:30` caps): `ctf_Mint` **W 7-3** (`35.02M`), `ctf_Rotten` **W 10-8** (`37.34M`), `ctf_Guardian` L 5-9 (`35.63M`), `ctf_Ash` L 9-10 (`39.43M`); **0 overruns**, **0 traps**.
- **Metered WASM Quick Gauntlet (`runner/gauntlet.mjs --quick`, 36 x 10-min matches)**:
  - Provisional League: **Platinum** (`-225 [-410, -44]` top-scale, **0 overruns**, **0 traps** across all 36 matches)
  - `starter`: **6-0-0** (`60:0`) | `stock-aimbot`: **6-0-0** (`60:0`) | `fr-nav`: **6-0-0** (`60:1`)
  - `flagrun-v2`: **4-2-0** (`29:13`) | `flagrun-v2-mid`: `2-1-3` (`21:18`) | `flagrun-v2-max`: `1-0-5` (`25:37`)
- **Full 24-Map Native Benchmark vs `house/flagrun-v2-max` (48 x 10-min matches, seed 1, both sides)**:

| Split | Matches | W-D-L | Captures | Kill Diff |
|---|---:|---|---:|---:|
| Dev (6 maps) | 12 | `5-2-5` | `60:65` | `+57` (`2,120:2,063`) |
| Validation (6 maps) | 12 | `3-0-9` | `58:83` | `+150` (`1,850:1,700`) |
| Unseen Pool 12 (12 maps) | 24 | `8-6-10` | `87:91` | `+149` (`3,703:3,554`) |
| **Total (24 maps)** | **48** | **`16-8-24` (20.0 pts)** | **`205:239`** | **`+356` (`7,673:7,317`)** |
