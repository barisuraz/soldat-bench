package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

// -----------------------------------------------------------------------------
// Forward-Model Frag Grenade Solver (exact soldier_combat.odin:494-518 physics)
// -----------------------------------------------------------------------------

NADE_FRIENDLY_SAFE_RADIUS :: f32(95.0)
NADE_MAX_SIM_TICKS        :: i32(180)
NADE_SCAN_INTERVAL        :: u32(3)
NADE_FUEL_MARGIN          :: i64(2_000_000)

grenade_decide :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Tactical_Order,
	move: ^Move_Plan,
	cur_buttons: game.Buttons,
	cur_aim: Vec2,
) -> (
	override: bool,
	buttons: game.Buttons,
	aim: Vec2,
) {
	w := &g.world
	me := &w.soldiers[slot]
	if !me.active || me.vitals.dead || me.arsenal.grenades <= 0 || me.vitals.cease_fire >= 0 {
		return false, cur_buttons, cur_aim
	}
	if is_rolling(&me.pose.body) || me.pose.body.id == .Change || me.pose.body.id == .Melee {
		return false, cur_buttons, cur_aim
	}

	// Running Carriers must never start a 36-tick .Throw windup that blocks backflips and guns!
	if order.carrying_flag {
		if !order.hold_ground && me.pose.body.id != .Throw {
			return false, cur_buttons, cur_aim
		}
		own_base := lib.base_of(g, b.team)
		if utils.length(move.next_pos - own_base) < 260.0 {
			return false, cur_buttons, cur_aim
		}
	}

	ns := &b.combat.nade[slot]
	body := &me.pose.body

	// -------------------------------------------------------------------------
	// Case A: Already winding up a grenade throw (body.id == .Throw)
	// -------------------------------------------------------------------------
	if body.id == .Throw {
		frame := body.frame
		hand := me.arsenal.throw_hand

		// Before frame 15 we cannot release a live grenade yet; keep holding .Throw
		if frame <= 14 {
			dir := ns.planned_dir
			if dir.x == 0 && dir.y == 0 do dir = {f32(me.body.direction), -0.35}
			return true, (cur_buttons - {.Fire}) + {.Throw}, hand + dir * 3000.0 - move.next_vel
		}

		// Emergency LOS abort: if an enemy steps into clear LOS < 340 px, release immediately
		// so our gun is back in hand on the next tick!
		enemy_in_close_los := false
		my_chest := move.next_pos + Vec2{0, -9.0}
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active do continue
			e := &w.soldiers[ei]
			if e.vitals.cease_fire > 10 do continue
			d := utils.length(e.body.pos - move.next_pos)
			if d < 340.0 {
				if _, blocked := res.ray_cast(&g.polymap, my_chest, lib.chest(e), d + 2.0, res.Ray_Filter{bullet = true, team = me.team}); !blocked {
					enemy_in_close_los = true
					break
				}
			}
		}

		// Evaluate releasing NOW at `frame` vs holding for target_frame (up to 36)
		best_now_score: f32 = -1e9
		best_now_safe := false
		best_now_dir := ns.planned_dir
		if best_now_dir.x == 0 && best_now_dir.y == 0 do best_now_dir = {f32(me.body.direction), -0.35}

		// Test planned_dir and small angle perturbations around it for exact release
		if lib.instructions_left() > order.hard_stop_fuel + 600_000 {
			base_ang := math.atan2(best_now_dir.y, best_now_dir.x)
			offsets := [5]f32{0.0, -0.10, 0.10, -0.22, 0.22}
			for da in offsets {
				ang := base_ang + da
				cand_dir := Vec2{math.cos(ang), math.sin(ang)}
				sc, safe := eval_grenade_throw(b, g, slot, move, hand, cand_dir, frame, 0)
				if safe && sc > best_now_score {
					best_now_score = sc
					best_now_dir = cand_dir
					best_now_safe = true
				}
			}
		}

		if enemy_in_close_los {
			rel_dir := best_now_dir if best_now_safe else Vec2{f32(me.body.direction) * 0.4, -0.92}
			aim_pt := hand + rel_dir * 3000.0 - move.next_vel
			ns.planned_score = 0
			return true, cur_buttons - {.Throw, .Fire}, aim_pt
		}

		// Also check if holding to a higher frame (e.g., frame+4 or 36) is better
		best_later_score: f32 = best_now_score
		if frame < 36 && lib.instructions_left() > order.hard_stop_fuel + 900_000 {
			next_f := min(frame + 5, i32(36))
			sc_later, safe_later := eval_grenade_throw(b, g, slot, move, hand, best_now_dir, next_f, next_f - frame)
			if safe_later && sc_later > best_later_score + 12.0 {
				best_later_score = sc_later
			}
		}

		// Release NOW if we hit frame 36, or reached planned frame with good score, or now >= later
		if frame >= 36 || (best_now_score >= 45.0 && (frame >= ns.target_frame || best_now_score >= best_later_score)) {
			// Omit .Throw to release!
			aim_pt := hand + best_now_dir * 3000.0 - move.next_vel
			ns.planned_score = 0
			return true, cur_buttons - {.Throw, .Fire}, aim_pt
		}

		// Keep holding .Throw to wind up further
		ns.planned_dir = best_now_dir
		aim_pt := hand + best_now_dir * 3000.0 - move.next_vel
		return true, (cur_buttons - {.Fire}) + {.Throw}, aim_pt
	}

	// -------------------------------------------------------------------------
	// Case B: Not yet throwing — only start throws OUT of direct enemy gun LOS!
	// -------------------------------------------------------------------------
	if !me.arsenal.grenade_can_throw do return false, cur_buttons, cur_aim
	if lib.instructions_left() <= order.hard_stop_fuel + NADE_FUEL_MARGIN do return false, cur_buttons, cur_aim
	if g.world.tick - ns.last_scan_tick < NADE_SCAN_INTERVAL && (g.world.tick + u32(slot)) % NADE_SCAN_INTERVAL != 0 {
		return false, cur_buttons, cur_aim
	}
	ns.last_scan_tick = g.world.tick

	// Never start a 36-tick grenade windup while any alive enemy has clear bullet LOS within 520 px!
	my_chest := move.next_pos + Vec2{0, -9.0}
	cand_enemies: [3]int
	cand_count := 0
	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 20 do continue
		d := utils.length(e.body.pos - move.next_pos)
		if d < 520.0 && e.vitals.cease_fire <= 10 {
			if _, blocked := res.ray_cast(&g.polymap, my_chest, lib.chest(e), d + 2.0, res.Ray_Filter{bullet = true, team = me.team}); !blocked {
				return false, cur_buttons, cur_aim
			}
		}
		if d >= 135.0 && d <= 780.0 && cand_count < 3 {
			cand_enemies[cand_count] = ei
			cand_count += 1
		}
	}
	if cand_count == 0 do return false, cur_buttons, cur_aim

	// Estimate hand position (throw_hand is valid on next tick; current throw_hand is close)
	hand := me.arsenal.throw_hand
	if hand.x == 0 && hand.y == 0 {
		joints := game.soldier_pose(g.resources.animations, me, move.next_pos)
		hand = joints[14]
	}

	hold_frames := [4]i32{17, 24, 30, 36}
	best_score: f32 = 0.0
	best_dir: Vec2
	best_frame: i32 = 24
	best_target := -1

	// ~24 candidates total across up to 2 best enemy directions × 3 pitch angles × 4 hold frames
	max_targets := min(cand_count, 2)
	for ti in 0 ..< max_targets {
		if lib.instructions_left() <= order.hard_stop_fuel + 1_000_000 do break
		ei := cand_enemies[ti]
		e := &w.soldiers[ei]
		to_e := (e.body.pos + e.body.velocity * 25.0 + {0, -8.0}) - hand
		base_ang := math.atan2(to_e.y, to_e.x)
		// Test direct, moderate lob, high lob
		pitches := [3]f32{-0.18, -0.45, -0.78}

		for dp in pitches {
			ang := base_ang + dp
			// Keep throw angled roughly toward target side
			cand_dir := Vec2{math.cos(ang), math.sin(ang)}
			for hf in hold_frames {
				if lib.instructions_left() <= order.hard_stop_fuel + 800_000 do break
				sc, safe := eval_grenade_throw(b, g, slot, move, hand, cand_dir, hf, hf)
				if safe && sc > best_score {
					best_score = sc
					best_dir = cand_dir
					best_frame = hf
					best_target = ei
				}
			}
		}
	}

	// Threshold: >= 65 expected damage normally, or >= 45 onto flag carrier / enemy base blocker
	threshold: f32 = 65.0
	if best_target >= 0 {
		ours := lib.flag_of(w, b.team)
		enemy_base := lib.base_of(g, lib.enemy_of(b.team))
		own_base := lib.base_of(g, b.team)
		te := &w.soldiers[best_target]
		if holder, held := ours.holder.?; held && int(holder) == best_target {
			threshold = 45.0
		} else if utils.length(te.body.pos - enemy_base) < 160.0 || utils.length(te.body.pos - own_base) < 160.0 {
			threshold = 45.0
		}
	}

	if best_score >= threshold {
		ns.planned_dir = best_dir
		ns.target_frame = best_frame
		ns.planned_score = best_score
		ns.target_slot = i32(best_target)
		aim_pt := hand + best_dir * 3000.0 - move.next_vel
		return true, (cur_buttons - {.Fire}) + {.Throw}, aim_pt
	}

	return false, cur_buttons, cur_aim
}

// -----------------------------------------------------------------------------
// Exact Throw & Flight Simulator (soldier_combat.odin:494-518 + bullet_collision)
// -----------------------------------------------------------------------------

@(private = "file")
eval_grenade_throw :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	move: ^Move_Plan,
	hand_now: Vec2,
	aim_dir: Vec2,
	release_frame: i32,
	delay_ticks: i32,
) -> (
	score: f32,
	safe: bool,
) {
	w := &g.world
	me := &w.soldiers[slot]
	polymap := &g.polymap
	frag := &g.resources.weapons[.Frag_Grenade].stats

	// Project shooter hand/pos forward by delay_ticks if planning ahead
	proj_vel := move.next_vel
	proj_pos := move.next_pos + proj_vel * f32(delay_ticks) * 0.6
	hand := hand_now + proj_vel * f32(delay_ticks) * 0.6

	// Exact Soldat grenade arc warp (soldier_combat.odin:500-504)
	dir := utils.normalize(aim_dir)
	sign_x: f32 = 1.0 if dir.x > 0 else (-1.0 if dir.x < 0 else 0.0)
	arc := sign_x / 8.0 * (1.0 - abs(dir.y))
	arc_x := math.sin(dir.y * game.PI / 2.0) * arc
	arc_y := math.sin(dir.x * game.PI / 2.0) * arc
	dir = utils.normalize(Vec2{dir.x + arc_x, dir.y - arc_y})

	// Exact release velocity & origin (soldier_combat.odin:506-513)
	vel := dir * (f32(release_frame) / frag.speed)
	if release_frame < 24 do vel *= 0.65
	vel += proj_vel * frag.inherited_velocity

	origin := Vec2{hand.x + vel.x * 3.0, hand.y - 2.0 + vel.y * 3.0}
	head := Vec2{proj_pos.x, proj_pos.y - 12.0}

	// Verify origin is not inside solid and ray head->origin is clear!
	if _, inside := res.inside_solid(polymap, origin, false); inside {
		return 0, false
	}
	if _, blocked := res.ray_cast(polymap, head, origin, 50.0, res.Ray_Filter{bullet = true, team = me.team}); blocked {
		return 0, false
	}

	// Step grenade up to 180 ticks with 0.88 bounce + enemy HIT_PARTS circle (r=8)
	pos := origin
	grav := w.gravity * game.BULLET_GRAVITY
	bound := f32(polymap.sector_reach * polymap.sector_size - 10)
	explode_pos := pos
	explode_tick := NADE_MAX_SIM_TICKS
	direct_enemy := -1
	direct_is_legs := false

	for t in i32(0) ..< NADE_MAX_SIM_TICKS {
		if abs(pos.x) > bound || abs(pos.y) > bound {
			return 0, false
		}
		next_p := pos + vel
		total_t := delay_ticks + t

		// Check direct hit on enemies (r = 8 on legs/chest)
		hit_e := false
		for ei in 0 ..< game.MAX_PLAYERS {
			if !b.threat.enemies[ei].active do continue
			e := &w.soldiers[ei]
			if e.vitals.cease_fire > total_t do continue
			ep := e.body.pos + e.body.velocity * f32(min(total_t, i32(35)))
			// Check legs first (167 instant kill!)
			legs_p := ep + Vec2{-2.0, -3.0}
			if seg_circle_hit(pos, next_p, legs_p, 8.0) {
				explode_pos = legs_p
				explode_tick = t
				direct_enemy = ei
				direct_is_legs = true
				hit_e = true
				break
			}
			chest_p := ep + Vec2{-2.0, -10.0}
			if seg_circle_hit(pos, next_p, chest_p, 8.0) {
				explode_pos = chest_p
				explode_tick = t
				direct_enemy = ei
				direct_is_legs = false
				hit_e = true
				break
			}
		}
		if hit_e do break

		// Map polygon bounce (GRENADE_SURFACE_COEFFICIENT = 0.88)
		steps := max(int(max(abs(vel.x), abs(vel.y)) / 3.0), 1)
		step := vel * (1.0 / f32(steps))
		bounced := false
		for k in 0 ..< steps {
			probe := pos + step * f32(k)
			for idx in res.polygons_near(polymap, probe) {
				poly := &polymap.polygons[idx]
				if !bullet_poly_solid(poly.type, me.team) do continue
				if res.point_in_polygon_edges(probe, poly) {
					normal, dist, _ := res.closest_edge(poly, pos)
					pos = probe
					vel = (vel - utils.normalize(normal) * dist) * game.GRENADE_SURFACE_COEFFICIENT
					bounced = true
					break
				}
			}
			if bounced do break
		}

		// Collider detonation (after 2 ticks)
		if t > 2 {
			hit_col := false
			for col in polymap.colliders {
				if !col.active do continue
				if p, ok := utils.line_circle_collision(pos, pos + vel, col.pos, col.radius / 1.7); ok {
					explode_pos = p
					explode_tick = t
					hit_col = true
					break
				}
			}
			if hit_col do break
		}

		if t + 1 == NADE_MAX_SIM_TICKS {
			explode_pos = pos
			explode_tick = t
			break
		}

		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}

	total_exp_t := delay_ticks + explode_tick

	// Strict Friendly Veto: reject any throw whose blast comes within 95 px of me or any alive teammate
	safe_r2 := NADE_FRIENDLY_SAFE_RADIUS * NADE_FRIENDLY_SAFE_RADIUS
	for k in i32(0) ..< b.my_count {
		fid := b.my_slots[k]
		fs := &w.soldiers[fid]
		if !fs.active || fs.vitals.dead do continue
		fp := fs.body.pos + fs.body.velocity * f32(min(total_exp_t, i32(30))) + Vec2{0, -9.0}
		d := explode_pos - fp
		if d.x * d.x + d.y * d.y < safe_r2 {
			return 0, false
		}
	}

	// Score expected enemy blast damage
	blast_r2 := game.FRAG_EXPLOSION_RADIUS * game.FRAG_EXPLOSION_RADIUS
	total_dmg: f32 = 0.0
	ours := lib.flag_of(w, b.team)

	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > total_exp_t do continue
		ep := e.body.pos + e.body.velocity * f32(min(total_exp_t, i32(35))) + Vec2{0, -9.0}
		d := explode_pos - ep
		d2 := d.x * d.x + d.y * d.y
		if d2 >= blast_r2 do continue

		dist := math.sqrt(d2)
		mod: f32 = 0.63
		if ei == direct_enemy {
			mod = 1.0 if direct_is_legs else 0.63
			dist = 8.0
		}
		dmg := (1.0 / (dist + 1.0)) * frag.damage * mod
		// Discount slightly for longer fuse times (enemies can dodge)
		time_factor := clamp(1.15 - f32(total_exp_t) * 0.0045, 0.45, 1.0)
		if holder, held := ours.holder.?; held && int(holder) == ei {
			time_factor *= 1.5
		}
		total_dmg += min(dmg, e.vitals.health + 20.0) * time_factor
	}

	return total_dmg, true
}
