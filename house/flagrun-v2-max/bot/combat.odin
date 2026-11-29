package flagrun_v2_3000

// Combat: whom to shoot, where to point, and the buttons that are not movement.
//
// The interface the rest of the bot uses (keep these signatures):
//
//   combat_new_round(c, g)
//   combat_loadout(c, g, sense, id)           the guns for the soldier's next life
//   combat_think(c, g, sense, id, intent)     this tick's Order for one soldier
//   combat_hear(c, g, sense)                  after the tick: g.output is that tick's
//
// How it works (notes/combat-impl.md):
//   combat_aim.odin    the exact shot: muzzle, spread, flight, the target's flight (the
//                      forward model under a few button hypotheses), the solve
//   combat_guns.odin   the loadout, fire discipline, reloads, the secondary
//   combat_nade.odin   grenades
//   this file          the tick: candidates, the choice of target, the order
//
// The aim is only taken (Order.engaged) on the ticks a shot, a wind-up or a throw needs
// it: the arms turn to the aim within the tick, so between shots navigation keeps the
// aim for its own moves (facing, backflips).

import sa "core:container/small_array"

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

Combat :: struct {
	sim:       Sim,
	scratch:   game.Soldier,
	predictor: Predictor,
	tracks:    [game.MAX_PLAYERS][HYPOTHESES]Track,
	mine:      [game.MAX_PLAYERS]Soldier_Mind,
	mine_ids:  [dynamic; game.MAX_PLAYERS]game.Soldier_Id, // our soldiers, from the sense
	tick:      u32, // the tick the shared per-tick state below is for, plus one
	incoming:  [game.MAX_PLAYERS]f32, // damage our bullets in flight will do, by enemy
	claimed:   [game.MAX_PLAYERS]f32, // damage our shots this tick will do, by enemy
	stats:     Combat_Stats,
	debug:     [game.MAX_PLAYERS]Shot_Debug, // the last shot ordered, for the measuring tools
	// overrides for the measuring tools; zero values leave the bot's own choice
	force_loadout: Maybe(game.Loadout),
	held_weight:   f32, // the held hypothesis' weight against each other's 1 (0: HELD_WEIGHT)
	no_nades:  bool,
	delay:     Delay, // what is true now when the view is late (delay.odin)
	meter:     ^Meter, // the team's compute (bot.odin)
}

// What one of our soldiers remembers between ticks.
Soldier_Mind :: struct {
	target:     Maybe(game.Soldier_Id),
	pulsed:     game.Buttons, // one-shot buttons sent last tick: never held two ticks
	main:       res.Weapon,   // the primary of this life
	nade:       Nade_Plan,
	fire_held:  bool,         // Fire was sent last tick
	life:       u8,
}

Shot_Debug :: struct {
	tick:     u32,
	origin:   Vec2,
	velocity: Vec2,
	ticks:    int,
	p:        f32,
	target:   game.Soldier_Id,
}

Combat_Stats :: struct {
	shots:       int,
	think_ticks: int,
	evaluations: int, // candidate_eval calls
	solves:      int,
	tests:       int,
	no_line:     int, // the straight line was blocked
	no_solution: int,
	no_hit:      int,
	blocked:     int, // path_clear or a teammate
	doomed:      int,
	sim_steps:   int,
	changes:     int,
	reloads:     int,
	empty_fights: int,
}

// What strategy wants of a soldier's fighting this tick.
Intent :: struct {
	goal:        Vec2, // where it is heading
	carrying:    bool, // it has their flag: getting home matters more than a kill
	must_kill:   Maybe(game.Soldier_Id), // an enemy that matters most (their flag carrier)
	hold_fire:   bool,
}

// The fighting half of a command.
Order :: struct {
	engaged:  bool,          // the aim is needed for a target now; navigation must leave it alone
	aim:      Vec2,          // where to point, when engaged
	buttons:  game.Buttons,  // Fire, Throw, Reload, Change, Drop, Flag_Throw only
	target:   Maybe(game.Soldier_Id),
	// where combat would rather stand (cover, range), if it has a view; strategy may use it
	position: Maybe(Vec2),
	// a stance it asks of navigation while engaged: Crouch steadies the aim
	crouch:   bool,
	// the enemy this soldier is fighting, aimed or not (target is only set on firing ticks)
	threat:   Maybe(game.Soldier_Id),
}

// weights of the target choice (tuned in mirror matches, notes/combat-impl.md)
MUST_KILL_BONUS :: f32(#config(T3000_FR_MUST_KILL, 2.0))
THREAT_WEIGHT :: f32(#config(T3000_FR_THREAT, 0.5))
FOCUS_BONUS :: f32(#config(T3000_FR_FOCUS, 0.3))
FIRE_SCALE :: f32(#config(T3000_FR_FIRE_SCALE, 1.0))

MAX_RANGE :: f32(1300)   // past this nobody is shot at
MAX_FLIGHT :: 60         // ticks: past this a prediction is noise

// A build-time predictor for mirror measurements (0 Ensemble, 1 Held, 2 Ballistic, 3 Linear).
FR_PRED :: #config(T3000_FR_PRED, 0)

combat_new_round :: proc(c: ^Combat, g: ^game.Game) {
	if c.sim.world == nil {
		sim_init(&c.sim)
		c.predictor = Predictor(FR_PRED)
	}
	c.tracks = {}
	c.mine = {}
	c.tick = 0
	delay_new_round(&c.delay, g)
}

combat_think :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense, id: game.Soldier_Id, intent: Intent) -> (order: Order) {
	w := &g.world
	if delay_new_call(&c.delay, id) {
		c.tick = w.tick + 1
		clear(&c.mine_ids)
		for o in sense.mine do append(&c.mine_ids, o)
		delay_update(c, g, sense)
		c.claimed = {}
		incoming_update(c, g, sense)
	}
	me := present_of(c, g, id) // our soldier now (the view itself when it is current)
	mind := &c.mine[id]
	if mind.life != me.vitals.life {
		mind^ = {life = me.vitals.life, main = me.loadout.primary}
	}
	c.stats.think_ticks += 1

	pulse: game.Buttons
	defer {
		// a one-shot button is never sent two ticks running (held, it would act again)
		if .Change in (pulse - mind.pulsed) do c.stats.changes += 1
		if .Reload in (pulse - mind.pulsed) do c.stats.reloads += 1
		order.buttons += pulse - mind.pulsed
		mind.pulsed = pulse
		mind.fire_held = .Fire in order.buttons
	}

	guess := me.controls.buttons & MOVE_BUTTONS
	sh := shooter_make(g, id, guess, me)
	weapon := &me.arsenal.primary
	stats := &sh.info.stats
	melee := sh.info.bullet_style == .Punch || sh.info.bullet_style == .Knife || weapon.weapon == .Chainsaw

	// a shot is only worked out when the gun can go off (or wind up) this tick
	ready := weapon_ready(&sh, weapon)
	windup := stats.start_up_time > 0
	// the minigun keeps its wind-up only while Fire stays held, through the cooldown too
	spinning := weapon.weapon == .Minigun && mind.fire_held && weapon.startup_count == 0
	evaluate := !melee && weapon.ammo > 0 && sh.can_fire && (ready || (windup && weapon.fire_count == 0) || spinning)

	// the candidates: every enemy alive in range with a clear shot
	best: Candidate
	nearest: Maybe(game.Soldier_Id)
	nearest_d := max(f32)
	eye := me.body.pos + {0, -13}
	for e in sense.theirs {
		if !alive(w, e) do continue
		them := &w.soldiers[e]
		d := utils.length(them.body.pos - me.body.pos)
		if d > MAX_RANGE do continue
		if d < nearest_d && clear_shot(g, eye, them.body.pos + {0, -10}, c.meter) do nearest, nearest_d = e, d
		if !evaluate do continue
		cand := candidate_eval(c, g, &sh, me, e, intent)
		if cand.ok && cand.score > best.score do best = cand
	}
	order.threat = nearest
	if t, ok := nearest.?; ok && !intent.carrying do order.position = position_hint(g, me, &w.soldiers[t], mind.main)

	throwing := !intent.hold_fire && nade_think(c, g, sense, id, &order, nearest, nearest_d)
	if best.ok && !intent.hold_fire && !order.engaged {
		target := best.target
		order.target = target
		cmd, origin := shot_aim(g, &sh, best.u)
		if ready && best.fire {
			order.engaged = true
			order.aim = cmd
			order.buttons += {.Fire}
			c.claimed[target] += best.damage * best.p
			c.stats.shots += 1
			c.debug[id] = {w.tick, origin, bullet_velocity(&sh, best.u, 0), best.ticks, best.p, target}
		} else if windup && !ready && weapon.ammo > 0 && best.p > 0.2 && (weapon.fire_count == 0 || spinning) {
			// the wind-up only counts down with Fire held
			order.engaged = true
			order.aim = cmd
			order.buttons += {.Fire}
		} else if ready && spinning {
			// a poor shot, but letting go would cost the wind-up again
			order.engaged = true
			order.aim = cmd
			order.buttons += {.Fire}
			c.stats.shots += 1
		}
		mind.target = target
	} else if evaluate {
		mind.target = nil
	}
	if weapon.weapon == .LAW && order.engaged do order.crouch = true

	if !throwing do gun_upkeep(c, g, sense, id, &order, &pulse, nearest, nearest_d)
	return
}

// An enemy as a target this tick.
Candidate :: struct {
	ok:     bool,
	target: game.Soldier_Id,
	u:      Vec2,
	p:      f32, // the share of the hypotheses the shot hits under
	damage: f32,
	ticks:  int,
	score:  f32,
	fire:   bool,
}

HELD_WEIGHT :: f32(3)

candidate_eval :: proc(c: ^Combat, g: ^game.Game, sh: ^Shooter, me: ^game.Soldier, e: game.Soldier_Id, intent: Intent) -> (cand: Candidate) {
	w := &g.world
	them := &w.soldiers[e]
	stats := &sh.info.stats
	cand.target = e
	// a wall straight between: no shot (the bullets fly nearly straight)
	filter := res.Ray_Filter{bullet = true, team = me.team}
	c.stats.evaluations += 1
	if c.meter != nil do c.meter.rays += 1
	if _, blocked := res.ray_cast(w.polymap, sh.s.body.pos + {0, -12}, track_point(c, g, e, .Held, 4).pos + {0, -10}, 100000, filter); blocked {
		c.stats.no_line += 1
		return
	}

	hyps: []Hypothesis
	all := [?]Hypothesis{.Held, .Release, .Reverse, .Jet}
	if c.predictor == .Ensemble do hyps = all[:]
	else do hyps = all[:1]

	sols: [HYPOTHESES]Solution
	any := false
	for h, i in hyps {
		sols[i] = solve(c, g, sh, e, h, MAX_FLIGHT)
		c.stats.solves += 1
		if sols[i].ok do any = true
		// the first one's path looked at before the rest are worked out: a wall or a
		// collider in the way of one is in the way of all
		if i == 0 && sols[0].ok {
			_, origin := shot_aim(g, sh, sols[0].u)
			if !path_clear(g, sh, origin, sols[0].u, sols[0].ticks, c.meter) {
				c.stats.blocked += 1
				return
			}
		}
	}
	if !any {
		c.stats.no_solution += 1
		return
	}

	// the direction that hits under the most of them (weighted)
	weights := [Hypothesis]f32{.Held = c.held_weight if c.held_weight > 0 else HELD_WEIGHT, .Release = 1, .Reverse = 1, .Jet = 1}
	total: f32
	for h in hyps do total += weights[h]
	best_p: f32 = -1
	best_u: Vec2
	best_r: Shot_Result
	for i in 0 ..< len(hyps) {
		if !sols[i].ok do continue
		u := sols[i].u
		_, origin := shot_aim(g, sh, u)
		score: f32
		r0: Shot_Result
		for h, j in hyps {
			r := shot_test(c, g, sh, origin, u, e, h, MAX_FLIGHT)
			c.stats.tests += 1
			if r.hit do score += weights[h]
			if j == 0 || (r.hit && !r0.hit) do r0 = r
		}
		if score > best_p {
			best_p, best_u, best_r = score, u, r0
		}
		if best_p >= total do break
	}
	if best_p <= 0 {
		c.stats.no_hit += 1
		return
	}
	_, origin := shot_aim(g, sh, best_u)
	ticks := best_r.ticks
	if !path_clear(g, sh, origin, best_u, ticks, c.meter) || team_in_line(c, g, sh, origin, best_u, ticks, e) {
		c.stats.blocked += 1
		return
	}

	cand.ok = true
	cand.u = best_u
	cand.p = best_p / total
	cand.damage = best_r.damage
	cand.ticks = ticks

	// what a hit is worth: the share of what it has left, a kill most
	health := max(them.vitals.health - c.incoming[e] - c.claimed[e], 1)
	if them.vitals.health - c.incoming[e] - c.claimed[e] <= 0 { // doomed already: leave it
		c.stats.doomed += 1
		return
	}
	kill := min(cand.damage / health, 1)
	cand.score = cand.p * (0.5 + kill + (1 if kill >= 1 else 0))
	if mt, ok := intent.must_kill.?; ok && mt == e do cand.score += MUST_KILL_BONUS
	if them.carrying.held != nil do cand.score += 0.5
	cand.score += threat_of(g, them, me) * THREAT_WEIGHT
	// fire focused with the team: the one a teammate is already on
	for o in c.mine_ids {
		if o == sh.id || !alive(w, o) do continue
		if t, ok := c.mine[o].target.?; ok && t == e do cand.score += FOCUS_BONUS
	}
	cand.fire = cand.p >= fire_threshold(sh.weapon) * FIRE_SCALE
	return
}

// The share of hypotheses a shot must hit under to be worth a round.
fire_threshold :: proc(weapon: res.Weapon) -> f32 {
	#partial switch weapon {
	case .MP5, .Minigun, .Minimi, .Steyr_AUG, .AK74, .USSOCOM: return 0.3
	case .Barrett, .Ruger77, .M79, .LAW: return 0.5
	}
	return 0.4
}

// How dangerous `them` is to `me`, 0..1: near, with a loaded gun.
threat_of :: proc(g: ^game.Game, them: ^game.Soldier, me: ^game.Soldier) -> f32 {
	d := utils.length(them.body.pos - me.body.pos)
	t := clamp(1 - d / 900, 0, 1)
	gun := &them.arsenal.primary
	if gun.ammo <= 0 do t *= 0.3
	interval := f32(g.resources.weapons[gun.weapon].stats.fire_interval)
	if interval > 0 do t *= 1 - 0.5 * clamp(f32(gun.fire_count) / interval, 0, 1)
	if them.vitals.cease_fire >= 0 do t *= 0.2
	return t
}

// Whether one of ours stands in the line of a shot before it gets to the target (bullets
// slower than 23 stop in a teammate; faster ones lose a quarter).
team_in_line :: proc(c: ^Combat, g: ^game.Game, sh: ^Shooter, origin: Vec2, u: Vec2, ticks: int, target: game.Soldier_Id) -> bool {
	w := &g.world
	team := sh.s.team
	for &v, i in w.soldiers {
		if !v.active || v.vitals.dead || v.team != team || game.Soldier_Id(i) == sh.id do continue
		s := &c.delay.present[i] // where it is now
		v := mean_velocity(sh, u)
		p := origin
		for k in 0 ..= ticks {
			q := p + v
			at := s.body.pos + s.body.velocity * f32(k + 1) + {-2, -9}
			if utils.length(nearest_on(p, q, at) - at) < 15 do return true
			v += sh.gravity
			p += v
			v *= game.BULLET_DAMPING
		}
	}
	return false
}

// Whether the gun goes off this tick if Fire is pressed.
weapon_ready :: proc(sh: ^Shooter, weapon: ^game.Weapon_State) -> bool {
	if !sh.can_fire || weapon.fire_count != 0 || weapon.ammo <= 0 do return false
	if sh.info.stats.start_up_time > 0 && weapon.startup_count > 0 do return false
	return true
}

combat_hear :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense) {
}

// What our bullets in flight will do to each enemy, under the held hypothesis: so a kill
// already on its way is not paid for twice.
incoming_update :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense) {
	c.incoming = {}
	w := &g.world
	grav := Vec2{0, w.gravity * game.BULLET_GRAVITY}
	for &b in w.bullets {
		if !b.active || b.style != .Plain && b.style != .Shotgun do continue
		owner := &w.soldiers[b.owner]
		if owner.team != sense.team do continue
		speed := utils.length(b.velocity)
		if speed < 3 do continue
		for e in sense.theirs {
			if !alive(w, e) do continue
			them := &w.soldiers[e]
			rel := them.body.pos - b.pos
			// only bullets heading its way
			if rel.x * b.velocity.x + rel.y * b.velocity.y <= 0 do continue
			dist := utils.length(rel)
			if dist > speed * 40 do continue
			ahead := (rel.x * b.velocity.x + rel.y * b.velocity.y) / speed
			if dist * dist - ahead * ahead > 60 * 60 do continue
			// fly it against the track
			p, v := b.pos, b.velocity
			n := int(dist / speed) + 4
			for k in 0 ..< min(n, MAX_FLIGHT) {
				pt := track_point_abs(c, g, e, .Held, k)
				q := p + v
				centre := pt.pos + {-2, -9}
				if utils.length(nearest_on(p, q, centre) - centre) < 9 {
					c.incoming[e] += speed * b.damage * 0.95
					break
				}
				v += grav
				p += v
				v *= game.BULLET_DAMPING
			}
		}
	}
	// and the shots fired since the view, which it does not hold yet
	for &ls in sa.slice(&c.delay.late) {
		if ls.weapon != .Plain && ls.weapon != .Shotgun do continue
		speed := utils.length(ls.vel)
		for e in sense.theirs {
			if !alive(w, e) do continue
			rel := w.soldiers[e].body.pos - ls.pos
			if rel.x * ls.vel.x + rel.y * ls.vel.y <= 0 do continue
			p, v := ls.pos, ls.vel
			n := int(utils.length(rel) / max(speed, 1)) + 8
			for k in 0 ..< min(n, MAX_FLIGHT) {
				pt := track_point_abs(c, g, e, .Held, ls.at + k)
				q := p + v
				centre := pt.pos + {-2, -9}
				if utils.length(nearest_on(p, q, centre) - centre) < 9 {
					c.incoming[e] += speed * ls.damage * 0.95
					break
				}
				v += grav
				p += v
				v *= game.BULLET_DAMPING
			}
		}
	}
}

// Where this fight is better fought: at the range the gun likes, on the line from the
// enemy through us (nil when we are near enough to it already).
position_hint :: proc(g: ^game.Game, me, them: ^game.Soldier, gun: res.Weapon) -> Maybe(Vec2) {
	ideal: f32 = 260
	#partial switch gun {
	case .MP5, .Minigun:                    ideal = 220
	case .Spas12:                           ideal = 120
	case .AK74, .Steyr_AUG, .Minimi, .M79:  ideal = 380
	case .Ruger77:                          ideal = 450
	case .Barrett:                          ideal = 700
	}
	to := me.body.pos - them.body.pos
	d := utils.length(to)
	if abs(d - ideal) < 80 || d < 1 do return nil
	return them.body.pos + to / d * ideal
}
