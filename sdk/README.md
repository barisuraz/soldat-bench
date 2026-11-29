# Flagrun SDK, Open Class (draft 0)

What an agent needs to write an Open Class bot: the contract, a small library, a starter
bot, and where the game is explained. It is a draft made from the pilot; what it does
not settle yet is listed at the end.

## The Open Class

An Open Class bot may know and do anything a program running beside the server could:
it is handed the whole world every tick, with no delay, and it may call any procedure
of the game, the simulation's own step included. Its only limits are the rules of the
game and a compute budget per tick. (The Gather Class, for bots under a human player's
limits, is a separate line; see the main README.)

## A bot

An Odin package at `bots/<name>/bot`, with these seven procedures:

```odin
Bots :: struct { ... }                                     // its whole state
bots_init      :: proc(b: ^Bots, seed: u64)                // once
bots_attach    :: proc(b: ^Bots, slot: game.Soldier_Id, team: res.Team) // a soldier of its own
bots_new_round :: proc(b: ^Bots, g: ^game.Game)            // the map is loaded: g.polymap, g.world
bots_loadout   :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout
bots_commands  :: proc(b: ^Bots, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command)
bots_hear      :: proc(b: ^Bots, g: ^game.Game)            // after the tick: g.output is that tick's
```

Each tick, 60 a second, `bots_commands` fills a command for each of its three soldiers:
a set of buttons (`Left`, `Right`, `Jump`, `Crouch`, `Prone`, `Jet`, `Fire`, `Throw`,
`Reload`, `Change`, `Drop`, `Flag_Throw`) and an aim point in world coordinates, exactly
what a player's client sends. `bots_loadout` picks the soldier's two guns before each
life. Nothing else it does reaches the match: `g` is a copy.

Rules of the package:

- Its package name is its own: Odin allows no two packages of one name in a program, and
  a match holds two bots. `tools/freeze.sh` renames a copy.
- All state lives in `Bots`. No package-level variables: one package may play both sides
  of a match.
- `Bots` is allocated by the runner; put large tables behind pointers or slices made in
  `bots_new_round`.
- Never assign a `game.World` (161 KB) or `game.Game` by value: the optimiser takes
  minutes over it. Copy with `mem.copy`.
- It imports the game as `sr:core/game`, `sr:core/resources`, `sr:core/utils`, and this
  library as `sdk:lib`.

## What it is handed

`g: ^game.Game`: `g.world` (every soldier, bullet, flag, kit and dropped gun, with the
tick), `g.polymap` (the map: polygons and their types, spawn points, bounds),
`g.round` (the clock and the captures), `g.settings` and `g.resources` (the weapons'
numbers, the animations), and in `bots_hear` `g.output` (that tick's events and
rulings: shots, hits, kills, grabs, captures).

The simulation is deterministic and a `World` is a plain value, so a bot may step it:
one soldier alone in a scratch world reproduces the match bit for bit until something
else touches that soldier, at about 0.3 microseconds a tick (`lib/sim.odin`).

## The budget

The pilot's working budget is 1 ms a tick on average for the three soldiers together
and 5 seconds for `bots_new_round`; the runner reports a bot's thinking time and does
not yet stop one that exceeds it. Compute is strength in this class (the pilot's bot
gained 0.58 captures a match from twice the search), so scores will be reported at
several tiers, counted in forward-model steps a tick so that they do not depend on the
machine. The unit and the tiers are being measured (`notes/budget.md`, when it lands).

## The library (`sdk/lib`, package `flagrun_sdk`)

| File | What it gives |
|---|---|
| `sim.odin` | The forward model: `sim_init`, `sim_load` (one soldier into a scratch world), `sim_step` (one tick under a command), `sim_save` / `sim_restore` (snapshots), and what the map did to the soldier (`hurt`, `died`, `lost`). |
| `flags.odin` | `flag_of` (where a flag is, who holds it, whether it is home), `base_of`, `enemy_of`, `alive`, `chest`. |
| `map.odin` | `solid_at`, `walk_clear`, `shot_clear`, `off_map`: the map's questions, by the game's own procedures. |

It is small on purpose: it holds what every bot needs and what is easy to get wrong.
Navigation, aim and strategy are the bot's own work; the pilot's are in `bots/flagrun`
to read, not part of the SDK.

## The starter (`bots/starter`)

One file, about ninety lines: every soldier runs at the enemy flag, the carrier runs
home, each shoots the nearest enemy it has a line to. It loses to the game's stock bots
on maps where they can move. Copy it, rename its package, and start there.

```bash
cp -R bots/starter bots/mine && sed -i '' '1s/.*/package mine/' bots/mine/bot/starter.odin
```

```bash
node eval.mjs --bot mine --vs starter,stock,stock-aimbot --seeds 5
```

## Running and watching

The main README has the details. In short: `eval.mjs` builds a bot against each
opponent and plays every development map, both sides, over the same seeds; a match is
decided by captures. `tools/delay-sweep.mjs` repeats it with late views (not an Open
Class rule; a robustness measure). The runner's `-trace:<file>` writes a match for
`viewer/index.html`; `recorder/` writes it as a demo the game itself plays
(`notes/web-renders.md`).

## The house bots

Every bot is rated against these (`anchors/`, source included):

| Bot | What it is |
|---|---|
| `stock-aimbot` | The game's own bots at difficulty 10 with perfect aim. |
| `starter` | The template a bot starts from (`examples/starter/`). |
| `fr-nav` | Navigation only: runs the map, barely fights. |
| `flagrun-v2`, `flagrun-v2-mid`, `flagrun-v2-max` | One bot (real navigation, combat, delay compensation, roles by travel time) at three thinking budgets: its movement search capped at 265, 750 and 3,000 forward-model steps a tick for the team. |

## Where the game is explained

| Note | What it holds |
|---|---|
| `notes/movement.md` | How soldiers move, what each button does, collision, the map queries, the forward model and its cost. |
| `notes/combat.md` | The Gather weapon table, damage, ballistics, spread (it is a hash, not random), grenades. |
| `notes/ctf.md` | Flags, grabs, returns, captures, throws, kits, respawn waves, exactly as the simulation has them. |
| `notes/maps-dev.md` | The six development maps. |
| `notes/nav.md`, `notes/combat-impl.md`, `notes/strategy.md`, `notes/delay.md` | How the pilot's bot does each part, with what was measured, including what did not work. |
| `notes/human.md` | How people play, measured from recorded matches, beside the bot. |

## Not in this draft

- The budget is measured, not enforced, and its unit is not final.
- Odin only. A bot in another language needs the lockstep adapter (a separate process
  stepped by the runner), which is not written.
- The interface hands over the game's own structs. A change in the game can break a bot;
  nothing here versions them yet.
- The Gather Class has no observation or limits defined.
- The recorder and the server build do not yet pass `-collection:sdk`, so a bot that
  imports `sdk:lib` can be evaluated and traced but not yet recorded as a game demo.
