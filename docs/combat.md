# Combat: weapons, ballistics, damage, and how the stock bots fight

Everything below is read from the game source (`game/core/...`, cited `file:line`) and
checked by running code. The measuring programs are in the Flagrun project, not in this repository: `scratch/combat/` (one package, a
mode per measurement). Build and rerun them all with:

```bash
cd game/assets && ../../tools/odin/odin build ../../scratch/combat -collection:sr=.. -o:speed -out:../../build/combat-fast
../../scratch/combat/tools/runall.sh      # about 40 s on 8 cores; outputs in build/combat-out/
python3 ../../scratch/combat/tools/summary.py 'build/combat-out/comp/duel-*.txt'
```

The duels run on a flat arena built in memory (`scratch/combat/arena.odin`: one floor
triangle, no waypoints, no colliders, no kits) under the Gather settings that
`runner/native/main.odin:101` uses. Units: pixels, ticks (60 a second). Positive y is down.

## 0. The ten things that matter most

1. **Health is 150, there is no armour, no friendly fire.** A bullet's damage is
   `|velocity at impact| x weapon damage x part modifier`, halved once past 500 px of
   flight and again past 900 (not for the Barrett, M79, LAW or knife).
2. **Stock bots cannot see past 651 px** (head to head, a ray that bullet-blocking
   polygons stop) and they never shoot at what they cannot see, even after being hit
   by it. Out of that range our soldiers can shoot them for free: 100% duel wins with
   every gun that reaches (section 6.4).
3. **Spread is not random.** Every shot's deviation is a hash of the shooter's id and its
   shot count (`soldier_combat.odin:334`), computable before the shot, so our bot can
   cancel it. Doing so makes the MP5, Minigun, Minimi, AUG and a hit-sprayed Barrett as
   accurate as a still Ruger (residual error 0.0005 rad; section 2.4).
4. **The stock lead (`bots.aim_at_target`) is public** and returns the exact command aim
   for a target that keeps its velocity. Use it, with the plan forced to the chest.
   Aim at the chest, not the head: head aim lost up to 45 points of duel win rate
   (Deagles 94 -> 55%, Ruger 95 -> 50%) because a target that crouches during the flight drops its head 8 px (section 6.3).
5. **Seven of the sixteen stock profiles carry a semi-automatic** (Spas, Deagles,
   Ruger, Barrett) and, inside 350 px on x, hold Fire every tick, which a
   semi-automatic never fires on twice: they get one shot, then another only when
   something releases the trigger (about every 5 s). Barrett bots never fire at all
   past 350 px on x (they can't hold the 19-tick wind-up through their random trigger).
6. **A stock bot carrying our flag never shoots** at anyone who isn't carrying a flag
   (`control.odin:87`). Bot flag carriers are free kills.
7. **Holding a Ruger or Barrett makes every stock bot (difficulty < 60) stop, crouch
   and, without the aimbot, aim at our feet** (`decision.odin:137`): their hit rate on
   us falls from ~95% to 12-30%.
8. **Movement barely spoils the stock aim.** Hit circles are 7 px circles on 7 body
   points (a 26 px tall, ~18 px wide target) and flights are 5 to 20 ticks. Jetting
   around cut the bots' damage by 28%, the best of nine patterns; standing, crouching,
   prone, strafing, stutter-stepping changed it by under 10% (section 5.6). Fights are
   won by killing first, not by dodging.
9. **Best loadout measured: Desert Eagles** (3 shots, 46 ticks, no movement penalty at
   all, 88 to 96% duel wins at every range from 60 to 620 px against both stock aims),
   with **Ruger 77** close behind (95% crouched, better past 350 px, worse inside 120)
   and **MP5 with spread cancelling** (93%). Secondary: **LAW** (a direct rocket is a
   kill at any range; crouch to fire) or USSOCOM. Section 7.
10. **Crouch to fight.** Crouched (still or crouch-running) was the best policy for
    every gun: no movement penalty while crouch-running, spread /1.3, and a lower body.

## 1. The Gather weapon table

`GATHER_WEAPONS` (`core/resources/weapons.odin:117-136`) is what matches play
(`runner/native/main.odin:108`). Bullet style, semi-auto and clip reload come from
`WEAPON_BASES` (`core/game/weapon.odin:159-177`). Soldat's `Recoil`, `BulletStyle` and
`NoCollision` keys are ignored (`weapons.odin:112`); there is no recoil kick on the aim.

| Weapon | dmg | interval | ammo | reload | speed | startup | spread | moveacc | push | inherit | head/chest/legs | style | semi |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Desert Eagles | 1.65 | 23 | 7 | 70 | 19 | 0 | 0.1 (2 bullets) | 0 | 0.023 | 0.5 | 1.03/1/1 | Plain x2 | yes |
| MP5 | 1.01 | 6 | 25 | 70 | 18.5 | 0 | 0.147 | 0 | 0.0114 | 0.5 | 1.02/0.95/0.9 | Plain | no |
| AK-74 | 1.007 | 10 | 35 | 150 | 25.25 | 0 | 0.02 | 0.009 | 0.0138 | 0.5 | 1/0.89/0.79 | Plain | no |
| Steyr AUG | 0.685 | 7 | 26 | 88 | 26.5 | 0 | 0.064 | 0 | 0.0086 | 0.5 | 1/0.92/0.83 | Plain | no |
| Spas-12 | 1.11 | 33 | 7 | 175 | 14.1 | 0 | 0.8 (6 pellets) | 0 | 0.0188 | 0.5 | 1/0.98/0.92 | Shotgun | yes |
| Ruger 77 | 2.87 | 56 | 3 | 66 | 31 | 0 | 0 | 0.0156 | 0.0195 | 0.5 | 1.005/1/1 | Plain | yes |
| M79 | 1550 | 6 | 1 | 180 | 10.7 | 0 | 0 | 0 | 0.036 | 0.5 | 1.15/1/0.9 | M79 | no |
| Barrett M82A1 | 4.45 | 230 | 10 | 100 | 55 | 19 | 0 | 0.05 | 0.018 | 0.5 | 1/1/1 | Plain | yes |
| FN Minimi | 0.86 | 9 | 50 | 170 | 27 | 0 | 0.058 | 0.013 | 0.0128 | 0.5 | 1/0.91/0.85 | Plain | no |
| XM214 Minigun | 0.466 | 3 | 100 | 480 | 29 | 25 | 0.3 | 0.063 | 0.0135 | 0.5 | 1/0.92/0.81 | Plain | no |
| USSOCOM (2nd) | 1.38 | 11 | 12 | 67 | 18 | 0 | 0 | 0 | 0.02 | 0.5 | 1/0.9/0.8 | Plain | no (this game's choice, `weapon.odin:171`) |
| LAW (2nd) | 2150 | 6 | 1 | 260 | 23 | 11 | 0 | 0 | 0.028 | 0.5 | 1.15/1/0.9 | LAW | no |
| Combat Knife (2nd) | 2310 | 6 | 1 | 3 | 6 | 0 | 0 | 0 | 0.12 | 0 | 1.15/1/0.98 | Knife (melee) | no |
| Chainsaw (2nd) | 50 | 2 | 200 | 110 | 8 | 0 | 0 | 0 | 0.0028 | 0 | 1.15/1/0.9 | Knife (melee) | no |
| Hands (punch) | 330 | 6 | 1 | 3 | 5 | 0 | 0 | 0 | 0 | 0 | 1.15/1/0.9 | Punch | no |
| Frag grenade | 1505 | 80 | 1 | 20 | 5 (divisor) | 0 | 0 | 0 | 0 | 1 | 0.63/0.63/1 | Frag | - |

The bink column is 0 for every gun but the Barrett (73); see 2.5. The thrown knife takes
the knife's numbers (`weapon.odin:68`).

### 1.1 Damage per hit, shots to kill, time to kill

Measured by flying a bullet fired level from a still shooter through the game's own
`bullet_fly` and the falloff rule (`scratch/combat/table.odin`, `combat-test table`).
"Bullets" is per bullet on the chest of a full-health (150) soldier; TTK is
`(shots - 1) x interval` with every bullet hitting, from the first shot leaving, plus the
flight. Deagles fire 2 bullets a shot, the Spas 6 pellets.

| Weapon | flight to 100 / 300 / 600 px (ticks) | chest dmg/bullet at 100 / 300 / 600 | bullets to kill 100 / 300 / 600 | TTK ticks 100 / 300 / 600 | sustained DPS incl. reload (chest, close) |
|---|---|---|---|---|---|
| Desert Eagles | 5 / 17 / 37 | 29.8 / 26.7 / 11.3 | 6 / 6 / 14 (3 / 3 / 7 shots) | 46 / 46 / 138 | 113 |
| MP5 | 5 / 17 / 39 | 16.9 / 15.1 / 6.3 | 9 / 10 / 24 | 48 / 54 / 138 | 119 |
| AK-74 | 4 / 12 / 26 | 21.7 / 20.1 / 8.8 (head 24.4 / 22.6 / 9.9) | 7 / 8 / 18 (head 7 / 7 / 16) | 60 / 70 / 170 | 94 |
| Steyr AUG | 3 / 11 / 25 | 16.2 / 15.0 / 6.6 | 10 / 11 / 23 | 63 / 70 / 154 | 95 |
| Spas-12 | 7 / 23 / 55 | 14.3 / 12.5 / 5.4 per pellet | 11 / 12 / 28 pellets (2 / 2 / 5 shots if all hit) | 33 / 33 / 132 | 92 |
| Ruger 77 | 3 / 10 / 21 | 86.3 / 80.5 / 72.4 (34.9 at 700) | 2 / 2 / 3 | 56 / 56 / 112 | 68 |
| M79 | 9 / 32 / 81 | direct hit kills; splash below | 1 | 0 | one per 185 ticks |
| Barrett | 1 / 5 / 11 | 242 / 233 / 219 (206 at 900, no falloff) | 1 | 0 (+19 wind-up) | one per 249 ticks |
| FN Minimi | 3 / 11 / 25 | 20.5 / 19.0 / 8.3 | 8 / 8 / 19 | 63 / 63 / 162 | 101 |
| Minigun | 3 / 10 / 23 | 12.1 / 11.3 / 9.9 (4.8 at 700) | 13 / 14 / 16 | 36 / 39 / 45 (+25 wind-up) | 92 (burst 246) |
| USSOCOM | 5 / 18 / 40 | 21.3 / 18.9 / 8.0 | 8 / 8 / 19 | 77 / 77 / 198 | 80 |
| LAW | 4 / 13 / 30 | direct hit kills | 1 | 0 (+11 wind-up, crouched) | one per 277 ticks |

Drop of a level shot (px) at 300 / 600: Deagles 20 / 88, MP5 21 / 93, AK 11 / 47, AUG 10
/ 42, Spas 37 / 176, Ruger 7 / 30, M79 67 / 356, Barrett 2.4 / 9, Minimi 10 / 41, Minigun
8 / 35, USSOCOM 22 / 99, LAW 13 / 57. Full table: `build/combat-out/misc/table.txt`.

Where the falloff starts depends on the 6-tick check (2.2): the damage halves for hits
past 600 px for the Ruger and the Minigun, past 500 for the rest.

The measured fire cycles (`combat-test probe`, pressing Fire whenever `fire_count == 0`):

| Weapon | shot gaps | reload gap (last shot of a clip to the next shot) | first shot after spawn |
|---|---|---|---|
| Desert Eagles | 23 | 93 | tick 24 |
| MP5 | 6 | 76 | 7 |
| AK-74 | 10 | 160 | 11 |
| Steyr AUG | 7 | 95 | 8 |
| Spas-12 | 33 for the 7 in the tube, then 58 a shell while firing | shell by shell | 34 |
| Ruger 77 | 56 | 122 | 57 |
| M79 | 185 | (every shot is a reload) | 186: it spawns empty |
| Barrett | 249 (230 + 19 wind-up) | ~349 | 250 |
| Minimi | 9 | 179 | 10 |
| Minigun | 3 | 480 + 25 wind-up | 29 |
| USSOCOM | 11 | 78 | 12 |
| LAW | 277 | (every shot) | 55, crouched |

A fresh gun starts with `fire_count = fire_interval` (`soldier_combat.odin:22-31`), so
after a spawn or a pickup the first shot waits one full interval. Spawn protection (90
ticks) covers that for everything but the M79 (186) and the Barrett (250: a Barrett
soldier is unarmed for 2.7 s after its protection ends).

### 1.2 How a hit's damage is computed

* Plain bullets, pellets, punches, blades: `amount = |bullet.velocity| x bullet.damage x
  modifier` (`bullet_collision.odin:592-593`). `bullet.damage` starts at the weapon's
  damage and is halved by the falloff (`bullet.odin:184-192`). The velocity is the
  bullet's when it meets the body, after the 0.99-a-tick damping.
* The modifier is the part's (`hitbox_modifier`, `bullet_collision.odin:176-181`): pose
  points 0-3 (feet, knees) legs, 4-10 chest, 11 and up head. Which part a hit is on is
  `hit_label` (`:66-93`): the first capsule of the drawn body the bullet's path goes into
  (thighs, shins, feet, hips 2.35-2.55 px thick, the torso 3.2, the head a 6 px square).
  Whether it hits at all is the bigger circles (1.3).
* Health: `DEFAULT_HEALTH :: 150` (`soldier.odin:31`). Dead below 1 (`referee.odin:178`).
  No armour or vest exists in this game. Health never goes above 150 (`soldier.odin:372`).
* No friendly fire: `wounds` (`referee.odin:147-152`) returns false for a teammate's hit
  (but the hit still shoves). Your own explosions do wound you.
* Headshots: the head modifier is 1.0 to 1.03 for every gun (1.15 for M79/LAW/melee),
  so a headshot is worth at most 12% more (AK: 1.0 vs 0.89 chest). Not worth aiming for
  (6.3).
* Rockets and grenades: section 3.

### 1.3 The hit test

`body_collide` (`bullet_collision.odin:512-659`), run every tick for every bullet:

* Candidates are every active, non-spectator soldier, **teammates included**, nearest
  first (`:441-466`). The shooter itself is skipped for its bullet's first 20 ticks (a
  grenade's first 50) (`:442`, `:450`). Corpses count once their body exists.
* The bullet's path this tick, `pos` to `pos + velocity`, is tested against circles of
  radius `PART_RADIUS = 7` (8 for a frag) around the pose points `HIT_PARTS = {11, 10, 9,
  5, 4, 3, 2}` (head, neck, chest, hips, knees), each shifted 2 px left
  (`:17`, `:28`, `:562`). Measured on the stand pose (`combat-test probe`, relative to
  `body.pos`, which is at the feet): the circles span y -23.2 to +3.4 standing, -15.0 to
  +6.9 crouched, -13.6 to +7.3 prone (prone is also longer in x). The stock part points
  (`bots.part_point`): head (-1.8, -19.1), chest (-2.2, -11.6), legs (-1.7, -6.3)
  standing; head (-1.4, -10.9), chest (-2.4, -4.8) crouched; head (+1.7, -6.8), chest
  (-2.2, -2.8) prone (facing right).
* What happens after a hit (`:603-617`): through a corpse at 0.9 of its speed; through
  anyone it kills, or anyone at all when faster than 23, at 0.75; through anyone when it
  is still at 90% of its muzzle speed (roughly its first 10 ticks) at 0.66; otherwise it
  stops. So AK, AUG, Ruger, Barrett, Minimi and Minigun rounds go through soldiers, and
  **a bullet that passes through a teammate loses a quarter or a third of its speed and
  therefore of its damage** on the enemy behind. Deagles, MP5, USSOCOM and Spas rounds
  stop in a teammate once they have slowed (past roughly 10 ticks / 170 px).
* Spawn protection (`cease_fire >= 0`): the bullet passes straight through, unslowed
  (`:577`) and can hit whoever is behind.

### 1.4 What blocks a bullet

* Polygons (`map_collide`, `:322-384`; types `bullet_polygon_collides` `:245-251` and
  `res.bullet_collides`, `polymap.odin:716-726`): every polygon but Only_Player,
  Doesnt, Only_Flaggers, Not_Flaggers, Background, Background_Transition, the
  team-player types and Non_Flagger_Collides. Red/Blue/Yellow/Green_Bullets stop only
  that team's bullets (Red = Alpha, Blue = Bravo).
* Plain bullets ricochet off a glancing hit (`ricochet`, `:275-302`): the new velocity is
  25/35 of the old plus 10/35 of the reflection; a second hit within 50 px of the last
  ricochet, or a deflection into more wall, stops it.
* Map colliders (the invisible circles behind sandbags): a bullet meeting a collider
  circle of radius `collider.radius / 1.7` stops; rockets and M79 rounds explode; a frag
  explodes unless it is in its first 2 ticks (`collider_collide`, `:390-426`). **Bot sight
  is not blocked by colliders** (they are not polygons), so bots shoot into them.
* Bullets also knock flags (and kits/guns if the round says so) without stopping.
* Out of the map's sector grid the bullet ends (`bullet.odin:164-169`).

## 2. Ballistics

### 2.1 From the command to the muzzle

* The command's aim point is led by the soldier's own velocity and rounded to whole
  pixels: `controls.aim = round(command.aim + body.velocity)` (`soldier.odin:252-255`),
  using the velocity after this tick's integration (`soldier.odin:243`: `velocity =
  (velocity + gravity) x 0.99`, plus any knockback). So to aim at world point P, send
  `P - v'` where `v' = (v + (0, 0.06)) x 0.99 + next_push`. To keep the rounding from
  bending the line, push the aim point far out along the line (1000+ px).
* The direction is from the hand (pose point 14) to the aim (`soldier_combat.odin:318`);
  the hand itself turns toward the aim (`soldier_pose.odin:48-52`). The bullet starts at
  `hand - dir x 4 - (0, 2)` (`:319`), 2.5 px lower if that is inside a wall (`:339`).
  Measured muzzle relative to `body.pos` aiming level right: (+1.3, -13.4) standing,
  (+0.9, -7.8) crouched, (+5.5, -3.6) prone. The pose is the one after this tick's
  integration (pos already moved by v + gravity) and before the legs' animation advances.
* Velocity: `normalize(dir + deviation) x speed + shooter.velocity x inherited`
  (`:336`). Every gun inherits 0.5 of the shooter's velocity (the frag 1.0; knife, chainsaw
  and punch 0).
* The Deagles fire two bullets: one from the muzzle, one 3 px beside it, each the shot's
  velocity plus `shot_random x 0.1` per axis (`:357-363`). The Spas fires six pellets,
  each the velocity plus `shot_random x 0.8` per axis (`:364-370`) and pushes its shooter
  back by `velocity x (0.0412, 0.041)`. The Minigun pushes its shooter back too (`:371-377`).

### 2.2 Flight

Each tick, after every soldier has moved (`world.odin:110-120`): the bullet's path `pos ..
pos + velocity` is tested against the map, colliders, soldiers and things
(`bullet_collision.odin:197-233`); then `bullet_fly` (`bullet.odin:196-204`):

```
velocity.y += 0.06 x 2.25          (BULLET_GRAVITY, world gravity 0.06)
pos += velocity
velocity *= 0.99                   (BULLET_DAMPING)
```

So a bullet's first test is on the tick it is fired, from the muzzle, with the
undamped muzzle velocity. Lifetime: 420 ticks for bullets, 180 for a frag, 1 tick for
melee (`weapon.odin:34-36`). Falloff: every tick whose remaining timeout is a multiple of
6, if the distance from the muzzle is over 500 the damage halves, then once more over
900 (`bullet.odin:184-192`); not for the Barrett, M79, knife, LAW.

### 2.3 Inaccuracy (`soldier_fire`, `soldier_combat.odin:321-336`)

```
inacc  = hit_spray x 0.01 + movement_inaccuracy
       + spread           (standing; not for the Deagles or Spas, whose spread is per bullet)
       + spread / 1.3     (legs Crouch past frame 13, Crouch_Run, Crouch_Run_Back)
       + spread / 1.625   (legs Prone past frame 23, Prone_Move)
inacc  = min(inacc x 0.25, 0.5)
maxdev = 0.5 x sin(inacc / 0.5 x pi/2)
deviation = (shot_random(key, 0), shot_random(key, 1)) x maxdev   added to the unit aim
```

`movement_inaccuracy` (`:605-623`) is `moveacc x 7` with the legs in Jump, Jump_Side,
Run, Run_Back, Roll, Roll_Back, or with Jet held and fuel left; `moveacc x 3` when not
crouched/prone and not on the ground two ticks running (`on_ground_permanent`), getting
up, or still going down prone; 0 otherwise. **Crouch-running and crawling cost nothing.**
Guns with `moveacc = 0` (Deagles, MP5, AUG, Spas, M79, USSOCOM, LAW) are exactly as
accurate running, jumping and jetting as standing.

Half-width of the deviation square in radians, and in px at 300 px (`combat-test table`):

| Gun | still standing | crouched | prone | airborne (x3) | running/jetting (x7) |
|---|---|---|---|---|---|
| Deagles (per bullet) | 0.0053 (1.6) | same | same | same | same |
| MP5 | 0.058 (17.3) | 0.044 (13.3) | 0.036 (10.6) | 0.058 | 0.058 |
| AK-74 | 0.0079 (2.4) | 0.0060 | 0.0048 | 0.0185 (5.5) | 0.0326 (9.8) |
| AUG | 0.025 (7.5) | 0.019 | 0.016 | 0.025 | 0.025 |
| Spas (per pellet) | 0.057 (17) | same | same | same | same |
| Ruger | 0 | 0 | 0 | 0.018 (5.5) | 0.043 (12.8) |
| Barrett | 0 | 0 | 0 | 0.059 (17.6) | 0.136 (40.7) |
| Minimi | 0.023 (6.8) | 0.018 | 0.014 | 0.038 (11.4) | 0.058 (17.5) |
| Minigun | 0.117 (35) | 0.090 | 0.072 | 0.187 (56) | 0.275 (82) |
| USSOCOM, M79, LAW | 0 | 0 | 0 | 0 | 0 |

### 2.4 The spread is predictable: cancel it

The "random" numbers are `shot_random(key, i)`, a lowbias32 hash, with `key = (id + 1)
<< 16 | (shot_count & 0xFFFF)` and `shot_count` the soldier's count before this shot
(`soldier_combat.odin:334`, `:404-420`). The Deagles' and Spas' per-bullet spread uses
`shot_count + 1` and indices `2 + 2b`, `3 + 2b` (`:356`, `:423-429`). Nothing else
enters, so the deviation of the next shot is known from the world state.
`scratch/combat/comp.odin` replicates it (`next_deviation`) and solves the aim so that
`normalize(a + dev)` is the wanted direction (`compensate`; `shot_random` is
file-private in the game, so it is copied). Measured on 1500 ticks of fire per gun
(`combat-test spread`, mean |angle error| in rad, raw -> cancelled):

| | still | running | jetting |
|---|---|---|---|
| MP5 | 0.0277 -> 0.0005 | 0.0277 -> 0.0015 | 0.0276 -> 0.0013 |
| AK-74 | 0.0037 -> 0.0002 | 0.0154 -> 0.0011 | 0.0073 -> 0.0012 |
| AUG | 0.0119 -> 0.0003 | 0.0120 -> 0.0010 | 0.0119 -> 0.0012 |
| Ruger | 0 | 0.0188 -> 0.0007 | 0.0052 -> 0.0010 |
| Barrett | 0 | 0.0546 -> 0.0005 | 0.0101 -> 0.0004 |
| Minimi | 0.0107 -> 0.0003 | 0.0273 -> 0.0011 | 0.0153 -> 0.0012 |
| Minigun | 0.0561 -> 0.0010 | 0.1315 -> 0.0024 | 0.0801 -> 0.0021 |

The residual when moving comes from guessing this tick's legs animation (the game reads
the legs before the movement step switches them; `jets_control` may switch them to Fall
first, `soldier_movement.odin:105-134`). The Deagles' two bullets and the Spas' pellets
can't all be cancelled (one shot, several deviations); centre the pattern instead. Duel
win rates with cancelling (6.3): MP5 84 -> 93%, Minigun 55 -> 82%, Barrett 58 -> 86%.
`shot_count` also counts grenades, knife throws, punches and (oddly) lava sparks
(`soldier_collision.odin:286`); always read it from the world the tick you fire.

### 2.5 Bink and hit spray

`hit_spray` adds `0.01` of inaccuracy per point and falls by 1 a tick
(`soldier.odin:246`). A hit raises the victim's `hit_spray` by the bink of **the gun the
victim holds** (`soldier_hit_spray`, `soldier_combat.odin:575-595`; diminishing:
`calculate_bink`, `:554-559`). In Gather only the Barrett has a bink (73), so **only a
Barrett holder's aim is disturbed by being hit** (by up to 0.27 rad). A negative bink
(a gun's own kick) exists in no Gather gun. Teammates' hits and the dead give none.
Switching guns clears the spray (`:150`). With spread cancelling the spray is harmless:
it is in the same formula.

### 2.6 The stock aimbot's lead, and calling it

`core/bots/aim.odin`. Public and callable from a candidate package (`import stock
"sr:core/bots"`):

```odin
stock.aim_at_target :: proc(br: ^stock.Brain, g: ^game.Game, me: game.Soldier_Id, miss: int) -> (aim: utils.Vec2, ok: bool)
stock.part_point    :: proc(joints: ^game.Joints, part: stock.Aim_Part) -> utils.Vec2  // .Head .Chest .Legs
stock.miss_chance   :: proc(setting: i32, accuracy: i32) -> int
stock.head_of       :: proc(g: ^game.Game, s: ^game.Soldier) -> utils.Vec2
game.soldier_pose   :: proc(animations: ^res.Animations, soldier: ^game.Soldier, pos: utils.Vec2, ...) -> game.Joints
game.bullet_fly     :: proc(bullet: ^game.Bullet, gravity: f32)
game.movement_inaccuracy :: proc(resources: ^game.Resources, soldier: ^game.Soldier) -> f32
game.hit_label, game.hitbox_modifier, game.calculate_bink   // also public
```

How we used it (`scratch/combat/duel.odin`, `drive`): keep one `stock.Brain` per soldier,
and every tick

```odin
br.target = enemy
br.plan = {part = .Chest, target = enemy, shots = me.arsenal.shot_count, rolled = true}
aim, ok := stock.aim_at_target(&br, g, me_id, 0)   // ok false: a blade, fists, chainsaw, throwing
cmd.aim = aim                                       // it is already the command's aim
```

Forcing the plan each tick skips its dice; `miss = 0` never goes wide. If the part is not
visible from our head it falls back to the chest. Cost: about 10 µs a call.

What `solve` (`aim.odin:90-136`) does: it moves the shooter as the step will (pos += v +
g, velocity damped plus knockback), then 6 times: poses the shooter for that aim, takes the
muzzle and the bullet velocity exactly as `soldier_fire` will (inherited velocity
included), flies the bullet tick by tick with gravity and damping (up to 180 ticks)
against the target's predicted position plus the part's offset, and moves the aim by the
miss at closest approach until under 0.25 px.

What it does not do (the target model, `predict`, `aim.odin:141-156`):

* On the ground the target keeps its current velocity exactly: no friction, no running
  acceleration, no stop (a soldier that lets go of the keys on flat ground stops dead in
  one tick; measured), no reversal (reversing from 2.3 px/tick takes about 22 ticks).
* In the air: gravity, and the jets as held *right now* for the whole flight, damping, and
  stop dead when the predicted point enters a solid polygon. No horizontal air control,
  no jump start (a jump's lift comes at frames 9-14 of the jump animation, after
  `on_ground` is still true).
* The part's offset from `body.pos` is the current pose's: a crouch, prone, roll or
  get-up during the flight moves the part and the bullet misses it (head most: 8 px when
  crouching).
* No spread, movement inaccuracy or bink cancelling: our own gun's deviation still applies.
* It does not check the bullet's path for walls or colliders, only a straight ray from the
  shooter's head to the part (`part_seen`, `:203-209`); and it can't lob: when the shot
  falls short it keeps the last aim (`:131`). That is why the M79 lost at 350 px and
  beyond in our duels (25-30%) while winning 98-100% at 60 to 200 px.

For better than the stock lead, predict the target by stepping its body with its current
buttons (they are in `soldier.controls.buttons`): ground friction and acceleration are
then right. We did not measure that improvement.

## 3. Grenades and explosives

### 3.1 Frag grenades

* A soldier spawns with `max_grenades / 2 = 1` grenade (`soldier.odin:331`); a grenade
  kit sets it to `max_grenades = 2` (`kit.odin:79`), and is only taken below 2
  (`kit.odin:47`).
* Throw (`throw_grenade`, `soldier_combat.odin:480-530`): pressing Throw starts the
  Throw animation (1 tick a frame). Releasing it at frame f with `14 < f < 37` throws at
  `f / 5` px/tick, times 0.65 if `f < 24`; at frame 36 it throws itself even if still
  held. Released before frame 15 nothing is thrown and nothing is spent. Measured
  (`combat-test grenade`): Throw held k ticks then released gives frame k + 1:

  | held ticks | 14 | 15 | 18 | 20 | 22 | 23 | 24 | 25 | 30 | 34 | 35+ |
  |---|---|---|---|---|---|---|---|---|---|---|---|
  | speed | 1.95 | 2.08 | 2.47 | 2.73 | 2.99 | 4.80 | 5.00 | 5.20 | 6.20 | 7.00 | 7.18 |

  Plus 1.0 x the thrower's velocity. The direction gets a small arc toward up
  (`:500-504`). It leaves from the hand of the previous tick's pose, `+ velocity x 3`, and
  is not thrown at all if that point is in a wall or the ray from the head to it is
  blocked. Spawn protection blocks it. Each throw counts as a shot (`shot_count`).
* Fuse: 180 ticks from the throw (measured 179), then it goes off where it is
  (`bullet.odin:174-182`). It bounces off polygons keeping 0.88 of its velocity after
  the normal component is removed (`bullet_collision.odin:369-373`). It explodes on the
  first soldier it touches (circles of radius 8; its owner only after 50 ticks), on a
  collider after its first 2 ticks, and when another blast within 50 px sets it off
  (`explosion.odin:65-73`). It rolls over corpses.
* Full-power throw from a still soldier on flat ground goes off this far away: level 216
  px, 15 deg up 400, 30 deg 300, 45 deg 346, 60 deg 261 (after bouncing and rolling).
* Blast (`blast_soldier`, `explosion.odin:103-156`): radius 85. For each living soldier
  the pose point (of `HIT_PARTS`) nearest the blast takes `1505 / (d + 1) x modifier`,
  `d` its distance, modifier by that point: **legs 1.0, chest and head 0.63**. Measured
  on a standing soldier, blast on the floor at horizontal distance d from the feet:
  `0-5: 167, 10: 161, 15: 112, 20: 83, 25: 66, 30: 54, 40: 40, 50: 32, 60: 26, 70: 22,
  80: 19, 90: 0`. A kill needs the blast within ~9 px of a knee or hip, or a direct hit
  on a leg circle (1505 / 9 = 167); a direct hit elsewhere does 105 and kills no one at
  full health (`tests/grenade/main.odin` checks this). Spawn-protected soldiers take no
  damage but are thrown.
* **Self-damage is full**: a grenade dropped at one's own feet did 167 to its thrower.
  No damage to teammates (no friendly fire), but they are thrown about.

### 3.2 M79 and LAW

* Both explode as kind `.M79` (radius 64) with the **M79's** numbers: `1550 / (d + 1) x
  modifier` on the nearest pose point (`explosion.odin:96`, `:115`). Measured: `10: 137,
  15: 96, 20: 72, 25: 58, 30: 48, 40: 36, 50: 29, 60: 24, 70: 0`.
* A direct hit (the rocket's path meets a body circle) also wounds with `speed x damage`
  (`bullet_collision.odin:635-641`): 10.7 x 1550 or 23 x 2150, always a kill.
* They explode on any polygon or collider they meet (no ricochet unless glancing), just
  short of the wall (`:356-368`); an M79 round that times out goes off as a frag.
* The M79 spawns empty and reloads 180 ticks (`soldier_combat.odin:26`); a spent casing
  holds its reload a tick (`:198`). Speed 10.7: drop 67 px at 300.
* The LAW fires only crouched (Crouch past frame 13, crouch-running, prone past frame 23)
  and on the ground, and its 11-tick wind-up only counts down so (`:300-303`,
  `:379-383`, `law_stance` `:437-446`). Standing it never fires (our stand duels: 0%).
  Speed 23, reload 260.
* Self-damage applies (the blast hits everyone in range, its owner too).

### 3.3 Knife, chainsaw, punch, rifle butt

* Fire with the knife or bare hands starts the Punch animation; at frame 11 it puts a
  1-tick "bullet" of velocity 0.1 at the hand (`soldier_combat.odin:177-183`): knife
  `0.1 x 2310 = 231 x modifier`, a kill; punch 33 x modifier. Reach is about 12 px from
  the hand. A punched enemy starts throwing its gun away (`bullet_collision.odin:597-600`).
* Rifle butt: Fire while standing within 12 px of a standing enemy plays the Melee
  animation and punches at frame 12 (`soldier_combat.odin:86-92`, `:186-192`).
* Thrown knife: Drop with the knife in hand; it flies at frame 16 or when Drop is let go,
  at `6 x 1.5 x clamp(frame, 8, 16) / 16` px/tick (`:534-548`), wounding `speed x 2310 x
  0.01` with no part modifier: a kill above 6.5 px/tick (frame 12 or later).
* Chainsaw: a 1-tick blade 2 velocities ahead of the muzzle, `8 x 50 = 400 x modifier`
  every 2 ticks, a kill on touch.
* Melee is useless against stock bots: they back away inside 35 px on x and fire
  (`decision.odin:22-24`). Knife and chainsaw won 0% of our duels.

## 4. Everything else in a fight

* **Spawn**: health 150, 90 ticks of spawn protection (`DEFAULT_CEASE_FIRE`,
  `soldier.odin:32`, counted down in `referee.odin:73`): it cannot fire, punch or throw
  (`soldier_combat.odin:290`, `:494`), bullets pass through it, blasts don't hurt it.
  Guns full but `fire_count = interval` (1.1). Loadout: `bots_loadout` is asked before
  the first life and every dead tick; `loadout_allowed` (`weapon.odin:109-119`) forces
  the primary into Deagles..Minigun and the secondary into USSOCOM..LAW (anything else
  becomes Deagles / Knife). Respawn waits for the wave: 2 to 4 s.
* **Switching** (Change): the guns swap at frame 25 of the Change animation (23 ticks
  measured); trigger is blocked while it plays, first shot at 39 ticks for the USSOCOM,
  50 for the LAW (with its wind-up). The holstered gun's timers do not run: a gun put
  away empty is still empty when it comes back. Switching clears hit spray. Switching is
  faster than reloading every gun but the MP5/Deagles/USSOCOM: when an AK (160),
  Minimi (179), Spas, M79, Barrett or LAW runs dry mid-fight, switch to the USSOCOM
  (39).
* **Reload**: automatic at 0 ammo. Pressing Reload throws away the rest of the clip
  (`ammo = 0`, `soldier_combat.odin:129-131`) and does a full reload, except the Spas,
  which loads one shell (29 ticks). Clip guns spend `0.8 x reload` taking the clip out
  and `0.3 x reload` putting it in (`weapon.odin:74-75`); reloading is blocked while
  rolling, changing or throwing. Measured reload-key-to-next-shot: AK 160, MP5 76, AUG
  95, Minimi 179, Deagles 93, USSOCOM 78, Ruger 122, Barrett 349.
* **Semi-automatics** (Deagles, Spas, Ruger, Barrett): holding Fire after a shot freezes
  `fire_count` at 1 (`soldier_combat.odin:97-100`); let go for one tick. Best rate:
  press Fire on the ticks the world shows `fire_count == 0`, release otherwise.
* **Wind-ups**: Barrett 19, Minigun 25, LAW 11 ticks of Fire held, reset whenever Fire
  is let go, while rolling, meleeing or changing (`:275-306`). It cannot be wound up
  during the fire cooldown; the Minigun keeps it while Fire stays held.
* **Dropping and picking up**: Drop throws the gun in hand (it leaves at frame 19 of
  Throw_Weapon; hands become the fists). A gun on the ground can be taken after half a
  second, only with empty hands (`dropped_gun.odin:12`, `:30-32`), with its ammo; it lies
  20 s (`thing.odin:519`). A death drops the dead soldier's primary with its ammo
  (`soldier.odin:388-393`). Only the primary drops.
* **Crouch/prone**: spread / 1.3 and / 1.625 (2.3); crouch-running and crawling have no
  movement penalty; the LAW needs them. Crouched near a collider the body plays
  Hands_Up_Aim and can't fire until its frame 11 (`soldier_combat.odin:281`).
* **Medikits**: a medikit sets health to 150 (`kit.odin:78`); a soldier waits
  `medikit_cooldown = 2 s` before another (`settings.odin:31`, `kit.odin:46`, `:55`).
  Grenade kits: 2 grenades. Kits come up again elsewhere when taken.
* **Map polygons that hurt**: Deadly kills, Hurts and Lava take 5 one tick in ten,
  Regenerates heals 2 every 12 ticks, Explodes is an M79 at the feet plus 4000
  (`soldier_collision.odin:268-300`).
* **Knockback**: `push = bullet.velocity x push` per hit, taken next tick; blasts throw
  harder (`EXPLOSION_IMPACT_MULTIPLY = 3.75`, y doubled).

## 5. How the stock bots fight

All from `core/bots`. The opponents are 3 distinct profiles drawn at random from the 16
in `assets/data/bots` (`runner/native/main.odin:147-154`), at difficulty 10, with
`miss_chance = 5`, aimbot on or off.

### 5.1 The profiles at difficulty 10

`accuracy = profile accuracy x difficulty / 100` (`bots.odin:94`), so 0 to 7 here: the
original aim's vertical jitter in pixels (5.3), i.e. almost none.

| Profile | gun (+2nd) | acc. at 10 | camping | grenade freq (1 in n ticks; halved at difficulty 10) | shoots corpses |
|---|---|---|---|---|---|
| Admiral | Minimi (USSOCOM) | 7 | 0 | 160 -> 80 | no |
| Billy | Spas (Knife) | 2 | 0 | 122 -> 61 | no |
| Blain | Minigun (USSOCOM) | 2 | 0 | 550 -> 275 | no |
| Boogie Man | Chainsaw, which is no primary: **Deagles** (USSOCOM) | 0 | 255 | 10000 | no |
| Commando | AUG (Knife) | 2 | 255 | 152 -> 76 | no |
| Dangerous Dave | AK (Chainsaw) | 3 | 128 | 180 -> 90 | no |
| Danko | AK (USSOCOM) | 1 | 128 | 145 -> 72 | yes |
| Dutch | Minimi (USSOCOM) | 1 | 255 | 160 -> 80 | no |
| John | Deagles (Knife) | 1 | 0 | 125 -> 62 | yes |
| Kruger | Ruger (USSOCOM) | 0 | 255 | 500 -> 250 | no |
| Poncho | MP5 (USSOCOM) | 2 | 0 | 133 -> 66 | no |
| Roach | M79 (USSOCOM) | 3 | 255 | 400 -> 200 | no |
| Sgt. Mac | Spas (USSOCOM) | 3 | 0 | 144 -> 72 | no |
| Sniper | Barrett (USSOCOM) | 1 | 255 | 1000 -> 500 | no |
| Stevie | AUG (USSOCOM) | 5 | 255 | 200 -> 100 | yes |
| Terminator | Barrett (USSOCOM) | 0 | 255 | 10000 | no |

Bots never switch guns, never reload by hand, never pick up guns (only a knife if the
knife is their favourite), never throw knives here (no favourite is the knife).

### 5.2 Seeing and choosing a target (`control.odin:34-155`)

* Every tick: the closest enemy whose head (pose point 11; 6 px lower if inside a wall)
  a ray from the bot's head - 2 px reaches, within `SEE_DISTANCE = 651` px Euclidean,
  through polygons that stop bullets (team-bullet polygons don't block it, colliders
  don't) (`:50-68`). `shoot_dead` profiles may also target a corpse under 180 ticks old.
* Whoever last hit it (`pissed_off`, set by any Hit event, `bots.odin:157-165`) replaces
  that target if visible; it is forgotten when not visible, or 1 tick in 190 at random
  (`:70-83`, `:153`).
* **Holding a flag and the target not holding one, it doesn't fight: it runs**
  (`:86-90`).
* No target in sight: it walks the waypoints (and can't be fired on by it, of course).
* A frag grenade (not M79/LAW rounds) within 119 px: it runs horizontally away from it,
  overriding left/right only (`:114-126`).
* Every 320 ticks of no waypoint progress its keys are replaced by a lone Jump
  (`:131-136`): that releases Fire, which is what lets its semi-automatics fire again.

### 5.3 The distance bands (`decision.odin`; marks `control.odin:14-21`, on x only)

| `|dx|` | keys |
|---|---|
| <= 35 | walk away, Fire |
| 35-55 | stop, Fire; empty: walk away, no Fire |
| 55-95 | stop, Crouch, Fire; empty: walk away |
| 95-180 | toward (crouch-run), Crouch, Fire; empty: away |
| 180-350 | toward, Fire; campers (camping > 127) stop and crouch |
| 350-500 | toward with Jump, Fire on 1 tick in 2 (Minigun: always); campers stop, crouch, go prone 1 in 250 |
| 500-730 | toward, Fire 1 tick in 4 (Minigun: always); campers stop, crouch, prone 1 in 300 |

Plus: jets when the target is more than 95 px above (`:109`; `check_distance` returns the band's mark, so `dist_y >= DIST_ROCK_THROW` means over 95); crouch next to a collider
(`:79-86`); go round a target behind a collider; fists close in. Without `go_thing`
(a flag, kit or knife it walks to), the default is always "toward" (`:18`).

Grenades (`:112-122`): each tick with `|dx| <= 180` (the band mark below DIST_FAR), a
grenade left, and either the bot above the target or at most 35 px below it, one chance in `frequency / 2` (halved
again while reloading or on a waiting waypoint). On level ground with exactly equal y it
never throws. The throw is at full power (they let go at frame 36), aimed with the
original aim, not the aimbot's (`aim.odin:214` stops the aimbot while throwing).

### 5.4 The aim

* Original aim (`decision.odin:131-135`): at `target.pos + target.velocity x 10` (pos is
  the feet), raised by `0.5 x mark / speed` (`1.75 x` once `|dx|` > 180, the 350 mark and up), where
  `mark` is the band's mark (35, 55, 95, 180, 350, 500, 730), not the distance, minus a
  0..accuracy jitter. A fixed 10-tick lead whatever the range, at the feet.
* **Against a Ruger or Barrett holder** (difficulty < 60, `:137-155`): it aims at our
  feet led by our velocity times `dist / OUR gun's speed` with no drop at all, and its
  keys become exactly Fire + Crouch whenever its `fire_count < 3`: it stops moving.
  Measured bot hit rate on us without the aimbot: 12-30% holding a Ruger/Barrett, ~55-65%
  with other guns in the same duels.
* Aimbot (`:160-162`, `aim.odin`): the exact lead of 2.6 at the head 30%, chest 40%,
  legs 30% of the time (`aim.odin:19`), rolled again each shot, the chest if the part is
  hidden; `miss_chance(5, acc) = 5 x (20 + acc) / 40` = 2 to 3% thrown wide on purpose.
  Not while throwing a grenade, nor with a blade or fists.
* The gun's own spread and movement inaccuracy still apply to the bots.

### 5.5 Measured: the bots' fire on a target that doesn't shoot back

`combat-test botfire policy=stand` (`build/combat-out/bf/`): our soldier standing, kept
alive, 30 s per cell; shots/s, hit %, damage/s, per starting gap (bots walk toward us, so
the gap shrinks).

| Bot (gun) | 50 px | 200 px | 450 px | 600 px |
|---|---|---|---|---|
| Admiral (Minimi) | 5.1/s 100% 110 dps | 5.1 100% 115 | 5.1 99% 115 | 5.1 87% 100 |
| Poncho (MP5) | 6.7 85% 103 | 5.7 89% 98 | 5.6 79% 80 | 5.5 80% 84 |
| Blain (Minigun) | 10.1 100% 127 | 10.1 82% 94 | 10.0 24% 29 | 10.1 16% 30 |
| Danko (AK) | 3.6 99% 84 | 3.6 100% 80 | 4.1 97% 74 | 3.6 96% 28 |
| John (Deagles) | **0.5** 100% 25 | 0.8 74% 29 | 1.2 84% 38 | 1.7 100% 55 |
| Kruger (Ruger) | **0.3** 100% 27 | 0.3 100% 32 | 0.8 100% 61 | 0.7 95% 51 |
| Billy (Spas) | **1.3** 100% 27 | 1.9 100% 37 | 3.3 90% 47 | 4.5 75% 50 |
| Sniper (Barrett) | 0.2 100% 55 | 0.3 100% 61 | **0** | **0** |
| Roach (M79) | 0.2, ~540-1650 dps (each hit a kill) | | 0 (it can't lob) | 0 |

The aimbot changes these numbers by under 10%: at difficulty 10 the original aim is
already near perfect on a target that doesn't move erratically.

### 5.6 Measured: what our movement does to their fire

Same setup, our soldier moving by a policy, damage/s averaged over gaps 50-600 and the 15
non-M79 profiles (`build/combat-out/bf/`):

| our movement | original aim | aimbot |
|---|---|---|
| stand | 63.6 | 64.9 |
| crouch | 60.3 | 62.8 |
| prone | 60.4 | 64.4 |
| stutter (run 3-12 ticks / stop) | 62.0 | 64.0 |
| crouch-run back and forth | 59.1 | 62.0 |
| run back and forth at full speed | 55.1 | 58.3 |
| run, and stop when a bullet would hit (reactive) | 54.7 | 56.8 |
| jitter (random run/jump/crouch every 4-15 ticks) | 52.0 | 55.0 |
| hover (jets on/off at random, drifting) | **43.0** | **46.9** |

Hovering cut the Minigun's damage by ~68%, the Minimi's by ~40%, the AK's by ~25%.
But our own fire suffers when jetting with a `moveacc` gun, and in duels crouching
still beat hovering for every gun (6.3). Use jets to cross open ground, crouch to trade.

### 5.7 Weaknesses to exploit

1. **651 px sight**: engage from 652+ px. Every gun but the Spas and M79 won 100% of
   duels started at 700-760 px (6.4). The Barrett one-shots at any range (206 at 900).
2. **Semi-auto bots** (John, Boogie Man: Deagles; Billy, Sgt. Mac: Spas; Kruger: Ruger;
   Sniper, Terminator: Barrett) fire once and then about once per 5 s inside 350 px on x.
   Fight them close. Past 350 px their random trigger frees them (more shots), except the
   Barrett, which then never fires.
3. **Bot flag carriers never shoot back** unless our soldier carries a flag.
4. **A Ruger/Barrett in our hands freezes them in a crouch and ruins their original aim.**
5. **The M79 bot (Roach)** spawns empty for 186 ticks and reloads 185 ticks after each
   shot; its round is slow (10.7) and can't reach past ~300 px on the stock solver. Kill
   it in those windows or from range; in a ready-vs-ready duel it beat us 56% (each hit is
   a kill).
6. **Aimbot target model** (2.6): constant ground velocity, current jets, current pose.
   Stopping dead, reversing, toggling jets, crouching during the flight all make its
   shots miss; but each trick buys a few missed bullets, not immunity (5.6).
7. **Grenades**: bots dodge only frags, sideways, and only within 119 px; they don't dodge
   M79/LAW rounds. They throw only within 180 px on x, from above or at most 35 px below; a bot
   exactly level with us never throws.
8. **Colliders**: bots see through them and shoot into them.
9. **Corpse shooters** (Danko, John, Stevie) can waste fire on fresh corpses.
10. **Bots never switch to their secondary** while reloading (AK 2.5 s, Minimi 3 s,
    Minigun 8 s): push them when the world shows `ammo == 0`.

## 6. Duel measurements

### 6.1 Setup

`scratch/combat/duel.odin`. Our soldier (slot 0, alpha) against one stock bot (slot 1,
bravo) with its profile's gun, on the flat arena, both full health and unprotected, the
bot `gap` px away on x (150, 300, 500 unless noted), up to 15 s, until one dies. Each
cell is 16 profiles x 3 gaps x 6 seeds = 288 duels. Our driver: aim with
`stock.aim_at_target` at the chosen part, no misses; fire every tick (semi-autos: when
`fire_count == 0`); move by a policy. "cold" = both just spawned (guns at their spawn
`fire_count`); "warm" = both guns ready (fire_count 0, M79 loaded), as in mid-match;
"comp" = warm plus spread cancelling (2.4).

### 6.2 Win rate per gun, crouched, aiming at the chest, warm, spread cancelled

From `build/combat-out/comp/duel-crouch-chest.txt` (288 duels per cell):

| Our gun | vs aimbot | vs original aim | lost mostly to |
|---|---|---|---|
| Ruger 77 | **95.1%** | 99.3% | Roach (M79) |
| Desert Eagles | **94.1%** | 96.2% | Roach, Kruger |
| MP5 | **93.4%** | 96.2% | Roach, Kruger |
| Barrett | 85.8% | 91.7% | draws with Sniper/Terminator, Roach |
| AK-74 | 83.0% | 91.0% | fast-TTK guns up close |
| Minigun | 82.3% | 85.8% | Barrett bots, Roach |
| Minimi | 81.2% | 84.7% | |
| Steyr AUG | 79.5% | 81.6% | |
| Spas-12 | 68.8% | 81.6% | everyone past 300 px |
| M79 | 56.2% | 58.3% | anyone past 300 px |
| LAW (as the gun in hand) | 87.5% | 89.2% | Barrett bots, Roach |
| USSOCOM (in hand) | 62.8% | 76.4% | |
| Knife, Chainsaw | 0% | 0% | everyone |

### 6.3 Policy and aim part (warm, spread cancelled; vs aimbot / vs original)

| Gun | stand chest | crouch chest | prone chest | crouch-run chest | jitter chest | hover chest | crouch head | stand head |
|---|---|---|---|---|---|---|---|---|
| Deagles | 88.9 / 96.2 | **94.1 / 96.2** | 93.4 / 98.6 | 91.7 / 95.5 | 92.0 / 97.2 | 88.5 / 95.8 | 55.2 / 66.7 | 42.0 / 46.9 |
| MP5 | 91.7 / 95.8 | **93.4 / 96.2** | 90.6 / 96.2 | 91.0 / 91.3 | 91.0 / 95.1 | 93.1 / 96.5 | 87.2 / 89.9 | 82.3 / 79.2 |
| AK-74 | 74.0 / 78.5 | **83.0 / 91.0** | 79.5 / 85.8 | 80.9 / 81.6 | 83.0 / 84.4 | 80.6 / 79.9 | 66.0 / 70.5 | 54.2 / 56.2 |
| Ruger | 88.9 / 95.1 | **95.1 / 99.3** | 94.1 / 99.7 | 88.5 / 97.9 | 89.6 / 97.6 | 89.6 / 96.2 | 50.3 / 79.9 | 48.3 / 81.9 |
| Barrett | 85.4 / 91.7 | 85.8 / 91.7 | 85.4 / 91.7 | **87.5 / 93.8** | 85.8 / 89.6 | 85.4 / 88.2 | 85.8 / 91.7 | 85.4 / 91.7 |
| Minimi | 75.7 / 80.9 | 81.2 / 84.7 | 78.1 / 82.3 | **84.7 / 85.8** | 80.2 / 85.4 | 80.2 / 84.7 | 66.3 / 75.7 | 64.6 / 66.7 |
| Minigun | 79.5 / 73.6 | **82.3 / 85.8** | 75.3 / 79.9 | 82.3 / 82.6 | 81.2 / 82.3 | 81.6 / 81.6 | 83.7 / 86.1 | 81.6 / 86.5 |

Without cancelling (warm, crouch chest): MP5 84.4, AK 82.3, AUG 81.9, Barrett 57.6,
Minimi 80.9, Minigun 54.9 vs aimbot. Cold starts (both just spawned) favour the
fast-interval guns: Deagles 85, MP5 87, AK 82, AUG 91, Minimi 86, Ruger 52, Barrett 22
vs aimbot crouched (the Ruger and Barrett wait 57 and 250 ticks for their first shot).

**Aim at the chest.** Aiming at the head cut the Deagles from 94 to 55% and the Ruger
from 95 to 50%: our hit rate fell from ~91% to ~62% because the bots crouch as they
close in, which drops the head 8 px under shots already flying.

### 6.4 By starting gap (crouch, chest, warm, cancelled; vs aimbot / original)

| Gun | 60 | 120 | 200 | 350 | 500 | 620 |
|---|---|---|---|---|---|---|
| Deagles | 89 / 91 | 90 / 90 | 95 / 88 | 95 / 96 | 94 / 95 | 95 / 94 |
| MP5 | 86 / 90 | 89 / 90 | 95 / 88 | 82 / 84 | 93 / 95 | 97 / 94 |
| AK-74 | 45 / 43 | 45 / 41 | 83 / 94 | 76 / 77 | 92 / 92 | 95 / 94 |
| AUG | 54 / 55 | 58 / 61 | 81 / 94 | 86 / 71 | 91 / 95 | 95 / 94 |
| Spas | 95 / 94 | 95 / 94 | 95 / 100 | 50 / 57 | 53 / 52 | 51 / 49 |
| Ruger | 74 / 80 | 77 / 84 | 94 / 99 | 95 / 100 | 99 / 100 | 84 / 100 |
| M79 | 100 / 100 | 98 / 94 | 100 / 100 | 30 / 32 | 25 / 25 | 28 / 31 |
| Barrett | 81 / 81 | 91 / 100 | 82 / 88 | 88 / 88 | 88 / 100 | 88 / 100 |
| Minimi | 52 / 55 | 77 / 77 | 91 / 94 | 92 / 88 | 96 / 95 | 97 / 94 |
| Minigun | 38 / 41 | 69 / 68 | 82 / 88 | 80 / 59 | 93 / 95 | 100 / 100 |
| USSOCOM | 36 / 31 | 37 / 31 | 61 / 99 | 48 / 57 | 72 / 67 | 70 / 73 |
| LAW | 81 / 81 | 82 / 81 | 82 / 88 | 88 / 88 | 98 / 99 | 100 / 100 |

Up close it is a pure time-to-kill race (both sides hit ~99%): the Deagles (46 ticks),
MP5 (48) and Spas (33) win it; the AK, AUG and Minimi (60-63) lose half. From 700-760 px
(`misc/far-*.txt`, outside the bots' sight): 100% for every gun but the Spas and M79,
the bot never firing a shot.

## 7. Recommendation

**Loadout: Desert Eagles + LAW.** The Deagles were the only gun at 88% or better at every
gap against both stock aims, need no spread cancelling, lose nothing to running,
jumping or jetting (`moveacc 0`), kill in 3 shots / 46 ticks to 500 px, and carry 7 shots
(2 kills and a shot) with a 93-tick reload. The LAW kills with any direct hit or a blast
within ~9 px, from any range, as an opener on a target that hasn't seen us or for a flag
carrier (crouch, 11-tick wind-up, then switch back: 23 ticks); otherwise take the
USSOCOM as the empty-clip fallback.

Alternatives by role:

* **Ruger 77** for a defender or anyone fighting at 200-600 px: 95% crouched, and it
  makes original-aim bots stop and shoot at our feet. Weak inside 120 px and slow off a
  spawn (57 ticks).
* **MP5 with spread cancelling** if the cancelling is implemented: 93%, the best sustained
  DPS (119), `moveacc 0`. Without cancelling, 84%.
* **Barrett** only for a long-range lane (past 651 px it is a free one-shot every 4 s),
  never off a fresh spawn (250 ticks to the first shot). Needs cancelling while being hit.
* Avoid the Spas past 200 px, the M79 past 300 px, the knife and chainsaw.

**Fighting behaviour that won the most 1v1s against the aimbot:**

1. Fight crouched: hold Crouch, still or crouch-running (no movement penalty, spread
   /1.3, smaller body). Crouched beat standing by 5 to 9 points and jitter/hover by 2 to 6.
2. Aim with `stock.aim_at_target`, plan forced to `.Chest`, `miss = 0`, then cancel the
   spread with `scratch/combat/comp.odin` (`compensate(g, me, aim, next_deviation(g, me,
   buttons))`) for every gun with spread or movement inaccuracy.
3. Semi-automatics: press Fire exactly on the ticks `fire_count == 0` (and hold through a
   wind-up); never hold it.
4. Choose the range: inside 200 px only with the Deagles, MP5 or Spas; with anything else
   keep 200+ px, and outside 651 px whenever the map allows a line that long.
5. When a clip empties mid-fight with a slow-reload gun, switch to the secondary (39 ticks
   to fire) rather than reload.
6. Cross open ground on jets (bots' damage -28%), not running.
7. Prefer targets in this order: bot flag carriers (harmless), semi-auto bots inside 350
   px (one shot per 5 s), bots reloading (`ammo == 0`), Barrett bots past 350 px on x
   (harmless), then the rest; leave a loaded Roach (M79) to range or to its reload window.

What the duels don't cover: maps (walls, slopes, colliders, waypoints moving the bots),
more than one opponent, teammates in the line of fire, kits, grenades thrown by bots (they
throw only from above, which the flat arena never gives). The `-delay` option (our view
6-16 ticks old) would hurt our lead; nothing here measured it.

## 8. Files

* `scratch/combat/main.odin` the modes and Gather settings; `arena.odin` the flat arena;
  `table.odin` ballistics; `probe.odin` poses, running, fire cycles, switching, reloads;
  `grenade.odin`; `spread.odin` and `comp.odin` (spread prediction and cancelling, ready
  to copy into a bot); `botfire.odin` (bot fire on a kept-alive target); `duel.odin`
  (the duels and the driver, `drive`).
* `scratch/combat/tools/runall.sh` reruns everything; `tools/summary.py` tabulates duels.
* Raw outputs: `build/combat-out/{cold,warm,comp,gap,bf,misc}/`.
