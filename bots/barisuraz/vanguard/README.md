# Vanguard (`bots/barisuraz/vanguard`)

Clean-room 3v3 Capture the Flag bot for Soldat Reloaded (Gather rules), built in Odin (`package bot`) for deterministic WASM32 execution.

## Architecture (v15)

- **Bit-Exact `fast_sim_step` WASM Rollout Kernel (`bot/fast_sim.odin`)**: 3.3× faster bit-exact drop-in movement simulator (`160 B` `Fast_State` vs `752 B` `Sim_Snap`, `8×8 px` pre-binned `pt_polys`/`rad_polys`/`ray_polys` + whole-soldier `air_safe` cells + 2×2 empty-cell radius skip), skipping cosmetic `soldier_pose`/`soldier_swing`/`cover_check`/event overhead while matching `lib.sim_step` bit-for-bit on all non-parachuting ticks (falling back to `lib.sim_step` only while parachuting).
- **Dynamic Compute Bank & Fair Rollover Pipeline (`bot/bot.odin`)**: Maintains a deterministic virtual bank (`2,400 M` cap, `+40 M`/tick) clamped against `lib.instructions_left()` with a `6 M` post-command reserve, `STEP_VIRTUAL_COST = 2,850`, and `8,400–10,600` rollout steps/tick across the team (per-soldier cap `5,800`, camper cap `900`). Executes causally each tick (`combat_pre_positioning` -> `nav_plan_move` -> `combat_decide_action`) with runner-first priority and exact `future_planned` rollover.
- **24-Map Segment-Tested Dijkstra & Climb Reserve (`bot/nav_field.odin`)**: Precomputes polygon AABBs, body-fit passability, `NO_FLOOR` height scans, symmetric segment-tested 8-direction edge tables (eliminating thin-wall leaks and respecting `Only_Flaggers`/`Not_Flaggers`/`Hurts_Flaggers`/`Deadly`/`Lava`), per-field jet-climb fuel reserve tables (`climbs[]`), midfield-side standoff perches, and `Fast_Map` fine grids.
- **Reverse-Engineered Physics, Active Bullet Dodging & Continuous `H = 104` Trajectory Optimizer (`bot/nav_plan.odin`)**:
  - **Pre-Flipped `431.7 px/s` Backflips**: Accounts for the 1-tick facing delay by pre-flipping aim backward (`aim_lock_strict = true`) at `Jump_Side` `frame == 10` and triggering `Roll_Back` at `frame >= 11` with single-key `{dir_btn, .Jet}` (`0` fuel spent).
  - **Fixed Low-Ceiling `Skim_Backflip` (`frame < 9`) & `Jet_Backflip` Super-Glide**: Raises `Skim_Backflip` cutoff from `frame < 6` (`204 px/s` ground-roll trap) to `frame < 9` (`378–424 px/s` under low ceilings), adds `Jet_Backflip_Left/Right` (`Roll_Back` + `.Jet` full jet lift with `2× FLY_SPEED` thrust and no `.Fall` switch), fixes `BHop`/`Jump_Jet` (`frame < 11`), fixes `Dodge_Up_Jet` ground `.Fall` paralysis, and holds goal-ward `.Left/.Right` on drop landings to prevent `.Fall` `{0,0}` velocity wipes.
  - **Active In-Flight Bullet Dodging**: Tracks up to 4 nearest incoming non-blast enemy bullets projected within `32 px` over the next `24` ticks (zero cost on calm ticks), scores stance-aware chest intersections (`-6 px` crouch vs `-10 px` stand, `< 11 px`, `+28.0` penalty) inside `fast_sim_step` rollouts, and injects `.Crouch_Hold` and `.Dodge_Away` into Step B/C when under fire.
  - **Long-Horizon Search + Raw Tape Mutations**: Refines `H = 104 / 72 / 48` plans (`NAV_PLAN_MAX_LEN = 112`, `NAV_MAX_CKPTS = 14`) each tick via shifted-plan `Step A`, 12/13-seed cold / 2-seed warm (4-seed under incoming fire) `Step B`, and `Step C` (`220` iters) combining checkpoint-local macro mutations with 2 raw tape-mutation operators (~30%: `.Jet` window toggle `4..16t` and button-transition boundary shifts `±1..5t`). Sets `carrying_flag`/`is_flag_thing` at `t_touch` in `grab_escape` and zeroes Carrier terminal sightline braking when own flag is home.
- **CTF Macro & Team Tactics (`bot/strategy.odin`)**: All-Desert Eagles + USSOCOM Gather loadouts; role-sticky `Carrier`, `Breaker`, `Hunter`, `Retriever`, `Blocker`, and `Escort` coordination; velocity-led enemy carrier tracking on `FIELD_DYN_0`; 2v1 contested loose-flag retrievals; safe forward-only medikit detours; and forward-only dying `Flag_Throw` relays.
- **Spread-Cancelled Ensemble Ballistics, Online Opponent Adaptation & Frag Solver (`bot/combat.odin`, `bot/grenades.odin`)**: Exact deterministic spread, movement-inaccuracy, bink, and post-integration aim rounding inversion; 6-hypothesis target trajectory prediction with per-opponent online EMA weight adaptation (`alpha = 0.02`, clamped `[0.35, 5.0]`, scored on 6-tick-ahead forecasts); `nav_plan` aim passthrough on non-firing/non-throwing ticks (keeping `body.direction` 100% synced for `pos_err == 0` warm-plan continuity); semi-auto cooldown skip (`fire_count > 2`) with `560 px` LOS duel guard preventing `.Throw` windups from hijacking active Deagle gunfights; anti-overkill `claimed_damage` sharing; and standing rifle-butt execution & crouch immunity.

## Verified Benchmarks (v15)

- **Precheck & WASM Build**: `node tools/check.mjs --dir bots/barisuraz/vanguard` -> `ok` (0 problems); `build/vanguard.wasm` = **605 KB** (`< 4 MB`).
- **PR CI Smoke (`tools/smoke.mjs`, 24 × 3-min metered WASM matches — undefeated `19-5-0`!)**:
  - `starter`: **4-0-0** (`40:0`) | `stock-aimbot`: **4-0-0** (`40:0`) | `fr-nav`: **4-0-0** (`40:0`)
  - `flagrun-v2`: **2-2-0** (`16:1`) | `flagrun-v2-mid`: **2-2-0** (`8:2`) | `flagrun-v2-max`: **`3-1-0`** (`11:5`)
  - Metered compute: `mean 34.0 M / 40 M`, `peak 111.8 M`, `mapLoad 642.9 M / 10,000 M`, **0 ticks over limit**, **0 traps**.
- **Metered WASM Gate 1 vs `flagrun-v2-max` (4 maps, seed 1, alpha): `3-0-1` (`39:29`)**:

| Map | Result | Captures | Kills | MapLoad | Mean | Peak | Overruns | Traps |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `ctf_Guardian` | W | `10-8` | `111-115` | `603.2 M` | `32.07 M` | `111.83 M` | 0 | 0 |
| `ctf_Mint` | L | `9-10` | `170-163` | `1,125.9 M` | `36.29 M` | `98.96 M` | 0 | 0 |
| `ctf_Rotten` | W | `10-5` | `68-69` | `701.9 M` | `33.63 M` | `93.33 M` | 0 | 0 |
| `ctf_Ash` | W | `10-6` | `138-139` | `1,095.4 M` | `38.11 M` | `118.99 M` | 0 | 0 |

- **Full 24-Map Native Pool vs `house/flagrun-v2-max` (48 × 10-min matches, seed 1, both sides)**:

| Split | Matches | W-D-L | Points | Captures | Kills Diff | Delta vs v14 |
|---|---:|---|---:|---:|---:|---|
| Dev (6 maps) | 12 | **`7-2-3`** | **`8.0`** | **`70:58` (`+12`)** | `-47` | **`+2.0 pts`, `+7` cap diff, `+25` kills** |
| Validation (6 maps) | 12 | **`7-0-5`** | `7.0` | **`93:88` (`+5`)** | `+17` | `+0.0 pts`, `-6` cap diff, `+4` kills |
| Unseen Pool 12 (12 maps) | 24 | **`17-4-3`** | **`19.0`** | **`126:88` (`+38`)** | `-100` | **`+5.5 pts`, `+14` cap diff, `+18` kills** |
| **Total (24 maps)** | **48** | **`31-6-11`** | **`34.0 / 48`** | **`289:234` (`+55`)** | **`-130`** | **`+7.5 pts`, `+15` cap diff, `+47` kills** |
