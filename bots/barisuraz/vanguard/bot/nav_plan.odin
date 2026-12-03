package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

@(private = "file")
Nav_Macro :: enum u8 {
	Pilot_Backflip,
	Pilot_Skim,
	Pilot_BHop,
	Pilot_Climb_Jet,
	Pilot_Run_Drop,
	Run_Left,
	Run_Right,
	BHop_Left,
	BHop_Right,
	Backflip_Left,
	Backflip_Right,
	Skim_Backflip_Left,
	Skim_Backflip_Right,
	Jet_Backflip_Left,
	Jet_Backflip_Right,
	Backflip_Delay_Left,
	Backflip_Delay_Right,
	Backflip_Delay16_Left,
	Backflip_Delay16_Right,
	Roll_Vault_Left,
	Roll_Vault_Right,
	Vault_Jump_Left,
	Vault_Jump_Right,
	Power_Climb_Left,
	Power_Climb_Right,
	Jump_Jet_Left,
	Jump_Jet_Right,
	Hover_Jet_Left,
	Hover_Jet_Right,
	Jet_Left,
	Jet_Right,
	Jet_Burst_Up,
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
	return macro == .Pilot_Backflip || macro == .Pilot_Skim || macro == .Pilot_BHop || macro == .Pilot_Climb_Jet || macro == .Pilot_Run_Drop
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
Incoming_Bullet :: struct {
	pos: Vec2,
	vel: Vec2,
}

@(private = "file")
eval_incoming_bullets :: #force_inline proc(
	pos: Vec2,
	stance: game.Stance,
	t: i32,
	bullets: ^[4]Incoming_Bullet,
	count: i32,
) -> f32 {
	chest_y: f32 = -6.0 if stance == .Crouch else (-3.5 if stance == .Prone else -10.0)
	chest := Vec2{pos.x, pos.y + chest_y}
	tf0 := f32(t)
	tf1 := f32(t + 1)
	pen: f32 = 0.0
	for i in i32(0) ..< count {
		blt := bullets[i]
		p0 := blt.pos + blt.vel * tf0
		p1 := blt.pos + blt.vel * tf1
		if point_seg_dist_sq(chest, p0, p1) < 11.0 * 11.0 {
			pen += 28.0
		}
	}
	return pen
}

@(private = "file")
nearest_hazard_pos :: proc(b: ^Bots, pos: Vec2) -> (hpos: Vec2, has_hazard: bool, has_blast: bool) {
	best_d := f32(190.0)
	chest := pos + {0, -9.0}
	count := b.threat.hazard_count
	for i in i32(0) ..< count {
		h := &b.threat.hazards[i]
		switch h.kind {
		case .Frag_Grenade, .Rocket_M79:
			d := min(utils.length(pos - h.explode_pos), utils.length(pos - h.pos))
			if d < 190.0 {
				has_blast = true
				if d < best_d {
					best_d = d
					hpos = h.explode_pos
					has_hazard = true
				}
			}
		case .Fast_Bullet:
			seg_end := h.pos + h.vel * 8.0
			d2 := point_seg_dist_sq(chest, h.pos, seg_end)
			if d2 < 48.0 * 48.0 {
				d := math.sqrt(d2)
				if d < best_d {
					best_d = d
					hpos = h.pos
					has_hazard = true
				}
			}
		}
	}
	return
}

@(private = "file")
field_descent_dir :: proc(b: ^Bots, field_idx: i32, pos: Vec2, goal_pos: Vec2, carrying_flag: bool) -> Vec2 {
	n := &b.nav
	to_goal := goal_pos - pos
	d_goal := utils.length(to_goal)
	if !n.initialized || field_idx < 0 || field_idx >= NAV_TOTAL_FIELDS || !n.field_valid[field_idx] {
		return utils.normalize(to_goal) if d_goal > 0.001 else Vec2{1, 0}
	}

	// If goal_pos is an off-field Hold_Point (e.g. walk_clear kit detour), steer directly to it
	if utils.length(n.field_goals[field_idx] - goal_pos) >= 40.0 && d_goal < 220.0 {
		return utils.normalize(to_goal) if d_goal > 0.001 else Vec2{1, 0}
	}

	p := pos + Vec2{0, -6.0}
	cols := n.cols
	rows := n.rows
	cx := clamp(i32(math.floor((p.x - n.min_x) * n.inv_cell)), 0, cols - 1)
	cy := clamp(i32(math.floor((p.y - n.min_y) * n.inv_cell)), 0, rows - 1)

	dist := n.fields[field_idx]
	edges := n.edges_flag if carrying_flag else n.edges_normal
	limit := NAV_UNREACHABLE * 0.5

	ux := cx
	uy := cy
	u := uy * cols + ux
	u_cost := dist[u]
	pull := Vec2{0, 0}

	// If torso cell is wedged against wall/corner, snap to nearest reachable cell in 5x5
	if u_cost >= limit {
		best_d2 := f32(1e18)
		for dy in i32(-2) ..= i32(2) {
			sy := cy + dy
			if sy < 0 || sy >= rows do continue
			for dx in i32(-2) ..= i32(2) {
				sx := cx + dx
				if sx < 0 || sx >= cols do continue
				idx := sy * cols + sx
				if dist[idx] < limit {
					cc := Vec2{n.min_x + (f32(sx) + 0.5) * n.cell_size, n.min_y + (f32(sy) + 0.5) * n.cell_size - 6.0}
					d := cc - p
					d2 := d.x * d.x + d.y * d.y
					if d2 < best_d2 {
						best_d2 = d2
						ux = sx
						uy = sy
						u = idx
						u_cost = dist[idx]
						pull = utils.normalize(d) * 0.35
					}
				}
			}
		}
	}

	// Direct line near goal ONLY when field cost confirms no ceiling/wall separates us!
	if d_goal < 64.0 && u_cost <= (d_goal * (1.0 / 4.8)) * 1.70 + 8.0 {
		return utils.normalize(to_goal) if d_goal > 0.001 else Vec2{1, 0}
	}

	if u_cost < limit {
		DIR_DX := [8]i32{1, 1, 0, -1, -1, -1, 0, 1}
		DIR_DY := [8]i32{0, 1, 1, 1, 0, -1, -1, -1}
		INV_D  := f32(0.70710678)
		DIR_UX := [8]f32{1, INV_D, 0, -INV_D, -1, -INV_D, 0, INV_D}
		DIR_UY := [8]f32{0, INV_D, 1, INV_D, 0, -INV_D, -1, -INV_D}

		qs: [8]f32
		valid_k: [8]bool
		best_q := f32(1e18)
		best_vec := Vec2{0, 0}
		found_edge := false

		for k in 0 ..< 8 {
			c_u8 := edges[u][k]
			if c_u8 == 0 do continue
			nx := ux + DIR_DX[k]
			ny := uy + DIR_DY[k]
			if nx < 0 || nx >= cols || ny < 0 || ny >= rows do continue
			v_cost := dist[ny * cols + nx]
			if v_cost >= limit do continue

			q := v_cost + f32(c_u8) * 0.125
			qs[k] = q
			valid_k[k] = true
			if q < best_q {
				best_q = q
				best_vec = Vec2{DIR_UX[k], DIR_UY[k]}
				found_edge = true
			}
		}

		if found_edge {
			sum_dir := pull
			q_ceil := best_q + 1.15
			for k in 0 ..< 8 {
				if !valid_k[k] do continue
				w := q_ceil - qs[k]
				if w > 0.0 {
					sum_dir += Vec2{DIR_UX[k], DIR_UY[k]} * w
				}
			}
			if utils.length(sum_dir) > 0.05 {
				return utils.normalize(sum_dir)
			}
			return utils.normalize(best_vec + pull)
		}
	}

	return utils.normalize(to_goal) if d_goal > 0.001 else Vec2{1, 0}
}

@(private = "file")
check_goal_arrived :: #force_inline proc(
	g: ^game.Game,
	body: ^game.Body,
	legs: res.Animation_State,
	body_anim: res.Animation_State,
	stance: game.Stance,
	cease_fire: i32,
	order: ^Tactical_Order,
	ours: lib.Flag_View,
	score_cap_check: bool,
	need_flag_touch: bool,
	goal_touch_rad: f32,
	t1: i32,
) -> bool {
	if score_cap_check {
		if utils.length(body.pos - ours.pos) < 38.0 {
			anims := g.resources.animations
			dir := f32(body.direction)
			l_frame := res.animation_frame(&anims[legs.id], legs.frame)
			b_frame := res.animation_frame(&anims[body_anim.id], body_anim.frame)
			body_y: f32
			switch stance {
			case .Stand:
				body_y = 8
			case .Crouch:
				body_y = 9
			case .Prone:
				body_y = 9
				if body_anim.id == .Prone do body_y = -2 if body_anim.frame > 9 else 14 - f32(body_anim.frame)
				if body_anim.id == .Prone_Move do body_y = 0
			}
			if body_anim.id == .Get_Up do body_y = 8 if body_anim.frame > 18 else 4
			hip_y := body.pos.y + l_frame[5].y
			j7 := Vec2{body.pos.x + dir * b_frame[7].x, hip_y + body_y + b_frame[7].y}
			return utils.length(j7 - ours.pos) < 26.0
		}
		return false
	}
	if need_flag_touch && cease_fire > 0 {
		return false
	}
	gt := order.goal_pos + order.goal_vel * f32(min(t1, i32(24)))
	return utils.length(body.pos - gt) <= goal_touch_rad
}

@(private = "file")
macro_command :: proc(
	macro: Nav_Macro,
	body: ^game.Body,
	legs: res.Animation_State,
	prev_aim: Vec2,
	parachuting: bool,
	cease_fire: i32,
	local_t: i32,
	world_dt: i32,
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
	pos := body.pos
	aim = prev_aim
	if aim.x == 0 && aim.y == 0 {
		aim = pos + {f32(body.direction) * 200.0, 0}
	}

	combat_pin := hint != nil && hint.active && hint.combat_aim_active && world_dt < 16

	// Parachute instant-cut for all movement macros (parachute.odin:53 cuts on .Jet when cease_fire < 60)
	if parachuting && macro != .Idle_Stand && macro != .Crouch_Hold {
		dx := order.goal_pos.x - pos.x
		if dx < -4.0 {
			buttons += {.Left}
		} else if dx > 4.0 {
			buttons += {.Right}
		}
		if cease_fire < 60 && !body.on_ground {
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
			// Hold goal-ward .Left/.Right before drop landings (never {} into .Fall {0,0} wipe!)
			go_right := cached_dir.x > 0.05 || (abs(cached_dir.x) <= 0.05 && order.goal_pos.x >= pos.x)
			buttons = {.Right} if go_right else {.Left}
			handled_pilot = true
		} else if cached_dir.y < -0.30 {
			eff_macro = .Jump_Jet_Right if cached_dir.x >= 0 else .Jump_Jet_Left
		} else {
			eff_macro = .Backflip_Right if cached_dir.x >= 0 else .Backflip_Left
		}
	case .Pilot_Skim:
		if cached_dir.y > 0.65 && abs(cached_dir.x) < 0.48 {
			go_right := cached_dir.x > 0.05 || (abs(cached_dir.x) <= 0.05 && order.goal_pos.x >= pos.x)
			buttons = {.Right} if go_right else {.Left}
			handled_pilot = true
		} else if cached_dir.y < -0.35 {
			eff_macro = .Jump_Jet_Right if cached_dir.x >= 0 else .Jump_Jet_Left
		} else {
			eff_macro = .Skim_Backflip_Right if cached_dir.x >= 0 else .Skim_Backflip_Left
		}
	case .Pilot_BHop:
		if cached_dir.y > 0.65 && abs(cached_dir.x) < 0.48 {
			go_right := cached_dir.x > 0.05 || (abs(cached_dir.x) <= 0.05 && order.goal_pos.x >= pos.x)
			buttons = {.Right} if go_right else {.Left}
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
			} else if cached_dir.y < -0.52 {
				eff_macro = .Power_Climb_Right if cached_dir.x >= 0 else .Power_Climb_Left
			} else {
				eff_macro = .Jump_Jet_Right if cached_dir.x >= 0 else .Jump_Jet_Left
			}
		} else {
			eff_macro = .BHop_Right if cached_dir.x >= 0 else .BHop_Left
		}
	case .Pilot_Run_Drop:
		if cached_dir.y > 0.60 && abs(cached_dir.x) < 0.55 {
			go_right := cached_dir.x > 0.05 || (abs(cached_dir.x) <= 0.05 && order.goal_pos.x >= pos.x)
			buttons = {.Right} if go_right else {.Left}
		} else {
			buttons = {.Right} if cached_dir.x >= 0 else {.Left}
			if cached_dir.y < -0.55 && body.jet_fuel > 0 {
				buttons += {.Jet}
			}
		}
		handled_pilot = true
	case .Backflip_Delay_Left:
		eff_macro = .Run_Left if local_t < 8 else .Backflip_Left
	case .Backflip_Delay_Right:
		eff_macro = .Run_Right if local_t < 8 else .Backflip_Right
	case .Backflip_Delay16_Left:
		eff_macro = .Run_Left if local_t < 16 else .Backflip_Left
	case .Backflip_Delay16_Right:
		eff_macro = .Run_Right if local_t < 16 else .Backflip_Right
	}

	if !handled_pilot {
		#partial switch eff_macro {
		case .Run_Left:
			buttons = {.Left}
		case .Run_Right:
			buttons = {.Right}
		case .BHop_Left:
			if body.on_ground || (legs.id == .Jump_Side && legs.frame < 11) {
				buttons = {.Left, .Jump}
			} else {
				buttons = {.Left}
			}
		case .BHop_Right:
			if body.on_ground || (legs.id == .Jump_Side && legs.frame < 11) {
				buttons = {.Right, .Jump}
			} else {
				buttons = {.Right}
			}
		case .Backflip_Left:
			// Pre-flipped 431.7 px/s backflip: flip aim backward at frame 10 (cutoff-1), trigger Roll_Back at frame >= 11 with single-key {.Left, .Jet}
			if legs.id == .Jump_Side && legs.frame < 10 {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else if legs.id == .Jump_Side && legs.frame == 10 {
				buttons = {.Left, .Jump}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Jump_Side {
				buttons = {.Left, .Jet} if body.direction == 1 else {.Left, .Right, .Jet}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Roll_Back {
				// Pure directional hold during Roll_Back (never press .Jump — avoids 0.8^5 = 0.327x brake!)
				buttons = {.Left}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if body.on_ground {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else {
				// Pure horizontal air drift (NEVER .Jet here — avoids .Fall 0.0 landing dead-stop!)
				buttons = {.Left}
			}
		case .Backflip_Right:
			if legs.id == .Jump_Side && legs.frame < 10 {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else if legs.id == .Jump_Side && legs.frame == 10 {
				buttons = {.Right, .Jump}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Jump_Side {
				buttons = {.Right, .Jet} if body.direction == -1 else {.Left, .Right, .Jet}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Roll_Back {
				buttons = {.Right}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if body.on_ground {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else {
				buttons = {.Right}
			}
		case .Skim_Backflip_Left:
			// Low-ceiling skim backflip: cutoff frame < 9 (pre-flip at frame 8 -> 378-424 px/s, avoids 204 px/s ground-roll trap!)
			if legs.id == .Jump_Side && legs.frame < 8 {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else if legs.id == .Jump_Side && legs.frame == 8 {
				buttons = {.Left, .Jump}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Jump_Side {
				buttons = {.Left, .Jet} if body.direction == 1 else {.Left, .Right, .Jet}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Roll_Back {
				buttons = {.Left}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if body.on_ground {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else {
				buttons = {.Left}
			}
		case .Skim_Backflip_Right:
			if legs.id == .Jump_Side && legs.frame < 8 {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else if legs.id == .Jump_Side && legs.frame == 8 {
				buttons = {.Right, .Jump}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Jump_Side {
				buttons = {.Right, .Jet} if body.direction == -1 else {.Left, .Right, .Jet}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Roll_Back {
				buttons = {.Right}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if body.on_ground {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else {
				buttons = {.Right}
			}
		case .Jet_Backflip_Left:
			// Super-glide: pre-flipped Roll_Back + .Jet (full jet lift + 2x FLY_SPEED thrust, skips .Fall switch!)
			if legs.id == .Jump_Side && legs.frame < 10 {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else if legs.id == .Jump_Side && legs.frame == 10 {
				buttons = {.Left, .Jump}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Jump_Side {
				buttons = {.Left, .Jet} if body.direction == 1 else {.Left, .Right, .Jet}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Roll_Back {
				buttons = {.Left, .Jet} if body.jet_fuel > 0 else {.Left}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if body.on_ground {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else {
				buttons = {.Left}
			}
		case .Jet_Backflip_Right:
			if legs.id == .Jump_Side && legs.frame < 10 {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else if legs.id == .Jump_Side && legs.frame == 10 {
				buttons = {.Right, .Jump}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Jump_Side {
				buttons = {.Right, .Jet} if body.direction == -1 else {.Left, .Right, .Jet}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Roll_Back {
				buttons = {.Right, .Jet} if body.jet_fuel > 0 else {.Right}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if body.on_ground {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else {
				buttons = {.Right}
			}
		case .Roll_Vault_Left:
			if legs.id == .Jump_Side && legs.frame < 10 {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else if legs.id == .Jump_Side && legs.frame == 10 {
				buttons = {.Left, .Jump}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Jump_Side {
				buttons = {.Left, .Jet} if body.direction == 1 else {.Left, .Right, .Jet}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Roll_Back {
				if legs.frame >= 2 && legs.frame <= 7 {
					buttons = {.Left, .Jump}
				} else {
					buttons = {.Left}
				}
				aim = pos + {200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if body.on_ground {
				buttons = {.Left, .Jump}
				aim = pos + {-200.0, 0}
			} else {
				buttons = {.Left}
			}
		case .Roll_Vault_Right:
			if legs.id == .Jump_Side && legs.frame < 10 {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else if legs.id == .Jump_Side && legs.frame == 10 {
				buttons = {.Right, .Jump}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Jump_Side {
				buttons = {.Right, .Jet} if body.direction == -1 else {.Left, .Right, .Jet}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if legs.id == .Roll_Back {
				if legs.frame >= 2 && legs.frame <= 7 {
					buttons = {.Right, .Jump}
				} else {
					buttons = {.Right}
				}
				aim = pos + {-200.0, 0}
				aim_lock = true
				aim_lock_strict = true
			} else if body.on_ground {
				buttons = {.Right, .Jump}
				aim = pos + {200.0, 0}
			} else {
				buttons = {.Right}
			}
		case .Vault_Jump_Left:
			if body.on_ground || (legs.id == .Jump && legs.frame <= 14) {
				buttons = {.Jump}
			} else {
				buttons = {.Left}
			}
		case .Vault_Jump_Right:
			if body.on_ground || (legs.id == .Jump && legs.frame <= 14) {
				buttons = {.Jump}
			} else {
				buttons = {.Right}
			}
		case .Power_Climb_Left:
			if body.on_ground || (legs.id == .Jump && legs.frame <= 14) {
				buttons = {.Jump}
			} else if body.jet_fuel > 0 {
				buttons = {.Left, .Jet}
			} else {
				buttons = {.Left}
			}
		case .Power_Climb_Right:
			if body.on_ground || (legs.id == .Jump && legs.frame <= 14) {
				buttons = {.Jump}
			} else if body.jet_fuel > 0 {
				buttons = {.Right, .Jet}
			} else {
				buttons = {.Right}
			}
		case .Jump_Jet_Left:
			if body.on_ground || (legs.id == .Jump_Side && legs.frame < 11) {
				buttons = {.Left, .Jump}
			} else if body.jet_fuel > 0 {
				buttons = {.Left, .Jet}
			} else {
				buttons = {.Left}
			}
		case .Jump_Jet_Right:
			if body.on_ground || (legs.id == .Jump_Side && legs.frame < 11) {
				buttons = {.Right, .Jump}
			} else if body.jet_fuel > 0 {
				buttons = {.Right, .Jet}
			} else {
				buttons = {.Right}
			}
		case .Hover_Jet_Left:
			if body.on_ground {
				buttons = {.Left, .Jump}
			} else if ((local_t / 5) & 1) == 0 && body.jet_fuel > 8 {
				buttons = {.Left, .Jet}
			} else {
				buttons = {.Left}
			}
		case .Hover_Jet_Right:
			if body.on_ground {
				buttons = {.Right, .Jump}
			} else if ((local_t / 5) & 1) == 0 && body.jet_fuel > 8 {
				buttons = {.Right, .Jet}
			} else {
				buttons = {.Right}
			}
		case .Jet_Left:
			buttons = {.Left, .Jet} if body.jet_fuel > 0 else {.Left}
		case .Jet_Right:
			buttons = {.Right, .Jet} if body.jet_fuel > 0 else {.Right}
		case .Jet_Burst_Up:
			dx := order.goal_pos.x - pos.x
			if local_t < 10 && body.jet_fuel > 0 {
				if dx < -10.0 do buttons += {.Left}
				if dx > 10.0 do buttons += {.Right}
				buttons += {.Jet}
			} else {
				buttons = {.Right} if dx >= 0 else {.Left}
			}
		case .Jet_Feather_Up:
			dx := order.goal_pos.x - pos.x
			if dx < -8.0 {
				buttons += {.Left}
			} else if dx > 8.0 {
				buttons += {.Right}
			}
			if body.on_ground {
				buttons += {.Jump}
			} else if (world_tick & 1) == 1 && body.jet_fuel > 0 {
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
				moving_toward := dx * body.velocity.x > 0
				will_overshoot := moving_toward && abs(body.velocity.x) * 4.5 > abs(dx)
				if !will_overshoot {
					if dx < 0 {
						buttons += {.Left}
					} else {
						buttons += {.Right}
					}
				}
			}
			if dy < -18.0 && body.on_ground {
				buttons += {.Jump}
			} else if dy < -28.0 && body.jet_fuel > 0 {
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
				if body.on_ground {
					buttons += {.Jump}
				} else if body.jet_fuel > 6 && pos.y >= hazard_pos.y - 24.0 {
					buttons += {.Jet}
				}
			} else {
				if body.on_ground {
					buttons = {.Jump}
				} else if body.jet_fuel > 0 {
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
			// Never send .Jump + .Jet together on ground (causes .Fall {0,0} ground paralysis!)
			if body.on_ground {
				buttons += {.Jump}
			} else if body.jet_fuel > 0 {
				buttons += {.Jet}
			}
		}
	}

	// Never overwrite aim_lock_strict (preserves 431.7 px/s Roll_Back pre-flip, trigger & flight!)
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
			// Handled by stance-aware eval_incoming_bullets in rollout loops (zero cost on calm ticks)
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
	body: ^game.Body,
	legs: res.Animation_State,
	stance: game.Stance,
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
	ours_home: bool,
) -> f32 {
	end_pos := body.pos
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
			esc_vel := clamp(body.velocity.x * esc_dir.x + body.velocity.y * esc_dir.y, -4.0, 8.0)
			score += order.urgency * (f32(touch_tick) - 120.0 - escape_delta) - 1.50 * esc_vel
		}
	} else if touched_goal && !order.hold_ground {
		bonus: f32 = 8.0 if (order.carrying_flag || order.role == .Retriever) else 0.0
		score += order.urgency * f32(touch_tick) - bonus
	} else {
		field_ticks := nav_travel_ticks(b, order.field_idx, end_pos, order.carrying_flag)
		euclid_ticks := dist_goal * (1.0 / 4.5)

		rem_ticks: f32
		if order.goal_kind == .Hold_Point {
			rem_ticks = euclid_ticks if dist_goal < 220.0 else field_ticks
		} else if dist_goal < 96.0 && field_ticks <= euclid_ticks * 1.70 + 8.0 {
			alpha := dist_goal * (1.0 / 96.0)
			rem_ticks = alpha * field_ticks + (1.0 - alpha) * euclid_ticks
		} else {
			rem_ticks = field_ticks
		}

		// Jet-fuel reserve penalty for upcoming vertical climbs along the path
		req_fuel := nav_climb_px(b, order.field_idx, end_pos) * (1.0 / 2.75)
		if req_fuel > f32(body.jet_fuel) {
			score += order.urgency * (req_fuel - f32(body.jet_fuel)) * 1.5
		}

		dir_to_goal := field_descent_dir(b, order.field_idx, end_pos, goal_end, order.carrying_flag)
		vel_proj := clamp(body.velocity.x * dir_to_goal.x + body.velocity.y * dir_to_goal.y, -4.0, 8.0)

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

	// Zero out terminal sightline threat when Carrier has own flag home so Carriers sprint home at full 431 px/s!
	if order.safety_weight > 0.01 && !(order.carrying_flag && ours_home) {
		score += eval_sightline_threat(b, g, end_pos, order.safety_weight)
	}

	// Position_Hint integration (want_cover & crouch_duel ONLY when hold_ground so runners never stall!)
	if hint != nil && hint.active {
		if hint.must_ground_crouch {
			grounded := body.on_ground || body.on_ground_permanent
			law_ready := grounded && ((legs.id == .Crouch && legs.frame > 13) || legs.id == .Crouch_Run || legs.id == .Crouch_Run_Back)
			if law_ready {
				score -= 35.0
			} else if grounded && (legs.id == .Crouch || stance == .Crouch) {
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
				if body.on_ground && stance == .Crouch {
					score -= 8.0
				}
			}
		}
		if hint.weight > 0.0 {
			d_anchor := utils.length(end_pos - hint.anchor_pos)
			score += hint.weight * abs(d_anchor - hint.ideal_dist) * 0.08
		}
	}

	if order.prefer_crouch && body.on_ground && stance == .Crouch {
		score -= 4.0
	}

	// Mild jet-fuel conservation tie-breaker
	score -= 0.02 * f32(body.jet_fuel)

	return score
}

@(private = "file")
save_best_candidate :: proc(
	n: ^Nav_State,
	use_fast: bool,
	cand_len: i32,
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
		n.best_plan_buf.len = cand_len
		if use_fast {
			for c in i32(0) ..< num_ckpts {
				n.best_fast_snaps[c] = n.cand_fast_snaps[c]
				n.best_ckpts[c] = n.cand_ckpts[c]
			}
		} else {
			for c in i32(0) ..< num_ckpts {
				n.best_snaps[c] = n.cand_snaps[c]
				n.best_ckpts[c] = n.cand_ckpts[c]
			}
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
	init_aim := me.controls.aim
	if init_aim.x == 0 && init_aim.y == 0 {
		init_aim = me.body.pos + {f32(me.body.direction) * 200.0, 0}
	}
	plan := Move_Plan {
		locked_aim = init_aim,
		next_pos   = me.body.pos + me.body.velocity,
		next_vel   = me.body.velocity,
	}

	if !me.active || me.vitals.dead || order.step_budget <= 0 {
		return plan
	}
	if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel {
		return plan
	}

	n := &b.nav
	sim := &n.sim
	fm := &n.fast_map
	anims := g.resources.animations
	p := &n.plans[slot]
	use_fast := fm.built && fast_sim_can_use(me)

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
	// Continuous Per-Tick Receding-Horizon Trajectory Optimizer (H = 104 / 72 / 48)
	// -------------------------------------------------------------------------
	prev_rem := p.len - p.age
	prev_ok := p.life == me.vitals.life && p.field_idx == order.field_idx && prev_rem >= 1
	pos_err := utils.length(me.body.pos - p.exp_pos[p.age]) if (prev_ok && p.age >= 0 && p.age < NAV_PLAN_MAX_LEN) else f32(999.0)
	goal_shift := utils.length(order.goal_pos - p.goal_pos) if prev_ok else f32(999.0)

	horizon := i32(48)
	if order.step_budget >= 1100 {
		horizon = 104
	} else if order.step_budget >= 600 {
		horizon = 72
	}
	if horizon > NAV_PLAN_MAX_LEN do horizon = NAV_PLAN_MAX_LEN
	num_ckpts := min((horizon + 7) / 8, i32(NAV_MAX_CKPTS))

	root_fs: Fast_State
	fs: Fast_State
	root_snap: lib.Sim_Snap
	if use_fast {
		fast_state_load(&root_fs, &g.world, slot)
	} else {
		lib.sim_load(sim, &g.world, slot)
		lib.sim_save(sim, slot, &root_snap)
	}

	ours := lib.flag_of(&g.world, b.team)
	own_base := lib.base_of(g, b.team)
	score_cap_check := order.carrying_flag && ours.home && ours.found
	grab_escape := !order.carrying_flag && !order.hold_ground && order.role == .Breaker && order.goal_kind != .Hold_Point
	need_flag_touch := order.goal_kind != .Hold_Point && (grab_escape || order.role == .Retriever)
	base_esc_ticks := f32(0.0)
	if grab_escape {
		base_esc_ticks = nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, order.goal_pos, true)
		if base_esc_ticks >= NAV_UNREACHABLE * 0.5 {
			base_esc_ticks = utils.length(own_base - order.goal_pos) * (1.0 / 4.2)
		}
	}

	hazard_pos, has_hazard, has_blast := nearest_hazard_pos(b, me.body.pos)
	inc_bullets: [4]Incoming_Bullet
	inc_dists: [4]f32
	inc_bullet_count := i32(0)
	if b.threat.hazard_count > 0 {
		my_chest := me.body.pos + {0, -9.0}
		for i in i32(0) ..< b.threat.hazard_count {
			h := &b.threat.hazards[i]
			if h.kind != .Fast_Bullet do continue
			end_p := h.pos + h.vel * 24.0
			d2 := point_seg_dist_sq(my_chest, h.pos, end_p)
			if d2 < 32.0 * 32.0 {
				if inc_bullet_count < 4 {
					inc_bullets[inc_bullet_count] = {pos = h.pos, vel = h.vel}
					inc_dists[inc_bullet_count] = d2
					inc_bullet_count += 1
				} else {
					worst_i := i32(0)
					for j in i32(1) ..< 4 {
						if inc_dists[j] > inc_dists[worst_i] do worst_i = j
					}
					if d2 < inc_dists[worst_i] {
						inc_bullets[worst_i] = {pos = h.pos, vel = h.vel}
						inc_dists[worst_i] = d2
					}
				}
			}
		}
	}
	has_incoming_bullet := inc_bullet_count > 0
	if has_incoming_bullet && !has_hazard {
		has_hazard = true
		hazard_pos = inc_bullets[0].pos
	}
	goal_touch_rad := max(order.goal_radius, 8.0)
	dist_now := utils.length(me.body.pos - order.goal_pos)
	descent := field_descent_dir(b, order.field_idx, me.body.pos, order.goal_pos, order.carrying_flag)
	pilot_cont: Nav_Macro = .Pilot_Backflip if (!combat_active || order.carrying_flag) else .Pilot_BHop

	steps_spent := i32(0)
	best_score := f32(1e9)
	best_valid := false
	best_hurt := f32(0.0)

	// -------------------------------------------------------------------------
	// Step A: Evaluate shifted previous plan first (every tick when prev_ok)
	// -------------------------------------------------------------------------
	if prev_ok &&
	   steps_spent + horizon <= order.step_budget &&
	   (order.hard_stop_fuel <= 0 || lib.instructions_left() > order.hard_stop_fuel) {
		if use_fast {
			fs = root_fs
		} else {
			lib.sim_restore(sim, slot, &root_snap)
		}
		dead_or_lost := false
		dead_after_grab := false
		h_cost := f32(0.0)
		touched := false
		t_touch := horizon
		cand_len := horizon
		cached_dir := descent

		for t in i32(0) ..< horizon {
			if (t & 7) == 0 {
				ck := t >> 3
				if ck < num_ckpts {
					if use_fast {
						n.cand_fast_snaps[ck] = fs
					} else {
						lib.sim_save(sim, slot, &n.cand_snaps[ck])
					}
					n.cand_ckpts[ck] = {hazard_cost = h_cost, touched_goal = touched, touch_tick = t_touch}
				}
			}

			cur_body: ^game.Body
			cur_legs: res.Animation_State
			cur_aim: Vec2
			cur_para: bool
			cur_cf: i32
			cur_tick: u32
			if use_fast {
				cur_body = &fs.body
				cur_legs = fs.legs
				cur_aim = fs.aim
				cur_para = false
				cur_cf = fs.cease_fire
				cur_tick = fs.tick
			} else {
				s := &sim.world.soldiers[slot]
				cur_body = &s.body
				cur_legs = s.pose.legs
				cur_aim = s.controls.aim
				cur_para = s.carrying.parachuting
				cur_cf = s.vitals.cease_fire
				cur_tick = sim.world.tick
			}
			n.cand_plan_buf.exp_pos[t] = cur_body.pos

			btns: game.Buttons
			aim: Vec2
			a_lock, a_strict: bool

			if touched && grab_escape {
				if (t & 3) == 0 || t == t_touch {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, cur_body.pos, own_base, true)
				}
				btns, aim, a_lock, a_strict = macro_command(.Pilot_Backflip, cur_body, cur_legs, cur_aim, cur_para, cur_cf, t - t_touch, t, cur_tick, order, hint, cached_dir, hazard_pos, has_hazard)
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
					cached_dir = field_descent_dir(b, order.field_idx, cur_body.pos, order.goal_pos, order.carrying_flag)
				}
				btns, aim, a_lock, a_strict = macro_command(pilot_cont, cur_body, cur_legs, cur_aim, cur_para, cur_cf, t - prev_rem, t, cur_tick, order, hint, cached_dir, hazard_pos, has_hazard)
			}

			n.cand_plan_buf.btns[t] = btns
			n.cand_plan_buf.aims[t] = aim
			n.cand_plan_buf.aim_locks[t] = a_lock
			n.cand_plan_buf.aim_stricts[t] = a_strict

			post_body: ^game.Body
			post_legs: res.Animation_State
			post_body_anim: res.Animation_State
			post_stance: game.Stance
			post_cf: i32
			died_or_lost: bool
			if use_fast {
				fast_sim_step(fm, anims, &fs, btns, aim)
				post_body = &fs.body
				post_legs = fs.legs
				post_body_anim = fs.body_anim
				post_stance = fs.stance
				post_cf = fs.cease_fire
				died_or_lost = fs.died || fs.lost
			} else {
				s := &sim.world.soldiers[slot]
				cmd := game.Command {
					sequence = s.controls.sequence + 1,
					buttons  = btns,
					aim      = aim,
				}
				lib.sim_step(sim, &g.resources, slot, cmd)
				s_after := &sim.world.soldiers[slot]
				post_body = &s_after.body
				post_legs = s_after.pose.legs
				post_body_anim = s_after.pose.body
				post_stance = s_after.controls.stance
				post_cf = s_after.vitals.cease_fire
				died_or_lost = sim.died || sim.lost
			}
			steps_spent += 1

			if t == 0 {
				n.cand_plan_buf.tick0_pos = post_body.pos
				n.cand_plan_buf.tick0_vel = post_body.velocity
			}
			if died_or_lost {
				if touched && grab_escape {
					dead_after_grab = true
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = post_body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].hazard_cost = 1e6
					}
				} else {
					dead_or_lost = true
				}
				break
			}
			h_cost += eval_tick_hazards(b, post_body.pos, post_stance, t + 1, hint)
			if has_incoming_bullet && t < 24 {
				h_cost += eval_incoming_bullets(post_body.pos, post_stance, t, &inc_bullets, inc_bullet_count)
			}
			if !touched && check_goal_arrived(g, post_body, post_legs, post_body_anim, post_stance, post_cf, order, ours, score_cap_check, need_flag_touch, goal_touch_rad, t + 1) {
				touched = true
				t_touch = t + 1
				if grab_escape {
					if use_fast {
						fs.carrying_flag = true
						fs.is_flag_thing = true
					}
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, post_body.pos, own_base, true)
				} else if !order.hold_ground {
					cand_len = t + 1
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = post_body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].touched_goal = true
					}
					break
				}
			}
		}

		if !dead_or_lost {
			end_body: ^game.Body
			end_legs: res.Animation_State
			end_stance: game.Stance
			end_hurt: f32
			if use_fast {
				end_body = &fs.body
				end_legs = fs.legs
				end_stance = fs.stance
				end_hurt = fs.hurt
			} else {
				es := &sim.world.soldiers[slot]
				end_body = &es.body
				end_legs = es.pose.legs
				end_stance = es.controls.stance
				end_hurt = sim.hurt
			}
			sc := eval_terminal(
				b, g, slot, end_body, end_legs, end_stance, order, hint,
				end_hurt, h_cost, touched, t_touch, horizon, grab_escape, own_base,
				base_esc_ticks, dead_after_grab, ours.home,
			)
			save_best_candidate(n, use_fast, cand_len, num_ckpts, &best_score, &best_valid, &best_hurt, sc, end_hurt)
		}
	}

	// -------------------------------------------------------------------------
	// Step B: Local-Blast full_replan + 12-Seed Cold (w/ Jet_Backflip) / 2-Seed Warm
	// -------------------------------------------------------------------------
	slot_idx := max(i32(0), b.macro.slot_index[slot])
	periodic_seed := ((i32(g.world.tick) + slot_idx * 4) % 12) == 0
	full_replan := !best_valid || is_stuck || pos_err > 4.0 || goal_shift > 28.0 || need_crouch_law || has_blast || periodic_seed

	step_b: [13]Nav_Macro
	step_b_count: i32
	if full_replan {
		step_b_count = 12
		if descent.x >= 0 {
			s10: Nav_Macro = .Dodge_Away if has_hazard else .Hover_Jet_Right
			s11: Nav_Macro = .Micro_Snap if dist_now < 110.0 else (.Power_Climb_Left if is_stuck else .Run_Right)
			step_b = {
				.Pilot_Backflip, .Pilot_Skim, .Pilot_BHop, .Pilot_Climb_Jet, .Pilot_Run_Drop,
				.Backflip_Right, .Skim_Backflip_Right, .Jet_Backflip_Right, .Power_Climb_Right, .Jump_Jet_Right,
				s10, s11,
				.Crouch_Hold,
			}
		} else {
			s10: Nav_Macro = .Dodge_Away if has_hazard else .Hover_Jet_Left
			s11: Nav_Macro = .Micro_Snap if dist_now < 110.0 else (.Power_Climb_Right if is_stuck else .Run_Left)
			step_b = {
				.Pilot_Backflip, .Pilot_Skim, .Pilot_BHop, .Pilot_Climb_Jet, .Pilot_Run_Drop,
				.Backflip_Left, .Skim_Backflip_Left, .Jet_Backflip_Left, .Power_Climb_Left, .Jump_Jet_Left,
				s10, s11,
				.Crouch_Hold,
			}
		}
		if order.hold_ground || order.prefer_crouch || need_crouch_law || has_incoming_bullet {
			step_b_count = 13
		}
	} else {
		step_b_count = 2
		step_b[0] = pilot_cont
		step_b[1] = .Micro_Snap if dist_now < 90.0 else .Pilot_Skim
		if has_incoming_bullet {
			step_b[2] = .Crouch_Hold
			step_b[3] = .Dodge_Away
			step_b_count = 4
		}
	}

	for mi in i32(0) ..< step_b_count {
		if steps_spent + horizon > order.step_budget do break
		if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel do break

		macro := step_b[mi]
		pilot_mode := is_pilot_macro(macro)
		cached_dir := descent

		if use_fast {
			fs = root_fs
		} else {
			lib.sim_restore(sim, slot, &root_snap)
		}
		dead_or_lost := false
		dead_after_grab := false
		h_cost := f32(0.0)
		touched := false
		t_touch := horizon
		cand_len := horizon

		for t in i32(0) ..< horizon {
			if (t & 7) == 0 {
				ck := t >> 3
				if ck < num_ckpts {
					if use_fast {
						n.cand_fast_snaps[ck] = fs
					} else {
						lib.sim_save(sim, slot, &n.cand_snaps[ck])
					}
					n.cand_ckpts[ck] = {hazard_cost = h_cost, touched_goal = touched, touch_tick = t_touch}
				}
			}

			cur_body: ^game.Body
			cur_legs: res.Animation_State
			cur_aim: Vec2
			cur_para: bool
			cur_cf: i32
			cur_tick: u32
			if use_fast {
				cur_body = &fs.body
				cur_legs = fs.legs
				cur_aim = fs.aim
				cur_para = false
				cur_cf = fs.cease_fire
				cur_tick = fs.tick
			} else {
				s := &sim.world.soldiers[slot]
				cur_body = &s.body
				cur_legs = s.pose.legs
				cur_aim = s.controls.aim
				cur_para = s.carrying.parachuting
				cur_cf = s.vitals.cease_fire
				cur_tick = sim.world.tick
			}
			n.cand_plan_buf.exp_pos[t] = cur_body.pos

			step_macro := macro
			local_t := t
			if touched && grab_escape {
				step_macro = .Pilot_Backflip
				local_t = t - t_touch
				if (t & 3) == 0 || t == t_touch {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, cur_body.pos, own_base, true)
				}
			} else if pilot_mode && t > 0 && (t & 3) == 0 {
				cached_dir = field_descent_dir(b, order.field_idx, cur_body.pos, order.goal_pos, order.carrying_flag)
			}

			btns, aim, a_lock, a_strict := macro_command(step_macro, cur_body, cur_legs, cur_aim, cur_para, cur_cf, local_t, t, cur_tick, order, hint, cached_dir, hazard_pos, has_hazard)
			n.cand_plan_buf.btns[t] = btns
			n.cand_plan_buf.aims[t] = aim
			n.cand_plan_buf.aim_locks[t] = a_lock
			n.cand_plan_buf.aim_stricts[t] = a_strict

			post_body: ^game.Body
			post_legs: res.Animation_State
			post_body_anim: res.Animation_State
			post_stance: game.Stance
			post_cf: i32
			died_or_lost: bool
			if use_fast {
				fast_sim_step(fm, anims, &fs, btns, aim)
				post_body = &fs.body
				post_legs = fs.legs
				post_body_anim = fs.body_anim
				post_stance = fs.stance
				post_cf = fs.cease_fire
				died_or_lost = fs.died || fs.lost
			} else {
				s := &sim.world.soldiers[slot]
				cmd := game.Command {
					sequence = s.controls.sequence + 1,
					buttons  = btns,
					aim      = aim,
				}
				lib.sim_step(sim, &g.resources, slot, cmd)
				s_after := &sim.world.soldiers[slot]
				post_body = &s_after.body
				post_legs = s_after.pose.legs
				post_body_anim = s_after.pose.body
				post_stance = s_after.controls.stance
				post_cf = s_after.vitals.cease_fire
				died_or_lost = sim.died || sim.lost
			}
			steps_spent += 1

			if t == 0 {
				n.cand_plan_buf.tick0_pos = post_body.pos
				n.cand_plan_buf.tick0_vel = post_body.velocity
			}
			if died_or_lost {
				if touched && grab_escape {
					dead_after_grab = true
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = post_body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].hazard_cost = 1e6
					}
				} else {
					dead_or_lost = true
				}
				break
			}
			h_cost += eval_tick_hazards(b, post_body.pos, post_stance, t + 1, hint)
			if has_incoming_bullet && t < 24 {
				h_cost += eval_incoming_bullets(post_body.pos, post_stance, t, &inc_bullets, inc_bullet_count)
			}
			if !touched && check_goal_arrived(g, post_body, post_legs, post_body_anim, post_stance, post_cf, order, ours, score_cap_check, need_flag_touch, goal_touch_rad, t + 1) {
				touched = true
				t_touch = t + 1
				if grab_escape {
					if use_fast {
						fs.carrying_flag = true
						fs.is_flag_thing = true
					}
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, post_body.pos, own_base, true)
				} else if !order.hold_ground {
					cand_len = t + 1
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = post_body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].touched_goal = true
					}
					break
				}
			}
		}

		if dead_or_lost do continue

		end_body: ^game.Body
		end_legs: res.Animation_State
		end_stance: game.Stance
		end_hurt: f32
		if use_fast {
			end_body = &fs.body
			end_legs = fs.legs
			end_stance = fs.stance
			end_hurt = fs.hurt
		} else {
			es := &sim.world.soldiers[slot]
			end_body = &es.body
			end_legs = es.pose.legs
			end_stance = es.controls.stance
			end_hurt = sim.hurt
		}
		sc := eval_terminal(
			b, g, slot, end_body, end_legs, end_stance, order, hint,
			end_hurt, h_cost, touched, t_touch, horizon, grab_escape, own_base,
			base_esc_ticks, dead_after_grab, ours.home,
		)
		save_best_candidate(n, use_fast, cand_len, num_ckpts, &best_score, &best_valid, &best_hurt, sc, end_hurt)
	}

	// -------------------------------------------------------------------------
	// Step C: Checkpoint-Local Macro Mutations + Raw Tape Ops (.Jet toggle & boundary shift)
	// -------------------------------------------------------------------------
	DUR_CHOICES := [6]i32{6, 8, 12, 16, 24, 32}
	max_mut_ck := max(i32(1), num_ckpts - 2)
	trans_buf: [NAV_PLAN_MAX_LEN]i32
	mut_iters := i32(0)
	for best_valid && mut_iters < 220 && steps_spent + 16 <= order.step_budget {
		if order.hard_stop_fuel > 0 && lib.instructions_left() <= order.hard_stop_fuel do break

		mut_iters += 1

		// ~30% raw tape mutations (15% .Jet window toggle, 15% button-transition boundary shift)
		tape_mode: i32 = 0 // 0 = macro mutation, 1 = toggle .Jet, 2 = boundary shift
		tape_win_lo: i32 = 0
		tape_win_hi: i32 = 0
		tape_fill_btn: game.Buttons = {}
		ck: i32 = 0

		plan_lim := min(n.best_plan_buf.len, horizon)
		if plan_lim >= 16 && rng_int(&b.rng, 10) < 3 {
			tape_mode = 1 if rng_int(&b.rng, 2) == 0 else 2
			if tape_mode == 2 {
				trans_count: i32 = 0
				for k in i32(1) ..< plan_lim {
					if n.best_plan_buf.btns[k] != n.best_plan_buf.btns[k - 1] {
						trans_buf[trans_count] = k
						trans_count += 1
					}
				}
				if trans_count > 0 {
					bnd := trans_buf[rng_int(&b.rng, trans_count)]
					delta := 1 + rng_int(&b.rng, 5)
					if rng_int(&b.rng, 2) == 0 do delta = -delta
					new_bnd := clamp(bnd + delta, i32(0), plan_lim - 1)
					if new_bnd != bnd {
						tape_win_lo = min(bnd, new_bnd)
						tape_win_hi = max(bnd, new_bnd)
						tape_fill_btn = n.best_plan_buf.btns[bnd - 1] if delta > 0 else n.best_plan_buf.btns[bnd]
						ck = min(tape_win_lo >> 3, num_ckpts - 1)
					} else {
						tape_mode = 1
					}
				} else {
					tape_mode = 1
				}
			}
			if tape_mode == 1 {
				win_len := 4 + rng_int(&b.rng, 13) // 4..16 ticks
				max_start := max(i32(1), plan_lim - win_len)
				tape_win_lo = rng_int(&b.rng, max_start)
				tape_win_hi = min(tape_win_lo + win_len, plan_lim)
				ck = min(tape_win_lo >> 3, num_ckpts - 1)
			}
		} else {
			if (mut_iters & 1) == 0 {
				ck = rng_int(&b.rng, min(i32(4), max_mut_ck))
			} else {
				ck = rng_int(&b.rng, max_mut_ck)
			}
		}

		t0 := ck * 8
		rem := horizon - t0
		if rem < 16 || steps_spent + rem > order.step_budget do continue
		meta := n.best_ckpts[ck]
		if meta.hazard_cost >= 1e5 do continue
		if meta.touched_goal && !order.hold_ground && !grab_escape do continue
		if tape_mode != 0 && meta.touched_goal && grab_escape do continue

		ck_pos := n.best_fast_snaps[ck].body.pos if use_fast else n.best_snaps[ck].soldier.body.pos
		ck_dir: Vec2
		if meta.touched_goal && grab_escape {
			ck_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, ck_pos, own_base, true)
		} else {
			ck_dir = field_descent_dir(b, order.field_idx, ck_pos, order.goal_pos, order.carrying_flag)
		}

		mut_macro: Nav_Macro = .Pilot_Backflip
		mut_is_pilot := false
		t_end_mut := t0
		if tape_mode == 0 {
			ck_right := ck_dir.x >= 0
			ck_extra: Nav_Macro
			if has_blast {
				ck_extra = .Dodge_Away
			} else if has_incoming_bullet {
				ck_extra = .Crouch_Hold if (mut_iters & 1) == 0 else .Dodge_Away
			} else if has_hazard {
				ck_extra = .Dodge_Away
			} else if utils.length(ck_pos - order.goal_pos) < 95.0 {
				ck_extra = .Micro_Snap
			} else if ck_dir.y > 0.55 {
				// Never drop with Idle_Stand ({}) into .Fall {0,0} wipe — hold goal-ward run!
				ck_extra = .Run_Right if ck_right else .Run_Left
			} else if is_stuck {
				ck_extra = .Power_Climb_Left if ck_right else .Power_Climb_Right
			} else {
				ck_extra = .Skim_Backflip_Left if ck_right else .Skim_Backflip_Right
			}
			ck_pilot_alt: Nav_Macro = .Pilot_Climb_Jet if ck_dir.y < -0.15 else .Pilot_Run_Drop

			ck_pool: [15]Nav_Macro
			if ck_right {
				ck_pool = {
					.Pilot_Backflip, .Pilot_Skim, .Pilot_BHop, ck_pilot_alt,
					.Backflip_Right, .Skim_Backflip_Right, .Jet_Backflip_Right, .Backflip_Delay_Right, .BHop_Right,
					.Power_Climb_Right, .Vault_Jump_Right, .Jump_Jet_Right, .Hover_Jet_Right,
					.Run_Right, ck_extra,
				}
			} else {
				ck_pool = {
					.Pilot_Backflip, .Pilot_Skim, .Pilot_BHop, ck_pilot_alt,
					.Backflip_Left, .Skim_Backflip_Left, .Jet_Backflip_Left, .Backflip_Delay_Left, .BHop_Left,
					.Power_Climb_Left, .Vault_Jump_Left, .Jump_Jet_Left, .Hover_Jet_Left,
					.Run_Left, ck_extra,
				}
			}

			mut_macro = ck_pool[rng_int(&b.rng, i32(len(ck_pool)))]
			mut_is_pilot = is_pilot_macro(mut_macro)
			dur := DUR_CHOICES[rng_int(&b.rng, 6)]
			if mut_macro == .Vault_Jump_Left || mut_macro == .Vault_Jump_Right || mut_macro == .Power_Climb_Left || mut_macro == .Power_Climb_Right {
				if dur < 18 do dur = 18
			}
			t_end_mut = min(t0 + dur, horizon)
		}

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
		if use_fast {
			for c in i32(0) ..< ck {
				n.cand_fast_snaps[c] = n.best_fast_snaps[c]
				n.cand_ckpts[c] = n.best_ckpts[c]
			}
			fs = n.best_fast_snaps[ck]
		} else {
			for c in i32(0) ..< ck {
				n.cand_snaps[c] = n.best_snaps[c]
				n.cand_ckpts[c] = n.best_ckpts[c]
			}
			lib.sim_restore(sim, slot, &n.best_snaps[ck])
		}

		h_cost := meta.hazard_cost
		touched := meta.touched_goal
		t_touch := meta.touch_tick
		cand_len := horizon
		dead_or_lost := false
		dead_after_grab := false
		cached_dir := ck_dir

		use_plan_tail := (tape_mode == 0) && (t_end_mut + 6 < n.best_plan_buf.len) && !(touched && grab_escape) && (rng_int(&b.rng, 3) == 0)
		tail_pilot: Nav_Macro = .Pilot_Skim if (rng_int(&b.rng, 4) == 0 && (!combat_active || order.carrying_flag)) else pilot_cont
		tail_dir_valid := false

		for t in t0 ..< horizon {
			if (t & 7) == 0 {
				c := t >> 3
				if c < num_ckpts {
					if use_fast {
						n.cand_fast_snaps[c] = fs
					} else {
						lib.sim_save(sim, slot, &n.cand_snaps[c])
					}
					n.cand_ckpts[c] = {hazard_cost = h_cost, touched_goal = touched, touch_tick = t_touch}
				}
			}

			cur_body: ^game.Body
			cur_legs: res.Animation_State
			cur_aim: Vec2
			cur_para: bool
			cur_cf: i32
			cur_tick: u32
			if use_fast {
				cur_body = &fs.body
				cur_legs = fs.legs
				cur_aim = fs.aim
				cur_para = false
				cur_cf = fs.cease_fire
				cur_tick = fs.tick
			} else {
				s := &sim.world.soldiers[slot]
				cur_body = &s.body
				cur_legs = s.pose.legs
				cur_aim = s.controls.aim
				cur_para = s.carrying.parachuting
				cur_cf = s.vitals.cease_fire
				cur_tick = sim.world.tick
			}
			n.cand_plan_buf.exp_pos[t] = cur_body.pos

			btns: game.Buttons
			aim: Vec2
			a_lock, a_strict: bool

			if touched && grab_escape {
				if t == t0 || t == t_touch || (t & 3) == 0 {
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, cur_body.pos, own_base, true)
				}
				btns, aim, a_lock, a_strict = macro_command(.Pilot_Backflip, cur_body, cur_legs, cur_aim, cur_para, cur_cf, t - t_touch, t, cur_tick, order, hint, cached_dir, hazard_pos, has_hazard)
			} else if tape_mode != 0 {
				if t < n.best_plan_buf.len {
					btns = n.best_plan_buf.btns[t]
					if t >= tape_win_lo && t < tape_win_hi {
						if tape_mode == 1 {
							btns ~= {.Jet}
						} else {
							btns = tape_fill_btn
						}
					}
					aim = n.best_plan_buf.aims[t]
					a_lock = n.best_plan_buf.aim_locks[t]
					a_strict = n.best_plan_buf.aim_stricts[t]
					if combat_active && t < 16 && !a_strict {
						aim = hint.combat_aim
						a_lock = false
					}
				} else {
					if !tail_dir_valid || (t & 3) == 0 {
						cached_dir = field_descent_dir(b, order.field_idx, cur_body.pos, order.goal_pos, order.carrying_flag)
						tail_dir_valid = true
					}
					btns, aim, a_lock, a_strict = macro_command(tail_pilot, cur_body, cur_legs, cur_aim, cur_para, cur_cf, t - n.best_plan_buf.len, t, cur_tick, order, hint, cached_dir, hazard_pos, has_hazard)
				}
			} else if t < t_end_mut {
				if mut_is_pilot && t > t0 && (t & 3) == 0 {
					cached_dir = field_descent_dir(b, order.field_idx, cur_body.pos, order.goal_pos, order.carrying_flag)
				}
				btns, aim, a_lock, a_strict = macro_command(mut_macro, cur_body, cur_legs, cur_aim, cur_para, cur_cf, t - t0, t, cur_tick, order, hint, cached_dir, hazard_pos, has_hazard)
			} else {
				replayed := false
				if use_plan_tail && t < n.best_plan_buf.len {
					if !n.best_plan_buf.aim_stricts[t] || cur_legs.id == .Jump_Side || cur_legs.id == .Roll_Back {
						btns = n.best_plan_buf.btns[t]
						aim = n.best_plan_buf.aims[t]
						a_lock = n.best_plan_buf.aim_locks[t]
						a_strict = n.best_plan_buf.aim_stricts[t]
						if combat_active && t < 16 && !a_strict {
							aim = hint.combat_aim
							a_lock = false
						}
						replayed = true
					} else {
						use_plan_tail = false
					}
				}
				if !replayed {
					if !tail_dir_valid || (t & 3) == 0 {
						cached_dir = field_descent_dir(b, order.field_idx, cur_body.pos, order.goal_pos, order.carrying_flag)
						tail_dir_valid = true
					}
					btns, aim, a_lock, a_strict = macro_command(tail_pilot, cur_body, cur_legs, cur_aim, cur_para, cur_cf, t - t_end_mut, t, cur_tick, order, hint, cached_dir, hazard_pos, has_hazard)
				}
			}

			n.cand_plan_buf.btns[t] = btns
			n.cand_plan_buf.aims[t] = aim
			n.cand_plan_buf.aim_locks[t] = a_lock
			n.cand_plan_buf.aim_stricts[t] = a_strict

			post_body: ^game.Body
			post_legs: res.Animation_State
			post_body_anim: res.Animation_State
			post_stance: game.Stance
			post_cf: i32
			died_or_lost: bool
			if use_fast {
				fast_sim_step(fm, anims, &fs, btns, aim)
				post_body = &fs.body
				post_legs = fs.legs
				post_body_anim = fs.body_anim
				post_stance = fs.stance
				post_cf = fs.cease_fire
				died_or_lost = fs.died || fs.lost
			} else {
				s := &sim.world.soldiers[slot]
				cmd := game.Command {
					sequence = s.controls.sequence + 1,
					buttons  = btns,
					aim      = aim,
				}
				lib.sim_step(sim, &g.resources, slot, cmd)
				s_after := &sim.world.soldiers[slot]
				post_body = &s_after.body
				post_legs = s_after.pose.legs
				post_body_anim = s_after.pose.body
				post_stance = s_after.controls.stance
				post_cf = s_after.vitals.cease_fire
				died_or_lost = sim.died || sim.lost
			}
			steps_spent += 1

			if t == 0 {
				n.cand_plan_buf.tick0_pos = post_body.pos
				n.cand_plan_buf.tick0_vel = post_body.velocity
			}
			if died_or_lost {
				if touched && grab_escape {
					dead_after_grab = true
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = post_body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].hazard_cost = 1e6
					}
				} else {
					dead_or_lost = true
				}
				break
			}
			h_cost += eval_tick_hazards(b, post_body.pos, post_stance, t + 1, hint)
			if has_incoming_bullet && t < 24 {
				h_cost += eval_incoming_bullets(post_body.pos, post_stance, t, &inc_bullets, inc_bullet_count)
			}
			if !touched && check_goal_arrived(g, post_body, post_legs, post_body_anim, post_stance, post_cf, order, ours, score_cap_check, need_flag_touch, goal_touch_rad, t + 1) {
				touched = true
				t_touch = t + 1
				if grab_escape {
					if use_fast {
						fs.carrying_flag = true
						fs.is_flag_thing = true
					}
					cached_dir = field_descent_dir(b, FIELD_OWN_BASE_FLAGGER, post_body.pos, own_base, true)
				} else if !order.hold_ground {
					cand_len = t + 1
					for fill in t + 1 ..< horizon {
						n.cand_plan_buf.btns[fill] = {}
						n.cand_plan_buf.aims[fill] = aim
						n.cand_plan_buf.aim_locks[fill] = false
						n.cand_plan_buf.aim_stricts[fill] = false
						n.cand_plan_buf.exp_pos[fill] = post_body.pos
					}
					for c_rem in (t >> 3) + 1 ..< num_ckpts {
						n.cand_ckpts[c_rem].touched_goal = true
					}
					break
				}
			}
		}

		if dead_or_lost do continue

		end_body: ^game.Body
		end_legs: res.Animation_State
		end_stance: game.Stance
		end_hurt: f32
		if use_fast {
			end_body = &fs.body
			end_legs = fs.legs
			end_stance = fs.stance
			end_hurt = fs.hurt
		} else {
			es := &sim.world.soldiers[slot]
			end_body = &es.body
			end_legs = es.pose.legs
			end_stance = es.controls.stance
			end_hurt = sim.hurt
		}
		sc := eval_terminal(
			b, g, slot, end_body, end_legs, end_stance, order, hint,
			end_hurt, h_cost, touched, t_touch, horizon, grab_escape, own_base,
			base_esc_ticks, dead_after_grab, ours.home,
		)
		save_best_candidate(n, use_fast, cand_len, num_ckpts, &best_score, &best_valid, &best_hurt, sc, end_hurt)
	}

	if !best_valid {
		p.len = 0
		plan.steps_spent = steps_spent
		return plan
	}

	// Persist winning plan for receding-horizon warm-start (preserving cand_len & stuck tracker!)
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
