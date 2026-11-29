# Capture the flag as the simulation plays it

For the engineers writing Flagrun's strategy and navigation. Every rule is from the
game source at `game/core` (paths below are relative to it). Every number marked
*measured* comes from programs in `scratch/ctf/` run under the harness's Gather
settings: 3v3, 10 min, 10 captures, 2 grenades, waves of 2 to 4 s, GatherWM weapons,
stock bots at difficulty 10.

Units: 1 tick = 1/60 s (`TICK_RATE`, `game/world.odin:28`); distances in map pixels;
y grows downward.

Tools (build each from `game/assets` with `../../tools/odin/odin build ../../scratch/ctf/<dir> -collection:sr=.. -o:minimal -out:../../build/ctf-<dir>`):

| Program | What it does |
|---|---|
| `scratch/ctf/mapsurvey` | Map survey (see `notes/maps-dev.md`). |
| `scratch/ctf/match` | Stock-vs-stock match with counters for grabs, captures, returns, drops, respawn waits, kill positions, base presence and standoffs. `-probe:x,y` puts alpha slot 0 at x,y every life and leaves it idle. `-log:1` prints the flag events. Built at `-o:speed` as `build/ctf-match`. |
| `scratch/ctf/run_matches.py` | Runs `ctf-match` on 6 maps × N seeds in parallel and prints the summaries (`scratch/ctf/out/summary-aim{0,1}.txt`, raw rows in `matches-aim*.json`). |
| `scratch/ctf/flagphys` | Where flags settle (`<map>`), flag throws (`<map> throw`), and whether a defender blocks a grab (`<map> block`). |
| `scratch/ctf/reader` | The section 2 fragments, compiled and checked against a live match. |

---

## 1. Flags

### Where they start
- `things_place` (`game/thing.odin:46-56`) clears every thing and creates one flag of
  each kind at a random active spawn point of kind `.Alpha_Flag` (5) or `.Bravo_Flag`
  (6), jittered by x −4..+3 and y −4..−1 (`spawn_jitter`, `thing.odin:251-255`). All six
  development maps have exactly one flag spawn per team.
- **The base** is the map's *first* active spawn point of the flag's kind
  (`flag_base`, `game/flag.odin:21-27`). Every in-base test is measured from it.
- A new flag replaces any old flag of the same kind (`thing.odin:72-76`): there is always
  at most one flag per team.
- A flag dropped at its spawn falls and settles 8 to 21 px from the base on every dev
  map, inside the base radius (*measured*, `flagphys`). It is a 4-point Verlet body
  (pole foot = `points[0]`, cloth = `points[1..3]`).

### In base
- `in_base` = pole foot (`points[0]`) within `BASE_RADIUS = 75` of the base, recomputed
  every tick (`flag.odin:10, 33`). This holds whether the flag is loose or **carried**. A
  flag the enemy has just grabbed is still `in_base` until the carrier leaves the 75 px circle.
- While in base its timeout and interest are reset every tick (`flag.odin:34-36`), so a
  loose flag lying within 75 px of its base stays there for good. It does not go back to
  the spawn point.

### The grab (`thing_taker`, `thing.odin:490-512`, and `judge_flag_touch`, `referee_things.odin:32-45`)
Each tick, after the flag's physics, the referee finds **the single nearest eligible
soldier** in reach, of either team:
- Reach is `thing_radius = 19` (`thing.odin:529`), measured from `soldier.body.pos` to
  the midpoint of `points[0]` and `points[1]`. If that point is out of reach it falls
  back to `points[0]`, then to `points[1]`.
- Eligible means active, alive, not a spectator, and `cease_fire <= 0` (spawn protection
  over, `thing.odin:507`). A spawn-protected soldier can never touch a flag.
- Then, for that nearest soldier:
  - Own team and flag in base: nothing happens (`referee_things.odin:37`).
  - Flag held by someone, or the soldier's `flag_grab_cooldown >= 1`: nothing (`:38`).
  - Own team and flag loose outside its base: **instant return** (`Flag_Return`, `:40-41`).
  - Enemy team: **grab** (`Flag_Grab`, `:43`). `thing.holder` is set at once
    (`flag.odin:63-65`). `soldier.carrying.held` is only set at the flag's next tick
    (`thing.odin:357`).
- You cannot steal a carried flag from a carrier, and an own-team carrier never exists
  (touching your own loose flag sends it home at once).
- **A defender standing on its own flag at home blocks the grab.** The nearest soldier
  is chosen before the team test, so if a living, unprotected defender is nearer the flag
  than the attacker, the attacker gets nothing, every tick. *Measured* (`flagphys block`,
  Guardian/Blade/Campeche): with the defender 1, 6 or 12 px from the pole and the
  attacker 15-16 px from it, there was no grab in 400 ticks. Without the defender, the
  same attacker grabbed at tick 90, the moment its own spawn protection ended. The stock
  bots never use this. We can.
- Every touch (`flag_touch`, `flag.odin:56-60`) wakes the flag and resets its timeout.

### Carrying
- A carried flag's pole is pinned to the carrier's hand, joint 7 (`thing.odin:351-363`).
  *Measured*: pole minus `body.pos` averages (0.6, −11.0), x ±6.6, y −16..−1.
- Only the cloth tip (`points[1]`) meets the map while carried (`thing.odin:324`).
- **No speed penalty, no weapon restriction, no visibility mark.** Nothing in
  `soldier_movement.odin` or `soldier_combat.odin` reads the flag. The only effects:
  - The Minigun's recoil push is scaled by (0.5, 0.7) while holding anything
    (`soldier_combat.odin:374`).
  - The polygon types `Only_Flaggers` (21) and `Not_Flaggers` (22) collide only with
    holders or non-holders (`soldier_collision.odin:78-79, 198-199`). Note: they test
    `carrying.held != nil`, which a parachute also sets.
  - `Hurts_Flaggers` (20) does 10 damage on 1 tick in 10 to a flag carrier
    (`soldier_collision.odin:302-307`).
  - None of the dev maps have these three types (see maps-dev.md).
- A carried flag never times out (`thing.odin:358`, `referee_things.odin:68-69`).
- Bullets still knock the cloth (but not the carrier's own bullets,
  `bullet_collision.odin:673`).

### Dropping
- **Death**: `soldier_kill` asks `Let_Go` (`soldier.odin:403`). At the things' turn the
  flag is let go where it hangs (`thing_request.odin:85-95`), with the motion it had, and
  a `Flag_Drop` event fires. Suicide, polygons and `/kill` all count as deaths.
- **The `Flag_Throw` button** (`soldier.odin:59`) is one-shot: a held button counts once
  (`ONE_SHOT_BUTTONS`, `soldier.odin:63`). It is ignored while rolling
  (`soldier_combat.odin:102-106`). At the things' turn (`thing_request.odin:63-72`,
  `flag.odin:75-113`):
  - Direction: `normalize(aim − joint14)` (joint 14 is the throwing hand), times
    `FLAG_THROW_POWER = 4.225` px/tick, **plus the soldier's own velocity**.
  - The flag is moved `5 × dir + velocity` ahead of the hand, so the thrower does not
    re-grab it at once.
  - Refused (the flag stays carried, no error) if a flag-filter ray from joint 14 to any
    of cloth points 1-3 (shifted ahead) is blocked, or any corner of a 20×16 box around
    the shifted pole is inside the solid. Throwing into a wall or the floor does nothing.
  - The thrower gets `flag_grab_cooldown = FLAG_GRAB_COOLDOWN = 15` ticks
    (`flag.odin:13`). **Teammates have no cooldown**, so a throw is a pass.
  - An enemy of the carrier touching the thrown flag returns it at once (it is their own
    loose flag).
  - *Measured* on Guardian (`flagphys throw`):
    - Standing throws came to rest 92-361 px away: 0° gave 249, 20° up gave 361, 45° up
      146, 70° up 92 (it bounces and slides).
    - Running and jetting at (−1.1, −1.2) px/tick added little range (251-259 px) but
      kept the flag in the air longer.
    - Aiming 20° down from standing was refused (floor).
    - A 70° throw while jetting was caught again by the thrower after 41 ticks.
- **The `Drop` button** throws the *gun* (`soldier_combat.odin:112-116`), never the flag.
- The stock bots never press `Flag_Throw`: 0 throws in 240 matches (*measured*).

### A loose flag
- Physics: Verlet, damping 0.991, full gravity (0.06 px/tick², `thing.odin:446`,
  `settings.odin:32`). Points bounce off the map. The pole foot stops dead on contact and
  feels ±10 px around itself, so the flag stands up on ledges (`thing.odin:326-334, 397-404`).
- It rests once two points touch and the average movement is < 0.63 px
  (`thing.odin:346-349`).
- **Flags pass every team-coloured polygon** (types 10-17, `thing.odin:387`) and also
  `Only_Bullets`, `Only_Player`, `Doesnt`, `Only_Flaggers` and `Not_Flaggers` (`:388`).
  So a flag falls through player-only floors that soldiers stand on.
- They collide with Normal, Ice, Deadly, Bloody_Deadly, Hurts, Regenerates, Lava,
  Bouncy, Explodes, Hurts_Flaggers and Non_Flagger_Collides, and with background
  polygons by the background rules.
- Bullets always knock flags (`thing.odin:468`; push = weapon push × 9,
  `bullet_collision.odin:20, 664-703`; the same bullet re-knocks the same flag only after
  60 ticks). Grenades do not (`bullet_collision.odin:665`).
- **Goes home by itself**: a loose flag outside its base counts `timeout` down from
  `FLAG_TIMEOUT = 1500` ticks (25 s, `thing.odin:518`). At 0 it gets `Flag_Return` with
  no returner (`thing.odin:280-282`, `referee_things.odin:65-73`).
  - *Measured*: drop at t=3899, return at t=5397.
  - The countdown restarts on any touch (a grab, a return, a thrower's touch during its
    cooldown) but not on bullet knocks. It is frozen while carried or in base.
- **Off the map**: if any point passes |x| or |y| > `sector_reach × sector_size − 10`
  (`thing.odin:456-462`, printed per map in maps-dev.md), the flag is respawned at its
  base (`Thing_Respawn`, `thing.odin:289-291`). A carrier whose body passes
  `sector_reach × sector_size − 50` is respawned at once, alive and with no wave wait
  (`referee.odin:68-70`). Its flag goes back to its base (`things_on_respawn`,
  `thing_request.odin:100-110`).
- Bots' `interest` (`thing.odin:30, 537`) is 1500 ticks, reset while held or in base.
  Each stock bot that sees a loose flag and goes for it lowers it by 1 a tick. At 0 they
  give up on it (`bots/things.odin:52-58`).

### The return
- **By touch**: the nearest eligible soldier of the flag's team within 19 px of a loose
  flag outside its base returns it instantly (`referee_things.odin:40-41`). It goes to a
  random spawn point of its kind (`thing_respawn`, `thing.odin:163-179`).
- **By time**: 25 s loose outside base, as above.
- **A carried flag brought into its own base** by its own team would be returned
  (`judge_flag_home`, `referee_things.odin:48-55`), but its own team can never hold it.

### The capture (`judge_touchdown` / `flag_touches_down`, `flag.odin:39, 44-53`, `referee_things.odin:58-62`)
- Checked every tick for each carried flag, after its physics. A capture happens when
  **the carried flag's pole (the carrier's hand) is within `TOUCHDOWN_RADIUS = 28` px of
  the pole (`points[0]`) of another flag that is `in_base` and not held.** That other
  flag is the carrier's own: the only other flag thing.
- So **your own flag must be home**: within 75 px of its base and loose. If the enemy
  holds it, or it lies anywhere outside the 75 px circle, you cannot score. You must wait,
  or go and return it.
- You score at the flag where it actually lies, not at the base point. A flag dropped 60 px
  from its base still counts and must be touched there.
- *Measured* (`reader`): at the tick before each capture the hand was 23.5-29.1 px from
  the own flag's pole.
- Effect (`flag_capture`, `flag.odin:68-71`): the carrier's `tally.flags` goes up by 1,
  the enemy flag goes back to its spawn, and `round.captures[team]` goes up by 1
  (`round.odin:57-61`).
- The capture ruling is `Flag_Capture`. The capturer keeps running with nothing.

---

## 2. Reading it from the world a bot is handed

The candidate gets `g: ^game.Game`, a copy `delay` ticks old (the full world; there is
no fog). The stock bots see only by line of sight (section 6). The fragments below are
compiled and checked in `scratch/ctf/reader/main.odin`. Over a 5-minute Campeche
match they gave 0 grab mismatches and agreed with every capture.

```odin
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

flag_kind_of :: proc(team: res.Team) -> game.Thing_Kind { return .Alpha_Flag if team == .Alpha else .Bravo_Flag }
enemy_of     :: proc(team: res.Team) -> res.Team        { return .Bravo if team == .Alpha else .Alpha }

Flag_View :: struct {
	found:   bool,
	id:      game.Thing_Id,
	pos:     utils.Vec2,             // pole foot points[0]; a carried flag's is the carrier's hand
	holder:  Maybe(game.Soldier_Id), // the carrier, always of the other team
	in_base: bool,                   // within 75 of its base, carried or not
	home:    bool,                   // in base AND loose: what a capture needs of your own flag
	timeout: i32,                    // ticks until a loose flag outside its base goes home
}

// "Where is my flag / their flag": flag_of(&g.world, my_team), flag_of(&g.world, enemy_of(my_team))
flag_of :: proc(w: ^game.World, team: res.Team) -> (f: Flag_View) {
	kind := flag_kind_of(team)
	for &th, i in w.things {
		if th.kind != kind do continue
		f = {found = true, id = game.Thing_Id(i), pos = th.points[0], holder = th.holder, in_base = th.in_base, timeout = th.timeout}
		f.home = th.in_base && th.holder == nil
		return
	}
	return
}

// "Where is each base": fixed for the round, compute once in bots_new_round.
base_of :: proc(w: ^game.World, team: res.Team) -> utils.Vec2 {
	return game.flag_base(w.polymap, flag_kind_of(team))
}

// "Who carries what". Read the flag's holder, not soldier.carrying.held: a grab sets
// the holder at once, carrying.held a tick later, and carrying.held is also a parachute.
flag_carried :: proc(w: ^game.World, id: game.Soldier_Id) -> (flag: game.Thing_Id, team_of_flag: res.Team, ok: bool) {
	for &th, i in w.things {
		if !game.thing_is_flag(th.kind) do continue
		if who, held := th.holder.?; held && who == id do return game.Thing_Id(i), game.flag_team(th.kind), true
	}
	return
}
carrier_of :: proc(w: ^game.World, team: res.Team) -> (game.Soldier_Id, bool) { // who holds team's flag
	f := flag_of(w, team)
	if who, held := f.holder.?; held do return who, true
	return 0, false
}

// "Is my flag home": flag_of(w, my_team).home
// Would this carrier score if it stood still now?
can_score_now :: proc(w: ^game.World, carrier: game.Soldier_Id) -> bool {
	flag, _, ok := flag_carried(w, carrier)
	if !ok do return false
	mine := flag_of(w, w.soldiers[carrier].team)
	return mine.home && utils.length(w.things[flag].points[0] - mine.pos) < game.TOUCHDOWN_RADIUS
}
```

Other things worth reading:
- `g.round.captures[team]` and `g.round.time_left` (ticks).
- `s.vitals.dead`, `s.vitals.respawn_counter` (ticks until a dead soldier comes back;
  set from the `Kill` ruling's `respawn`), `s.vitals.cease_fire` (≥ 0: protected; > 0:
  cannot grab), `s.carrying.flag_grab_cooldown`, `s.carrying.medikit_cooldown`.
- The tick's events and rulings, in `g.output` during `bots_hear`: `Flag_Grab`,
  `Flag_Return` (`returner == nil` = timeout), `Flag_Capture`, `Kill` (in
  `g.output.rulings`), and `Flag_Drop` and `Flag_Thrown` (in `g.output.events`). With
  `delay > 0` they arrive late with the rest of the view.
- `g.world.wave` is the server's wave clock. A death now waits
  `wave + respawn_min_wave` ticks.

---

## 3. Kits and dropped guns

### Kits (`game/kit.odin`)
- **Only medical kits and grenade kits exist.** Cluster, vest, flamer, berserk and
  predator spawn points are ignored: there is no thing kind for them (`thing.odin:35-43`).
- **How many**: the map header's `medikits` and `grenade_packs` counts, not the number of
  spawn points (`thing.odin:54-55`). Grenade kits only when `max_grenades > 0` (it is 2).
- **Where**: each comes up at a spawn point of its kind (`.Medical_Kit` = 8,
  `.Grenade_Kit` = 7), jittered ±25 px in x and y (`KIT_SPAWN_JITTER`, `kit.odin:14, 37-38`,
  plus the −4..+3 spawn jitter). The pick goes round the spawn points: never the same
  one twice running for a slot, unless it is the only one (`thing_spawn_boxes`,
  `thing.odin:212-246`). If the map has none of the kind, there are no kits of it.
- **Respawn timer: none.** A kit taken is respawned *at once* at another of its spawn
  points (`kit_take` → `thing_respawn`, `kit.odin:54-57`). So the number of kits on the
  map is constant, and a kit disappears from where you saw it the moment anyone takes
  it. Kits never time out. Off the map, they respawn. Bullets do not knock them
  (`kits_collide` is false).
- **Pickup**: the nearest living, non-spectator soldier of either team within
  `12` px (`thing.odin:533`) who *wants* it (`kit_wanted`, `kit.odin:44-50`;
  `thing_taker`, `thing.odin:502-506`; `judge_pickup`, `referee_things.odin:24-25`).
  Spawn protection does not stop it.
  - **Medikit**: wanted if `health < 150` and `medikit_cooldown <= 0`. Gives full health,
    150 (`kit.odin:78`). The taker then can't take another for
    `medikit_cooldown = 2 s = 120` ticks (`settings.odin:31`, `round.odin:132`).
  - **Grenade kit**: wanted if `grenades < max_grenades` (2). Sets grenades to 2
    (`kit.odin:79`). Everyone spawns with 1, so a fresh soldier always wants one.
  - A full soldier walks over a kit without taking it. The next nearest wanting soldier
    in reach can take it the same tick.
  - What a kit gives lands at the end of the things' turn (`thing_gift.odin:32-42`).

### Dropped guns (`game/dropped_gun.odin`)
- A death drops the primary if it is a real gun (`soldier.odin:389-392`). The `Drop`
  button throws it (the throw animation, released at frame 19).
- It lies `GUN_RESIST_TIME = 1200` ticks (20 s) and then vanishes (`thing.odin:519, 283-285`).
  Off the map it vanishes.
- **Pickup** (`dropped_gun_wanted`, `dropped_gun.odin:30-32`): the nearest soldier within
  10 px (15 for a knife, `thing.odin:531`), only if its **primary is Punch** (empty
  hands, i.e. it threw its gun away), it is not mid weapon-change, and the gun has lain
  30 ticks (`PICKUP_RESIST = 1170`). It takes the gun with the ammo left in it, as its
  primary (`dropped_gun.odin:40-43`).
- In practice: you can only swap guns by pressing `Drop` first and walking onto another.

---

## 4. Respawns

### The wave (`referee.odin:47-106`)
- `world.wave` counts down by 1 every tick. When it falls below 1 it is reset to
  `wave_time`. That is `players × 60`, but if that exceeds `respawn_min_wave` it is
  `respawn_max_wave`, minus `respawn_min_wave`, and at least 1 (`referee.odin:82-88`).
- With 6 players and the harness's min 120 / max 240 (`runner/native/main.odin:105-106`): 360 >
  120, so the wave period is 240 − 120 = **120 ticks**. The dead come back in batches
  every 2 s.
- A death's wait is `Kill.respawn = wave + respawn_min_wave`, so **121 to 240 ticks**
  (`referee.odin:200`; `soldier.odin:396`). The counter counts down in `judge_lives` and
  the soldier is placed when it is below 1.
- *Measured* over 2,000+ deaths on 4 maps: **min 121, mean 181, max 240 ticks** from the
  `Kill` ruling to the `Respawn` ruling. So a death costs 2-4 s (3 s on average) plus the
  walk back from spawn.
- Exceptions: a corpse that slides off the map respawns at once (`referee.odin:61-62`).
  A *living* soldier off the map is placed again at once, with no death, no wave and no
  kill credit to anyone (`:68-70`).

### Where
- `spawn_point` (`spawn.odin:9-27`): uniformly random among the team's active spawn
  points (kind = team number: Alpha 1, Bravo 2). If the team has none, a random General
  (0) one. If there are none of those either, the origin. No spawn jitter, no check for
  enemies.
- `world.spawns_set[id]` overrides it (a host's say; the harness never sets it).

### What you respawn with (`soldier_spawn`, `soldier.odin:309-345`)
- Health 150 and the map's `jet_fuel` (maps-dev.md lists it).
- Primary and secondary from the loadout, after `guns_off`. The harness asks
  `bots_loadout` every tick you are dead, so you can change guns between lives.
- **1 grenade** (`max_grenades / 2`, `:331`). A grenade kit tops it up to 2.
- `cease_fire = DEFAULT_CEASE_FIRE = 90` (`soldier.odin:32`), counted down in
  `judge_lives` (`referee.odin:73`).
- The tally (kills, deaths, flags) carries over. Nothing else does.

### Spawn protection (cease fire) lasts while `cease_fire >= 0`, 91 ticks (about 1.5 s)
- Bullets pass through you (`bullet_collision.odin:577`), and explosions do 0 damage
  (`explosion.odin:154`).
- You cannot fire (`soldier_combat.odin:290`), throw grenades (`:494`) or rifle-butt (`:86`).
- You **cannot grab or return a flag** while `cease_fire > 0` (`thing.odin:507`).
  *Measured*: the first grab possible is on the 90th tick of life.
- Deadly, lava and other polygons still hurt you. Kits can be taken.

### Parachutes (`parachute.odin:21-40`)
- At placement, if nothing solid lies within 500 px straight below the spawn, the
  soldier gets a parachute and floats down. While under it, left and right steer the
  canopy.
- It lets go on landing, or on `Jet` once 30 ticks of protection have passed (`:53`).
- None of the dev maps' team spawns need one (maps-dev.md checks it).

---

## 5. The round

- **Clock**: `time_left = minutes × 3600` (36,000 ticks for the harness's 10 minutes,
  `runner/native/main.odin:103`), minus 1 per tick.
- **Capture limit**: 10 (`:104`). After each tick, captures are counted from that tick's
  `Flag_Capture` rulings. At 10 for either team, or at 0 time left, the round ends
  (`round.odin:55-67`). The harness stops at the first tick the phase is not `Playing`
  (`runner/native/main.odin:195`). There is no sudden death and no overtime.
- **Win**: more captures by `g.round.captures` (`runner/native/main.odin:241-245`). Kills,
  grabs and returns do not count. Equal captures are a draw, including 0-0.
- **Scoring** (`eval.mjs:108-117`): score = (wins + 0.5 × draws) / matches, and cap_diff =
  mean(caps − opp_caps). A 1-0 is as good as a 10-0 for the win rate, but not for
  cap_diff.
- `ROUND_END_TICKS` (the scoreboard pause) does not matter to the harness.

---

## 6. How the stock bots play the objective (`core/bots/`)

### Each tick (`brain_think`, `control.odin:34-155`)
1. **Target.** The bot looks for the closest living enemy whose head it can see from its
   own head: one ray, `SEE_DISTANCE = 651` px (`control.odin:28, 50-68`). Whoever last
   hit it (`pissed_off`) overrides that if visible (`:74-83`; forgotten on 1 tick in 190,
   `:153`). There is no priority for carriers: the nearest visible enemy is the target,
   carrier or not.
2. **Carrier logic.** If the bot holds a flag and the target is not itself a carrier, it
   **does not fight**. `run_away` makes it keep walking, firing only at whoever last hit
   it (`control.odin:85-90`, `waypoints.odin:57-63`). An enemy carrier carrying *their*
   flag is fought normally.
3. **No target: walk the waypoints** (`walk_waypoints`, `waypoints.odin:10-101`).
   - `path_num` = team number (alpha 1, bravo 2). **While holding a flag it is the other
     team's path**, which "leads home" (`:25-26`): bravo's path 2 runs from bravo's
     spawns to alpha's flag, so an alpha carrier follows it home.
   - With no current waypoint, it takes **the first active waypoint by index within 350
     px, whatever its path** (`find_closest`, `:19-20, 112-119`). After that it only
     takes up a waypoint of its own path within 21 px (`:28`).
   - The next waypoint is a random connection (`:32-39`). It presses that waypoint's
     left/right/jump/crouch/jet keys (`:41-46`) and waits where the mapper said (action
     2-6, not while carrying; action 1 = camp).
   - Stuck 90 ticks: jump. 320 ticks on the way: back to the last waypoint, with a jump
     (`control.odin:131-136`). 480 on one waypoint: forget the path and find the nearest
     again (`:137-142`).
4. **Things** (`look_for_things`, `things.odin:10-68`), after fighting or walking:
   - The bot considers the first flag, wanted kit or knife whose `points[1]` it can see
     with a ray shorter than `DIST_FAR = 350`. It then goes straight to it by left/right,
     jetting if it is more than 35 px above (`go_to_thing`, `:71-107`). That overrides the path,
     and in a fight the bot stops moving toward or away from its target (`go_thing`).
   - Its rules (`:34-49`):
     - **Its own flag at home is ignored**, unless it carries theirs: then it goes to
       its own flag to score.
     - **Its own flag loose or carried is chased**: a loose one is returned, a carried
       one means going after the carrier, if within 350 and visible.
     - **The enemy flag is ignored while its own flag is away**. That includes a
       teammate carrying it.
     - **The enemy flag at home is only gone for within `DIST_CLOSE = 95` px.** The bot
       reaches it because its path ends there.
     - An enemy flag loose or carried by a teammate is gone for. Following a teammate
       carrier is the only **escort**: stay behind it, crouch within 55 px, jet when it
       jets (`:91-103`). This happens only while its own flag is home.
     - Kits: a medikit if hurt, a grenade kit if under 2 grenades, never while running
       with the flag. A medikit within 55 px is taken if health < 25.
5. **Grenades**: it runs from any frag grenade within 119 px (`control.odin:114-126`).

### What they do with the flag
- They walk it home along the enemy team's waypoints. They never throw it (0 throws in
  240 matches). They do not stop for kits. They fire only back at whoever hit them.
- At home with their own flag gone, they chase their flag only if they can see it within
  350. Otherwise they wander the path end.
  - *Measured*: carriers spent 3-27 s a match within 150 px of their base with their own
    flag away.

### Do they defend, return, escort, chase?
- **Defend: no.** No waypoint on the dev maps has action 1 (camp). The bots ignore their
  own flag at home, and nothing sends them back to base.
  - *Measured*: a team had a living member within 250 px of its own base 9-59% of the
    time. That is almost all freshly respawned soldiers; the high figures are on Rotten
    and Blade, where spawns are at or above the base.
  - Kills within 300 px of the killer's own base were only 7-33% of its kills.
- **Return: yes, opportunistically**, when a loose own flag is visible within 350 px.
  *Measured*: 4-15 returns by touch a match.
- **Escort: weakly.** Only when their own flag is home, and only a teammate carrier
  within 350 px in sight.
- **Chase carriers: only in sight.** An enemy carrying their flag is a visible enemy
  (fought) and a "thing" (gone to) within 350 px. Out of sight it is forgotten.

### Exploitable weaknesses
- **No base guard.** Their flag at home sits undefended except by soldiers that just
  respawned (spawns are 46-353 px from base). A grab often happens with nobody watching.
- **Their carrier won't fight.** It walks its fixed path and shoots only whoever last
  hit it. Intercepting it from the side or ahead, or with two shooters, is cheap.
- **They never block their flag** by standing on it, and never pass or throw.
- **Both flags taken.** Their non-carriers ignore their own carrier and the enemy flag.
  They chase our carrier only by chance of sight. *Measured*: both flags were away 8-19%
  of the time, with the longest standoff a match a median of 23-32 s; it is usually
  ended by a kill or the 25 s timeout. A team that hunts the enemy carrier on purpose
  will win these.
- **Our carrier can be ignored by them** if it stays out of line of sight. They have no
  memory of where it went and no global knowledge (we have both).
- **They don't go for their flag at home from afar** (95 px), and don't go for kits or
  flags beyond 350 px or out of sight.
- **They target the nearest visible enemy**, not the carrier. An escort placed between
  draws the fire.
- **Side asymmetry.** With no current waypoint a bot takes the *first-indexed* waypoint
  within 350 px. On all four working maps path-1 waypoints come first and lie near both
  spawns, so bravo bots start on alpha's path. The survey shows it ("start on another
  path's waypoint"). It is a likely reason the stock baseline does worse as bravo.
  *Measured* stock vs stock: Campeche alpha 17 wins to 2 (aimbot 13-6). Bravo's first
  grab was slower on Guardian (median 17 s vs 12) and Blade (50 vs 34).

### Why they do nothing on ctf_Spark and ctf_newLava
- **ctf_Spark has 0 waypoints.**
- **ctf_newLava has 10, all path 1, all in the sky at y ≈ −1340 to −1470.** That is
  above the top of the map's polygons (y −950); the nearest is 1,500 px from either base
  and none is within 350 px of any spawn.
- So `find_closest` never finds a waypoint. `walk_waypoints` returns at once with no keys
  pressed (`waypoints.odin:30`), and every 320 ticks the waypoint timeout presses `Jump`
  (`control.odin:131-136`).
- The two teams spawn 1,380-1,500 px apart, over twice the 651 px sight line, so nobody
  ever sees an enemy.
- *Measured*: 20 matches each, 0 shots, 0 kills, 0 grabs. Mean farthest distance from
  the spawn point per life was 12 px (Spark) and 16 px (newLava): they jump in place.
  newLava's alpha also takes the grenade kit 38 px from its spawn.
- **They are not inert when approached.** With an idle alpha soldier placed at a bravo
  spawn (`ctf-match -probe`), the bravo bots saw it, moved toward it and killed it 3-7
  times a minute on Spark, and 0-5 on newLava.
- **They do not see their own base from their spawns.** An idle alpha placed on the
  bravo flag on Spark grabbed it at its 90th tick and was never shot in 60 s, in 3 seeds.
- So on these two maps a bot that can navigate walks in, grabs, and walks home. It only
  meets resistance where its route passes within 651 px in sight of the enemy spawns.
  The navigation code must work with no waypoints at all.

---

## 7. Measured stock vs stock on the four working maps

20 seeds per map, original aim (`scratch/ctf/out/summary-aim0.txt`, aimbot in
`summary-aim1.txt`). All times are game seconds.

| | Guardian | Rotten | Blade | Campeche |
|---|---|---|---|---|
| Captures a match, alpha / bravo | 5.9 / 5.5 | 1.45 / 0.80 | 1.7 / 1.2 | 5.45 / 2.0 |
| Result, alpha-draw-bravo | 9-3-8 | 11-5-4 | 9-4-7 | 17-1-2 |
| First grab of the match (median, p10) | 12-17 s (10 s) | 30-43 s (11 s) | 34-50 s (20 s) | 18 s (16 s) |
| Carrier's grab → capture (median) | 12 s | 12-14 s | 16-22 s | 16-17 s |
| Base grabs that became captures | 25-27% | 12-16% | 22-27% | 21-36% |
| Re-grabs of a loose flag (of all grabs) | 10-13% | 13-19% | 23-24% | 16-17% |
| Carriers killed a match (per team) | 16-21 | 7-9 | 6 | 9-12 |
| Kills a match (per team) | 81-87 | 80 | 67-69 | 72-74 |
| Both flags away (share of the match) | 19% | 8% | 8% | 19% |
| Kills by x, alpha base → bravo base, % per tenth | 3 5 7 13 13 13 16 12 9 9 | 10 7 5 4 8 10 6 8 18 25 | 27 6 4 4 6 6 5 4 5 32 | 6 10 10 10 11 12 13 10 11 7 |

What this says for strategy:
- **Travel time.** The p10 of the first grab is close to the unopposed walking time from
  spawn to the enemy flag along the stock path: about 10 s on Guardian and Rotten, 16 s
  on Campeche, 20 s on Blade. The waypoint path is 1,500-2,400 px. A good navigator with
  jets should beat these.
- **Getting home.** A carrier that survives takes 12-22 s from grab to capture.
- **Conversion.** Only 1 in 4 grabs becomes a capture. Most carriers die on the way
  (carriers dropped per team ≈ grabs − captures), and the flag is then returned by touch
  (4-15 a match) or by the timeout (0.4-2.2 a match). **Carrier survival is the lever.**
  Escorting, and killing whoever chases, should convert far more than 25%.
- **Where the fights happen.**
  - Guardian and Campeche fight across the middle.
  - Blade fights at the two ends: the spawns sit above the bases, and 59% of kills
    happen within a tenth of the span of a base.
  - Rotten fights at bravo's end (x < −400: 43% of kills).
- **Low-scoring maps.** On Rotten and Blade even stock teams score 1-2 a match, so one
  capture often decides it. There were 3 scoreless draws in 20 on each, so defending the
  first lead matters.
- **Aimbot opponents** (`summary-aim1.txt`): slightly fewer captures on Guardian (4-5)
  and Blade (1), more kills (94-105), and the same timings.
- **On Spark and newLava** anything that captures once wins. Navigation without
  waypoints is the whole game there.
