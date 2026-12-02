package bot

import "sr:core/game"
import "sr:core/utils"
import lib "sdk:lib"

@(private = "file")
Nav_Macro :: enum u8 {
	Pilot_Backflip,
	Pilot_BHop,
	Pilot_Climb_Jet,
	Pilot_Run_Drop,
	Run_Left,
	Run_Right,
	BHop_Left,
	BHop_Right,
	Backflip_Left,
	Backflip_Right,
	Backflip_Delay_Left,
	Backflip_Delay_Right,
	Backflip_Delay16_Left,
	Backflip_Delay16_Right,
	Jump_Jet_Left,
	Jump_Jet_Right,
	Hover_Jet_Left,
	Hover_Jet_Right,
	Jet_Left,
	Jet_Right,
	Jet_Feather_Up,
	Crouch_Roll_Left,
	Crouch_Roll_Right,
	Crouch_Hold,
	Idle_Stand,
	Micro_Snap,
	Dodge_Away,
	Dodge_Up_Jet,
}

@(private = "file")
is_pilot_macro :: proc(macro: Nav_Macro) -> bool {
	return macro == .Pilot_Backflip || macro == .Pilot_BHop || macro == .Pilot_Climb_Jet || macro == .Pilot_Run_Drop
}

@(private = "file")
point_seg_dist_sq :: proc(p, a, b: Vec2) -> f32 {
	ab := b - a
	len_sq := ab.x * ab.x + ab.y * ab.y
	if len_sq < 0.0001 {
		d := p - a
		return d.x * d.x + d.y * d.y
	}
	t := ((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / len_sq
	if t < 0.0 do t = 0.0
	if t > 1.0 do t = 1.0
	proj := Vec2{a.x + ab.x * t, a.y + ab.y * t}
	d := p - proj
	return d.x * d.x + d.y * d.y
}

@(private = "file")
nearest_hazard_pos :: proc(b: ^Bots, pos: Vec2) -> (hpos: Vec2, found: bool) {
	best_d := f32(1e9)
	count := b.threat.hazard_count
	for i in i32(0) ..< count {
		h := &b.threat.hazards[i]
		p := h.explode_pos if (h.kind == .Frag_Grenade || h.kind == .Rocket_M79) else h.pos
		d := utils.length(pos - p)
		if d < best_d {
			best_d = d
			hpos = p
			found = true
		}
	}
	return
}

@(private = "file")
field_descent_dir :: proc(b: ^Bots, field_idx: i32, pos: Vec2, goal_pos: Vec2, carrying_flag: bool) -> Vec2 {
	if utils.length(goal_pos - pos) < 64.0 {
		return utils.normalize(goal_pos - pos)
	}
	step := f32(16.0)
	dl := nav_travel_ticks(b, field_idx, pos + {-step, 0}, carrying_flag)
	dr := nav_travel_ticks(b, field_idx, pos + {step, 0}, carrying_flag)
	du := nav_travel_ticks(b, field_idx, pos + {0, -step}, carrying_flag)
	dd := nav_travel_ticks(b, field_idx, pos + {0, step}, carrying_flag)
	grad := Vec2{dl - dr, du - dd}
	if utils.length(grad) > 0.05 {
		return utils.normalize(grad)
	}
	return utils.normalize(goal_pos - pos)
}

@(private = "file")
check_goal_arrived :: proc(
	g: ^game.Game,
	s: ^game.Soldier,
	order: ^Tactical_Order,
	ours: lib.Flag_View,
	score_cap_check: bool,
	goal_touch_rad: f32,
	t1: i32,
) -> bool {
	if score_cap_check {
		if utils.length(s.body.pos - ours.pos) < 38.0 {
			joints := game.soldier_pose(g.resources.animations, s, s.body.pos)
			return utils.length(joints[7] - ours.pos) < 26.0
		}
		return false
	}
	gt := order.goal_pos + order.goal_vel * f32(min(t1, i32(24)))
	return utils.length(s.body.pos - gt) <= goal_touch_rad
}

@(private = "file")
macro_command :: proc(
	macro: Nav_Macro,
	s: ^game.Soldier,
	step_t: i32,
	world_tick: u32,
	order: ^Tactical_Order,
	hint: ^Position_Hint,
	cached_dir: Vec2,
	hazard_pos: Vec2,
	has_hazard: bool,
) -> (
	buttons: game.Buttons,
	aim: Vec2,
	aim_lock: bool,
	aim_lock_strict: bool,
) {
	pos := s.body.pos
	aim = s.controls.aim
	if aim.x == 0 && aim.y == 0 {
		aim = pos + {f32(s.body.direction) * 200.0, 0}
	}

	combat_pin := hint != nil && hint.active && hint.combat_aim_active && step_t < 16

	// Parachute instant-cut for all movement macros (parachute.odin:53 cuts on .Jet when cease_fire < 60)
	if s.carrying.parachuting && macro != .Idle_Stand && macro != .Crouch_Hold {
		dx := order.goal_pos.x - pos.x
		if dx < -4.0 {
			buttons += {.Left}
		} else if dx > 4.0 {
			buttons += {.Right}
		}
		if s.vitals.cease_fire < 60 && !s.body.on_ground {
			buttons += {.Jet}
		}
		if combat_pin {
			aim = hint.combat_aim
		}
		return
	}

	// Resolve field-guided Pilot_* and phased Backflip_Delay_* macros into concrete primitives
	eff_macro := macro
	handled_pilot := false
	#partial switch macro {
	case .Pilot_Backflip:
		if cached_dir.y > 0.65 && abs(cached_dir.x) < 0.48 {
			if cached_dir.x > 0.18 {
				buttons = {.Right}
			} else if cached_dir.x < -0.18 {
				buttons = {.Left}
			}
			handled_pilot = true
		} else if cached_dir.y < -0.30 {
			eff_macro = .Jump_Jet_Right if cached_dir.x >= 0 else .Jump_Jet_Left
		} else {
			eff_macro = .Backflip_Right if cached_dir.x >= 0 else .Backflip_Left
		}
	case .Pilot_BHop:
		if cached_dir.y > 0.65 && abs(cached_dir.x) < 0.48 {
			if cached_dir.x > 0.18 {
				buttons = {.Right}
			} else if cached_dir.x < -0.18 {
				buttons = {.Left}
			}
			handled_pilot = true
		} else if cached_dir.y < -0.30 {
			eff_macro = .Jump_Jet_Right if cached_dir.x >= 0 else .Jump_Jet_Left
		} else {
			eff_macro = .BHop_Right if cached_dir.x >= 0 else .BHop_Left
		}
	case .Pilot_Climb_Jet:
		if cached_dir.y < -0.18 {
			if abs(cached_dir.x) < 0.25 {
				eff_macro = .Jet_Feather_Up
			} else {
				eff_macro = .Jump_Jet_Right if cached_dir.x >= 0 else .Jump_Jet_Left
			}
		} else {
			eff_macro = .BHop_Right if cached_dir.x >= 0 else .BHop_Left
		}
	case .Pilot_Run_Drop:
		if cached_dir.y > 0.60 && abs(cached_dir.x) < 0.55 {
			buttons = {}
		} else {
			buttons = {.Right} if cached_dir.x >= 0 else {.Left}
			if cached_dir.y < -0.55 && s.body.jet_fuel > 0 {
				buttons += {.Jet}
			}
		}
		handled_pilot = true
	case .Backflip_Delay_Left:
		eff_macro = .Run_Left if step_t < 8 else .Backflip_Left
	case .Backflip_Delay_Right:
		eff_macro = .Run_Right if step_t < 8 else .Backflip_Right
	case .Backflip_Delay16_Left:
		eff_macro = .Run_Left if step_t < 16 else .Backflip_Left
	case .Backflip_Delay16_Right:
		eff_macro = .Run_Right if step_t < 16 else .Backflip_Right
	}

	if !handled_pilot {
		#partial switch eff_macro {
		case .Run_Left:
			buttons = {.Left}
		case .Run_Right:
			buttons = {.Right}
		case .BHop_Left:
			if s.body.on_ground || (s.pose.legs.id == .Jump_Side && s.pose.legs.frame <= 11) {
				buttons = {.Left, .Jump}
			} else {
				buttons = {.Left}
			}
		case .BHop_Right:
			if s.body.on_ground || (s.pose.legs.id == .Jump_Side && s.pose.legs.frame <= 11) {
				buttons = {.Right, .Jump}
			} else {
				buttons = {.Right}
			}
		case .Backflip_Left:
			if s.pose.legs.id == .Jump_Side && s.pose.legs.frame < 11 {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else if s.pose.legs.id == .Jump_Side {
				buttons = {.Left, .Right, .Jet}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if s.pose.legs.id == .Roll_Back {
				// Pure directional hold during Roll_Back (never press .Jump — avoids 0.8^5 = 0.327x brake!)
				buttons = {.Left}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if s.body.on_ground {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else {
				// Pure horizontal air drift (NEVER .Jet here — avoids .Fall 0.0 landing dead-stop!)
				buttons = {.Left}
			}
		case .Backflip_Right:
			if s.pose.legs.id == .Jump_Side && s.pose.legs.frame < 11 {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else if s.pose.legs.id == .Jump_Side {
				buttons = {.Left, .Right, .Jet}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if s.pose.legs.id == .Roll_Back {
				buttons = {.Right}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if s.body.on_ground {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else {
				buttons = {.Right}
			}
		case .Jump_Jet_Left:
			if s.body.on_ground || (s.pose.legs.id == .Jump_Side && s.pose.legs.frame <= 11) {
				buttons = {.Left, .Jump}
			} else if s.body.jet_fuel > 0 {
				buttons = {.Left, .Jet}
			} else {
				buttons = {.Left}
			}
		case .Jump_Jet_Right:
			if s.body.on_ground || (s.pose.legs.id == .Jump_Side && s.pose.legs.frame <= 11) {
				buttons = {.Right, .Jump}
			} else if s.body.jet_fuel > 0 {
				buttons = {.Right, .Jet}
			} else {
				buttons = {.Right}
			}
		case .Hover_Jet_Left:
			if s.body.on_ground {
				buttons = {.Left, .Jump}
			} else if ((step_t / 5) & 1) == 0 && s.body.jet_fuel > 8 {
				buttons = {.Left, .Jet}
			} else {
				buttons = {.Left}
			}
		case .Hover_Jet_Right:
			if s.body.on_ground {
				buttons = {.Right, .Jump}
			} else if ((step_t / 5) & 1) == 0 && s.body.jet_fuel > 8 {
				buttons = {.Right, .Jet}
			} else {
				buttons = {.Right}
			}
		case .Jet_Left:
			buttons = {.Left, .Jet} if s.body.jet_fuel > 0 else {.Left}
		case .Jet_Right:
			buttons = {.Right, .Jet} if s.body.jet_fuel > 0 else {.Right}
		case .Jet_Feather_Up:
			dx := order.goal_pos.x - pos.x
			if dx < -8.0 {
				buttons += {.Left}
			} else if dx > 8.0 {
				buttons += {.Right}
			}
			if s.body.on_ground {
				buttons += {.Jump}
			} else if (world_tick & 1) == 1 && s.body.jet_fuel > 0 {
				buttons += {.Jet}
			}
		case .Crouch_Roll_Left:
			buttons = {.Left, .Crouch}
		case .Crouch_Roll_Right:
			buttons = {.Right, .Crouch}
		case .Crouch_Hold:
			buttons = {.Crouch}
		case .Idle_Stand:
			buttons = {}
		case .Micro_Snap:
			dx := order.goal_pos.x - pos.x
			dy := order.goal_pos.y - pos.y
			rad := max(order.goal_radius, 3.0)
			if abs(dx) > 2.2 {
				moving_toward := dx * s.body.velocity.x > 0
				will_overshoot := moving_toward && abs(s.body.velocity.x) * 4.5 > abs(dx)
				if !will_overshoot {
					if dx < 0 {
						buttons += {.Left}
					} else {
						buttons += {.Right}
					}
				}
			}
			if dy < -18.0 && s.body.on_ground {
				buttons += {.Jump}
			} else if dy < -28.0 && s.body.jet_fuel > 0 {
				buttons += {.Jet}
			}
			if abs(dx) <= rad + 1.5 && abs(dy) <= 18.0 && (order.prefer_crouch || order.hold_ground) {
				buttons += {.Crouch}
			}
		case .Dodge_Away:
			if has_hazard {
				if pos.x >= hazard_pos.x {
					buttons += {.Right}
				} else {
					buttons += {.Left}
				}
				if s.body.on_ground {
					buttons += {.Jump}
				} else if s.body.jet_fuel > 6 && pos.y >= hazard_pos.y - 24.0 {
					buttons += {.Jet}
				}
			} else {
				if s.body.on_ground {
					buttons = {.Jump}
				} else if s.body.jet_fuel > 0 {
					buttons = {.Jet}
				}
			}
		case .Dodge_Up_Jet:
			if has_hazard {
				if pos.x >= hazard_pos.x {
					buttons += {.Right}
				} else {
					buttons += {.Left}
				}
			}
			if s.body.on_ground {
				buttons += {.Jump}
			}
			if s.body.jet_fuel > 0 {
				buttons += {.Jet}
			}
		}
	}

	// Never overwrite aim_lock_strict (preserves 388 px/s Roll_Back trigger & flight!)
	if combat_pin && !aim_lock_strict {
		aim = hint.combat_aim
		aim_lock = false
	}

	return
}

@(private = "file")
eval_tick_hazards :: proc(
	b: ^Bots,
	pos: Vec2,
	stance: game.Stance,
	t: i32,
	hint: ^Position_Hint,
) -> f32 {
	cost := f32(0.0)
	chest := pos + {0, -9}
	tf := f32(t)

	count := b.threat.hazard_count
	for i in i32(0) ..< count {
		h := &b.threat.hazards[i]
		switch h.kind {
		case .Frag_Grenade, .Rocket_M79:
			if t <= h.ticks_left + 1 {
				proj := h.pos + h.vel * tf
				d_proj := utils.length(chest - proj)
				if d_proj < 24.0 {
					cost += 12.0 * (24.0 - d_proj)
				}
			}
			if abs(t - h.ticks_left) <= 6 {
				d_exp := utils.length(chest - h.explode_pos)
				if d_exp < h.blast_radius + 12.0 {
					cost += 8.0 * h.peak_damage / (d_exp + 4.0)
				}
			}
		case .Fast_Bullet:
			if t <= 8 {
				seg_end := h.pos + h.vel * tf
				d2 := point_seg_dist_sq(chest, h.pos, seg_end)
				if d2 < 256.0 {
					d := utils.length(chest - seg_end)
					cost += 4.0 * h.peak_damage / (min(d, 16.0) + 4.0)
				}
			}
		}
	}

	if hint != nil && hint.active && hint.evade_melee && t <= 12 {
		if stance == .Stand && utils.length(pos - hint.evade_melee_pos) < 15.0 {
			cost += 80.0
		}
	}

	return cost
}

@(private = "file")
eval_sightline_threat :: proc(b: ^Bots, g: ^game.Game, pos: Vec2, safety_weight: f32) -> f32 {
	if safety_weight <= 0.01 do return 0.0
	cost := f32(0.0)
	chest := pos + {0, -9}
	for i in 0 ..< game.MAX_PLAYERS {
		e := &b.threat.enemies[i]
		if !e.active || e.cease_fire > 10 do continue
		d := utils.length(pos - e.pos)
		if d >= 750.0 do continue
		if lib.shot_clear(g, chest, e.pos + {0, -9}) {
			cost += safety_weight * e.danger_score * 2.5 * (1.0 - d * (1.0 / 900.0))
		}
	}
	return cost
}

@(private = "file")
eval_terminal :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	s: ^game.Soldier,
	order: ^Tactical_Order,
	hint: ^Position_Hint,
	hurt: f32,
	hazard_cost: f32,
	touched_goal: bool,
	touch_tick: i32,
	horizon: i32,
	grab_escape: bool,
	own_base: Vec2,
	base_esc_ticks: f32,
	dead_after_grab: bool,
) -> f32 {
	end_pos := s.body.pos
	hurt_mult := f32(45.0) if order.carrying_flag else f32(28.0)
	score := hazard_cost + hurt_mult * hurt

	goal_end := order.goal_pos + order.goal_vel * f32(min(horizon, i32(24)))
	dist_goal := utils.length(end_pos - goal_end)

	// Two-Phase Grab-and-Escape objective for Breakers: scale-invariant across all 24 maps!
	if touched_goal && grab_escape {
		if dead_after_grab {
			score += order.urgency * (f32(touch_tick) - 120.0) + 50.0
		} else {
			esc_ticks := nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, end_pos, true)
			if esc_ticks >= NAV_UNREACHABLE * 0.5 {
				esc_ticks = utils.length(own_base - end_pos) * (1.0 / 4.2)
			}
			escape_delta := clamp(base_esc_ticks - esc_ticks, -120.0, 180.0)
			esc_dir := field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, end_pos, own_base, true)
			esc_vel := clamp(s.body.velocity.x * esc_dir.x + s.body.velocity.y * esc_dir.y, -4.0, 8.0)
			score += order.urgency * (f32(touch_tick) - 120.0 - escape_delta) - 1.50 * esc_vel
		}
	} else if touched_goal && !order.hold_ground {
		score += order.urgency * f32(touch_tick)
	} else {
		field_ticks := nav_travel_ticks(b, order.field_idx, end_pos, order.carrying_flag)
		euclid_ticks := dist_goal * (1.0 / 4.5)

		rem_ticks: f32
		if order.goal_kind == .Hold_Point {
			rem_ticks = euclid_ticks if dist_goal < 140.0 else field_ticks
		} else if dist_goal < 96.0 {
			alpha := dist_goal * (1.0 / 96.0)
			rem_ticks = alpha * field_ticks + (1.0 - alpha) * euclid_ticks
		} else {
			rem_ticks = field_ticks
		}

		// Jet-fuel reserve penalty for upcoming vertical climbs along the path
		req_fuel := nav_climb_px(b, order.field_idx, end_pos) * (1.0 / 2.75)
		if req_fuel > f32(s.body.jet_fuel) {
			score += order.urgency * (req_fuel - f32(s.body.jet_fuel)) * 1.5
		}

		dir_to_goal := field_descent_dir(b, order.field_idx, end_pos, goal_end, order.carrying_flag)
		vel_proj := clamp(s.body.velocity.x * dir_to_goal.x + s.body.velocity.y * dir_to_goal.y, -4.0, 8.0)

		score += order.urgency * (f32(horizon) + rem_ticks) - 1.35 * vel_proj
	}

	if order.hold_ground {
		over := dist_goal - order.goal_radius
		if over > 0.0 {
			score += over * 4.0
		}
	}

	// Anti-stacking: spread friendly soldiers into crossfire lanes
	if !order.hold_ground && dist_goal > 40.0 {
		for i in i32(0) ..< b.my_count {
			other_id := b.my_slots[i]
			if other_id == slot || !lib.alive(&g.world, other_id) do continue
			if utils.length(end_pos - g.world.soldiers[other_id].body.pos) < 22.0 {
				score += 6.0
			}
		}
	}

	if order.safety_weight > 0.01 {
		score += eval_sightline_threat(b, g, end_pos, order.safety_weight)
	}

	// Position_Hint integration (want_cover & crouch_duel ONLY when hold_ground so runners never stall!)
	if hint != nil && hint.active {
		if hint.must_ground_crouch {
			grounded := s.body.on_ground || s.body.on_ground_permanent
			legs := s.pose.legs
			law_ready := grounded && ((legs.id == .Crouch && legs.frame > 13) || legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back)
			if law_ready {
				score -= 35.0
			} else if grounded && (legs.id == .Crouch || s.controls.stance == .Crouch) {
				score -= 18.0
			}
		}
		if order.hold_ground {
			if hint.want_cover {
				if !lib.shot_clear(g, end_pos + {0, -9}, hint.anchor_pos + {0, -9}) {
					score -= 25.0
				}
			}
			if hint.crouch_duel {
				if s.body.on_ground && s.controls.stance == .Crouch {
					score -= 8.0
				}
			}
		}
		if hint.weight > 0.0 {
			d_anchor := utils.length(end_pos - hint.anchor_pos)
			score += hint.weight * abs(d_anchor - hint.ideal_dist) * 0.08
		}
	}

	if order.prefer_crouch && s.body.on_ground && s.controls.stance == .Crouch {
		score -= 4.0
	}

	// Mild jet-fuel conservation tie-breaker
	score -= 0.02 * f32(s.body.jet_fuel)

	return score
}

@(private = "file")
save_best_candidate :: proc(
	n: ^Nav_State,
	horizon: i32,
	num_ckpts: i32,
	best_score: ^f32,
	best_valid: ^bool,
	best_hurt: ^f32,
	cand_score: f32,
	cand_hurt: f32,
) {
	if !best_valid^ || cand_score < best_score^ {
		best_valid^ = true
		best_score^ = cand_score
		best_hurt^ = cand_hurt
		n.best_plan_buf = n.cand_plan_buf
		n.best_plan_buf.len = horizon
		for c in i32(0) ..< num_ckpts {
			n.best_snaps[c] = n.cand_snaps[c]
			n.best_ckpts[c] = n.cand_ckpts[c]
		}
	}
}

nav_plan_move :: proc(
	b: ^Bots,
	g: ^game.Game,
	slot: game.Soldier_Id,
	order: ^Tactical_Order,
	hint: ^Position_Hint,
) -> Move_Plan {
	me := &g.world.soldiers[slot]
	plan := Move_Plan {
		next_pos = me.body.pos + me.body.velocity,
		next_vel = me.body.velocity,
	}

	if !me.active || me.vitals.dead || order.step_budget <= 0 {
		return plan
	}
	if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel {
		return plan
	}

	n := &b.nav
	sim := &n.sim
	p := &n.plans[slot]

	combat_active := hint != nil && hint.active && hint.combat_aim_active
	need_crouch_law := hint != nil && hint.active && hint.must_ground_crouch

	// Stuck-escape tracker
	if !order.hold_ground && utils.length(me.body.pos - p.last_pos) < 3.0 {
		p.stuck_ticks += 1
	} else {
		p.stuck_ticks = 0
		p.last_pos = me.body.pos
	}
	is_stuck := p.stuck_ticks >= 14

	// -------------------------------------------------------------------------
	// Fast On-Plan Warm-Start Reuse (1 sim_step on non-replan ticks!)
	// -------------------------------------------------------------------------
	if !is_stuck &&
	   p.age < p.len - 20 &&
	   p.life == me.vitals.life &&
	   p.field_idx == order.field_idx &&
	   utils.length(me.body.pos - p.exp_pos[p.age]) < 2.2 &&
	   utils.length(order.goal_pos - p.goal_pos) < 16.0 &&
	   b.threat.hazard_count == 0 &&
	   (!combat_active || !p.aim_stricts[p.age]) &&
	   !need_crouch_law &&
	   (int(g.world.tick) + int(slot)) % 6 != 0 {
		idx := p.age
		step_aim := hint.combat_aim if (combat_active && !p.aim_stricts[idx]) else p.aims[idx]
		step_lock := false if (combat_active && !p.aim_stricts[idx]) else p.aim_locks[idx]
		step_strict := p.aim_stricts[idx]

		lib.sim_load(sim, &g.world, slot)
		cmd := game.Command {
			sequence = me.controls.sequence + 1,
			buttons  = p.btns[idx],
			aim      = step_aim,
		}
		lib.sim_step(sim, &g.resources, slot, cmd)
		if !sim.died && !sim.lost && sim.hurt <= 0.1 {
			s_after := &sim.world.soldiers[slot]
			p.age += 1
			return Move_Plan {
				buttons         = p.btns[idx],
				aim_lock        = step_lock,
				aim_lock_strict = step_strict,
				locked_aim      = step_aim,
				next_pos        = s_after.body.pos,
				next_vel        = s_after.body.velocity,
				steps_spent     = 1,
				expected_hurt   = sim.hurt,
			}
		}
	}

	// -------------------------------------------------------------------------
	// Full Receding-Horizon Trajectory Optimizer (H = 80 / 56 / 32)
	// -------------------------------------------------------------------------
	horizon := i32(80)
	if order.step_budget < 950 {
		horizon = 56
	}
	if order.step_budget < 480 {
		horizon = 32
	}
	if horizon > NAV_PLAN_MAX_LEN do horizon = NAV_PLAN_MAX_LEN
	num_ckpts := min((horizon + 7) / 8, i32(NAV_MAX_CKPTS))

	lib.sim_load(sim, &g.world, slot)
	root_snap: lib.Sim_Snap
	lib.sim_save(sim, slot, &root_snap)

	ours := lib.flag_of(&g.world, b.team)
	own_base := lib.base_of(g, b.team)
	score_cap_check := order.carrying_flag && ours.home && ours.found
	grab_escape := !order.carrying_flag && !order.hold_ground && order.role == .Breaker
	base_esc_ticks := f32(0.0)
	if grab_escape {
		base_esc_ticks = nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, order.goal_pos, true)
		if base_esc_ticks >= NAV_UNREACHABLE * 0.5 {
			base_esc_ticks = utils.length(own_base - order.goal_pos) * (1.0 / 4.2)
		}
	}

	hazard_pos, has_hazard := nearest_hazard_pos(b, me.body.pos)
	goal_touch_rad := max(order.goal_radius, 14.0)
	descent := field_descent_dir(b, order.field_idx, me.body.pos, order.goal_pos, order.carrying_flag)
	pilot_cont: Nav_Macro = .Pilot_Backflip if (!combat_active || order.carrying_flag) else .Pilot_BHop

	steps_spent := i32(0)
	best_score := f32(1e9)
	best_valid := false
	best_hurt := f32(0.0)

	// -------------------------------------------------------------------------
	// Step A: Evaluate shifted previous plan first (preserves multi-tick combos)
	// -------------------------------------------------------------------------
	prev_rem := p.len - p.age
	if p.life == me.vitals.life &&
	   p.field_idx == order.field_idx &&
	   prev_rem >= 8 &&
	   steps_spent + horizon <= order.step_budget &&
	   (order.hard_stop_fuel <= 0 || lib.instructions_left() > order.hard_stop_fuel) {
		lib.sim_restore(sim, slot, &root_snap)
		dead_or_lost := false
		dead_after_grab := false
		h_cost := f32(0.0)
		touched := false
		t_touch := horizon
		cached_dir := descent

		for t in i32(0) ..< horizon {
			if (t & 7) == 0 {
				ck := t >> 3
				if ck < num_ckpts {
					lib.sim_save(sim, slot, &n.cand_snaps[ck])
					n.cand_ckpts[ck] = {hazard_cost = h_cost, touched_goal = touched, touch_tick = t_touch}
				}
			}

			s := &sim.world.soldiers[slot]
			n.cand_plan_buf.exp_pos[t] = s.body.pos

			btns: game.Buttons
			aim: Vec2
			a_lock, a_strict: bool

			if touched && grab_escape {
				if (t & 3) == 0 || t == t_touch {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, s.body.pos, own_base, true)
				}
				btns, aim, a_lock, a_strict = macro_command(.Pilot_Backflip, s, t, sim.world.tick, order, hint, cached_dir, hazard_pos, has_hazard)
			} else if t < prev_rem {
				src := p.age + t
				btns = p.btns[src]
				aim = p.aims[src]
				a_lock = p.aim_locks[src]
				a_strict = p.aim_stricts[src]
				if combat_active && t < 16 && !a_strict {
					aim = hint.combat_aim
					a_lock = false
				}
			} else {
				if (t & 3) == 0 || t == prev_rem {
					cached_dir = field_descent_dir(b, order.field_idx, s.body.pos, order.goal_pos, order.carrying_flag)
				}
				btns, aim, a_lock, a_strict = macro_command(pilot_cont, s, t, sim.world.tick, order, hint, cached_dir, hazard_pos, has_hazard)
			}

			n.cand_plan_buf.btns[t] = btns
			n.cand_plan_buf.aims[t] = aim
			n.cand_plan_buf.aim_locks[t] = a_lock
			n.cand_plan_buf.aim_stricts[t] = a_strict

			cmd := game.Command {
				sequence = s.controls.sequence + 1,
				buttons  = btns,
				aim      = aim,
			}
			lib.sim_step(sim, &g.resources, slot, cmd)
			steps_spent += 1

			s_after := &sim.world.soldiers[slot]
			if t == 0 {
				n.cand_plan_buf.tick0_pos = s_after.body.pos
				n.cand_plan_buf.tick0_vel = s_after.body.velocity
			}
			if sim.died || sim.lost {
				if touched && grab_escape {
					dead_after_grab = true
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = s_after.body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].hazard_cost = 1e6
					}
				} else {
					dead_or_lost = true
				}
				break
			}
			h_cost += eval_tick_hazards(b, s_after.body.pos, s_after.controls.stance, t + 1, hint)
			if !touched && check_goal_arrived(g, s_after, order, ours, score_cap_check, goal_touch_rad, t + 1) {
				touched = true
				t_touch = t + 1
				if grab_escape {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, s_after.body.pos, own_base, true)
				} else if !order.hold_ground {
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = s_after.body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].touched_goal = true
					}
					break
				}
			}
		}

		if !dead_or_lost {
			sc := eval_terminal(
				b, g, slot, &sim.world.soldiers[slot], order, hint,
				sim.hurt, h_cost, touched, t_touch, horizon, grab_escape, own_base,
				base_esc_ticks, dead_after_grab,
			)
			save_best_candidate(n, horizon, num_ckpts, &best_score, &best_valid, &best_hurt, sc, sim.hurt)
		}
	}

	// -------------------------------------------------------------------------
	// Step B: Full 15 high-value candidates (+ Crouch_Hold when holding), no truncation
	// -------------------------------------------------------------------------
	step_b: [16]Nav_Macro
	step_b_count := i32(15)
	if descent.x >= 0 {
		step_b = {
			.Pilot_Backflip, .Pilot_BHop, .Pilot_Climb_Jet, .Pilot_Run_Drop,
			.Backflip_Right, .Backflip_Delay_Right, .Backflip_Delay16_Right,
			.BHop_Right, .Jump_Jet_Right, .Hover_Jet_Right, .Jet_Right, .Jet_Feather_Up,
			.Micro_Snap, .Dodge_Away, .Backflip_Left,
			.Crouch_Hold,
		}
	} else {
		step_b = {
			.Pilot_Backflip, .Pilot_BHop, .Pilot_Climb_Jet, .Pilot_Run_Drop,
			.Backflip_Left, .Backflip_Delay_Left, .Backflip_Delay16_Left,
			.BHop_Left, .Jump_Jet_Left, .Hover_Jet_Left, .Jet_Left, .Jet_Feather_Up,
			.Micro_Snap, .Dodge_Away, .Backflip_Right,
			.Crouch_Hold,
		}
	}
	if order.hold_ground || order.prefer_crouch || (hint != nil && hint.active && hint.must_ground_crouch) {
		step_b_count = 16
	}

	for mi in i32(0) ..< step_b_count {
		if steps_spent + horizon > order.step_budget do break
		if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel do break

		macro := step_b[mi]
		pilot_mode := is_pilot_macro(macro)
		cached_dir := descent

		lib.sim_restore(sim, slot, &root_snap)
		dead_or_lost := false
		dead_after_grab := false
		h_cost := f32(0.0)
		touched := false
		t_touch := horizon

		for t in i32(0) ..< horizon {
			if (t & 7) == 0 {
				ck := t >> 3
				if ck < num_ckpts {
					lib.sim_save(sim, slot, &n.cand_snaps[ck])
					n.cand_ckpts[ck] = {hazard_cost = h_cost, touched_goal = touched, touch_tick = t_touch}
				}
			}

			s := &sim.world.soldiers[slot]
			n.cand_plan_buf.exp_pos[t] = s.body.pos

			step_macro := macro
			if touched && grab_escape {
				step_macro = .Pilot_Backflip
				if (t & 3) == 0 {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, s.body.pos, own_base, true)
				}
			} else if pilot_mode && t > 0 && (t & 3) == 0 {
				cached_dir = field_descent_dir(b, order.field_idx, s.body.pos, order.goal_pos, order.carrying_flag)
			}

			btns, aim, a_lock, a_strict := macro_command(step_macro, s, t, sim.world.tick, order, hint, cached_dir, hazard_pos, has_hazard)
			n.cand_plan_buf.btns[t] = btns
			n.cand_plan_buf.aims[t] = aim
			n.cand_plan_buf.aim_locks[t] = a_lock
			n.cand_plan_buf.aim_stricts[t] = a_strict

			cmd := game.Command {
				sequence = s.controls.sequence + 1,
				buttons  = btns,
				aim      = aim,
			}
			lib.sim_step(sim, &g.resources, slot, cmd)
			steps_spent += 1

			s_after := &sim.world.soldiers[slot]
			if t == 0 {
				n.cand_plan_buf.tick0_pos = s_after.body.pos
				n.cand_plan_buf.tick0_vel = s_after.body.velocity
			}
			if sim.died || sim.lost {
				if touched && grab_escape {
					dead_after_grab = true
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = s_after.body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].hazard_cost = 1e6
					}
				} else {
					dead_or_lost = true
				}
				break
			}
			h_cost += eval_tick_hazards(b, s_after.body.pos, s_after.controls.stance, t + 1, hint)
			if !touched && check_goal_arrived(g, s_after, order, ours, score_cap_check, goal_touch_rad, t + 1) {
				touched = true
				t_touch = t + 1
				if grab_escape {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, s_after.body.pos, own_base, true)
				} else if !order.hold_ground {
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = s_after.body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].touched_goal = true
					}
					break
				}
			}
		}

		if dead_or_lost do continue

		sc := eval_terminal(
			b, g, slot, &sim.world.soldiers[slot], order, hint,
			sim.hurt, h_cost, touched, t_touch, horizon, grab_escape, own_base,
			base_esc_ticks, dead_after_grab,
		)
		save_best_candidate(n, horizon, num_ckpts, &best_score, &best_valid, &best_hurt, sc, sim.hurt)
	}

	// -------------------------------------------------------------------------
	// Step C: Focused 12-entry directional mutation pool from best_snaps[k]
	// -------------------------------------------------------------------------
	dir_pool: [12]Nav_Macro
	dist_to_goal_now := utils.length(me.body.pos - order.goal_pos)
	if descent.x >= 0 {
		extra: Nav_Macro = .Backflip_Left
		if is_stuck {
			extra = .Jump_Jet_Left
		} else if has_hazard {
			extra = .Dodge_Away
		} else if dist_to_goal_now < 95.0 {
			extra = .Micro_Snap
		}
		dir_pool = {
			.Pilot_Backflip, .Pilot_BHop, .Pilot_Climb_Jet, .Pilot_Run_Drop,
			.Backflip_Right, .Backflip_Delay_Right, .Backflip_Delay16_Right,
			.BHop_Right, .Jump_Jet_Right, .Hover_Jet_Right, .Jet_Feather_Up, extra,
		}
	} else {
		extra: Nav_Macro = .Backflip_Right
		if is_stuck {
			extra = .Jump_Jet_Right
		} else if has_hazard {
			extra = .Dodge_Away
		} else if dist_to_goal_now < 95.0 {
			extra = .Micro_Snap
		}
		dir_pool = {
			.Pilot_Backflip, .Pilot_BHop, .Pilot_Climb_Jet, .Pilot_Run_Drop,
			.Backflip_Left, .Backflip_Delay_Left, .Backflip_Delay16_Left,
			.BHop_Left, .Jump_Jet_Left, .Hover_Jet_Left, .Jet_Feather_Up, extra,
		}
	}

	max_mut_ck := min(i32(6), num_ckpts)
	mut_iters := i32(0)
	for best_valid && mut_iters < 52 && steps_spent + 24 <= order.step_budget {
		if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel do break
		mut_iters += 1

		ck := rng_int(&b.rng, max_mut_ck)
		t0 := ck * 8
		rem := horizon - t0
		if rem < 16 || steps_spent + rem > order.step_budget do continue
		if n.best_ckpts[ck].hazard_cost >= 1e5 do continue
		if n.best_ckpts[ck].touched_goal && !order.hold_ground && !grab_escape do continue

		mut_macro := dir_pool[rng_int(&b.rng, i32(len(dir_pool)))]
		mut_is_pilot := is_pilot_macro(mut_macro)
		dur := i32(16) + rng_int(&b.rng, 3) * 8
		t_end_mut := min(t0 + dur, horizon)

		for i in i32(0) ..< t0 {
			n.cand_plan_buf.btns[i] = n.best_plan_buf.btns[i]
			n.cand_plan_buf.aims[i] = n.best_plan_buf.aims[i]
			n.cand_plan_buf.aim_locks[i] = n.best_plan_buf.aim_locks[i]
			n.cand_plan_buf.aim_stricts[i] = n.best_plan_buf.aim_stricts[i]
			n.cand_plan_buf.exp_pos[i] = n.best_plan_buf.exp_pos[i]
		}
		if t0 > 0 {
			n.cand_plan_buf.tick0_pos = n.best_plan_buf.tick0_pos
			n.cand_plan_buf.tick0_vel = n.best_plan_buf.tick0_vel
		}
		for c in i32(0) ..< ck {
			n.cand_snaps[c] = n.best_snaps[c]
			n.cand_ckpts[c] = n.best_ckpts[c]
		}

		lib.sim_restore(sim, slot, &n.best_snaps[ck])
		meta := n.best_ckpts[ck]
		h_cost := meta.hazard_cost
		touched := meta.touched_goal
		t_touch := meta.touch_tick
		dead_or_lost := false
		dead_after_grab := false
		cached_dir := descent
		if touched && grab_escape {
			cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, sim.world.soldiers[slot].body.pos, own_base, true)
		}

		for t in t0 ..< horizon {
			if (t & 7) == 0 {
				c := t >> 3
				if c < num_ckpts {
					lib.sim_save(sim, slot, &n.cand_snaps[c])
					n.cand_ckpts[c] = {hazard_cost = h_cost, touched_goal = touched, touch_tick = t_touch}
				}
			}

			s := &sim.world.soldiers[slot]
			n.cand_plan_buf.exp_pos[t] = s.body.pos

			active_macro: Nav_Macro
			if touched && grab_escape {
				active_macro = .Pilot_Backflip
				if t == t0 || (t & 3) == 0 {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, s.body.pos, own_base, true)
				}
			} else {
				active_macro = mut_macro if t < t_end_mut else pilot_cont
				if (t >= t_end_mut || mut_is_pilot) && (t == t0 || t == t_end_mut || (t & 3) == 0) {
					cached_dir = field_descent_dir(b, order.field_idx, s.body.pos, order.goal_pos, order.carrying_flag)
				}
			}

			btns, aim, a_lock, a_strict := macro_command(active_macro, s, t, sim.world.tick, order, hint, cached_dir, hazard_pos, has_hazard)
			n.cand_plan_buf.btns[t] = btns
			n.cand_plan_buf.aims[t] = aim
			n.cand_plan_buf.aim_locks[t] = a_lock
			n.cand_plan_buf.aim_stricts[t] = a_strict

			cmd := game.Command {
				sequence = s.controls.sequence + 1,
				buttons  = btns,
				aim      = aim,
			}
			lib.sim_step(sim, &g.resources, slot, cmd)
			steps_spent += 1

			s_after := &sim.world.soldiers[slot]
			if t == 0 {
				n.cand_plan_buf.tick0_pos = s_after.body.pos
				n.cand_plan_buf.tick0_vel = s_after.body.velocity
			}
			if sim.died || sim.lost {
				if touched && grab_escape {
					dead_after_grab = true
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = s_after.body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].hazard_cost = 1e6
					}
				} else {
					dead_or_lost = true
				}
				break
			}
			h_cost += eval_tick_hazards(b, s_after.body.pos, s_after.controls.stance, t + 1, hint)
			if !touched && check_goal_arrived(g, s_after, order, ours, score_cap_check, goal_touch_rad, t + 1) {
				touched = true
				t_touch = t + 1
				if grab_escape {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, s_after.body.pos, own_base, true)
				} else if !order.hold_ground {
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = s_after.body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].touched_goal = true
					}
					break
				}
			}
		}

		if dead_or_lost do continue

		sc := eval_terminal(
			b, g, slot, &sim.world.soldiers[slot], order, hint,
			sim.hurt, h_cost, touched, t_touch, horizon, grab_escape, own_base,
			base_esc_ticks, dead_after_grab,
		)
		save_best_candidate(n, horizon, num_ckpts, &best_score, &best_valid, &best_hurt, sc, sim.hurt)
	}

	if !best_valid {
		p.len = 0
		plan.steps_spent = steps_spent
		return plan
	}

	// Persist winning plan for receding-horizon warm-start (preserving stuck tracker!)
	n.best_plan_buf.len = horizon
	n.best_plan_buf.age = 1
	n.best_plan_buf.goal_pos = order.goal_pos
	n.best_plan_buf.field_idx = order.field_idx
	n.best_plan_buf.life = me.vitals.life
	n.best_plan_buf.last_pos = p.last_pos
	n.best_plan_buf.stuck_ticks = p.stuck_ticks
	p^ = n.best_plan_buf

	return Move_Plan {
		buttons         = n.best_plan_buf.btns[0],
		aim_lock        = n.best_plan_buf.aim_locks[0],
		aim_lock_strict = n.best_plan_buf.aim_stricts[0],
		locked_aim      = n.best_plan_buf.aims[0],
		next_pos        = n.best_plan_buf.tick0_pos,
		next_vel        = n.best_plan_buf.tick0_vel,
		steps_spent     = steps_spent,
		expected_hurt   = best_hurt,
	}
}
