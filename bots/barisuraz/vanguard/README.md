# Vanguard (`bots/barisuraz/vanguard`)

Clean-room 3v3 Capture the Flag bot for Soldat Reloaded (Gather rules), built in Odin (`package bot`) for deterministic WASM32 execution.

## Architecture (v14)

- **Bit-Exact `fast_sim_step` WASM Rollout Kernel (`bot/fast_sim.odin`)**: 3.3× faster bit-exact drop-in movement simulator (`160 B` `Fast_State` vs `752 B` `Sim_Snap`, `8×8 px` pre-binned `pt_polys`/`rad_polys`/`ray_polys` + whole-soldier `air_safe` cells + 2×2 empty-cell radius skip), skipping cosmetic `soldier_pose`/`soldier_swing`/`cover_check`/event overhead while matching `lib.sim_step` bit-for-bit on all non-parachuting ticks (falling back to `lib.sim_step` only while parachuting).
- **Dynamic Compute Bank & Fair Rollover Pipeline (`bot/bot.odin`)**: Maintains a deterministic virtual bank (`2,400 M` cap, `+40 M`/tick) clamped against `lib.instructions_left()` with a `6 M` post-command reserve, `STEP_VIRTUAL_COST = 2,850`, and `8,400–10,600` rollout steps/tick across the team (per-soldier cap `5,800`, camper cap `900`). Executes causally each tick (`combat_pre_positioning` -> `nav_plan_move` -> `combat_decide_action`) with runner-first priority and exact `future_planned` rollover.
- **24-Map Segment-Tested Dijkstra & Climb Reserve (`bot/nav_field.odin`)**: Precomputes polygon AABBs, body-fit passability, `NO_FLOOR` height scans, symmetric segment-tested 8-direction edge tables (eliminating thin-wall leaks and respecting `Only_Flaggers`/`Not_Flaggers`/`Hurts_Flaggers`/`Deadly`/`Lava`), per-field jet-climb fuel reserve tables (`climbs[]`), midfield-side standoff perches, and `Fast_Map` fine grids.
- **Reverse-Engineered Physics & Continuous `H = 104` Trajectory Optimizer (`bot/nav_plan.odin`)**:
  - **Pre-Flipped `431.7 px/s` Backflips**: Accounts for the 1-tick facing delay by pre-flipping aim backward (`aim_lock_strict = true`) at `Jump_Side` `frame == 10` and triggering `Roll_Back` at `frame >= 11` with single-key `{dir_btn, .Jet}` (`0` fuel spent).
  - **Fixed Low-Ceiling `Skim_Backflip` (`frame < 9`) & `Jet_Backflip` Super-Glide**: Raises `Skim_Backflip` cutoff from `frame < 6` (`204 px/s` ground-roll trap) to `frame < 9` (`378–424 px/s` under low ceilings), adds `Jet_Backflip_Left/Right` (`Roll_Back` + `.Jet` full jet lift with `2× FLY_SPEED` thrust and no `.Fall` switch), fixes `BHop`/`Jump_Jet` (`frame < 11`), fixes `Dodge_Up_Jet` ground `.Fall` paralysis, and holds goal-ward `.Left/.Right` on drop landings to prevent `.Fall` `{0,0}` velocity wipes.
  - **Long-Horizon Search + Raw Tape Mutations**: Refines `H = 104 / 72 / 48` plans (`NAV_PLAN_MAX_LEN = 112`, `NAV_MAX_CKPTS = 14`) each tick via shifted-plan `Step A`, 12/13-seed cold / 2-seed warm `Step B`, and `Step C` (`220` iters) combining checkpoint-local macro mutations with 2 raw tape-mutation operators (~30%: `.Jet` window toggle `4..16t` and button-transition boundary shifts `±1..5t`). Sets `carrying_flag`/`is_flag_thing` at `t_touch` in `grab_escape` and zeroes Carrier terminal sightline braking when own flag is home.
- **CTF Macro & Team Tactics (`bot/strategy.odin`)**: All-Desert Eagles + USSOCOM Gather loadouts; role-sticky `Carrier`, `Breaker`, `Hunter`, `Retriever`, `Blocker`, and `Escort` coordination; velocity-led enemy carrier tracking on `FIELD_DYN_0`; 2v1 contested loose-flag retrievals; safe forward-only medikit detours; and forward-only dying `Flag_Throw` relays.
- **Spread-Cancelled Ensemble Ballistics, Aim-Sync & Frag Solver (`bot/combat.odin`, `bot/grenades.odin`)**: Exact deterministic spread, movement-inaccuracy, bink, and post-integration aim rounding inversion; 6-hypothesis target trajectory prediction; `nav_plan` aim passthrough on non-firing/non-throwing ticks (keeping `body.direction` 100% synced for `pos_err == 0` warm-plan continuity); semi-auto cooldown skip (`fire_count > 2`) falling through to bounce-simulated indirect frag grenades; anti-overkill `claimed_damage` sharing; and standing rifle-butt execution & crouch immunity.

## Verified Benchmarks (v14)

- **Precheck & WASM Build**: `node tools/check.mjs --dir bots/barisuraz/vanguard` -> `ok` (0 problems); `build/vanguard.wasm` = **601 KB** (`< 4 MB`).
- **Metered WASM Quick Gauntlet (`runner/gauntlet.mjs --quick`, 36 × 10-min matches)**:
  - Provisional League: **Master** (`+174 [-42, 461]` top-scale above `flagrun-v2-max`, bottom-scale `>= 525`, **0 overruns**, **0 traps** across all 36 matches)

| Anchor | League | W-D-L | Captures | Overruns | Verdict |
|---|---|---:|---:|---:|---|
| `starter` | Bronze | `6-0-0` | `60:0` | 0 | beaten |
| `stock-aimbot` | Silver | `6-0-0` | `60:0` | 0 | beaten |
| `fr-nav` | Gold | `6-0-0` | `60:0` | 0 | beaten |
| `flagrun-v2` | Platinum | `6-0-0` | `43:14` | 0 | beaten |
| `flagrun-v2-mid` | Diamond | `5-0-1` | `47:22` | 0 | beaten |
| `flagrun-v2-max` | Master | **`4-1-1`** | **`49:33`** | 0 | **beaten** |

- **Metered WASM Gate 1 vs `flagrun-v2-max` (4 maps, seed 1, alpha): `4-0-0` (`40:22`)**:

| Map | Result | Captures | Kills | MapLoad | Mean | Peak | Overruns | Traps |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `ctf_Guardian` | W | `10-6` | `116-127` | `603.2 M` | `30.95 M` | `103.38 M` | 0 | 0 |
| `ctf_Mint` | W | `10-4` | `163-150` | `1,125.9 M` | `35.32 M` | `89.78 M` | 0 | 0 |
| `ctf_Rotten` | W | `10-8` | `86-88` | `701.9 M` | `34.53 M` | `93.78 M` | 0 | 0 |
| `ctf_Ash` | W | `10-4` | `90-86` | `1,095.4 M` | `37.20 M` | `119.41 M` | 0 | 0 |

- **PR CI Smoke (`tools/smoke.mjs`, 24 × 3-min metered WASM matches)**:
  - `starter`: **4-0-0** (`40:0`) | `stock-aimbot`: **4-0-0** (`39:0`) | `fr-nav`: **4-0-0** (`40:0`)
  - `flagrun-v2`: **2-2-0** (`11:1`) | `flagrun-v2-mid`: **3-1-0** (`10:2`) | `flagrun-v2-max`: `1-1-2` (`12:6`)
  - Metered compute: `mean 33.3 M / 40 M`, `peak 105.3 M`, `mapLoad 642.9 M / 10,000 M`, **0 ticks over limit**, **0 traps**.
- **Full 24-Map Native Pool vs `house/flagrun-v2-max` (48 × 10-min matches, seed 1, both sides)**:

| Split | Matches | W-D-L | Points | Captures | Delta vs v13 |
|---|---:|---|---:|---:|---|
| Dev (6 maps) | 12 | **`6-0-6`** | `6.0` | **`66:61` (`+5`)** | `+0.0 pts`, `+10` cap diff |
| Validation (6 maps) | 12 | **`7-0-5`** | `7.0` | **`93:82` (`+11`)** | **`+4.0 pts`, `+36` cap diff** |
| Unseen Pool 12 (12 maps) | 24 | **`11-5-8`** | `13.5` | **`119:95` (`+24`)** | **`+2.5 pts`, `+28` cap diff** |
| **Total (24 maps)** | **48** | **`24-5-19`** | **`26.5 / 48`** | **`278:238` (`+40`)** | **`+6.5 pts`, `+74` cap diff** |
