# ringzero (`bots/humanova/ringzero`)

A 3v3 Capture the Flag bot for Soldat Reloaded (Gather rules), written in Odin (`package bot`).
It plays its three soldiers as one team. It started as flagrun's house bot (`house/flagrun-v2`)
and became flagrun v3 with the changes below.

## How it plays

- **Movement**: a rollout planner over the game's own physics (fast sim, about 9,000 steps a
  tick for the team). It searches jumps, jets, cannonballs and backflips, plus **superman**:
  going prone while jetting in the air keeps speed over long flights.
- **Grenades thrown the way humans throw them**: 30 recorded Gather rounds show humans throw
  about 5 frags a player a minute at any distance, and the bot used to throw about 1.4. ringzero
  throws at any enemy 90-420 px away and simulates every candidate throw for 65 ticks of flight.
  It throws only when the simulated grenade hits.
- **Guns and roles**: Desert Eagles with a USSOCOM, aimed by inverting the game's
  deterministic spread. Each soldier takes one role at a time: attack, carry, return, hunt,
  defend or escort. When the view is late, our own soldiers are stepped forward through the
  commands already sent.

## Numbers

Captures a match, ringzero minus the opponent, with ± one standard error. Native matches are
10 minutes on the 24 public maps, both sides.

| Opponent | Matches | Capture diff | Notes |
|---|---:|---:|---|
| `bots/barisuraz/vanguard` (v14) | 144 (seeds 1-3) | **+1.03 ± 0.29** | the same code without wide grenades: +0.02 ± 0.30 |
| `house/flagrun-v2-max` | 48 | **+2.96 ± 0.46** | kills 7,981:7,171 |
| `house/flagrun-v2` | 48 | +5.08 ± 0.51 | 40-8-0, captures 320:76 |
| vanguard v14, metered wasm | 48 | +0.33 ± 0.58 | 22-7-19, 0 overruns, mean 29 M instructions a tick |

Reference match (native, ctf_Ash, seed 1, alpha, delay 0, vs vanguard): 7:10, kills 95:95,
24,313 ticks.

`node tools/check.mjs --dir bots/humanova/ringzero` passes, and `runner/build-bot.sh` builds
a 606 KB module.
