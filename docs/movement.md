# Soldier movement, map collision and forward simulation

What the navigation engineer needs: how buttons move a soldier, what the map does to
it, and how to step one soldier ahead with the game's own code. All numbers were
measured by running the code in `scratch/movement/` (build line at the end); `file:line`
refers to `game/core/...`. Units: px (world units), ticks (1/60 s). y grows downward.

## The three things that matter most

1. **The forward model is exact and cheap.** `game.soldier_update` on a scratch `World`
   holding only your soldier reproduces the real match **bit for bit** (position,
   velocity, pose, fuel) until something outside the soldier touches it (a bullet's
   push, a flag grab). 320 ns per soldier-tick at `-o:speed`, 26 ns to load. The budget
   (1 ms a tick for three bots) buys about 3000 simulated ticks per game tick, e.g.
   each bot 16 candidates x 60 ticks every tick. Code: `scratch/movement/sim.odin`.
2. **Plain running is slow; jumping is the fast way.** Run 178 px/s. Bunny hopping
   (Right+Jump for 12-18 ticks, then Right for ~30, repeat) ~310 px/s. A free
   backflip trick (1 tick of Jet against the side jump, uses no fuel) ~388 px/s.
   Height: Jump for 15 ticks then Jet: 400 px in 2 s, 865 px in 4 s.
3. **The soldier is tiny to the map and collides only at a few points**: two head points
   12 px above `body.pos`, two foot points 2 px below, a 3 px circle. It runs at full
   speed through a 14 px gap, walls of 7 px or more stop a runner, and slopes up to
   about 55 degrees can be walked. Crouching and lying down do not change the collision
   points. Soldiers never collide with each other.

---

## 1. The movement model

### The step, in order (`soldier_update`, game/soldier.odin:230-278)

1. `parachute_catch` (a canopy that turned over sets `forces.y = gravity`).
2. `soldier_integrate` (soldier.odin:283): `forces.y += gravity; velocity += forces;
   pos += velocity; velocity *= 0.99 (SOLDIER_DAMPING); forces = 0`. **Forces set this
   tick act on the next tick's integration**: a button acts one tick late.
3. `velocity += next_push` (the knockback of last tick's hits).
4. The buttons (zeroed if `world.rules.frozen`) and the aim: `controls.aim =
   round(command.aim + velocity)`. **`body.direction` (facing) is 1 if `aim.x >= pos.x`
   else -1** (soldier.odin:259): facing comes from the aim only, not from Left/Right.
5. `soldier_control` (soldier_movement.odin:50): left/right resolution, jets, weapon,
   prone, cover, locomotion, rolls, body pose. Writes `forces`.
6. The animations advance one tick each (legs and body).
7. Off the map (`soldier_out_of_bounds`): **return**, nothing more moves it (the server
   respawns it in `judge_lives`, referee.odin:68).
8. `soldier_collide` (soldier_collision.odin:29), weapon timers, antics, the chain and
   hair, `parachute_carry` (lift `forces.y = -0.03` if hanging).
9. Jet fuel refill (soldier.odin:275): +1 if Jet not held and below the map's max: every
   tick on the ground, on even `world.tick` in the air.

Gravity is `Game_Settings.gravity` = 0.06 px/tick^2 (settings.odin:32). Velocity is
clamped to +-11 px/tick each axis after collision (MAX_VELOCITY, soldier_movement.odin:33).

### Constants (soldier_movement.odin:22-33)

| name | value | where it acts |
|---|---|---|
| RUN_SPEED | 0.118 | ground run force x (and `-RUN_SPEED/6 = -0.0197` in y) |
| FLY_SPEED | 0.03 | air control force x (Left/Right in the air, no Jump held) |
| JUMP_SPEED | 0.66 | up force while the Jump animation is in frames 9..14 |
| JUMP_DIRECTION_SPEED | 0.30 | side jump force x (frames 4..10), y is -0.25 |
| CROUCH_RUN_SPEED | 0.1967 | crouch-run force x; a roll out of a crouch-run 2x that |
| PRONE_SPEED | 0.472 | crawl force x (only on frames <4 or >14 of Prone_Move) |
| ROLL_SPEED | 0.0983 | roll force x on the ground; 2*FLY_SPEED in the air |
| JET_SPEED | 0.10 | jet force up in the air; on the ground -0.25 (2.5x) |

### What each button does

Left/Right held together keep the last direction (resolve_left_right,
soldier_movement.odin:81). Locomotion picks **one** move a tick, in this order
(movement_control, soldier_movement.odin:252-282): roll in progress; Left/Right+Crouch
(crouch-run or roll); lying down (crawl); Left/Right+Jump (side jump); Jump; Crouch;
Left/Right (run, or air control); nothing (Stand, or Fall in the air).

- **Left/Right on the ground**: force (+-0.118, -0.0197) (move_run, :391-403). Measured:
  2.96 px/tick = **178 px/s** steady (vx 0.11 after 1 tick, 0.77 after 10, 1.9 after 30,
  2.5 after 60, 2.76 after 120). Running backwards (facing away) is the same speed.
  The 0.97 surface coefficient applies each tick the feet touch (soldier_collision.odin:168).
- **Left/Right in the air**: only 0.03 px/tick^2: terminal ~3 px/tick. Air velocity
  decays only by 0.99 a tick, so speed gained on the ground or in a jump is kept.
  **Holding Jump in the air cancels air control** (Left/Right+Jump is the side-jump case,
  which applies no force unless in Jump_Side frames 4..10): Right+Jump+Jet held from the
  ground gives 0 px/s horizontally, Right+Jet gives 170 px/s.
- **Jump** (move_jump, :376): on the ground starts the Jump animation; frames 9..14 push
  up 0.66: **an 8-tick wind-up** before lift-off. Height of a standing jump: 85 px, top
  after ~60 ticks. Held, it jumps again after landing.
- **Left/Right+Jump** = side jump (move_side_jump, :355): from Run/Stand/Crouch on the
  ground, Jump_Side; frames 4..10 set forces (+-0.30, -0.25). From a full run, a 14-tick
  side jump takes vx from 2.9 to 4.5 px/tick and reaches 19 px high, airborne ~35 ticks.
  Clears a gap of 160 px on the same level from a full run (180 fails), more with jets.
- **Crouch**: on the ground the Crouch animation (no movement); Left/Right+Crouch is the
  crouch-run: 1.2 px/tick = **72 px/s** (x coefficient 0.85, collision.odin:166).
  Crouch from Run, Run_Back, Fall or the end of a prone starts a **roll**
  (move_crouch_run, :305-330): measured run-and-roll ~170 px/s, no gain.
- **Prone** is a toggle and must be sent for **one tick** (it is in ONE_SHOT_BUTTONS for
  players; for a bot held Prone keeps re-pressing: lie down, then get up again once
  frame > 23). Crawling (Left/Right while prone): **17.6 px/s**. Getting up: press Prone
  again or turn round (aim the other way); the Get_Up animation runs ~20 frames, and
  Jump in its last frames is a jump. Useless for travel.
- **Jet** (jets_control, :105-133): with fuel, on the ground `forces.y = -0.25`, in the
  air `forces.y -= 0.10` (net -0.04 against gravity), prone in the air
  `forces.x += dir*0.05`. Switches the legs to Fall. Fuel -1 a tick held (the last unit
  goes outright). From standing, Jet alone needs ~3 ticks before lifting (vy stays 0
  while `on_ground`), fastest climb 3.6 px/tick, 71 px after 1 s.
- **Backflip** (jets_control, :110-116): Jet pressed while the legs are Jump_Side and the
  soldier faces against the pressed direction (or both Left and Right held), or during a
  Roll_Back with Jump: legs and body switch to Roll_Back. **It costs no fuel and needs
  none.** A Roll_Back pushes `-dir*ROLL_SPEED` on the ground, `-dir*0.06` in the air (i.e.
  toward the way you were going when facing away), and Jump in its frames 2..7 adds -0.45
  up (move_rolling, :286-301).
- **Animation slowdown** (:225) divides velocity by `legs.speed` when > 1, but with the
  stock animation table (resources/animation.odin:76-124) it never triggers for movement.
- **Body animations that freeze locomotion** (:256-259): Take_Off, Piss, Mercy, Mercy2,
  Victory, Own, Breakdown, Dab, Yeah (taunts asked by chat). The idle antics a
  standing soldier gets after 8 s (cigar, tobacco, wipe, groin) do not freeze and are
  cut short by any key (antics_interrupt, :241).

### Jet fuel

`Poly_Map.jet_fuel` = `119 * header / 100` (resources/polymap.odin:282), per map:
Guardian, Rotten, Blade, newLava 226; Spark 220; Campeche 380 ticks of thrust. A life
starts full (soldier.odin:324). Burn 1/tick while Jet is held (even on the ground and
even with fuel 0 nothing happens). Refill only while Jet is **not** held: +1/tick on the
ground, +1 every other tick in the air (measured 126 -> 156 in 60 ticks airborne). Empty
to full on the ground: 226 ticks.

### Measured speeds (lab map, flat ground, through the full `game_tick`)

| how | px/s | notes |
|---|---|---|
| Right held | 178 | top speed 3.0 px/tick; 101 px in 1 s, 442 px in 3 s from standing |
| Right+Crouch (crouch-run) | 72 | |
| run with rolls | 170 | |
| prone crawl | 18 | |
| Right+Jet held (flying) | 170 | burns all fuel in 3.8 s, climbs 620 px meanwhile |
| Right+Jump held (side jump after side jump) | 196 | |
| Right, with Jump 8 ticks of every 40 | 275 | |
| bunny hop: [Right x31][Right+Jump x18] repeated | **312** | best without jets in a random search of 2x8x12000 patterns |
| backflip cycle: [Right x30 aim L][Right x8 aim R][Right+Jump x12 aim R][Left+Right+Jet x1 aim L] | **388** | best found; fuel stays full; vx peaks 7.5 px/tick |

Over a short horizon (3 s from standing) the best found was 243 px/s (jets allowed) /
214 (no jets); over 6 s 311 / 265. The backflip cycle above, traced
(`movement-test probe`): side jump 12 ticks takes vx 5.9 -> 7.5, the 1-tick Jet with
aim reversed starts a Roll_Back that floats ~30 ticks 15 px high losing only 0.01
px/tick a tick, lands running backwards at 6.3, side jumps again at once. Running into
the aim's opposite direction (aim L, Right held) is the same speed as forwards, and the
facing must be reversed for the backflip. The planner can rediscover such cycles itself
with the forward model; `scratch/movement/search.odin` is a template.

Height gained from standing (px, by 0.5 / 1 / 2 / 4 s):

| how | 0.5 s | 1 s | 2 s | 4 s |
|---|---|---|---|---|
| Jet held | 23 | 71 | 219 | 611 |
| Jump held | 52 | 85 | 85 | 86 |
| Jump 15 ticks, then Jet | 62 | 171 | **397** | **865** |
| Jump 20, then Jet | 56 | 154 | 365 | 820 |
| Jump 10, then Jet (too short: the jump hasn't lifted yet) | 21 | 71 | 222 | 626 |

Best total climb on one tank: Jump then Jet ~930 px (top 5 s in, momentum after the
fuel runs out at ~4 s). Crouch makes no difference to jetting.

### Slopes, steps, ceilings, falls (lab, Right held)

- Up a ramp, speed along it: 10 deg 166 px/s; 20 deg 86; 30 deg 82; 40 deg 79; 45 deg
  73; 50 deg 61; 55 deg 48; **60 deg and steeper: stalls** part way. Down any slope 173-184
  px/s. Standing still: no sliding up to 70 deg (friction holds, collision.odin:139-141:
  a standing soldier on a floor with `normal.y > 0.2` is put back at `old_pos`); at 75 deg
  it slides. A floor is a polygon edge with `normal.y > SLIDE_LIMIT (0.2)`.
- A vertical step: 1-2 px no effect; 3-6 px passes after hesitating; **7 px or more
  stops a runner** (jump or jet).
- A ceiling over flat ground: runs at full speed with 14 px of headroom; with 10-12 px it
  still gets through, slowly. Crouch-run and crawl do not help (same collision points).
- Falling from rest: 50 px in 44 ticks, 100 in 64, 200 in 94, 400 in 142, 800 in 222;
  terminal vy 5.83 px/tick (350 px/s). **There is no fall damage.** The stock bots break a
  fall with jets when vy > 3.35 until < 1.35 (bots/control.odin:145-147), for nothing.
- **What stops a soldier dead**: on a floor (`normal.y > 0.2`, not Ice or Bouncy), when
  the legs are Stand, Crouch or Fall (no direction key, or a jet-fall) the velocity is
  multiplied by 0 (STAND_SURFACE_COEFFICIENT, collision.odin:143-147): a run stops in 6
  px, and **a jump landed without Left/Right held loses all its speed** (landed with Right
  held it keeps 3.7 of 3.85). Also the swept circle check (collision.odin:210-211) sets
  `pos = old_pos` and the velocity to almost nothing when it meets a thin polygon.

## 2. Collision

### Polygon types (resources/polymap.odin:37-64) and what they do to a soldier

Who collides: `soldier_collides_with` (soldier_collision.odin:77-81) = for
Only_Flaggers: holding anything; Not_Flaggers: holding nothing; else not Doesnt, not
Only_Bullets and `res.object_collides(type, team)` (polymap.odin:729). "Holding" is
`carrying.held != nil`, so **a parachute counts as a flag** for these two types. What
it does on touch: `soldier_touch_polygon` (collision.odin:253-309), as Hit events on
itself, judged by the referee. Verified in the lab (floor of each type, alpha soldier):

| type | soldier stands on it | effect |
|---|---|---|
| 0 Normal | yes | |
| 1 Only_Bullets | no | |
| 2 Only_Player | yes | bullets pass |
| 3 Doesnt | no | nothing collides |
| 4 Ice | yes | no standing friction: a full run slides 288 px when keys are let go (6 on Normal); running speed the same |
| 5 Deadly | yes | wound = 50 + health: dead at the first touch |
| 6 Bloody_Deadly | yes | 450 + health: gibbed at once |
| 7 Hurts | yes | 5 with 1/10 chance a tick touched (world rng), 10 more when health < 1 |
| 8 Regenerates | yes | heals 2 every 12th tick (world.tick % 12) |
| 9 Lava | yes | as Hurts, plus sparks; killed a 100-health soldier within 4 s |
| 10/12/14/16 Red/Blue/Yellow/Green_Bullets | no | stops that team's bullets only |
| 11/13/15/17 Red/Blue/Yellow/Green_Player | only alpha/bravo/charlie/delta | team-only floor or wall: Red = alpha, Blue = bravo |
| 18 Bouncy | yes | push scaled by the polygon's bounciness (its third normal's length); slides 265 px on stopping |
| 19 Explodes | yes | 4000 wound, an M79 blast (authority) |
| 20 Hurts_Flaggers | yes | 10 with 1/10 chance a tick, only to one holding a flag |
| 21 Only_Flaggers | only holding something | |
| 22 Not_Flaggers | only holding nothing | |
| 23 Non_Flagger_Collides | **no, never** (flag or not) | `object_collides` returns false for it; bullets pass too. Rotten and newLava have 4 each |
| 24 Background | yes, unless "in transition" | see below |
| 25 Background_Transition | no | sets "in transition" |

Background polygons (collision.odin:316-362, state in `body.background`): a soldier
touching a Background_Transition polygon is "in transition" and then passes Background
polygons; it stays so while it is inside any background polygon; once a tick passes with
none touched it is out, and Background polygons are solid again. A soldier spawns in
transition. Only newLava uses them (4 + 60). The forward model carries this state in the
soldier; a planner over polygons must treat Background as one-way-ish.

Per dev map: Guardian Normal 241, Only_Player 23, Ice 4. Rotten Normal 221, Only_Bullets 2,
Only_Player 25, Doesnt 62, Bloody_Deadly 14, type 23 x4. Spark Normal 171, Only_Player 2,
Yellow_Player 4 (nobody in CTF collides with it). Blade Normal 16, Only_Player 20, Ice 108,
Lava 18. Campeche Normal 90, Only_Player 24, Doesnt 184, Ice 98, Deadly 1. newLava Normal 66,
Only_Player 14, Doesnt 144, Red_Player 2, Blue_Player 2, Bouncy 4, type 23 x4, Background 4,
Background_Transition 60.

### How soldier-vs-map is resolved (soldier_collide, collision.odin:29-74)

Every check tests `point + velocity` (where it is going), against the polygons of the
sector that point is in (`res.polygons_near`), first containing polygon wins:

1. Head: `pos + (-3.5, -12)` and `pos + (3.5, -12)`. Pushed out only when moving up
   (vy < 0) or sideways (|vx| > 0.2).
2. Feet: `pos + (2, 2)` and, only if that one touched nothing, `pos + (-2, 2)`; the
   trailing foot lifted 0.25 when running, or when a 0-length ray cast at
   `pos + (+-2, 1.9)` is inside the solid. A foot inside a polygon: `on_ground`, pushed
   out along the closest edge's normal by its distance, capped at the speed
   (`|push| <= |velocity|`), velocity reduced by the same push; then ground friction by
   the legs animation (collision.odin:133-170: 0.97 most moves, 0.85 x crouch-running,
   0 standing).
3. A circle of radius 3 (SOLDIER_COLLISION_RADIUS) centred `pos + (0, -4)`, swept along
   the velocity in 1-px steps (`check_radius_map_collision`, :174-217): if it is inside a
   polygon, `pos = old_pos` and the velocity is replaced. Sets `on_ground_for_law`.
4. Vertices within 3 px of `pos` push the soldier 1 px away from the vertex
   (`check_map_vertices_collision`, :221-247).
5. `on_ground` = feet or vertices; `on_ground_permanent` = the same two ticks running.

The push uses the polygon's **closest edge**, so a thin triangle (a wedge at a ramp's
foot, a long thin floor) can push a soldier the wrong way, through the floor: in the lab
a ramp triangle with nothing beneath let the soldier sink through its bottom edge. Real
maps' thin triangles do this too; only the forward model gets it right.

Soldiers do not collide with each other (nothing in the step reads another soldier's
body except cover checks and the rifle butt), and the comparison below confirms it.

### Dimensions (lab, measured with `game.soldier_pose`)

Standing, `body.pos` rests ~1 px above the floor (y = -0.94 on a floor at 0). Joints
relative to `body.pos`: standing y -16..0 (head point 12 at (0.2, -16)); crouched y
-10..0 (head (0.5, -8)); prone x -13.6..10.5, y -6.6..1 (head (3.6, -3.9)). The
collision points do not change with the stance. Flags are grabbed within 19 px of
`body.pos` (thing_radius, game/thing.odin:527, measured from the flag's points, and not
while spawn-protected, thing.odin:507); a capture is the carried flag's first point
within 28 px of its own flag at home (TOUCHDOWN_RADIUS, flag.odin:11); a flag is "in
base" within 75 px of its spawn.

### Map queries a planner can call

```odin
// the polygons of the sector `pos` is in; nil in the outermost ring and beyond
res.polygons_near :: proc(m: ^res.Poly_Map, pos: utils.Vec2) -> []u16            // polymap.odin:522
res.sector_polygons :: proc(m: ^res.Poly_Map, x, y: int) -> []u16                 // polymap.odin:512
res.point_in_polygon :: proc(p: utils.Vec2, polygon: ^res.Polygon) -> bool        // polymap.odin:533
res.closest_edge :: proc(polygon: ^res.Polygon, pos: utils.Vec2) -> (normal: utils.Vec2, distance: f32, edge: int) // :556
game.soldier_collides_with :: proc(soldier: ^game.Soldier, type: res.Polygon_Type) -> bool  // soldier_collision.odin:77
res.object_collides :: proc(type: res.Polygon_Type, team: res.Team) -> bool       // polymap.odin:729
// blocked, and where first; a segment longer than max_distance counts as blocked
res.ray_cast :: proc(m: ^res.Poly_Map, a, b: utils.Vec2, max_distance: f32, filter := DEFAULT_RAY_FILTER) -> (hit: res.Ray_Hit, blocked: bool) // :635
res.Ray_Filter :: struct { player: bool, flag: bool, bullet: bool, team: res.Team } // :618
// solid for a muzzle or a grenade (NOT the soldier's rule: skips team-player types,
// counts the team-bullet types)
res.inside_solid :: proc(m: ^res.Poly_Map, pos: utils.Vec2, carrying_flag: bool) -> (push: utils.Vec2, inside: bool) // :695
game.soldier_out_of_bounds :: proc(polymap: ^res.Poly_Map, pos: utils.Vec2) -> bool // soldier.odin:295
```

"Is this point solid ground for this soldier" (40 ns at -o:speed):

```odin
soldier_solid_at :: proc(polymap: ^res.Poly_Map, soldier: ^game.Soldier, pos: utils.Vec2) -> bool {
	for index in res.polygons_near(polymap, pos) {
		polygon := &polymap.polygons[index]
		if game.soldier_collides_with(soldier, polygon.type) && res.point_in_polygon(pos, polygon) do return true
	}
	return false
}
```

(Background is counted solid here; the real answer depends on `body.background`.)

"Is the straight line clear for a soldier": `res.ray_cast(m, a, b, 10000,
res.Ray_Filter{player = true, team = soldier.team, flag = soldier.carrying.held != nil})`.
With `bullet = false` this filter matches `soldier_collides_with` for every type except
Background (the ray passes it). It is true if `a` is inside a stopping polygon. Cost at
-o:speed: 110-120 ns for 50 px, 140-180 ns for 200 px, 210-380 ns for 600 px (it scans
every sector in the segment's bounding box). For sight lines the bots use the default
filter (bullets) from the head (`soldier_pose(...)[11]`), max 651 px.

### The sector grid and the bounds

`Poly_Map.sector_size` (38-58 px on the dev maps) and `sector_reach` (25 on all of them):
a (2*25+1)^2 grid of polygon index lists, sector (x, y) = `round_half_even(pos /
sector_size)`, stored at `(x + n) * (2n + 1) + (y + n)` (polymap.odin:512-518). A polygon
is listed in every sector it overlaps. `polygons_near` returns nothing for
`|x| >= reach` or `|y| >= reach` (the outer ring), so a soldier there meets no polygons.
`soldier_out_of_bounds` is `|x| > reach*size - 50 || |y| > reach*size - 50`
(soldier.odin:295): Guardian +-900, Rotten +-1050, Spark +-1125, Blade +-1025, Campeche
+-1125, newLava +-1400 (the polygons' bounding box is ~50 px inside). Off the map the
step stops moving the soldier and the server respawns it at once (referee.odin:68),
no death counted as a kill; the flag it held goes home (things_on_respawn,
thing_request.odin:100-110). Jetting up off the top of Guardian from a spawn at y -850
did exactly that.

## 3. Forward simulation from the bot package

### What `game.soldier_update` reads and writes

```odin
game.soldier_update :: proc(world: ^World, resources: ^Resources, id: Soldier_Id, command: Command, authority: ^Authority, out: ^Tick_Output) // soldier.odin:230
```

It is enough, with `authority = nil`. It reads from the world: `soldiers[id]`,
`polymap`, `gravity`, `tick` (jet refill parity, regeneration, cover every 10th tick),
`rules.frozen`, `rng` (only lava/hurting polygons roll it), the thing the soldier holds
(`parachute_of`, Hurts_Flaggers), the colliders and the other soldiers' stance and
position (cover check, the rifle butt when firing: body animation only). It writes the
soldier, `world.things_asked` (parachute steers, flag throws), bullets if it fires, and
events in `out`. It needs `^Resources` (the animations drive the legs; `g.resources` of
the game the bot is handed). `out` can be discarded; clear its `events` each tick
(`sa.clear`), not the whole 37 KB struct.

What `world_step` / `game_tick` do besides, for one soldier: the things' turn (only the
parachute matters for movement), the referee (wounds, deaths, flag grabs), and in
`round_update` `judge_lives` (spawn protection `cease_fire -= 1`, respawn off the map).
`sim.odin` copies the parachute's turn exactly (`game.things_take_requests` +
`game.thing_update` on the held parachute, both exported and inert without authority)
and the `cease_fire` decrement (the parachute is released once `cease_fire < 60` and on
the ground or jetting).

### The code (scratch/movement/sim.odin, working, ready to copy)

```odin
import sa "core:container/small_array"
import "sr:core/game"

Sim :: struct {
	world:  ^game.World,
	out:    game.Tick_Output,
	hurt:   f32,  // the map's wounds since the load, not applied
	died:   bool, // they would have killed it
	health: f32,
	lost:   bool, // went off the map: the server would respawn it
}

sim_init :: proc(s: ^Sim) { s.world = new(game.World) } // once: 161 KB

sim_load :: proc(s: ^Sim, from: ^game.World, id: game.Soldier_Id) {
	w := s.world
	w.polymap, w.gravity, w.tick, w.rules, w.rng = from.polymap, from.gravity, from.tick, from.rules, from.rng
	w.soldiers[id] = from.soldiers[id]
	if held, ok := from.soldiers[id].carrying.held.?; ok do w.things[held] = from.things[held]
	s.hurt, s.died, s.lost = 0, false, false
	s.health = from.soldiers[id].vitals.health
}

sim_step :: proc(s: ^Sim, resources: ^game.Resources, id: game.Soldier_Id, command: game.Command) {
	w := s.world
	sa.clear(&s.out.events)
	game.soldier_update(w, resources, id, command, nil, &s.out)
	soldier := &w.soldiers[id]
	if held, ok := soldier.carrying.held.?; ok && w.things[held].kind == .Parachute {
		game.things_take_requests(w, resources, nil, &s.out) // its steers
		game.thing_update(w, resources, held, nil, &s.out)   // canopy, flip, release
	} else {
		sa.clear(&w.things_asked)
	}
	if soldier.vitals.cease_fire > -1 do soldier.vitals.cease_fire -= 1
	if game.soldier_out_of_bounds(w.polymap, soldier.body.pos) do s.lost = true
	w.tick += 1
	for e in sa.slice(&s.out.events) {
		if hit, is_hit := e.(game.Hit); is_hit && hit.target == id {
			s.hurt += hit.amount
			if s.health - s.hurt <= 0 do s.died = true
		}
	}
}

// use, in bots_commands: g is the game the bot is handed
sim_load(&sim, &g.world, me)
for t in 0 ..< 60 {
	pos := sim.world.soldiers[me].body.pos
	sim_step(&sim, &g.resources, me, {buttons = plan[t], aim = pos + aim_offset[t]})
}
```

Notes: the aim is a world point; give it relative to the **simulated** position, as the
real soldier's will be. Other soldiers in the scratch world stay inactive (never write
them), so the cover check finds nobody. Do not press Fire, Throw or Change in rollouts
unless you mean to (firing spawns bullets into the scratch world that never fly, and a
Minigun or shotgun shot pushes the shooter, soldier_combat.odin:369-377). The world's
`rng` is copied so lava rolls the same, but nothing else depends on it. With the
harness's `-delay:N` the view is N ticks old: step your own soldier forward through the
N commands you have sent since to get "now".

### Proof: scratch method vs the full `game_tick` (scratch/movement/compare.odin)

Soldier 0 (alpha, AK-74) driven by a random button sequence (Left/Right/none, Jump 30%,
Jet 30%, Crouch 20%, Prone 4%, Reload 3%, held 3-42 ticks, random aim offsets), 3600
ticks on each development map, alone and with five stock bots (difficulty 10) playing
around it, once more with our soldier also firing.

- **One step** (every tick: load from the real world, one sim_step, compare after
  game_tick): bit-identical position, velocity, pose and fuel on **every** live tick, all
  six maps, alone and with bots (45,075 ticks). Hits from bullets land after the
  soldier's step and act through `next_push` at the start of the next, so they are
  already in the next tick's snapshot.
- **Open loop** (from snapshots every 100 ticks, rolled out up to 300 ticks on the
  recorded commands): alone, every rollout bit-exact at every horizon on every map. With
  bots, every rollout in which nothing touched our soldier is bit-exact at 300 ticks;
  the ones that differ are exactly those in which it was hit or shoved by another
  soldier's bullet. Typical error of those: 1-20 px after 10 ticks, 12-30 px after 60,
  up to 170 px after 300.
- **Parachute** (a soldier placed at (-800, -850) over Guardian): bit-exact all the way
  to landing (266 ticks idle, 197 steering right). Without stepping the parachute's own
  thing, it diverges after 5 ticks (the canopy's flips catch the fall).

Where it diverges and why: **bullets and blasts** (knockback `next_push`, the M79/LAW push
the soldier around; the wound itself does not move it); **flag grabs** (holding a flag
changes which Only_Flaggers/Not_Flaggers polygons collide; it is decided at the things'
turn); **death and respawn** (`sim.died` and `sim.lost` flag them); kit pickups do not
move the soldier. Other soldiers never block or push it.

## 4. Cost

| | bytes |
|---|---|
| `size_of(game.World)` | 161,184 |
| `size_of(game.Soldier)` | 664 (Body 96) |
| `size_of(game.Thing)` | 208 |
| `size_of(game.Tick_Output)` | 36,888 (world_step zeroes it every call) |
| `size_of(game.Game)` | 201,264 |

| (ns) | -o:speed | -o:minimal |
|---|---|---|
| `sim_step`, one soldier-tick, random buttons mid-match | **250-330** | 1,900-2,400 |
| `sim_load` (one Soldier + its thing) | 25 | 50-80 |
| copying a whole World | 2,600 | 2,500-3,400 |
| `world_step` on a World copy, 6 soldiers + bullets | 3,200-4,300 | 20,000-29,000 |
| `game_tick`, 6 soldiers | 4,000-7,600 | 22,000-48,000 |
| point query (`soldier_solid_at`) | 31-42 | 92-119 |
| `ray_cast` 50 / 200 / 600 px | 115 / 160 / 300 | 300 / 450 / 1,200 |

The evaluation builds at `-o:speed` (the README). At 1 ms a tick for three bots, a
single-soldier rollout tick at ~0.3 us gives ~3000 soldier-ticks a game tick, ~1000 per
bot. Stepping whole worlds instead is ~13x dearer per tick plus 2.6 us a copy, for the
other soldiers moving under their last commands, which the bot doesn't know anyway.
The random pattern search of section 1 ran 2x8x12000 rollouts of 720 ticks (138 M
soldier-ticks) in 36 s.

## 5. Other things a planner needs

- **Spawn and the parachute** (parachute.odin): a spawn with no player-stopping polygon
  within 500 px straight down gets a parachute (a thing held from the head) at the
  things' turn after placing. It lifts -0.03 a tick (half the gravity), Left/Right steer
  the canopy (no running), and it is let go of when on the ground or when Jet is held,
  but only once spawn protection has worn down 30 ticks (`cease_fire < 60`;
  DEFAULT_CEASE_FIRE 90). Spawn protection: 90 ticks; a protected soldier cannot grab a
  flag. The soldier holding a parachute counts as "holding" for Only_Flaggers polygons.
  No dev map's spawns are that high (no parachute appeared in any comparison run).
- **Spawn points**: a team's are `Spawn_Kind.Alpha`/`.Bravo` (= the team's number), one
  picked at random by the world rng, else the General ones (spawn.odin:9-27). Dev maps
  have 2-4 per team.
- **The flag and the weapon do not change speed.** Nothing in the movement reads the
  weapon or the flag, except: polygon types 20-22 for the flag holder, the Minigun's and
  shotgun's recoil push when firing (halved holding anything), and the LAW firing only on
  the ground. No fall damage, no stamina.
- **Ice** (Blade 108, Campeche 98 polygons): running speed unchanged, but no standing
  friction: a soldier slides ~290 px when it lets go. Braking means pressing the other
  way.
- **Deadly ground**: Rotten's 14 Bloody_Deadly and Campeche's Deadly kill on first touch;
  Blade's 18 Lava kill in a few seconds. A rollout must check `sim.died`.
- **Map waypoints** (`Poly_Map.waypoints`, 1-based, [0] blank): Spark has none and
  newLava 10; the others 182-362. A waypoint carries the keys to press toward it (left,
  right, up=jump, down=crouch, jet), a path (team, 0 any) and an action (camp, wait).
  Stock bots (bots/waypoints.odin) take the first active waypoint within 21 px, pick a
  random connection, press its keys; stuck (moved < 3 px a tick for 90 ticks) they jump;
  after 5.3 s they go back to the last waypoint with a jump, after 8 s they forget it
  (bots/control.odin:23-25, 130-141, waypoints.odin:86).
- **Frozen**: while the round is not Playing, `world_step` returns early (world.odin:93)
  and `soldier_update` zeroes the buttons.
- **Facing is the aim**: `direction` follows `aim.x` against `pos.x`, so to run
  backwards (and backflip) aim behind; turning round while prone gets up.

## Building and running the experiments

```bash
cd game/assets
../../tools/odin/odin build ../../scratch/movement -collection:sr=.. -o:minimal -out:../../build/movement-test
../../build/movement-test info      # sizes, the dev maps' fuel, sectors, bounds, polygon types
../../build/movement-test speeds    # speeds, heights, fuel, slopes, ceilings, steps (lab map)
../../build/movement-test probe     # backflip trace, side jump, heights, falls, gaps, types, ice, parachute
../../build/movement-test dims      # skeleton per stance
../../build/movement-test compare   # sim vs game_tick, all dev maps, alone and with bots
../../build/movement-test bench     # costs (build with -o:speed -out:../../build/movement-speed)
../../build/movement-speed search 720 120 [up]   # random pattern search: ticks, scored from, height
```

`lab.odin` builds maps in code (triangles with inward edge normals, as a .pms stores
them, sectors filled by overlap), useful for testing a planner on known shapes.
