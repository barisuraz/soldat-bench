package flagrun_v2_3000

// Grenades. A throw is Throw held: the Throw animation runs a frame a tick, and letting
// go at frame f (15..36) throws at f/5 px/tick (x0.65 under 24), plus the thrower's
// velocity; at frame 36 it goes by itself. Let go before 15 nothing is thrown. The grenade
// flies as a bullet (gravity x2.25, damping 0.99), bounces off polygons and goes off on
// the first body it touches (circles of 8; its owner only after 50 ticks) or after 180.
// A blast hurts the nearest body point 1505/(d+1), legs x1, chest and head x0.63: a touch
// on the legs kills, on the chest it does ~105.
//
// So a throw is only begun at an enemy near enough, wounded enough or caught reloading,
// and let go of at the first frame from 24 on at which the forward model of the grenade
// (the game's own bullet code, in the scratch world) meets the target's predicted body
// far enough from us; if none by frame 34, let go at 35 wherever it does most.

import sa "core:container/small_array"
import "core:math"

import "sr:core/game"
import "sr:core/utils"

USE_NADES :: #config(T3000_FR_NADES, true)

Nade_Plan :: struct {
	active: bool,
	target: game.Soldier_Id,
	started: u32,
}

NADE_DIRS :: 11
NADE_FLIGHT :: 50
NADE_SAFE :: f32(110) // a blast this near us is never risked

Nade_Shot :: struct {
	ok:     bool,
	aim:    Vec2, // command aim
	damage: f32,
}

// This tick's part of a throw, or the start of one. True while a throw is going on (the
// aim then belongs to it on the tick it is let go).
nade_think :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense, id: game.Soldier_Id, order: ^Order, threat: Maybe(game.Soldier_Id), threat_d: f32) -> bool {
	when !USE_NADES do return false
	if c.no_nades do return false
	w := &g.world
	me := present_of(c, g, id)
	mind := &c.mine[id]
	plan := &mind.nade
	body := &me.pose.body

	if plan.active {
		if body.id != .Throw || !alive(w, plan.target) {
			plan.active = false
			// before frame 15 a let go throws nothing: an abort
			return false
		}
		f := body.frame
		if f < 15 {
			order.buttons += {.Throw}
			return true
		}
		if f >= 24 {
			shot := nade_solve(c, g, id, plan.target, f)
			if (shot.ok && shot.damage >= min(w.soldiers[plan.target].vitals.health, 100)) || f >= 35 {
				// let go now, aimed
				if shot.ok || f >= 35 {
					order.engaged = true
					order.aim = shot.aim if shot.ok else me.body.pos + (w.soldiers[plan.target].body.pos - me.body.pos)
					plan.active = false
					return true
				}
			}
		}
		order.buttons += {.Throw}
		return true
	}

	// a new throw
	if me.arsenal.grenades <= 0 || me.vitals.cease_fire >= 0 do return false
	if body.id == .Throw || body.id == .Change || body.id == .Roll || body.id == .Roll_Back do return false
	// looked at every 6th tick, one soldier of ours a tick
	slot := 0
	for o, i in c.mine_ids do if o == id do slot = i
	if int(w.tick % 6) != slot * 2 do return false
	best: Maybe(game.Soldier_Id)
	for e in sense.theirs {
		if !alive(w, e) do continue
		them := &w.soldiers[e]
		d := utils.length(them.body.pos - me.body.pos)
		if d < 130 || d > 330 || them.vitals.cease_fire > 30 do continue
		wounded := them.vitals.health <= 105
		reloading := me.arsenal.primary.ammo == 0
		slow := utils.length(them.body.velocity) < 1.2 && them.body.on_ground
		if !(wounded || reloading || slow) do continue
		// a throw from here now, at full power, would meet it?
		shot := nade_solve(c, g, id, e, 36)
		if shot.ok && shot.damage >= 60 do best = e
	}
	if e, ok := best.?; ok {
		plan^ = {active = true, target = e, started = w.tick}
		order.buttons += {.Throw}
		return true
	}
	return false
}

// The best of a fan of throws let go at frame f this tick at e: the command aim and the
// blast's damage to e, by the game's own grenade flight in the scratch world.
nade_solve :: proc(c: ^Combat, g: ^game.Game, id: game.Soldier_Id, e: game.Soldier_Id, frame: i32) -> (best: Nade_Shot) {
	w := &g.world
	me := present_of(c, g, id)
	hand := me.arsenal.throw_hand
	// the body this tick, as the step will have it when the grenade goes
	vel := (me.body.velocity + me.body.forces + {0, w.gravity}) * game.SOLDIER_DAMPING + me.body.next_push
	pos := me.body.pos + me.body.velocity + me.body.forces + {0, w.gravity}
	speed := f32(frame) / 5
	if frame < 24 do speed *= 0.65
	to := track_point(c, g, e, .Held, 20).pos - hand
	base := math.atan2(to.y, to.x)
	sim := &c.sim
	sw := sim.world
	for i in 0 ..< NADE_DIRS {
		ang := base + (f32(i) / f32(NADE_DIRS - 1) - 0.5) * 2.0 // +-57 degrees around the line
		if to.x < 0 do ang = base - (f32(i) / f32(NADE_DIRS - 1) - 0.5) * 2.0
		aim_dir := Vec2{math.cos(ang), math.sin(ang)}
		// the game's arc
		dir := aim_dir
		arc := sign_of(dir.x) / 8 * (1 - abs(dir.y))
		ax := math.sin(dir.y * math.PI / 2) * arc
		ay := math.sin(dir.x * math.PI / 2) * arc
		dir = utils.normalize(Vec2{dir.x + ax, dir.y - ay})
		v := dir * speed + vel
		origin := Vec2{hand.x + v.x * 3, hand.y - 2 + v.y * 3}
		// fly it in the scratch world
		sw.polymap = w.polymap
		sw.gravity = w.gravity
		sw.tick = c.delay.now
		sw.soldiers[id] = me^ // its owner, for the team the map's bullet polygons go by
		sw.soldiers[id].active = false
		bid, made := game.bullet_fire(sw, &g.resources, {owner = id, weapon = .Frag_Grenade, pos = origin, velocity = v, damage = 1505})
		if !made do continue
		b := &sw.bullets[bid]
		damage: f32
		for k in 0 ..< NADE_FLIGHT {
			pt := track_point(c, g, e, .Held, k)
			p, q := b.pos, b.pos + b.velocity
			centre := pt.pos + {-2, -9}
			if utils.length(nearest_on(p, q, centre) - centre) < 28 {
				circles := track_circles(c, g, e, pt)
				met := false
				for cc, j in circles {
					if hit, ok := utils.line_circle_collision(p, q, cc, game.PART_RADIUS + 1); ok {
						if utils.length(hit - pos) < NADE_SAFE do break
						mod := f32(1) if j >= 3 else 0.63
						damage = 1505.0 / 9.0 * mod
						if pt.cease >= 0 do damage = 0
						met = true
						break
					}
				}
				if met do break
			}
			if meter_left(c.meter) <= 0 do break // the tick's budget is spent: this throw is not known
			game.bullet_update(sw, &g.resources, bid, nil, &sim.out)
			if c.meter != nil {
				c.meter.bullet_steps += 1
				c.meter.used += 1
			}
			if !b.active do break
			game.bullet_fly(b, sw.gravity)
		}
		b.active = false
		sa.clear(&sim.out.events)
		sa.clear(&sim.out.rulings)
		if damage > best.damage {
			world_aim := hand + aim_dir * 400
			best = {ok = true, aim = world_aim - vel, damage = damage}
			if damage >= w.soldiers[e].vitals.health do break
		}
	}
	return
}
