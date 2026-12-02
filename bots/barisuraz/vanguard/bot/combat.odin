package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

// -----------------------------------------------------------------------------
// Combat State (zero package-scope mutable globals; all state lives in Bots)
// -----------------------------------------------------------------------------

ENEMY_HIST_LEN :: 8
PRED_HYPOTHESES :: 6
PRED_MAX_TICKS :: 60
HYP_EMA_INIT :: [PRED_HYPOTHESES]f32{3.5, 1.2, 1.0, 1.0, 0.8, 0.9}

Enemy_Sample :: struct {
	valid:     bool,
	pos:       Vec2,
	vel:       Vec2,
	buttons:   game.Buttons,
	on_ground: bool,
	stance:    game.Stance,
	legs_id:   res.Animation_Id,
	direction: i8,
}

Enemy_Tracker :: struct {
	samples:    [ENEMY_HIST_LEN]Enemy_Sample,
	head:       i32,
	count:      i32,
	last_life:  u8,
	last_fire:  u32,
	shot_count: u32,
}

Nade_Slot_State :: struct {
	last_scan_tick: u32,
	target_frame:   i32,
	planned_dir:    Vec2,
	planned_score:  f32,
	target_slot:    i32,
}

Combat_State :: struct {
	incoming_damage: [game.MAX_PLAYERS]f32, // damage from bullets already in flight toward slot
	claimed_damage:  [game.MAX_PLAYERS]f32, // damage fired/claimed earlier this tick by teammates

	hyp_ema:         [game.MAX_PLAYERS][PRED_HYPOTHESES]f32,
	prev_pred:       [game.MAX_PLAYERS][PRED_HYPOTHESES]Vec2,
	prev_pred_tick:  [game.MAX_PLAYERS]u32,
	prev_pred_life:  [game.MAX_PLAYERS]u8,
	prev_pred_valid: [game.MAX_PLAYERS]bool,

	sim:       lib.Sim,
	rng:       Bot_Rng,
	trackers:  [game.MAX_PLAYERS]Enemy_Tracker,
	nade:      [game.MAX_PLAYERS]Nade_Slot_State,
	last_tick: u32,
}

// Lightweight kinematic trajectory for one enemy hypothesis.
Pred_Traj :: struct {
	weight: f32,
	pos:    [PRED_MAX_TICKS]Vec2, // body.pos at tick t (0 = after this tick's soldier_update)
	vel:    [PRED_MAX_TICKS]Vec2,
	chest:  [PRED_MAX_TICKS]Vec2, // approx center of mass for fast hit checks
	crouch: [PRED_MAX_TICKS]bool,
	prone:  [PRED_MAX_TICKS]bool,
	ticks:  i32,
}

// -----------------------------------------------------------------------------
// Lifecycle & Event Hooks
// -----------------------------------------------------------------------------

combat_init :: proc(b: ^Bots, seed: u64) {
	b.combat = {}
	lib.sim_init(&b.combat.sim)
	rng_seed(&b.combat.rng, seed ~ 0xC0B47A1D5EED1234)
	for i in 0 ..< game.MAX_PLAYERS {
		b.combat.nade[i].target_slot = -1
		b.combat.hyp_ema[i] = HYP_EMA_INIT
	}
}

combat_new_round :: proc(b: ^Bots, g: ^game.Game) {
	saved_rng := b.combat.rng
	saved_sim := b.combat.sim
	b.combat = {}
	b.combat.rng = saved_rng
	b.combat.sim = saved_sim
	for i in 0 ..< game.MAX_PLAYERS {
		b.combat.nade[i].target_slot = -1
		b.combat.hyp_ema[i] = HYP_EMA_INIT
	}
	_ = g
}

combat_hear :: proc(b: ^Bots, g: ^game.Game, hard_stop_fuel: i64) {
	if lib.instructions_left() <= hard_stop_fuel do return
	events := g.output.events.data[:g.output.events.len]
	for &ev in events {
		#partial switch e in ev {
		case game.Fired:
			idx := int(e.soldier)
			if idx >= 0 && idx < game.MAX_PLAYERS {
				b.combat.trackers[idx].last_fire = g.world.tick
			}
		}
	}
}

// -----------------------------------------------------------------------------
// Per-Tick Threat & Incoming Damage Analysis
// -----------------------------------------------------------------------------

combat_begin_tick :: proc(b: ^Bots, g: ^game.Game, hard_stop_fuel: i64) {
	b.combat.incoming_damage = {}
	b.combat.claimed_damage = {}
	b.combat.last_tick = g.world.tick
	b.threat.hazard_count = 0
	b.threat.enemies = {}

	w := &g.world

	// 1. Update enemy trackers and populate Threat_Map.enemies
	for i in 0 ..< game.MAX_PLAYERS {
		s := &w.soldiers[i]
		if !s.active || s.team == .Spectator do continue
		if s.team == b.team do continue

		tr := &b.combat.trackers[i]
		if s.vitals.dead {
			tr.count = 0
			tr.head = 0
			b.combat.prev_pred_valid[i] = false
			continue
		}
		if tr.last_life != s.vitals.life {
			tr.count = 0
			tr.head = 0
			tr.last_life = s.vitals.life
			b.combat.prev_pred_valid[i] = false
		}

		// Online opponent movement adaptation: score 6-tick-ahead hypothesis forecast against actual pos
		if b.combat.prev_pred_valid[i] && g.world.tick >= b.combat.prev_pred_tick[i] {
			if g.world.tick == b.combat.prev_pred_tick[i] && s.vitals.life == b.combat.prev_pred_life[i] {
				errs: [PRED_HYPOTHESES]f32
				min_err: f32 = 1e9
				for h in 0 ..< PRED_HYPOTHESES {
					e_dist := utils.length(b.combat.prev_pred[i][h] - s.body.pos)
					errs[h] = e_dist
					if e_dist < min_err do min_err = e_dist
				}
				ema := &b.combat.hyp_ema[i]
				for h in 0 ..< PRED_HYPOTHESES {
					target_w := f32(0.5) + f32(4.5) / (1.0 + (errs[h] - min_err) * 0.15)
					ema[h] = clamp(ema[h] * 0.98 + target_w * 0.02, 0.35, 5.0)
				}
			}
			b.combat.prev_pred_valid[i] = false
		}

		tr.samples[tr.head] = Enemy_Sample {
			valid     = true,
			pos       = s.body.pos,
			vel       = s.body.velocity,
			buttons   = s.controls.buttons,
			on_ground = s.body.on_ground || s.body.on_ground_permanent,
			stance    = s.controls.stance,
			legs_id   = s.pose.legs.id,
			direction = s.body.direction,
		}
		tr.head = (tr.head + 1) % ENEMY_HIST_LEN
		if tr.count < ENEMY_HIST_LEN do tr.count += 1
		tr.shot_count = s.arsenal.shot_count

		wpn := s.arsenal.primary.weapon
		reloading := s.arsenal.primary.ammo == 0 || s.pose.body.id == .Reload || s.pose.body.id == .Clip_Out || s.pose.body.id == .Clip_In
		danger := combat_weapon_danger(wpn, reloading, s.vitals.cease_fire, s.arsenal.primary.fire_count)

		b.threat.enemies[i] = Enemy_Sight {
			active       = true,
			slot         = game.Soldier_Id(i),
			pos          = s.body.pos,
			vel          = s.body.velocity,
			weapon       = wpn,
			ammo_est     = s.arsenal.primary.ammo,
			reloading    = reloading,
			cease_fire   = s.vitals.cease_fire,
			health       = s.vitals.health,
			danger_score = danger,
		}
	}

	// 2. Simulate active bullets, rockets, and grenades for hazards & anti-overkill
	if lib.instructions_left() <= hard_stop_fuel do return
	sim_active_projectiles(b, g, hard_stop_fuel)
}

@(private = "file")
combat_weapon_danger :: proc(wpn: res.Weapon, reloading: bool, cease_fire: i32, fire_count: i32) -> f32 {
	if cease_fire > 10 do return 0.15
	base: f32 = 1.0
	#partial switch wpn {
	case .Barrett:
		base = 2.0 if fire_count <= 20 else 0.45
	case .LAW:
		base = 1.9
	case .Minigun:
		base = 1.75
	case .Ruger77:
		base = 1.55
	case .M79:
		base = 1.5
	case .MP5:
		base = 1.35
	case .Desert_Eagles:
		base = 1.3
	case .Spas12:
		base = 1.25
	case .AK74, .Steyr_AUG, .Minimi:
		base = 1.15
	case .USSOCOM:
		base = 0.9
	case .Punch, .Knife:
		base = 0.5
	}
	if reloading do base *= 0.25
	return base
}

@(private = "file")
sim_active_projectiles :: proc(b: ^Bots, g: ^game.Game, hard_stop_fuel: i64) {
	w := &g.world
	polymap := &g.polymap
	grav := w.gravity * game.BULLET_GRAVITY
	bound := f32(polymap.sector_reach * polymap.sector_size - 10)

	for &blt in w.bullets {
		if !blt.active do continue
		if lib.instructions_left() <= hard_stop_fuel do break

		owner_idx := int(blt.owner)
		if owner_idx < 0 || owner_idx >= game.MAX_PLAYERS do continue
		owner_team := w.soldiers[owner_idx].team
		is_ours := owner_team == b.team

		#partial switch blt.style {
		case .Frag_Grenade:
			sim_active_frag(b, g, &blt, owner_team, is_ours, grav, bound)
		case .M79, .LAW:
			sim_active_rocket(b, g, &blt, owner_team, is_ours, grav, bound)
		case .Plain, .Shotgun:
			sim_active_bullet(b, g, &blt, owner_team, is_ours, grav, bound)
		}
	}
}

@(private = "file")
sim_active_frag :: proc(b: ^Bots, g: ^game.Game, blt: ^game.Bullet, owner_team: res.Team, is_ours: bool, grav: f32, bound: f32) {
	w := &g.world
	polymap := &g.polymap
	pos := blt.pos
	vel := blt.velocity
	timeout := min(blt.timeout, i32(180))
	explode_pos := pos
	ticks_left := timeout
	hit_direct_slot := -1

	for t in i32(0) ..< timeout {
		if abs(pos.x) > bound || abs(pos.y) > bound {
			ticks_left = -1
			break
		}

		// Check direct soldier hit (frag radius 8 on chest/legs)
		next_p := pos + vel
		direct_hit := false
		for si in 0 ..< game.MAX_PLAYERS {
			s := &w.soldiers[si]
			if !s.active || s.vitals.dead || s.team == .Spectator || s.vitals.cease_fire >= 0 do continue
			if game.Soldier_Id(si) == blt.owner && (blt.timeout - t) >= game.GRENADE_TIMEOUT - 50 do continue
			// Predict soldier linearly
			sp := s.body.pos + s.body.velocity * f32(t)
			if seg_circle_hit(pos, next_p, sp + {-2.0, -9.0}, 11.0) {
				explode_pos = sp + {-2.0, -9.0}
				ticks_left = t
				hit_direct_slot = si
				direct_hit = true
				break
			}
		}
		if direct_hit do break

		// Map bounce
		vel_len := utils.length(vel)
		steps := max(int(max(abs(vel.x), abs(vel.y)) / 3.0), 1)
		step := vel * (1.0 / f32(steps))
		bounced := false
		for k in 0 ..< steps {
			probe := pos + step * f32(k)
			for idx in res.polygons_near(polymap, probe) {
				poly := &polymap.polygons[idx]
				if !bullet_poly_solid(poly.type, owner_team) do continue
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

		// Collider explosion
		if (blt.timeout - t) < game.GRENADE_TIMEOUT - 2 {
			hit_col := false
			for col in polymap.colliders {
				if !col.active do continue
				if p, ok := utils.line_circle_collision(pos, pos + vel, col.pos, col.radius / 1.7); ok {
					explode_pos = p
					ticks_left = t
					hit_col = true
					break
				}
			}
			if hit_col do break
		}

		if t + 1 == timeout {
			explode_pos = pos
			ticks_left = t
			break
		}

		// Euler fly
		_ = vel_len
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}

	if ticks_left < 0 do return

	frag_dmg := g.resources.weapons[.Frag_Grenade].stats.damage
	// Record hazard for our bots to dodge (enemy frags OR our own self-damaging frags!)
	if b.threat.hazard_count < MAX_HAZARDS {
		b.threat.hazards[b.threat.hazard_count] = Hazard {
			kind         = .Frag_Grenade,
			owner        = blt.owner,
			pos          = blt.pos,
			vel          = blt.velocity,
			explode_pos  = explode_pos,
			ticks_left   = ticks_left,
			blast_radius = game.FRAG_EXPLOSION_RADIUS,
			peak_damage  = frag_dmg / 9.0,
		}
		b.threat.hazard_count += 1
	}

	// Anti-overkill: credit expected damage to enemies if this is our team's frag
	if is_ours {
		r2 := game.FRAG_EXPLOSION_RADIUS * game.FRAG_EXPLOSION_RADIUS
		for ei in 0 ..< game.MAX_PLAYERS {
			e := &w.soldiers[ei]
			if !e.active || e.vitals.dead || e.team == b.team || e.team == .Spectator || e.vitals.cease_fire >= 0 do continue
			ep := e.body.pos + e.body.velocity * f32(ticks_left) + {0, -9.0}
			d := explode_pos - ep
			d2 := d.x * d.x + d.y * d.y
			if d2 < r2 {
				dist := math.sqrt(d2)
				mod: f32 = 0.85 if ei == hit_direct_slot else 0.63
				dmg := (1.0 / (dist + 1.0)) * frag_dmg * mod
				b.combat.incoming_damage[ei] += dmg * 0.75
			}
		}
	}
}

@(private = "file")
sim_active_rocket :: proc(b: ^Bots, g: ^game.Game, blt: ^game.Bullet, owner_team: res.Team, is_ours: bool, grav: f32, bound: f32) {
	w := &g.world
	polymap := &g.polymap
	pos := blt.pos
	vel := blt.velocity
	max_t := min(blt.timeout, i32(45))
	explode_pos := pos
	ticks_left := max_t

	for t in i32(0) ..< max_t {
		if abs(pos.x) > bound || abs(pos.y) > bound {
			ticks_left = -1
			break
		}
		next_p := pos + vel

		// Check map ray
		if hit, blocked := res.ray_cast(polymap, pos, next_p, utils.length(vel) + 1.0, res.Ray_Filter{bullet = true, team = owner_team}); blocked {
			explode_pos = hit.point
			ticks_left = t
			break
		}

		// Check colliders
		hit_col := false
		for col in polymap.colliders {
			if !col.active do continue
			if p, ok := utils.line_circle_collision(pos, next_p, col.pos, col.radius / 1.7); ok {
				explode_pos = p
				ticks_left = t
				hit_col = true
				break
			}
		}
		if hit_col do break

		// Check soldiers
		hit_s := false
		for si in 0 ..< game.MAX_PLAYERS {
			s := &w.soldiers[si]
			if !s.active || s.vitals.dead || s.team == .Spectator || s.vitals.cease_fire >= 0 do continue
			if game.Soldier_Id(si) == blt.owner && t < 3 do continue
			sp := s.body.pos + s.body.velocity * f32(t) + {-2.0, -9.0}
			if seg_circle_hit(pos, next_p, sp, 10.0) {
				explode_pos = sp
				ticks_left = t
				hit_s = true
				break
			}
		}
		if hit_s do break

		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}

	if ticks_left < 0 do return

	if !is_ours && b.threat.hazard_count < MAX_HAZARDS {
		b.threat.hazards[b.threat.hazard_count] = Hazard {
			kind         = .Rocket_M79,
			owner        = blt.owner,
			pos          = blt.pos,
			vel          = blt.velocity,
			explode_pos  = explode_pos,
			ticks_left   = ticks_left,
			blast_radius = game.M79_EXPLOSION_RADIUS,
			peak_damage  = 160.0,
		}
		b.threat.hazard_count += 1
	}

	if is_ours {
		r2 := game.M79_EXPLOSION_RADIUS * game.M79_EXPLOSION_RADIUS
		m79_dmg := g.resources.weapons[.M79].stats.damage
		for ei in 0 ..< game.MAX_PLAYERS {
			e := &w.soldiers[ei]
			if !e.active || e.vitals.dead || e.team == b.team || e.team == .Spectator || e.vitals.cease_fire >= 0 do continue
			ep := e.body.pos + e.body.velocity * f32(ticks_left) + {0, -9.0}
			d := explode_pos - ep
			d2 := d.x * d.x + d.y * d.y
			if d2 < r2 {
				dist := math.sqrt(d2)
				dmg := (1.0 / (dist + 1.0)) * m79_dmg
				b.combat.incoming_damage[ei] += min(dmg, 160.0) * 0.8
			}
		}
	}
}

@(private = "file")
sim_active_bullet :: proc(b: ^Bots, g: ^game.Game, blt: ^game.Bullet, owner_team: res.Team, is_ours: bool, grav: f32, bound: f32) {
	w := &g.world
	spd := utils.length(blt.velocity)
	if spd < 2.0 do return

	if !is_ours {
		// Record fast enemy bullet hazard if it points toward any alive friendly within 24 ticks
		if b.threat.hazard_count < MAX_HAZARDS {
			end_p := blt.pos + blt.velocity * 24.0
			threatens := false
			for k in i32(0) ..< b.my_count {
				fs := &w.soldiers[b.my_slots[k]]
				if !fs.active || fs.vitals.dead do continue
				if seg_circle_hit(blt.pos, end_p, fs.body.pos + {0, -9.0}, 32.0) {
					threatens = true
					break
				}
			}
			if threatens {
				b.threat.hazards[b.threat.hazard_count] = Hazard {
					kind         = .Fast_Bullet,
					owner        = blt.owner,
					pos          = blt.pos,
					vel          = blt.velocity,
					explode_pos  = end_p,
					ticks_left   = 24,
					blast_radius = 18.0,
					peak_damage  = spd * blt.damage,
				}
				b.threat.hazard_count += 1
			}
		}
		return
	}

	// Our team's bullet: check if it will hit an enemy within 22 ticks for anti-overkill
	pos := blt.pos
	vel := blt.velocity
	max_t := min(blt.timeout, i32(22))
	stats := &g.resources.weapons[blt.weapon].stats

	for t in i32(0) ..< max_t {
		if abs(pos.x) > bound || abs(pos.y) > bound do break
		next_p := pos + vel
		for ei in 0 ..< game.MAX_PLAYERS {
			e := &w.soldiers[ei]
			if !e.active || e.vitals.dead || e.team == b.team || e.team == .Spectator || e.vitals.cease_fire >= 0 do continue
			if last, has := blt.last_hit.?; has && int(last) == ei do continue
			ep := e.body.pos + e.body.velocity * f32(t) + {-2.0, -9.0}
			if seg_circle_hit(pos, next_p, ep, 9.5) {
				// Quick wall check before crediting
				if _, blocked := res.ray_cast(&g.polymap, blt.pos, ep, utils.length(ep - blt.pos) + 1.0, res.Ray_Filter{bullet = true, team = owner_team}); !blocked {
					dmg := utils.length(vel) * blt.damage * stats.chest_modifier
					dist_flown := utils.length(pos - blt.fired_from)
					if blt.weapon != .Barrett && blt.weapon != .M79 && blt.weapon != .LAW {
						if dist_flown > 900 && blt.degrade_count < 2 {
							dmg *= 0.25
						} else if dist_flown > 500 && blt.degrade_count < 1 {
							dmg *= 0.5
						}
					}
					b.combat.incoming_damage[ei] += dmg * 0.85
				}
				return
			}
		}
		vel.y += grav
		pos += vel
		vel *= game.BULLET_DAMPING
	}
}

// -----------------------------------------------------------------------------
// Pre-Positioning Hint (Runs BEFORE nav_plan_move!)
// -----------------------------------------------------------------------------

combat_pre_positioning :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order) -> Position_Hint {
	hint: Position_Hint
	w := &g.world
	me := &w.soldiers[slot]
	if !me.active || me.vitals.dead do return hint

	my_chest := lib.chest(me)
	wpn := me.arsenal.primary.weapon
	sec := me.arsenal.secondary.weapon

	max_range: f32 = 950.0
	#partial switch wpn {
	case .Spas12:
		max_range = 360.0
	case .MP5, .Desert_Eagles, .USSOCOM:
		max_range = 760.0
	case .Ruger77, .Barrett:
		max_range = 1250.0
	case .M79:
		max_range = 720.0
	}

	// Find closest visible / threatening enemy
	best_enemy := -1
	best_dist: f32 = 1e9
	nearest_melee_dist: f32 = 1e9
	nearest_melee_pos: Vec2
	has_los := false

	for i in 0 ..< game.MAX_PLAYERS {
		es := &b.threat.enemies[i]
		if !es.active do continue
		e := &w.soldiers[i]
		d := utils.length(e.body.pos - me.body.pos)
		if d < nearest_melee_dist {
			nearest_melee_dist = d
			nearest_melee_pos = e.body.pos
		}
		if d > max_range do continue
		ec := lib.chest(e)
		_, blocked := res.ray_cast(&g.polymap, my_chest, ec, d + 2.0, res.Ray_Filter{bullet = true, team = me.team})
		if !blocked && d < best_dist {
			best_dist = d
			best_enemy = i
			has_los = true
		} else if !has_los && d < best_dist {
			best_dist = d
			best_enemy = i
		}
	}

	if best_enemy < 0 do return hint

	target := &w.soldiers[best_enemy]
	hint.active = true
	hint.anchor_pos = target.body.pos

	// 0. Pin nav_plan aim ONLY on the exact firing tick (fire_count == 0) for non-carriers!
	// Unlocks full-speed 260+ px/s backflips during Deagles' 18t cooldown between shots!
	ready_to_shoot := me.arsenal.primary.fire_count == 0 || (g.resources.weapons[wpn].stats.start_up_time > 0 && me.arsenal.primary.startup_count <= 4)
	if !order.carrying_flag && has_los && best_dist < 460.0 && me.vitals.cease_fire < 2 && me.arsenal.primary.ammo > 0 && target.vitals.cease_fire <= 2 && ready_to_shoot {
		spd := max(g.resources.weapons[wpn].stats.speed, 18.0)
		lead := clamp(best_dist / spd, 0.0, 28.0)
		hint.combat_aim_active = true
		hint.combat_aim = lib.chest(target) + target.body.velocity * lead
	}

	// 1. Evade standing rifle-butt if enemy is very close and we aren't executing them
	if nearest_melee_dist < 30.0 && me.vitals.cease_fire < 0 {
		hint.evade_melee = true
		hint.evade_melee_pos = nearest_melee_pos
	}

	// 2. LAW grounded crouch requirement (ONLY when LAW is already in hand!)
	if wpn == .LAW && me.arsenal.primary.ammo > 0 && has_los && best_dist < 580 && best_dist >= 165.0 {
		hint.must_ground_crouch = true
		hint.ideal_dist = 320.0
		hint.weight = 0.10 if order.hold_ground else 0.0
		return hint
	}

	// 3. Cover request ONLY when holding ground + reloading + low HP
	reloading := me.arsenal.primary.ammo == 0 && !(sec == .USSOCOM && me.arsenal.secondary.ammo > 0)
	low_hp := me.vitals.health < 45.0 && has_los && best_dist < 550.0
	if order.hold_ground && reloading && low_hp {
		hint.want_cover = true
		hint.weight = 0.10
		hint.ideal_dist = 450.0
		return hint
	}

	// 4. Mid-range crouch duel ONLY when holding ground
	if order.hold_ground && has_los && best_dist >= 90.0 && best_dist <= 340.0 && me.body.on_ground {
		hint.crouch_duel = true
	}

	// 5. Ideal weapon engagement range (0 weight unless holding ground!)
	hint.weight = 0.10 if order.hold_ground else 0.0
	#partial switch wpn {
	case .Spas12:
		hint.ideal_dist = 130.0
	case .MP5, .Desert_Eagles, .USSOCOM:
		hint.ideal_dist = 250.0
	case .AK74, .Steyr_AUG, .Minimi, .Minigun:
		hint.ideal_dist = 310.0
	case .Ruger77:
		hint.ideal_dist = 420.0
	case .Barrett:
		hint.ideal_dist = 560.0
	case:
		hint.ideal_dist = 260.0
	}

	return hint
}

// -----------------------------------------------------------------------------
// Main Combat Decision (Spread-Cancelled Ballistics + Weapon Mastery + Grenades)
// -----------------------------------------------------------------------------

combat_decide_action :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Tactical_Order,
	move: ^Move_Plan,
) -> game.Command {
	w := &g.world
	me := &w.soldiers[slot]
	if !me.active || me.vitals.dead {
		return game.Command{buttons = {}, aim = me.body.pos}
	}

	buttons := move.buttons
	// Default pre-aim in movement/facing direction
	face_dir: f32 = f32(me.body.direction)
	if abs(move.next_vel.x) > 0.3 {
		face_dir = 1.0 if move.next_vel.x > 0 else -1.0
	}
	default_aim := move.next_pos + Vec2{face_dir * 300.0, -10.0} - move.next_vel

	// 1. Tactical Flag_Throw relay (highest priority when requested by strategy)
	if order.want_flag_throw && !is_rolling(&me.pose.body) && me.carrying.held != nil {
		buttons -= {.Fire, .Throw, .Change, .Reload}
		buttons += {.Flag_Throw}
		aim := order.flag_throw_aim - move.next_vel
		return game.Command{buttons = buttons, aim = aim}
	}

	// 2. Respect strict backflip / Roll_Back aim-lock (cannot fire during Roll_Back anyway!)
	if move.aim_lock_strict {
		buttons -= {.Fire, .Throw, .Change, .Reload}
		return game.Command{buttons = buttons, aim = move.locked_aim}
	}

	// 3. If currently winding up a grenade throw, let grenade_decide manage release/hold
	if me.pose.body.id == .Throw {
		if ov, g_btn, g_aim := grenade_decide(b, g, slot, order, move, buttons, default_aim); ov {
			return game.Command{buttons = g_btn, aim = g_aim}
		}
	}

	// 4. Rifle-butt execution & immunity (soldier_combat.odin:86-91)
	wpn := me.arsenal.primary.weapon
	sec := me.arsenal.secondary.weapon
	melee_enemy := -1
	melee_dist: f32 = 1e9
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		d := utils.length(move.next_pos - e.body.pos)
		if d < melee_dist {
			melee_dist = d
			melee_enemy = i
		}
	}
	if melee_enemy >= 0 && melee_dist < 18.0 {
		e := &w.soldiers[melee_enemy]
		can_butt := me.controls.stance == .Stand &&
			e.controls.stance == .Stand &&
			me.vitals.cease_fire < 0 &&
			e.vitals.cease_fire < 0 &&
			wpn != .Punch && wpn != .Knife && wpn != .Chainsaw
		if melee_dist < game.MELEE_DISTANCE && can_butt && e.vitals.health <= 150.0 {
			aim := e.body.pos + {0, -9.0} - move.next_vel
			return game.Command{buttons = buttons + {.Fire}, aim = aim}
		}
		// Otherwise crouch to become 100% immune to enemy's standing rifle-butt!
		if e.controls.stance == .Stand && e.vitals.cease_fire < 0 && !order.carrying_flag {
			buttons += {.Crouch}
		}
	}

	// 5. Weapon switching logic (LAW stow/pull, USSOCOM fast finish, swap back to primary)
	if !is_rolling(&me.pose.body) && me.pose.body.id != .Change {
		// 5a. If holding LAW with 0 ammo, immediately stow it back to primary!
		if wpn == .LAW && me.arsenal.primary.ammo == 0 {
			return game.Command{buttons = buttons + {.Change}, aim = move.locked_aim if move.aim_lock else default_aim}
		}

		// 5b. If holding USSOCOM (secondary) and real primary has ammo & not in immediate close duel, switch back
		if wpn == .USSOCOM && game.weapon_is_primary(sec) {
			if me.arsenal.primary.ammo == 0 || (me.arsenal.secondary.ammo > 0 && melee_dist > 260.0) {
				return game.Command{buttons = buttons + {.Change}, aim = move.locked_aim if move.aim_lock else default_aim}
			}
		}

		// 5c. If primary is empty and USSOCOM is ready with close enemy in LOS -> fast 39t swap!
		if me.arsenal.primary.ammo == 0 && sec == .USSOCOM && me.arsenal.secondary.ammo > 0 {
			if has_close_los_enemy(b, g, me, move.next_pos, 420.0) {
				return game.Command{buttons = buttons + {.Change}, aim = move.locked_aim if move.aim_lock else default_aim}
			}
		}

		// 5d. Pull LAW from secondary when grounded and high-value target is in rocket range
		if sec == .LAW && me.arsenal.secondary.ammo > 0 && wpn != .LAW && (me.body.on_ground || me.body.on_ground_permanent || me.body.on_ground_for_law) {
			if has_law_opportunity(b, g, me, move.next_pos) {
				return game.Command{buttons = buttons + {.Change}, aim = move.locked_aim if move.aim_lock else default_aim}
			}
		}
	}

	// 6. LAW crouch & fire handling when holding LAW
	if wpn == .LAW && me.arsenal.primary.ammo > 0 {
		if law_ok, law_btn, law_aim := solve_law_shot(b, g, slot, order, move, buttons); law_ok {
			return game.Command{buttons = law_btn, aim = law_aim}
		}
		// If LAW has no good shot and an enemy is dangerously close, swap back to primary
		if melee_dist < 160.0 && game.weapon_is_primary(sec) && me.pose.body.id != .Change {
			return game.Command{buttons = buttons + {.Change}, aim = default_aim}
		}
	}

	// 7. Spread-cancelled 6-hypothesis ballistic gun solver
	best_slot := -1
	best_score: f32 = 0.0
	best_aim := default_aim
	best_dmg: f32 = 0.0
	any_enemy_in_650 := false

	info := &g.resources.weapons[wpn]
	can_shoot_now := me.vitals.cease_fire < 0 &&
		me.arsenal.primary.ammo > 0 &&
		me.pose.body.id != .Change &&
		me.pose.body.id != .Melee &&
		!is_rolling(&me.pose.body) &&
		wpn != .LAW && wpn != .Punch && wpn != .Knife

	// Check if any enemy is within 650 px LOS (manual reload discipline) or 560 px active duel LOS (semi-auto cooldown guard)
	any_enemy_los_560 := false
	my_chest := move.next_pos + {0, -9.0}
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		d := utils.length(e.body.pos - move.next_pos)
		if d < 650.0 {
			if _, blocked := res.ray_cast(&g.polymap, my_chest, lib.chest(e), d + 2.0, res.Ray_Filter{bullet = true, team = me.team}); !blocked {
				any_enemy_in_650 = true
				if d < 560.0 && e.vitals.cease_fire <= 5 {
					any_enemy_los_560 = true
					break
				}
			}
		}
	}

	semi_cooldown := info.semi_auto && me.arsenal.primary.fire_count > 2
	if can_shoot_now && !semi_cooldown && lib.instructions_left() > order.hard_stop_fuel + 1_200_000 {
		best_slot, best_score, best_aim, best_dmg = solve_best_gun_shot(b, g, slot, order, move, buttons)
	}

	// 8. Execute gun shot FIRST — never suppress a live gun shot to start a grenade windup!
	if best_slot >= 0 && best_score > 0.0 {
		// Semi-auto trigger discipline: pulse .Fire ONLY when fire_count == 0 && burst_count == 0
		should_fire := true
		if info.semi_auto {
			if me.arsenal.primary.fire_count > 0 || me.arsenal.burst_count > 0 {
				should_fire = false
			}
		}
		// Barrett / Minigun windup: hold Fire when fire_count == 0
		if info.stats.start_up_time > 0 && me.arsenal.primary.startup_count > 0 && me.arsenal.primary.fire_count == 0 && me.arsenal.burst_count == 0 {
			should_fire = true
		}

		if should_fire {
			buttons += {.Fire}
			if me.arsenal.primary.fire_count == 0 && me.arsenal.primary.startup_count == 0 {
				b.combat.claimed_damage[best_slot] += best_dmg * 0.75
			}
		} else {
			buttons -= {.Fire}
		}
		return game.Command{buttons = buttons, aim = best_aim}
	}

	// 9. Check frag grenade solver ONLY when no direct gun shot is taken (indirect / out-of-LOS)
	// Never let semi-auto cooldown fall through to a 36-tick .Throw windup during active LOS duels!
	in_semi_los_duel := semi_cooldown && can_shoot_now && any_enemy_los_560
	if !in_semi_los_duel && me.arsenal.grenades > 0 && me.vitals.cease_fire < 0 && melee_dist > 135.0 {
		if ov, g_btn, g_aim := grenade_decide(b, g, slot, order, move, buttons, default_aim); ov {
			return game.Command{buttons = g_btn, aim = g_aim}
		}
	}

	// 10. Manual reload discipline: never dump ammo near enemies, flag stands, or with 3+ Deagle rounds
	reload_thresh: i32 = 2 if wpn == .Desert_Eagles else info.stats.ammo / 3
	carrier_ok_reload := !order.carrying_flag || (me.arsenal.primary.ammo == 1 && melee_dist > 600.0)
	if !any_enemy_in_650 &&
	   melee_dist > 420.0 &&
	   utils.length(move.next_pos - order.goal_pos) > 220.0 &&
	   carrier_ok_reload &&
	   me.arsenal.primary.ammo > 0 &&
	   me.arsenal.primary.ammo <= reload_thresh &&
	   me.pose.body.id != .Change &&
	   me.pose.body.id != .Throw &&
	   !is_rolling(&me.pose.body) &&
	   wpn != .LAW && wpn != .Punch && wpn != .Knife && wpn != .Chainsaw {
		buttons -= {.Fire}
		buttons += {.Reload}
		return game.Command{buttons = buttons, aim = move.locked_aim if move.aim_lock else default_aim}
	}

	// 11. Keep nav_plan's simulated aim on non-firing/non-throwing ticks (body.direction 100% synced!)
	if move.locked_aim.x != 0 || move.locked_aim.y != 0 {
		return game.Command{buttons = buttons, aim = move.locked_aim}
	}
	return game.Command{buttons = buttons, aim = default_aim}
}

// -----------------------------------------------------------------------------
// Exact Spread, Movement Inaccuracy & Bink Cancellation
// -----------------------------------------------------------------------------

@(private = "file")
shot_random :: proc(key, index: u32) -> f32 {
	x := key * 2654435761 + index * 40503
	x ~= x >> 16
	x *= 0x7FEB352D
	x ~= x >> 15
	x *= 0x846CA68B
	x ~= x >> 16
	return f32(x >> 8) / f32(1 << 24) * 2.0 - 1.0
}

@(private = "file")
shot_key :: proc(id: game.Soldier_Id, count: u32) -> u32 {
	return (u32(id) + 1) << 16 | (count & 0xFFFF)
}

@(private = "file")
spread_offset :: proc(key: u32, bullet_idx: int, amount: f32) -> Vec2 {
	return Vec2 {
		shot_random(key, 2 + 2 * u32(bullet_idx)) * amount,
		shot_random(key, 3 + 2 * u32(bullet_idx)) * amount,
	}
}

// Replicates game.movement_inaccuracy using THIS tick's buttons (since jets_control
// runs before combat_control, and controls.buttons is updated before soldier_control).
@(private = "file")
predict_movement_inaccuracy :: proc(g: ^game.Game, me: ^game.Soldier, buttons: game.Buttons) -> f32 {
	accuracy := g.resources.weapons[me.arsenal.primary.weapon].stats.movement_accuracy
	if accuracy <= 0 do return 0

	legs := me.pose.legs
	#partial switch legs.id {
	case .Jump, .Jump_Side, .Run, .Run_Back, .Roll, .Roll_Back:
		return accuracy * 7.0
	}
	if .Jet in buttons && me.body.jet_fuel > 0 do return accuracy * 7.0

	lying_or_crouched :=
		legs.id == .Prone || legs.id == .Prone_Move || legs.id == .Crouch || legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back
	if (!me.body.on_ground_permanent && !lying_or_crouched) || legs.id == .Get_Up ||
	   (legs.id == .Prone && legs.frame < g.resources.animations[.Prone].frame_count) {
		return accuracy * 3.0
	}
	return 0
}

// Replicates soldier_combat.odin:321-335 bit-for-bit to compute next shot's exact `deviation`.
@(private = "file")
predict_shot_deviation :: proc(g: ^game.Game, slot: game.Soldier_Id, me: ^game.Soldier, buttons: game.Buttons) -> Vec2 {
	wpn := me.arsenal.primary.weapon
	info := &g.resources.weapons[wpn]
	stats := &info.stats

	// hit_spray is decremented by 1 at soldier.odin:246 BEFORE combat_control!
	hit_spray_now := max(i32(0), i32(me.aim.hit_spray) - 1)
	inaccuracy := f32(hit_spray_now) * 0.01 + predict_movement_inaccuracy(g, me, buttons)

	if wpn != .Desert_Eagles && wpn != .Spas12 && info.bullet_style != .Shotgun && stats.bullet_spread > 0 {
		legs := me.pose.legs
		if legs.id == .Prone_Move || (legs.id == .Prone && legs.frame > 23) {
			inaccuracy += stats.bullet_spread / 1.625
		} else if legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back || (legs.id == .Crouch && legs.frame > 13) {
			inaccuracy += stats.bullet_spread / 1.3
		} else {
			inaccuracy += stats.bullet_spread
		}
	}

	inaccuracy = min(inaccuracy * 0.25, game.MAX_INACCURACY)
	max_dev := game.MAX_INACCURACY * math.sin(inaccuracy / game.MAX_INACCURACY * (game.PI / 2.0))
	key := shot_key(slot, me.arsenal.shot_count)
	return Vec2 {
		shot_random(key, 0) * max_dev,
		shot_random(key, 1) * max_dev,
	}
}

// Closed-form spread inversion: given desired unit direction `u` and deterministic `dev`,
// returns unit aim direction `a` such that `normalize(a + dev) == u`.
@(private = "file")
invert_spread_dir :: proc(u, dev: Vec2) -> Vec2 {
	ud := u.x * dev.x + u.y * dev.y
	d2 := dev.x * dev.x + dev.y * dev.y
	disc := ud * ud + 1.0 - d2
	if disc <= 1e-6 {
		return utils.normalize(u - dev)
	}
	alpha := ud + math.sqrt(disc)
	return utils.normalize(u * alpha - dev)
}

// Given desired bullet velocity `v_want`, returns the exact world `cmd.aim` that produces it
// after inherited velocity, deterministic spread/bink cancellation, and soldier.odin:252 rounding.
@(private = "file")
aim_for_velocity :: proc(
	g: ^game.Game,
	slot: game.Soldier_Id,
	me: ^game.Soldier,
	hand: Vec2,
	next_vel: Vec2,
	buttons: game.Buttons,
	v_want: Vec2,
	target_dist: f32,
) -> (aim_world: Vec2, actual_v0: Vec2) {
	wpn := me.arsenal.primary.weapon
	stats := &g.resources.weapons[wpn].stats

	v_target := v_want
	// Desert Eagles deterministic spread compensation
	if wpn == .Desert_Eagles {
		skey := shot_key(slot, me.arsenal.shot_count + 1)
		s0 := spread_offset(skey, 0, stats.bullet_spread)
		s1 := spread_offset(skey, 1, stats.bullet_spread)
		if target_dist >= 360.0 {
			v_target -= s0
		} else {
			v_target -= (s0 + s1) * 0.5
		}
	}

	u_raw := (v_target - next_vel * stats.inherited_velocity) / max(stats.speed, 1.0)
	u := utils.normalize(u_raw)
	if u.x == 0 && u.y == 0 do u = {f32(me.body.direction), 0}

	dev := predict_shot_deviation(g, slot, me, buttons)
	a := invert_spread_dir(u, dev)
	actual_v0 = utils.normalize(a + dev) * stats.speed + next_vel * stats.inherited_velocity
	// Exact post-integration aim rounding compensation (soldier.odin:252-255)
	aim_world = hand + a * 3000.0 - next_vel
	return
}

// -----------------------------------------------------------------------------
// 6-Hypothesis Enemy Trajectory Predictor & Curved Ballistic Solver
// -----------------------------------------------------------------------------

@(private = "file")
solve_best_gun_shot :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Tactical_Order,
	move: ^Move_Plan,
	buttons: game.Buttons,
) -> (
	best_slot: int,
	best_score: f32,
	best_aim: Vec2,
	best_dmg: f32,
) {
	best_slot = -1
	w := &g.world
	me := &w.soldiers[slot]
	wpn := me.arsenal.primary.weapon
	info := &g.resources.weapons[wpn]
	stats := &info.stats

	joints := game.soldier_pose(g.resources.animations, me, move.next_pos)
	hand := joints[14]
	grav := w.gravity * game.BULLET_GRAVITY
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, lib.enemy_of(b.team))
	own_base := lib.base_of(g, b.team)

	max_range: f32 = 950.0
	#partial switch wpn {
	case .Spas12:
		max_range = 360.0
	case .MP5, .Desert_Eagles, .USSOCOM:
		max_range = 760.0
	case .Ruger77, .Barrett:
		max_range = 1250.0
	case .M79:
		max_range = 720.0
	}

	hyps: [PRED_HYPOTHESES]Pred_Traj
	centroid_traj: Pred_Traj

	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 2 do continue

		// Anti-overkill check
		rem_hp := e.vitals.health - (b.combat.incoming_damage[ei] + b.combat.claimed_damage[ei])
		if rem_hp <= 1.0 do continue

		dist := utils.length(e.body.pos - move.next_pos)
		if dist > max_range do continue
		if lib.instructions_left() <= order.hard_stop_fuel + 800_000 do break

		// Build 6 hypotheses up to needed flight time (H0 uses exact lib.Sim!)
		est_ticks := clamp(i32(dist / max(stats.speed, 6.0)) + 10, 6, PRED_MAX_TICKS - 1)
		build_enemy_hypotheses(b, g, ei, est_ticks, &hyps)

		// Pose-rotated muzzle hand (fixes up to 14 px arm-flip offset!)
		tmp_me := me^
		tmp_me.controls.aim = hyps[0].chest[min(est_ticks / 2, est_ticks - 1)]
		hand_ei := game.soldier_pose(g.resources.animations, &tmp_me, move.next_pos)[14]

		// Build synthetic ensemble centroid trajectory (weighted mean of hyps[0..5].chest[t])
		centroid_traj.ticks = est_ticks
		total_w: f32 = 0
		for h in 0 ..< PRED_HYPOTHESES do total_w += hyps[h].weight
		inv_w := 1.0 / max(total_w, 1e-5)
		for t in i32(0) ..< est_ticks {
			sum_c: Vec2
			for h in 0 ..< PRED_HYPOTHESES {
				sum_c += hyps[h].chest[t] * hyps[h].weight
			}
			centroid_traj.chest[t] = sum_c * inv_w
		}

		// Evaluate up to 3 candidate aims: H0 (exact sim), centroid (ensemble), and H1 (if fast grounded)
		cands: [3]^Pred_Traj
		cand_count := 2
		cands[0] = &hyps[0]
		cands[1] = &centroid_traj
		if (e.body.on_ground || e.body.on_ground_permanent) && abs(e.body.velocity.x) > 1.5 {
			cands[2] = &hyps[1]
			cand_count = 3
		}

		best_cand_dmg: f32 = 0.0
		best_cand_aim: Vec2
		for ci in 0 ..< cand_count {
			t_hit, v_want, solved := solve_ballistic_intercept(g, me, hand_ei, move.next_vel, stats.speed, stats.inherited_velocity, grav, cands[ci], est_ticks)
			if !solved do continue

			aim_world, actual_v0 := aim_for_velocity(g, slot, me, hand_ei, move.next_vel, buttons, v_want, dist)
			aim_dir := utils.normalize(actual_v0)
			origin := Vec2{hand_ei.x - aim_dir.x * 4.0, hand_ei.y - aim_dir.y * 4.0 - 2.0}
			if _, inside := res.inside_solid(&g.polymap, origin, false); inside do origin.y += 2.5

			exp_dmg := eval_shot_expected_damage(b, g, slot, ei, origin, actual_v0, t_hit, &hyps)
			if exp_dmg > best_cand_dmg {
				best_cand_dmg = exp_dmg
				best_cand_aim = aim_world
			}
		}

		is_enemy_carrier := false
		if holder, held := ours.holder.?; held && int(holder) == ei {
			is_enemy_carrier = true
		}
		min_dmg: f32 = 3.2 if is_enemy_carrier else 5.0
		if best_cand_dmg < min_dmg do continue

		// Priority weighting (sharpened CTF priorities)
		prio: f32 = 1.0
		if is_enemy_carrier {
			prio *= 6.5 // Enemy carrying our flag!
		}
		if ours.found && !ours.home && ours.holder == nil && utils.length(e.body.pos - ours.pos) < 240.0 {
			prio *= 4.0 // Deny enemy re-grabbing our loose dropped flag!
		}
		if theirs.found && !theirs.home && theirs.holder == nil && utils.length(e.body.pos - theirs.pos) < 220.0 {
			prio *= 3.0 // Deny enemy touch-returning their loose dropped flag!
		}
		if utils.length(e.body.pos - own_base) < 350.0 && ours.home {
			prio *= 2.2 // Enemy threatening our home flag!
		}
		if holder, held := theirs.holder.?; held {
			if holder == slot && dist < 350.0 {
				prio *= 1.5 // Immediate threat to us while we carry!
			} else if holder != slot && lib.alive(w, holder) && utils.length(e.body.pos - w.soldiers[holder].body.pos) < 260.0 {
				prio *= 2.5 // Shred chasers off our alive Carrier!
			}
		}
		if theirs.home && order.role == .Breaker && utils.length(e.body.pos - theirs.pos) < 90.0 {
			prio *= 1.8 // Clear enemy pole-blocker/defender on enemy home flag!
		}
		if order.focus_target == i32(ei) {
			prio *= 1.4
		}
		// Prefer targets we can kill quickly
		score := prio * (best_cand_dmg / max(rem_hp, 25.0))
		if best_cand_dmg >= rem_hp do score *= 1.35

		if score > best_score {
			best_score = score
			best_slot = ei
			best_aim = best_cand_aim
			best_dmg = best_cand_dmg
		}
	}

	_ = hand
	return
}

// Predicts 6 hypotheses: H0 uses bit-exact lib.Sim; H1..H5 use calibrated 0.97 ground-friction kinematics.
@(private = "file")
build_enemy_hypotheses :: proc(b: ^Bots, g: ^game.Game, ei: int, max_ticks: i32, out: ^[PRED_HYPOTHESES]Pred_Traj) {
	e := &g.world.soldiers[ei]
	eid := game.Soldier_Id(ei)

	in_roll_back := e.pose.legs.id == .Roll_Back || e.pose.legs.id == .Jump_Side
	on_ground := e.body.on_ground || e.body.on_ground_permanent

	// Online-adapted weights (per-opponent EMA modulated by live stance/animation)
	ema := b.combat.hyp_ema[ei]
	weights := [PRED_HYPOTHESES]f32 {
		ema[0],                                   // H0: Exact lib.Sim Current_Controls
		ema[1],                                   // H1: Release_Stop (instant ground brake)
		ema[2],                                   // H2: Reverse_Dir
		ema[3] * (1.2 if on_ground else 0.4),     // H3: Side_Jump
		ema[4] * (2.5 if in_roll_back else 0.35), // H4: Roll_Back_Continue
		ema[5],                                   // H5: Jet_Burst_Or_Crouch
	}

	// H0: Exact Soldat physics via lib.Sim!
	{
		traj := &out[0]
		traj.weight = weights[0]
		traj.ticks = max_ticks
		lib.sim_load(&b.combat.sim, &g.world, eid)
		b.combat.sim.world.soldiers[eid].remote = true // movement-only (skip weapon firing)
		e_cmd := game.Command {
			buttons = e.controls.buttons - game.ONE_SHOT_BUTTONS,
			aim     = e.controls.aim,
		}
		for t in i32(0) ..< max_ticks {
			lib.sim_step(&b.combat.sim, &g.resources, eid, e_cmd)
			s_sim := &b.combat.sim.world.soldiers[eid]
			pos := s_sim.body.pos
			crouch := s_sim.controls.stance == .Crouch
			prone := s_sim.controls.stance == .Prone
			traj.pos[t] = pos
			traj.vel[t] = s_sim.body.velocity
			chest_y: f32 = -3.5 if prone else (-6.0 if crouch else -10.5)
			traj.chest[t] = pos + Vec2{-2.0, chest_y}
			traj.crouch[t] = crouch
			traj.prone[t] = prone
		}
	}

	cur_dir: f32 = 0
	if .Right in e.controls.buttons && .Left not_in e.controls.buttons {
		cur_dir = 1.0
	} else if .Left in e.controls.buttons && .Right not_in e.controls.buttons {
		cur_dir = -1.0
	} else if abs(e.body.velocity.x) > 0.4 {
		cur_dir = 1.0 if e.body.velocity.x > 0 else -1.0
	}

	// H1..H5: Fast kinematic branches with exact 0.97 ground friction (0.85 crouched, 0.0 stand-stop)
	for h in 1 ..< PRED_HYPOTHESES {
		traj := &out[h]
		traj.weight = weights[h]
		traj.ticks = max_ticks

		pos := e.body.pos
		vel := e.body.velocity + e.body.next_push
		grav := g.world.gravity
		grounded := on_ground
		fuel := e.body.jet_fuel
		crouch := e.controls.stance == .Crouch
		prone := e.controls.stance == .Prone

		for t in i32(0) ..< max_ticks {
			// Integrate first (matches soldier_update order!)
			vel.y += grav
			pos += vel
			vel *= game.SOLDIER_DAMPING

			// Lightweight ground/wall clamp every tick
			grounded = false
			for idx in res.polygons_near(&g.polymap, pos + {0, 2.0}) {
				poly := &g.polymap.polygons[idx]
				if !game.soldier_collides_with(e, poly.type) do continue
				if res.point_in_polygon(pos + {0, 2.0}, poly) {
					n, d, _ := res.closest_edge(poly, pos + {0, 2.0})
					if n.y < -0.35 {
						pos.y -= d
						if vel.y > 0 do vel.y = 0
						grounded = true
					} else {
						pos += n * d
						vel.x *= 0.2
					}
					break
				}
			}

			// Exact Soldat surface friction when grounded!
			if grounded {
				if h == 1 {
					// H1: Release_Stop (STAND_SURFACE_COEFFICIENT = 0)
					vel.x = 0
					vel.y = 0
				} else if crouch {
					vel.x *= 0.85
				} else {
					vel.x *= 0.97
				}
			}

			traj.pos[t] = pos
			traj.vel[t] = vel
			chest_y: f32 = -3.5 if prone else (-6.0 if crouch else -10.5)
			traj.chest[t] = pos + Vec2{-2.0, chest_y}
			traj.crouch[t] = crouch
			traj.prone[t] = prone

			// Apply hypothesis control force for NEXT tick
			switch h {
			case 1: // Release_Stop (handled above when grounded; coast in air)
			case 2: // Reverse_Dir
				rev := -cur_dir if cur_dir != 0 else f32(-e.body.direction)
				if grounded {
					vel.x += rev * game.RUN_SPEED
				} else {
					vel.x += rev * game.FLY_SPEED
				}
			case 3: // Side_Jump
				if t == 1 && grounded {
					vel.y -= 2.9
					vel.x += cur_dir * 1.4
					grounded = false
				} else if !grounded {
					vel.x += cur_dir * game.FLY_SPEED
				}
			case 4: // Roll_Back_Continue
				dir_rb := cur_dir if cur_dir != 0 else (1.0 if vel.x >= 0 else -1.0)
				vel.x += dir_rb * (2.0 * game.FLY_SPEED)
			case 5: // Jet_Burst_Or_Crouch
				if !grounded && fuel > 2 {
					vel.y -= game.JET_SPEED
					fuel -= 1
				} else if grounded {
					crouch = true
					vel.x *= 0.85
				}
			}

			// Clamp velocity
			vel.x = clamp(vel.x, -game.MAX_VELOCITY, game.MAX_VELOCITY)
			vel.y = clamp(vel.y, -game.MAX_VELOCITY, game.MAX_VELOCITY)
		}
	}

	// Record 6-tick-ahead forecast for online hypothesis EMA adaptation
	if !b.combat.prev_pred_valid[ei] && max_ticks >= 6 {
		for h in 0 ..< PRED_HYPOTHESES {
			b.combat.prev_pred[ei][h] = out[h].pos[5]
		}
		b.combat.prev_pred_tick[ei] = g.world.tick + 6
		b.combat.prev_pred_life[ei] = e.vitals.life
		b.combat.prev_pred_valid[ei] = true
	}
}

// Solves curved ballistic launch velocity `v0` so that the bullet hits `traj.chest[T]`
// at tick `T`, using exact geometric series for `0.99` damping and `BULLET_GRAVITY`.
// Note: tick 0 checks segment `origin -> origin + v0` BEFORE first `bullet_fly`.
@(private = "file")
solve_ballistic_intercept :: proc(
	g: ^game.Game,
	me: ^game.Soldier,
	hand: Vec2,
	next_vel: Vec2,
	bullet_speed: f32,
	inherited: f32,
	grav: f32,
	traj: ^Pred_Traj,
	max_ticks: i32,
) -> (
	best_t: i32,
	best_v0: Vec2,
	ok: bool,
) {
	d := f32(game.BULLET_DAMPING)
	s_v: f32 = 0.0
	s_g: f32 = 0.0
	v_pow: f32 = 1.0 // d^k
	g_vel: f32 = 0.0 // accumulated gravity velocity before tick k

	best_err: f32 = 1e9
	_ = g
	_ = me

	for t in i32(0) ..< max_ticks {
		target_p := traj.chest[t]
		// Aim for midpoint of tick t's sweep: pos(t) + 0.5 * vel(t)
		eff_sv := s_v + 0.5 * v_pow
		eff_sg := s_g + 0.5 * g_vel

		// Approximate muzzle origin (4 px behind hand along aim, -2 y)
		approx_dir := utils.normalize(target_p - hand)
		origin := Vec2{hand.x - approx_dir.x * 4.0, hand.y - approx_dir.y * 4.0 - 2.0}

		req_dx := target_p.x - origin.x
		req_dy := target_p.y - origin.y - grav * eff_sg
		if eff_sv > 0.1 {
			v0 := Vec2{req_dx / eff_sv, req_dy / eff_sv}
			// Compare |v0 - next_vel*inherited| against bullet_speed
			rel := v0 - next_vel * inherited
			spd_err := abs(utils.length(rel) - bullet_speed)
			if spd_err < best_err {
				best_err = spd_err
				best_t = t
				best_v0 = v0
				if spd_err < 1.2 {
					ok = true
					break
				}
			}
		}

		// Advance geometric sums for one `bullet_fly` step:
		s_v += v_pow
		g_vel += 1.0
		s_g += g_vel
		v_pow *= d
		g_vel *= d
	}

	if !ok && best_err < max(bullet_speed * 0.22, 3.0) {
		ok = true
	}
	return
}

// Steps the actual curved bullet (or multi-pellet Deagles/Spas) checking walls, colliders,
// friendly body blocks, and expected hit damage across all 6 hypotheses.
@(private = "file")
eval_shot_expected_damage :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	ei: int,
	origin: Vec2,
	v0: Vec2,
	target_t: i32,
	hyps: ^[PRED_HYPOTHESES]Pred_Traj,
) -> f32 {
	w := &g.world
	me := &w.soldiers[slot]
	wpn := me.arsenal.primary.weapon
	info := &g.resources.weapons[wpn]
	stats := &info.stats
	grav := w.gravity * game.BULLET_GRAVITY
	max_t := min(target_t + 4, PRED_MAX_TICKS - 1)

	// Build bullet list (1 for plain, 2 for Deagles, 6 for Spas12)
	b_vels: [6]Vec2
	b_count := 1
	if wpn == .Desert_Eagles {
		skey := shot_key(slot, me.arsenal.shot_count + 1)
		b_vels[0] = v0 + spread_offset(skey, 0, stats.bullet_spread)
		b_vels[1] = v0 + spread_offset(skey, 1, stats.bullet_spread)
		b_count = 2
	} else if info.bullet_style == .Shotgun {
		skey := shot_key(slot, me.arsenal.shot_count + 1)
		b_count = 6
		for k in 0 ..< 6 {
			b_vels[k] = v0 + spread_offset(skey, k, stats.bullet_spread)
		}
	} else {
		b_vels[0] = v0
	}

	total_weight: f32 = 0
	for h in 0 ..< PRED_HYPOTHESES do total_weight += hyps[h].weight
	if total_weight <= 0 do return 0

	total_exp_dmg: f32 = 0

	for bi in 0 ..< b_count {
		pos := origin
		vel := b_vels[bi]
		hyp_hit: [PRED_HYPOTHESES]bool

		for t in i32(0) ..< max_t {
			next_p := pos + vel
			seg_len := utils.length(vel)

			// 1. Check map wall collision along this tick's segment
			if _, blocked := res.ray_cast(&g.polymap, pos, next_p, seg_len + 0.5, res.Ray_Filter{bullet = true, team = me.team}); blocked {
				break
			}

			// 2. Check map colliders (sandbags/invisible cover!)
			hit_col := false
			for col in g.polymap.colliders {
				if !col.active do continue
				if _, ok := utils.line_circle_collision(pos, next_p, col.pos, col.radius / 1.7); ok {
					hit_col = true
					break
				}
			}
			if hit_col do break

			// 3. Check friendly body blocking for ALL t >= 0 (hitting a teammate at t < 8 cuts speed to 0.66x!)
			if t < 8 || seg_len < 23.0 {
				blocked_friend := false
				for k in i32(0) ..< b.my_count {
					fs_id := b.my_slots[k]
					if fs_id == slot do continue
					fs := &w.soldiers[fs_id]
					if !fs.active || fs.vitals.dead do continue
					fp := fs.body.pos + fs.body.velocity * f32(t) + {-2.0, -9.0}
					if seg_circle_hit(pos, next_p, fp, 8.0) {
						blocked_friend = true
						break
					}
				}
				if blocked_friend do break
			}

			// 4. Score hit against each of the 6 enemy hypotheses
			for h in 0 ..< PRED_HYPOTHESES {
				if hyp_hit[h] || t >= hyps[h].ticks do continue
				// Approximate enemy hitbox: chest + head + legs circles (r=7)
				center := hyps[h].chest[t]
				hit_r: f32 = 8.5 if !hyps[h].prone[t] else 7.0
				hit := seg_circle_hit(pos, next_p, center, hit_r)
				if !hit && !hyps[h].prone[t] {
					// Also check head/legs offsets
					hit = seg_circle_hit(pos, next_p, center + {0, -5.0}, 6.5) ||
						seg_circle_hit(pos, next_p, center + {0, 6.0}, 6.5)
				}
				if hit {
					hyp_hit[h] = true
					dmg := seg_len * stats.damage * stats.chest_modifier
					if wpn == .M79 {
						dmg = 155.0
					} else if wpn != .Barrett && wpn != .LAW {
						dist_flown := utils.length(pos - origin)
						if dist_flown > 900 {
							dmg *= 0.25
						} else if dist_flown > 500 {
							dmg *= 0.5
						}
					}
					total_exp_dmg += dmg * (hyps[h].weight / total_weight)
				}
			}

			// Advance bullet
			vel.y += grav
			pos += vel
			vel *= game.BULLET_DAMPING
		}
	}

	_ = ei
	return total_exp_dmg
}

// -----------------------------------------------------------------------------
// LAW Rocket Mastery
// -----------------------------------------------------------------------------

@(private = "file")
law_stance_ok :: proc(s: ^game.Soldier) -> bool {
	legs := s.pose.legs
	#partial switch legs.id {
	case .Crouch:
		return legs.frame > 13
	case .Crouch_Run, .Crouch_Run_Back:
		return true
	case .Prone:
		return legs.frame > 23
	}
	return false
}

@(private = "file")
is_high_value_law_target :: proc(b: ^Bots, g: ^game.Game, ei: int) -> bool {
	w := &g.world
	e := &w.soldiers[ei]
	if e.vitals.cease_fire > 8 do return false
	ours := lib.flag_of(w, b.team)
	if holder, held := ours.holder.?; held && int(holder) == ei do return true
	own_base := lib.base_of(g, b.team)
	enemy_base := lib.base_of(g, lib.enemy_of(b.team))
	if utils.length(e.body.pos - own_base) < 260.0 do return true
	if utils.length(e.body.pos - enemy_base) < 160.0 do return true
	// Also high value if another enemy is clustered within 110 px
	for j in 0 ..< game.MAX_PLAYERS {
		if j == ei || !b.threat.enemies[j].active do continue
		if utils.length(w.soldiers[j].body.pos - e.body.pos) < 110.0 do return true
	}
	return e.vitals.health >= 90.0
}

@(private = "file")
has_law_opportunity :: proc(b: ^Bots, g: ^game.Game, me: ^game.Soldier, my_pos: Vec2) -> bool {
	w := &g.world
	my_chest := my_pos + {0, -9.0}
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		if !is_high_value_law_target(b, g, i) do continue
		e := &w.soldiers[i]
		d := utils.length(e.body.pos - my_pos)
		if d < 120.0 || d > 540.0 do continue
		if _, blocked := res.ray_cast(&g.polymap, my_chest, lib.chest(e), d + 2.0, res.Ray_Filter{bullet = true, team = me.team}); !blocked {
			return true
		}
	}
	return false
}

@(private = "file")
solve_law_shot :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Tactical_Order,
	move: ^Move_Plan,
	base_buttons: game.Buttons,
) -> (
	ok: bool,
	buttons: game.Buttons,
	aim: Vec2,
) {
	w := &g.world
	me := &w.soldiers[slot]
	if me.vitals.cease_fire >= 0 do return false, base_buttons, {}

	grounded := me.body.on_ground || me.body.on_ground_permanent || me.body.on_ground_for_law
	if !grounded do return false, base_buttons, {}

	joints := game.soldier_pose(g.resources.animations, me, move.next_pos)
	hand := joints[14]
	stats := &g.resources.weapons[.LAW].stats
	grav := w.gravity * game.BULLET_GRAVITY
	ours := lib.flag_of(w, b.team)

	best_ei := -1
	best_score: f32 = 0
	best_aim: Vec2

	for ei in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[ei].active do continue
		e := &w.soldiers[ei]
		if e.vitals.cease_fire > 12 do continue
		d := utils.length(e.body.pos - move.next_pos)
		if d < 165.0 || d > 620.0 do continue

		// Predict target position accounting for remaining LAW windup + flight time
		windup := max(i32(0), me.arsenal.primary.startup_count)
		flight := i32(d / stats.speed)
		lead_t := clamp(windup + flight, 1, 32)
		pred_p := e.body.pos + e.body.velocity * f32(lead_t)
		// Aim at feet/ground if enemy is grounded for guaranteed 64r splash + direct hit!
		aim_pt := pred_p + Vec2{0, 0.0 if (e.body.on_ground || e.body.on_ground_permanent) else -8.0}

		// Compute gravity-compensated launch velocity
		origin := hand + Vec2{0, -2.0}
		drop := 0.5 * grav * f32(flight * flight)
		v_dir := utils.normalize(Vec2{aim_pt.x - origin.x, aim_pt.y - drop - origin.y})
		v_want := v_dir * stats.speed
		cand_aim, actual_v0 := aim_for_velocity(g, slot, me, hand, move.next_vel, base_buttons + {.Crouch}, v_want, d)

		// Step curved rocket trajectory tick-by-tick verifying impact distance from self >= 110.0 px!
		r_pos := origin
		r_vel := actual_v0
		safe_rocket := true
		reached_target := false
		for rt in i32(0) ..< min(flight + 6, i32(36)) {
			r_next := r_pos + r_vel
			r_len := utils.length(r_vel)
			if hit, blocked := res.ray_cast(&g.polymap, r_pos, r_next, r_len + 0.5, res.Ray_Filter{bullet = true, team = me.team}); blocked {
				if utils.length(hit.point - move.next_pos) < 110.0 {
					safe_rocket = false
				} else if utils.length(hit.point - aim_pt) <= 68.0 {
					reached_target = true
				}
				break
			}
			col_hit := false
			for col in g.polymap.colliders {
				if !col.active do continue
				if p, hit := utils.line_circle_collision(r_pos, r_next, col.pos, col.radius / 1.7); hit {
					if utils.length(p - move.next_pos) < 110.0 {
						safe_rocket = false
					} else if utils.length(p - aim_pt) <= 68.0 {
						reached_target = true
					}
					col_hit = true
					break
				}
			}
			if col_hit do break
			if seg_circle_hit(r_pos, r_next, aim_pt, 16.0) {
				if utils.length(r_next - move.next_pos) < 110.0 {
					safe_rocket = false
				} else {
					reached_target = true
				}
				break
			}
			r_vel.y += grav
			r_pos += r_vel
			r_vel *= game.BULLET_DAMPING
		}
		if !safe_rocket || !reached_target do continue

		score: f32 = 1.0
		if holder, held := ours.holder.?; held && int(holder) == ei do score *= 3.5
		if order.focus_target == i32(ei) do score *= 1.4
		score *= 500.0 / (d + 80.0)

		if score > best_score {
			best_score = score
			best_ei = ei
			best_aim = cand_aim
		}
	}

	if best_ei < 0 do return false, base_buttons, {}

	buttons = base_buttons + {.Crouch}
	if law_stance_ok(me) {
		buttons += {.Fire}
		if me.arsenal.primary.startup_count <= 1 {
			b.combat.claimed_damage[best_ei] += 150.0
		}
	}
	return true, buttons, best_aim
}

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------

@(private = "file")
has_close_los_enemy :: proc(b: ^Bots, g: ^game.Game, me: ^game.Soldier, my_pos: Vec2, max_dist: f32) -> bool {
	w := &g.world
	my_chest := my_pos + {0, -9.0}
	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		if e.vitals.cease_fire > 4 do continue
		d := utils.length(e.body.pos - my_pos)
		if d > max_dist do continue
		if e.vitals.health < 95.0 || d < 260.0 {
			if _, blocked := res.ray_cast(&g.polymap, my_chest, lib.chest(e), d + 2.0, res.Ray_Filter{bullet = true, team = me.team}); !blocked {
				return true
			}
		}
	}
	return false
}

@(private = "file")
pick_pre_aim :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id, order: ^Tactical_Order, move: ^Move_Plan, fallback: Vec2) -> Vec2 {
	w := &g.world
	best_d: f32 = 1e9
	best_p := fallback
	found := false

	if order.focus_target >= 0 && order.focus_target < game.MAX_PLAYERS && b.threat.enemies[order.focus_target].active {
		e := &w.soldiers[order.focus_target]
		return lib.chest(e) - move.next_vel
	}

	for i in 0 ..< game.MAX_PLAYERS {
		if !b.threat.enemies[i].active do continue
		e := &w.soldiers[i]
		d := utils.length(e.body.pos - move.next_pos)
		if d < best_d && d < 900.0 {
			best_d = d
			best_p = lib.chest(e) - move.next_vel
			found = true
		}
	}
	_ = slot
	return best_p if found else fallback
}

is_rolling :: proc(body: ^res.Animation_State) -> bool {
	return body.id == .Roll || body.id == .Roll_Back
}

bullet_poly_solid :: proc(type: res.Polygon_Type, team: res.Team) -> bool {
	#partial switch type {
	case .Only_Player, .Doesnt, .Only_Flaggers, .Not_Flaggers, .Background, .Background_Transition:
		return false
	}
	return res.bullet_collides(type, team)
}

seg_circle_hit :: proc(a, b, center: Vec2, radius: f32) -> bool {
	ab := b - a
	len2 := ab.x * ab.x + ab.y * ab.y
	t: f32 = 0.0
	if len2 > 1e-6 {
		t = clamp(((center.x - a.x) * ab.x + (center.y - a.y) * ab.y) / len2, 0.0, 1.0)
	}
	closest := a + ab * t
	d := center - closest
	return d.x * d.x + d.y * d.y <= radius * radius
}
