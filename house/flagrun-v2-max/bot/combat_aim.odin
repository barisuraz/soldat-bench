package flagrun_v2_3000

// The shot: where the muzzle will be, how the bullet will fly, where the target will be
// while it flies, and the command aim that makes them meet.
//
//   shooter_make(g, id, buttons)      my soldier as its step will have it when the gun goes off
//   track_point(c, g, e, h, k)        enemy e, k ticks after this tick's step, under hypothesis h
//   solve(c, g, sh, e, h)             the bullet direction that meets e's body under h
//   shot_test(c, g, sh, u, e, h)      whether that bullet hits e under h, with what, when
//   shot_aim(g, sh, u)                the command aim that fires a bullet in direction u
//
// The order a tick runs in (world.odin): every soldier steps (and fires: the muzzle is
// the pose after this step's integration, before the map moves the body, with the legs
// and body animations as the last tick left them, but for the jets' switch to Fall), then
// every bullet is tested along pos..pos+velocity against the soldiers where their step
// left them, then flies (velocity += gravity x 2.25, pos += velocity, velocity x= 0.99).

import "core:math"

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

// Whether the shot's own deviation (a hash of the shooter and its shot count) is
// cancelled before firing. Off, the aim is solved as if the gun had no spread.
CANCEL_SPREAD :: #config(T3000_CANCEL_SPREAD, true)

AIM_REACH :: f32(3000) // the world aim is put this far out along the line: its rounding to whole pixels bends it little
TRACK_MAX :: 96         // ticks an enemy is followed, at most
SOLVE_STEPS :: 6
SOLVED :: f32(0.2)

// What a soldier is assumed to press while a bullet flies to it.
Hypothesis :: enum u8 {
	Held,    // what it pressed last tick, held
	Release, // nothing
	Reverse, // left and right swapped
	Jet,     // the jets toggled
}
HYPOTHESES :: len(Hypothesis)

// How targets are predicted (measured in scratch/duel; the best is the default).
Predictor :: enum u8 {
	Ensemble, // the aim that hits under the most of the hypotheses (the default)
	Held,     // the forward model, its last buttons held
	Ballistic, // the stock aimbot's: constant velocity on the ground, gravity and the jets held in the air
	Linear,   // constant velocity
}

// The shot's own spread and every bullet's share, known before it goes off.
Shooter :: struct {
	s:        game.Soldier, // a copy, moved as its step will move it
	id:       game.Soldier_Id,
	vel:      Vec2, // its velocity when it fires: the aim's lead, the bullets' inherited share
	weapon:   res.Weapon,
	info:     ^game.Weapon_Info,
	dev:      Vec2, // added to the unit aim
	bullets:  int,
	offsets:  [6]Vec2, // each bullet's velocity offset (the Eagles' two, the Spas' six)
	mean:     Vec2,
	beside:   bool, // the Eagles' second bullet leaves 3 px beside the first
	can_fire: bool, // the trigger can work this tick (not rolling, changing, throwing...)
	gravity:  Vec2, // a bullet's
}

// Lowbias32 of a shot's key and an index, in [-1, 1) (soldier_combat.odin shot_random).
shot_random :: proc(key, index: u32) -> f32 {
	x := key * 2654435761 + index * 40503
	x ~= x >> 16
	x *= 0x7FEB352D
	x ~= x >> 15
	x *= 0x846CA68B
	x ~= x >> 16
	return f32(x >> 8) / f32(1 << 24) * 2.0 - 1.0
}

shot_key :: proc(id: game.Soldier_Id, count: u32) -> u32 {
	return (u32(id) + 1) << 16 | (count & 0xFFFF)
}

// My soldier as its step will be when its trigger is looked at, pressing `buttons`
// (the movement ones matter only through the jets).
shooter_make :: proc(g: ^game.Game, id: game.Soldier_Id, buttons: game.Buttons, from: ^game.Soldier) -> (sh: Shooter) {
	sh.s = from^
	sh.id = id
	s := &sh.s
	b := &s.body
	anims := g.resources.animations
	grav := Vec2{0, g.world.gravity}
	sh.gravity = {0, g.world.gravity * game.BULLET_GRAVITY}
	v := b.velocity + b.forces + grav
	b.pos += v
	sh.vel = v * game.SOLDIER_DAMPING + b.next_push
	b.velocity = sh.vel
	b.forces = {}
	if s.aim.hit_spray > 0 do s.aim.hit_spray -= 1
	s.controls.buttons = buttons

	// the jets, before the trigger: a backflip rolls (no fire), the thrust switches the legs to Fall
	legs, body := &s.pose.legs, &s.pose.body
	left, right := .Left in buttons, .Right in buttons
	dir := b.direction
	against := legs.id == .Jump_Side && ((dir == -1 && right) || (dir == 1 && left) || (left && right))
	jet := .Jet in buttons
	backflip := jet && (against || (legs.id == .Roll_Back && .Jump in buttons))
	if backflip {
		res.animation_switch(anims, body, .Roll_Back)
		if legs.id != .Prone && legs.id != .Prone_Move do res.animation_switch(anims, legs, .Roll_Back)
	} else if jet && b.jet_fuel > 0 {
		if legs.id != .Get_Up && body.id != .Roll && body.id != .Roll_Back && legs.id != .Prone && legs.id != .Prone_Move {
			res.animation_switch(anims, legs, .Fall)
		}
		b.jet_fuel -= 1
		if b.jet_fuel == 1 do b.jet_fuel = 0
	}

	weapon := s.arsenal.primary.weapon
	sh.weapon = weapon
	sh.info = &g.resources.weapons[weapon]
	stats := &sh.info.stats
	busy := body.id == .Roll || body.id == .Roll_Back || body.id == .Melee || body.id == .Change
	sh.can_fire = !busy && (body.id != .Hands_Up_Aim || body.frame == 11) && s.vitals.cease_fire < 0

	inacc := f32(s.aim.hit_spray) * 0.01 + game.movement_inaccuracy(&g.resources, s)
	if weapon != .Desert_Eagles && weapon != .Spas12 && sh.info.bullet_style != .Shotgun && stats.bullet_spread > 0 {
		if legs.id == .Prone_Move || (legs.id == .Prone && legs.frame > 23) {
			inacc += stats.bullet_spread / 1.625
		} else if legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back || (legs.id == .Crouch && legs.frame > 13) {
			inacc += stats.bullet_spread / 1.3
		} else {
			inacc += stats.bullet_spread
		}
	}
	inacc = min(inacc * 0.25, game.MAX_INACCURACY)
	maxdev := game.MAX_INACCURACY * math.sin(inacc / game.MAX_INACCURACY * (math.PI / 2.0))
	key := shot_key(id, s.arsenal.shot_count)
	sh.dev = {shot_random(key, 0) * maxdev, shot_random(key, 1) * maxdev}

	key2 := shot_key(id, s.arsenal.shot_count + 1)
	sh.bullets = 1
	if weapon == .Desert_Eagles || sh.info.bullet_style == .Shotgun {
		sh.bullets = 2 if weapon == .Desert_Eagles else 6
		sh.beside = weapon == .Desert_Eagles
		for i in 0 ..< sh.bullets {
			sh.offsets[i] = {shot_random(key2, 2 + 2 * u32(i)), shot_random(key2, 3 + 2 * u32(i))} * stats.bullet_spread
			sh.mean += sh.offsets[i]
		}
		sh.mean /= f32(sh.bullets)
	}
	return
}

// The hand and the muzzle for a world aim (soldier_fire's).
shot_origin :: proc(g: ^game.Game, sh: ^Shooter, world_aim: Vec2) -> (origin, hand, a: Vec2) {
	sh.s.controls.aim = {f32(utils.round_half_even(world_aim.x)), f32(utils.round_half_even(world_aim.y))}
	joints := game.soldier_pose(g.resources.animations, &sh.s, sh.s.body.pos)
	hand = joints[14]
	a = utils.normalize(sh.s.controls.aim - hand)
	origin = {hand.x - a.x * 4, hand.y - a.y * 4 - 2}
	if _, inside := res.inside_solid(g.world.polymap, origin, false); inside do origin.y += 2.5
	return
}

// The unit aim `a` whose shot, after the deviation, goes along `u`: normalize(a + dev) = u.
undeviate :: proc(u, dev: Vec2) -> Vec2 {
	if dev == {} do return u
	ud := u.x * dev.x + u.y * dev.y
	d2 := dev.x * dev.x + dev.y * dev.y
	k := ud + math.sqrt(max(ud * ud - d2 + 1, 0))
	return utils.normalize(u * k - dev)
}

// The direction the main shot must take so that the bullets' mean goes along u.
main_direction :: proc(sh: ^Shooter, u: Vec2) -> Vec2 {
	if sh.bullets == 1 || !CANCEL_SPREAD do return u
	return utils.normalize(u * sh.info.stats.speed - sh.mean)
}

// The command aim that sends the (mean) bullet along u, and the muzzle it leaves from.
shot_aim :: proc(g: ^game.Game, sh: ^Shooter, u: Vec2) -> (command: Vec2, origin: Vec2) {
	m := main_direction(sh, u)
	a := undeviate(m, sh.dev) if CANCEL_SPREAD else m
	pos := sh.s.body.pos
	w := pos + {0, -10} + a * AIM_REACH
	for _ in 0 ..< 2 {
		_, hand, _ := shot_origin(g, sh, w)
		w = hand + a * AIM_REACH
	}
	origin, _, _ = shot_origin(g, sh, w)
	return w - sh.vel, origin
}

// The velocity of bullet `i` of a shot along u, as it will leave. Without CANCEL_SPREAD
// the bot does not use the hash at all: it expects every bullet to go along u.
bullet_velocity :: proc(sh: ^Shooter, u: Vec2, i: int) -> Vec2 {
	stats := &sh.info.stats
	when !CANCEL_SPREAD do return u * stats.speed + sh.vel * stats.inherited_velocity
	m := main_direction(sh, u)
	v := m * stats.speed + sh.vel * stats.inherited_velocity
	if sh.bullets > 1 do v += sh.offsets[i]
	return v
}

// The intended mean velocity of a shot along u.
mean_velocity :: proc(sh: ^Shooter, u: Vec2) -> Vec2 {
	stats := &sh.info.stats
	return u * stats.speed + sh.vel * stats.inherited_velocity
}

// ---------------------------------------------------------------------------------
// The target's flight

Track_Point :: struct {
	pos:    Vec2,
	vel:    Vec2,
	aim:    Vec2,
	legs:   res.Animation_State,
	body:   res.Animation_State,
	stance: game.Stance,
	dir:    i8,
	ground: bool,
	cease:  i32,
}

Track :: struct {
	tick:  u32, // the world tick it starts from, plus one (0: none)
	life:  u8,
	n:     int,
	rel:   Vec2, // its aim, from its body
	base:  game.Buttons,
	state: game.Soldier, // where the rollout stands, to go on from
	pts:   [TRACK_MAX]Track_Point,
}

PREDICT_BUTTONS :: game.Buttons{.Left, .Right, .Jump, .Crouch, .Jet}

hypothesis_buttons :: proc(h: Hypothesis, base: game.Buttons) -> game.Buttons {
	switch h {
	case .Held:    return base
	case .Release: return {}
	case .Reverse:
		b := base - {.Left, .Right}
		if .Left in base do b += {.Right}
		if .Right in base do b += {.Left}
		return b
	case .Jet:
		return base ~ {.Jet}
	}
	return base
}

// Point k (0: after the step of the tick our command acts at) of soldier e's flight under
// hypothesis h: the view's point k + delay.
track_point :: proc(c: ^Combat, g: ^game.Game, e: game.Soldier_Id, h: Hypothesis, k: int) -> ^Track_Point {
	return track_point_abs(c, g, e, h, k + delay_offset(c, g))
}

// Point k (0: after the view's own next step) of soldier e's flight under hypothesis h.
track_point_abs :: proc(c: ^Combat, g: ^game.Game, e: game.Soldier_Id, h: Hypothesis, k: int) -> ^Track_Point {
	t := &c.tracks[e][h]
	w := &g.world
	src := &w.soldiers[e]
	if t.tick != w.tick + 1 || t.life != src.vitals.life {
		t.tick = w.tick + 1
		t.life = src.vitals.life
		t.n = 0
		t.rel = src.controls.aim - src.body.pos
		t.base = src.controls.buttons & PREDICT_BUTTONS
		t.state = src^
	}
	k := min(k, TRACK_MAX - 1)
	if k < t.n do return &t.pts[k]

	switch c.predictor {
	case .Linear, .Ballistic:
		for t.n <= k {
			prev := t.pts[t.n - 1] if t.n > 0 else point_of(src)
			p := point_of(src)
			p.pos = prev.pos
			p.vel = prev.vel
			if c.predictor == .Linear || src.body.on_ground {
				p.pos += p.vel
			} else {
				force := w.gravity
				if .Jet in src.controls.buttons && src.body.jet_fuel > 0 do force -= game.JET_SPEED
				p.vel.y += force
				next := p.pos + p.vel
				p.vel *= game.SOLDIER_DAMPING
				if _, inside := res.inside_solid(w.polymap, next, false); inside {
					p.vel = {}
				} else {
					p.pos = next
				}
			}
			p.cease = src.vitals.cease_fire - i32(t.n) - 1
			t.pts[t.n] = p
			t.n += 1
		}
	case .Held, .Ensemble:
		sim := &c.sim
		sim_load(sim, w, e)
		sw := sim.world
		sw.soldiers[e] = t.state
		sw.tick = w.tick + u32(t.n)
		buttons := hypothesis_buttons(h, t.base)
		for t.n <= k {
			if meter_left(c.meter) <= 0 {
				// the tick's budget is spent: it stands where it was last seen to go
				t.pts[t.n] = t.pts[t.n - 1] if t.n > 0 else point_of(src)
				t.n += 1
				continue
			}
			ss := &sw.soldiers[e]
			cmd := game.Command{buttons = buttons, aim = ss.body.pos + t.rel - ss.body.velocity}
			sim_step(sim, &g.resources, e, cmd)
			c.stats.sim_steps += 1
			ss = &sw.soldiers[e]
			if sim.lost {
				// off the map: it stays where it was
				t.pts[t.n] = t.pts[t.n - 1] if t.n > 0 else point_of(src)
			} else {
				t.pts[t.n] = point_of(ss)
			}
			t.n += 1
		}
		t.state = sw.soldiers[e]
		sw.soldiers[e].active = false
	}
	return &t.pts[k]
}

point_of :: proc(s: ^game.Soldier) -> Track_Point {
	return {
		pos = s.body.pos, vel = s.body.velocity, aim = s.controls.aim, legs = s.pose.legs, body = s.pose.body,
		stance = s.controls.stance, dir = s.body.direction, ground = s.body.on_ground, cease = s.vitals.cease_fire,
	}
}

// The hit circles of soldier e as the track has it at point p (centres; radius PART_RADIUS).
track_circles :: proc(c: ^Combat, g: ^game.Game, e: game.Soldier_Id, p: ^Track_Point) -> (centres: [7]Vec2) {
	s := &c.scratch
	s^ = g.world.soldiers[e]
	s.body.pos = p.pos
	s.body.direction = p.dir
	s.controls.aim = p.aim
	s.controls.stance = p.stance
	s.pose.legs = p.legs
	s.pose.body = p.body
	joints := game.soldier_pose(g.resources.animations, s, p.pos)
	parts := game.HIT_PARTS
	for k, i in parts {
		centres[i] = joints[k] - {2, 0}
	}
	return
}

// Where to aim on a body: the middle of its circles.
body_centre :: proc(centres: ^[7]Vec2) -> Vec2 {
	sum: Vec2
	for p in centres do sum += p
	return sum / 7
}

// ---------------------------------------------------------------------------------
// The solve and the test

Solution :: struct {
	ok:     bool,
	u:      Vec2, // the mean bullet's direction
	ticks:  int,  // its flight to the body
	miss:   f32,
	origin: Vec2,
}

// The direction of a shot from `sh` that meets the middle of e's body under h.
solve :: proc(c: ^Combat, g: ^game.Game, sh: ^Shooter, e: game.Soldier_Id, h: Hypothesis, max_ticks: int) -> (sol: Solution) {
	stats := &sh.info.stats
	speed := stats.speed
	inh := sh.vel * stats.inherited_velocity
	grav := sh.gravity

	p0 := track_point(c, g, e, h, 0)
	circles := track_circles(c, g, e, p0)
	offset := body_centre(&circles) - p0.pos
	origin, _, _ := shot_origin(g, sh, p0.pos + offset)
	est := int(utils.length(p0.pos - origin) / max(speed, 1))
	if est >= max_ticks do return
	pk := track_point(c, g, e, h, est)
	u := utils.normalize(pk.pos + offset - origin)
	offset_tick := 0

	for step in 0 ..< SOLVE_STEPS {
		p := origin
		v := u * speed + inh
		found := false
		off: Vec2
		hit_k := 0
		for k in 0 ..< max_ticks {
			goal := track_point(c, g, e, h, k).pos + offset
			q := p + v
			if (goal.x - q.x) * v.x + (goal.y - q.y) * v.y <= 0 {
				off = goal - nearest_on(p, q, goal)
				hit_k = k
				found = true
				break
			}
			v += grav
			p += v
			v *= game.BULLET_DAMPING
		}
		if !found do return
		sol.ticks = hit_k
		// the body's middle where the bullet gets to it
		if hit_k != offset_tick && step < 3 {
			offset_tick = hit_k
			pt := track_point(c, g, e, h, hit_k)
			cc := track_circles(c, g, e, pt)
			offset = body_centre(&cc) - pt.pos
		}
		travelled := max(utils.length(p - origin), 1)
		vn := utils.normalize(v)
		along := off.x * vn.x + off.y * vn.y
		perp := off - vn * along
		sol.miss = utils.length(off)
		if sol.miss < SOLVED do break
		u = utils.normalize(u + perp / travelled)
	}
	sol.ok = sol.miss < 4
	sol.u = u
	sol.origin = origin
	return
}

Shot_Result :: struct {
	hit:     bool,
	ticks:   int,
	damage:  f32, // summed over the shot's bullets that hit
	hits:    int,
	impact:  Vec2,
}

// Whether a shot along u meets e's circles under h, bullet by bullet; walls and colliders
// on the way are looked at by the caller (path_clear).
shot_test :: proc(c: ^Combat, g: ^game.Game, sh: ^Shooter, origin: Vec2, u: Vec2, e: game.Soldier_Id, h: Hypothesis, max_ticks: int) -> (r: Shot_Result) {
	stats := &sh.info.stats
	grav := sh.gravity
	for b in 0 ..< sh.bullets {
		p := origin
		if sh.beside && b == 1 {
			vb := bullet_velocity(sh, u, 0) - sh.offsets[0] // the shot's velocity before the bullet's share
			n := utils.normalize(vb)
			p = {origin.x - sign_of(vb.x) * abs(n.y) * 3, origin.y + sign_of(vb.y) * abs(n.x) * 3}
		}
		v := bullet_velocity(sh, u, b)
		damage := stats.damage
		degraded := 0
		for k in 0 ..< max_ticks {
			pt := track_point(c, g, e, h, k)
			q := p + v
			centre := pt.pos + {-2, -9}
			d := nearest_on(p, q, centre)
			if utils.length(d - centre) < 26 {
				circles := track_circles(c, g, e, pt)
				best := max(f32)
				met := false
				part := 0
				for cc, i in circles {
					m, ok := utils.line_circle_collision(p, q, cc, game.PART_RADIUS)
					if !ok do continue
					dd := utils.length(m - p)
					if dd < best {best, part, met = dd, i, true; r.impact = m}
				}
				if met {
					if pt.cease >= 0 do break // spawn protection: it passes through
					r.hit = true
					r.hits += 1
					r.ticks = k
					modifier := stats.chest_modifier
					if part == 0 do modifier = stats.head_modifier
					if part >= 5 do modifier = stats.leg_modifier
					r.damage += utils.length(v) * damage * modifier
					break
				}
			}
			v += grav
			p += v
			v *= game.BULLET_DAMPING
			// the falloff, roughly as bullet_update does it every 6th tick
			if sh.weapon != .Barrett && sh.weapon != .M79 && sh.weapon != .LAW && (k + 1) % 6 == 0 {
				dist := utils.length(p - origin)
				if (degraded == 0 && dist > 500) || (degraded == 1 && dist > 900) {
					damage *= 0.5
					degraded += 1
				}
			}
		}
	}
	return
}

// Whether a bullet's path from `origin` along mean velocity v for `ticks` ticks meets a
// wall or a collider (or a teammate in the way, for the bullets that stop in one).
path_clear :: proc(g: ^game.Game, sh: ^Shooter, origin: Vec2, u: Vec2, ticks: int, meter: ^Meter = nil) -> bool {
	v := mean_velocity(sh, u)
	p := origin
	from := origin
	filter := res.Ray_Filter{bullet = true, team = sh.s.team}
	m := g.world.polymap
	CHUNK :: 6
	for k in 0 ..= ticks {
		q := p + v
		for col in m.colliders {
			if !col.active do continue
			if _, hit := utils.line_circle_collision(p, q, col.pos, col.radius / 1.7); hit do return false
		}
		if k == ticks || (k + 1) % CHUNK == 0 {
			if meter != nil do meter.rays += 1
			if _, blocked := res.ray_cast(m, from, q, 100000, filter); blocked do return false
			from = q
		}
		v += sh.gravity
		p += v
		v *= game.BULLET_DAMPING
	}
	return true
}

nearest_on :: proc(a, b, p: Vec2) -> Vec2 {
	ab := b - a
	l2 := ab.x * ab.x + ab.y * ab.y
	if l2 < 0.0001 do return a
	t := clamp(((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / l2, 0, 1)
	return a + ab * t
}

sign_of :: proc(x: f32) -> f32 {
	return 1 if x > 0 else -1 if x < 0 else 0
}
