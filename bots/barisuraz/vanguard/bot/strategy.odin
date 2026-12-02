package bot

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

strategy_new_round :: proc(b: ^Bots, g: ^game.Game) {
	_ = g
	for i in 0 ..< game.MAX_PLAYERS {
		b.macro.orders[i] = {}
		b.macro.prev_roles[i] = .Breaker
		b.macro.enemy_respawn_ticks[i] = 0
	}
	b.macro.standoff_ticks = 0
	b.macro.last_pass_tick = 0
}

strategy_loadout :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {
	_ = b
	_ = slot
	w := &g.world
	// All-3 Desert Eagles primary: 1-tick spread-cancelled burst + free 18t cooldown backflip window!
	prim_prefs := [4]res.Weapon{.Desert_Eagles, .MP5, .AK74, .Steyr_AUG}
	// Fast 39t USSOCOM secondary on all 3 slots: zero self-roots, zero LAW self-kills
	sec_prefs := [3]res.Weapon{.USSOCOM, .LAW, .Knife}

	primary := pick_allowed_weapon(w, prim_prefs[:], .Desert_Eagles)
	secondary := pick_allowed_weapon(w, sec_prefs[:], .USSOCOM)
	return {primary = primary, secondary = secondary}
}

strategy_hear :: proc(b: ^Bots, g: ^game.Game) {
	rulings := g.output.rulings.data[:g.output.rulings.len]
	for &r in rulings {
		switch v in r {
		case game.Kill:
			t := int(v.target)
			if t >= 0 && t < game.MAX_PLAYERS && !b.mine[t] {
				b.macro.enemy_respawn_ticks[t] = v.respawn
			}
		case game.Respawn:
			t := int(v.target)
			if t >= 0 && t < game.MAX_PLAYERS {
				b.macro.enemy_respawn_ticks[t] = 0
			}
		case game.Flag_Throw:
			s := int(v.soldier)
			if s >= 0 && s < game.MAX_PLAYERS && b.mine[s] {
				b.macro.last_pass_tick = g.world.tick
			}
		case game.Damage, game.Gun_Drop, game.Knife_Land, game.Flag_Grab, game.Flag_Return, game.Flag_Capture, game.Pickup, game.Thing_Respawn:
		}
	}
}

strategy_assign_orders :: proc(b: ^Bots, g: ^game.Game) {
	w := &g.world
	enemy_team := lib.enemy_of(b.team)
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, enemy_team)
	own_base := lib.base_of(g, b.team)
	enemy_base := lib.base_of(g, enemy_team)

	// Sync enemy respawn counters from world state
	for &s, k in w.soldiers {
		if !s.active || s.team == b.team || s.team == .Spectator {
			b.macro.enemy_respawn_ticks[k] = 0
			continue
		}
		if s.vitals.dead {
			b.macro.enemy_respawn_ticks[k] = s.vitals.respawn_counter
		} else {
			b.macro.enemy_respawn_ticks[k] = 0
		}
	}

	// Reset dynamic field requests for this tick
	for k in 0 ..< NAV_DYN_FIELDS {
		b.nav.dyn_req[k] = {}
	}

	// Clear orders for our slots
	alive_slots: [TEAM_SLOTS]game.Soldier_Id
	alive_count: i32 = 0
	for k in 0 ..< b.my_count {
		slot := b.my_slots[k]
		b.macro.orders[slot] = {focus_target = -1, goal_radius = 18.0, urgency = 2.0, safety_weight = 0.15}
		if lib.alive(w, slot) {
			alive_slots[alive_count] = slot
			alive_count += 1
		}
	}
	if alive_count == 0 do return

	// Identify carriers
	carrier_slot: i32 = -1
	if holder, ok := theirs.holder.?; ok && b.mine[holder] && lib.alive(w, holder) {
		carrier_slot = i32(holder)
	}
	enemy_carrier_slot: i32 = -1
	if holder, ok := ours.holder.?; ok && !b.mine[holder] && lib.alive(w, holder) {
		enemy_carrier_slot = i32(holder)
	}

	standoff := carrier_slot >= 0 && enemy_carrier_slot >= 0
	if standoff {
		b.macro.standoff_ticks += 1
	} else {
		b.macro.standoff_ticks = 0
	}

	// Exact own flag pole center for body-blocking
	own_flag_mid := own_base
	if ours.found {
		th := &w.things[ours.id]
		own_flag_mid = (th.points[0] + th.points[1]) * 0.5
	}

	// Configure FIELD_DYN_0: velocity-led enemy carrier OR loose enemy flag OR Carrier escort screen point
	dyn0_goal := enemy_base
	escort_pt := own_base
	loose_theirs_field := FIELD_DYN_0
	if enemy_carrier_slot >= 0 {
		ec := &w.soldiers[enemy_carrier_slot]
		lead := ec.body.pos + ec.body.velocity * 8.0
		dyn0_goal = lead if lib.walk_clear(g, b.team, ec.body.pos + {0, -8}, lead + {0, -8}, false) else ec.body.pos
		b.nav.dyn_req[0] = {active = true, goal_pos = dyn0_goal, carrying_flag = false}
	} else if theirs.found && !theirs.home && theirs.holder == nil {
		dyn0_goal = theirs.pos
		b.nav.dyn_req[0] = {active = true, goal_pos = dyn0_goal, carrying_flag = false}
	} else if carrier_slot >= 0 {
		// FIELD_DYN_0 is idle when we hold their flag and enemy does not hold ours -> dedicate to Escort screen point!
		c_pos := w.soldiers[carrier_slot].body.pos
		near_e := nearest_enemy_slot(w, b.team, c_pos, 600.0)
		dir := (w.soldiers[near_e].body.pos - c_pos) if near_e >= 0 else (own_base - c_pos)
		dlen := utils.length(dir)
		escort_pt = c_pos + (dir / dlen) * 45.0 if dlen > 1.0 else c_pos
		b.nav.dyn_req[0] = {active = true, goal_pos = escort_pt, carrying_flag = false}
	}

	// Configure FIELD_DYN_1: our loose flag OR standoff perch for carrier OR loose enemy flag (when FIELD_DYN_0 tracks enemy carrier)
	standoff_pos := own_base
	if carrier_slot >= 0 && !ours.home {
		standoff_pos = pick_standoff_spot(b, g, w.soldiers[carrier_slot].body.pos, w.soldiers[carrier_slot].vitals.health)
	}

	carrier_self_returns := false
	retriever_slot: i32 = -1
	best_mate_to_loose: f32 = NAV_UNREACHABLE

	if ours.found && !ours.home && ours.holder == nil {
		// Our flag is loose on the map
		b.nav.dyn_req[1] = {active = true, goal_pos = ours.pos, carrying_flag = false}

		best_ret_score: f32 = NAV_UNREACHABLE
		for i in 0 ..< alive_count {
			slot := alive_slots[i]
			if i32(slot) == carrier_slot do continue
			d_ticks := est_ticks_to_pos(b, FIELD_DYN_1, w.soldiers[slot].body.pos, ours.pos, false)
			sticky := d_ticks - (20.0 if b.macro.prev_roles[slot] == .Retriever else 0.0)
			if sticky < best_ret_score {
				best_ret_score = sticky
				best_mate_to_loose = d_ticks
				retriever_slot = i32(slot)
			}
		}

		if carrier_slot >= 0 {
			c_sol := &w.soldiers[carrier_slot]
			c_to_loose := est_ticks_to_pos(b, FIELD_DYN_1, c_sol.body.pos, ours.pos, true)
			enemy_camping_loose := nearest_enemy_dist(w, b.team, ours.pos) < 260.0
			if (c_sol.vitals.health > 60.0 || !enemy_camping_loose) && (retriever_slot < 0 || c_to_loose + 20.0 < best_mate_to_loose) {
				carrier_self_returns = true
				b.nav.dyn_req[1].carrying_flag = true
			}
		}
	} else if carrier_slot >= 0 && !ours.home {
		// True standoff: use FIELD_DYN_1 for carrier's safe standoff perch
		b.nav.dyn_req[1] = {active = true, goal_pos = standoff_pos, carrying_flag = true}
	} else if enemy_carrier_slot >= 0 && theirs.found && !theirs.home && theirs.holder == nil {
		// Enemy holds our flag AND their flag is loose: dedicate FIELD_DYN_1 to their loose flag so Breakers never follow enemy carrier!
		b.nav.dyn_req[1] = {active = true, goal_pos = theirs.pos, carrying_flag = false}
		loose_theirs_field = FIELD_DYN_1
	}

	assigned: [game.MAX_PLAYERS]bool

	// 1. Assign Carrier
	carrier_home_ticks: f32 = NAV_UNREACHABLE
	if carrier_slot >= 0 {
		c_id := game.Soldier_Id(carrier_slot)
		c_sol := &w.soldiers[carrier_slot]
		carrier_home_ticks = nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, c_sol.body.pos, true)
		if carrier_home_ticks >= NAV_UNREACHABLE * 0.5 {
			carrier_home_ticks = utils.length(c_sol.body.pos - own_base) / 4.2
		}

		order := &b.macro.orders[carrier_slot]
		order.role = .Carrier
		order.carrying_flag = true
		order.focus_target = -1

		if ours.home {
			order.goal_kind = .Base_Field
			order.field_idx = FIELD_OWN_BASE_FLAGGER
			order.goal_pos = ours.pos if ours.found else own_base
			order.goal_radius = 14.0
			order.urgency = 2.5
			order.safety_weight = 0.35
		} else if carrier_self_returns {
			order.goal_kind = .Dynamic_Field
			order.field_idx = FIELD_DYN_1
			order.goal_pos = ours.pos
			order.goal_radius = 14.0
			order.urgency = 2.5
			order.safety_weight = 0.35
		} else if ours.found && ours.holder == nil && retriever_slot >= 0 && best_mate_to_loose <= carrier_home_ticks + 30.0 {
			// Teammate will touch-return our flag right before/as we arrive home
			order.goal_kind = .Base_Field
			order.field_idx = FIELD_OWN_BASE_FLAGGER
			order.goal_pos = own_base
			order.goal_radius = 14.0
			order.urgency = 2.1
			order.safety_weight = 0.45
		} else {
			// Standoff kiting: route to safest standoff perch; never crouch/hold when enemy is within 420 px
			order.field_idx = FIELD_DYN_1
			order.goal_pos = standoff_pos
			order.goal_radius = 22.0
			dist_spot := utils.length(c_sol.body.pos - standoff_pos)
			e_near_c := nearest_enemy_dist(w, b.team, c_sol.body.pos)
			if dist_spot < 90.0 && e_near_c >= 420.0 {
				order.goal_kind = .Hold_Point
				order.hold_ground = true
				order.prefer_crouch = true
			} else {
				order.goal_kind = .Dynamic_Field
				order.hold_ground = false
				order.prefer_crouch = false
			}
			order.urgency = 1.7
			order.safety_weight = 0.90
		}

		// Evaluate tactical Flag_Throw relay pass (never onto an empty stand!)
		evaluate_flag_relay(b, g, c_id, ours, carrier_home_ticks, order)
		assigned[carrier_slot] = true
	}

	// 2. Assign Flag-Pole Body Blocker (or mobile guard) when our flag is home and threatened
	if ours.home {
		blocker_slot, hold_pole := pick_pole_blocker(b, g, alive_slots[:alive_count], &assigned, own_flag_mid, carrier_slot >= 0, carrier_home_ticks)
		if blocker_slot >= 0 {
			order := &b.macro.orders[blocker_slot]
			order.role = .Blocker
			order.field_idx = FIELD_OWN_BASE_NORMAL
			order.goal_pos = own_flag_mid
			if hold_pole {
				order.goal_kind = .Hold_Point
				order.goal_radius = 3.0
				order.hold_ground = true
				order.prefer_crouch = true
				order.urgency = 2.2
				order.safety_weight = 0.20
			} else {
				// Mobile guard mode: intercept incoming attackers from motion/cover
				order.goal_kind = .Base_Field
				order.goal_radius = 36.0
				order.hold_ground = false
				order.prefer_crouch = false
				order.urgency = 2.0
				order.safety_weight = 0.25
			}
			order.focus_target = nearest_enemy_slot(w, b.team, own_flag_mid, 750.0)
			assigned[blocker_slot] = true
		}
	}

	// 3. Assign Retriever (and 2nd Retriever on contested loose own flag!) if our flag is loose and carrier isn't self-returning
	if ours.found && !ours.home && ours.holder == nil && !carrier_self_returns {
		loose_threat := nearest_enemy_slot(w, b.team, ours.pos, 450.0)
		if retriever_slot >= 0 && !assigned[retriever_slot] {
			order := &b.macro.orders[retriever_slot]
			order.role = .Retriever
			order.goal_kind = .Dynamic_Field
			order.field_idx = FIELD_DYN_1
			order.goal_pos = ours.pos
			order.goal_radius = 16.0
			order.urgency = 2.5
			order.safety_weight = 0.10
			order.focus_target = loose_threat
			assigned[retriever_slot] = true
		}

		// 2nd Retriever: win contested loose-flag return races 2v1 when close (< 85t) and not right on enemy flag (> 200 px)
		for i in 0 ..< alive_count {
			slot := alive_slots[i]
			if assigned[slot] do continue
			s_pos := w.soldiers[slot].body.pos
			if theirs.found && utils.length(s_pos - theirs.pos) <= 200.0 do continue
			if est_ticks_to_pos(b, FIELD_DYN_1, s_pos, ours.pos, false) < 85.0 {
				order := &b.macro.orders[slot]
				order.role = .Retriever
				order.goal_kind = .Dynamic_Field
				order.field_idx = FIELD_DYN_1
				order.goal_pos = ours.pos
				order.goal_radius = 16.0
				order.urgency = 2.5
				order.safety_weight = 0.10
				order.focus_target = loose_threat
				assigned[slot] = true
				break
			}
		}
	}

	// 4. Assign Escort / Hunters when enemy holds our flag
	if enemy_carrier_slot >= 0 {
		ec := &w.soldiers[enemy_carrier_slot]
		ec_pos := ec.body.pos
		ec_vel := ec.body.velocity
		if standoff {
			// True standoff (both flags held): only peel Escort if carrier < 110 HP and enemy < 220 px; else 2v1 Hunter advantage!
			c_sol := &w.soldiers[carrier_slot]
			c_pos := c_sol.body.pos
			if c_sol.vitals.health < 110.0 {
				threat_slot := nearest_enemy_slot(w, b.team, c_pos, 220.0)
				if threat_slot >= 0 {
					escort_slot: i32 = -1
					best_d: f32 = 1e9
					for i in 0 ..< alive_count {
						slot := alive_slots[i]
						if assigned[slot] do continue
						d := utils.length(w.soldiers[slot].body.pos - c_pos)
						if d < best_d {
							best_d = d
							escort_slot = i32(slot)
						}
					}
					if escort_slot >= 0 && best_d < 700.0 {
						order := &b.macro.orders[escort_slot]
						order.role = .Escort
						order.goal_kind = .Hold_Point if best_d < 160.0 else .Dynamic_Field
						order.field_idx = FIELD_DYN_1
						order.goal_pos = c_pos
						order.goal_vel = c_sol.body.velocity
						order.goal_radius = 40.0
						order.urgency = 1.8
						order.safety_weight = 0.25
						order.focus_target = threat_slot
						assigned[escort_slot] = true
					}
				}
			}

			// Remaining unassigned teammates hunt the enemy carrier (2v1!)
			for i in 0 ..< alive_count {
				slot := alive_slots[i]
				if assigned[slot] do continue
				order := &b.macro.orders[slot]
				order.role = .Hunter
				order.goal_kind = .Dynamic_Field
				order.field_idx = FIELD_DYN_0
				order.goal_pos = ec_pos
				order.goal_vel = ec_vel
				order.goal_radius = 22.0
				order.urgency = 2.3
				order.safety_weight = 0.10
				order.focus_target = enemy_carrier_slot
				assigned[slot] = true
			}
		} else {
			// Enemy holds our flag, we do NOT hold theirs: Counter-Grab > blind 3-man chase!
			unassigned_n: i32 = 0
			for i in 0 ..< alive_count {
				if !assigned[alive_slots[i]] do unassigned_n += 1
			}

			// Pick ONLY 1 primary Hunter with 20t role stickiness (keep any soldier < 180 px from enemy flag as Breaker if another teammate exists)
			primary_hunter: i32 = -1
			best_h_ticks: f32 = NAV_UNREACHABLE
			fallback_hunter: i32 = -1
			best_fb_ticks: f32 = NAV_UNREACHABLE
			for i in 0 ..< alive_count {
				slot := alive_slots[i]
				if assigned[slot] do continue
				s_pos := w.soldiers[slot].body.pos
				t := est_ticks_to_pos(b, FIELD_DYN_0, s_pos, dyn0_goal, false)
				sticky := t - (20.0 if b.macro.prev_roles[slot] == .Hunter else 0.0)
				if sticky < best_fb_ticks {
					best_fb_ticks = sticky
					fallback_hunter = i32(slot)
				}
				if unassigned_n >= 2 && theirs.found && utils.length(s_pos - theirs.pos) < 180.0 {
					continue
				}
				if sticky < best_h_ticks {
					best_h_ticks = sticky
					primary_hunter = i32(slot)
				}
			}
			if primary_hunter < 0 {
				primary_hunter = fallback_hunter
			}
			if primary_hunter >= 0 {
				order := &b.macro.orders[primary_hunter]
				order.role = .Hunter
				order.goal_kind = .Dynamic_Field
				order.field_idx = FIELD_DYN_0
				order.goal_pos = ec_pos
				order.goal_vel = ec_vel
				order.goal_radius = 22.0
				order.urgency = 2.3
				order.safety_weight = 0.10
				order.focus_target = enemy_carrier_slot
				assigned[primary_hunter] = true
			}

			// Only assign a 2nd Hunter if already right on the enemy carrier (< 200 px) and far from enemy flag (> 260 px)
			for i in 0 ..< alive_count {
				slot := alive_slots[i]
				if assigned[slot] do continue
				s_pos := w.soldiers[slot].body.pos
				if utils.length(s_pos - ec_pos) < 200.0 && (!theirs.found || utils.length(s_pos - theirs.pos) > 260.0) {
					order := &b.macro.orders[slot]
					order.role = .Hunter
					order.goal_kind = .Dynamic_Field
					order.field_idx = FIELD_DYN_0
					order.goal_pos = ec_pos
					order.goal_vel = ec_vel
					order.goal_radius = 22.0
					order.urgency = 2.3
					order.safety_weight = 0.10
					order.focus_target = enemy_carrier_slot
					assigned[slot] = true
					break
				}
			}
			// All remaining unassigned soldiers fall through to Step 6 as Breakers to counter-grab!
		}
	}

	// 5. When we hold their flag and enemy does not hold ours: at most ONE Escort within 650 px using FIELD_DYN_0 screen point; rest push enemy_base as Breakers!
	if carrier_slot >= 0 && enemy_carrier_slot < 0 {
		c_sol := &w.soldiers[carrier_slot]
		c_pos := c_sol.body.pos
		threat_slot := nearest_enemy_slot(w, b.team, c_pos, 600.0)
		escort_slot: i32 = -1
		best_d: f32 = 650.0
		for i in 0 ..< alive_count {
			slot := alive_slots[i]
			if assigned[slot] do continue
			d := utils.length(w.soldiers[slot].body.pos - c_pos)
			if d < best_d {
				best_d = d
				escort_slot = i32(slot)
			}
		}
		if escort_slot >= 0 {
			order := &b.macro.orders[escort_slot]
			order.role = .Escort
			order.goal_kind = .Dynamic_Field
			order.field_idx = FIELD_DYN_0
			order.goal_pos = escort_pt
			order.goal_vel = c_sol.body.velocity
			order.goal_radius = 36.0
			order.urgency = 2.2
			order.safety_weight = 0.25
			order.focus_target = threat_slot
			assigned[escort_slot] = true
		}
	}

	// 6. All remaining unassigned teammates push relentlessly as Breakers!
	for i in 0 ..< alive_count {
		slot := alive_slots[i]
		if assigned[slot] do continue
		order := &b.macro.orders[slot]
		order.role = .Breaker
		if theirs.found && !theirs.home && theirs.holder == nil {
			order.goal_kind = .Dynamic_Field
			order.field_idx = loose_theirs_field
			order.goal_pos = theirs.pos
			order.goal_radius = 16.0
			order.urgency = 2.5
			order.safety_weight = 0.08
		} else {
			order.goal_kind = .Base_Field
			order.field_idx = FIELD_ENEMY_BASE_NORMAL
			order.goal_pos = theirs.pos if (theirs.found && theirs.home) else enemy_base
			order.goal_radius = 16.0
			order.urgency = 2.1
			order.safety_weight = 0.15
		}
		assigned[slot] = true
	}

	// 7. Opportunistic Medikit & Grenade-Kit Detours
	apply_kit_detours(b, g, alive_slots[:alive_count], ours, standoff)

	// 8. Split tick_step_pool across alive friendly soldiers by role weight
	total_weight: i32 = 0
	weights: [TEAM_SLOTS]i32
	for i in 0 ..< alive_count {
		slot := alive_slots[i]
		wt := role_budget_weight(b.macro.orders[slot].role)
		weights[i] = wt
		total_weight += wt
	}
	if total_weight <= 0 do total_weight = 1

	pool := b.budget.tick_step_pool
	for i in 0 ..< alive_count {
		slot := alive_slots[i]
		share := (pool * weights[i]) / total_weight
		if share < 120 && pool >= 360 {
			share = 120
		}
		b.macro.orders[slot].step_budget = share
		b.macro.prev_roles[slot] = b.macro.orders[slot].role
	}
}

@(private = "file")
pick_allowed_weapon :: proc(w: ^game.World, prefs: []res.Weapon, fallback: res.Weapon) -> res.Weapon {
	for p in prefs {
		if p not_in w.rules.guns_off {
			return p
		}
	}
	return fallback
}

@(private = "file")
role_budget_weight :: proc(r: Role) -> i32 {
	switch r {
	case .Carrier:   return 42
	case .Hunter:    return 34
	case .Retriever: return 32
	case .Breaker:   return 30
	case .Blocker:   return 28
	case .Escort:    return 24
	}
	return 24
}

@(private = "file")
est_ticks_to_pos :: proc(b: ^Bots, field_idx: i32, from, to: Vec2, carrying: bool) -> f32 {
	if field_idx >= 0 && field_idx < NAV_TOTAL_FIELDS && b.nav.field_valid[field_idx] && utils.length(b.nav.field_goals[field_idx] - to) < 64.0 {
		t := nav_travel_ticks(b, field_idx, from, carrying)
		if t < NAV_UNREACHABLE * 0.5 {
			return t
		}
	}
	return utils.length(to - from) / 4.2
}

@(private = "file")
nearest_enemy_dist :: proc(w: ^game.World, my_team: res.Team, pos: Vec2) -> f32 {
	best: f32 = 1e9
	for &s in w.soldiers {
		if !s.active || s.vitals.dead || s.team == my_team || s.team == .Spectator do continue
		d := utils.length(s.body.pos - pos)
		if d < best do best = d
	}
	return best
}

@(private = "file")
nearest_enemy_slot :: proc(w: ^game.World, my_team: res.Team, pos: Vec2, max_dist: f32) -> i32 {
	best_d := max_dist
	best_slot: i32 = -1
	for &s, k in w.soldiers {
		if !s.active || s.vitals.dead || s.team == my_team || s.team == .Spectator do continue
		d := utils.length(s.body.pos - pos)
		if d < best_d {
			best_d = d
			best_slot = i32(k)
		}
	}
	return best_slot
}

@(private = "file")
pick_standoff_spot :: proc(b: ^Bots, g: ^game.Game, carrier_pos: Vec2, carrier_hp: f32) -> Vec2 {
	w := &g.world
	metrics := &b.nav.metrics
	if metrics.standoff_count <= 0 {
		return lib.base_of(g, b.team)
	}

	best_score: f32 = -1e9
	best_pos := metrics.standoff_spots[0]
	for i in 0 ..< metrics.standoff_count {
		spot := metrics.standoff_spots[i]
		e_dist := nearest_enemy_dist(w, b.team, spot)
		c_dist := utils.length(spot - carrier_pos)
		score := min(e_dist, 950.0) * 1.8 - c_dist * 0.20
		if e_dist < 380.0 {
			score -= (380.0 - e_dist) * 3.0
		}

		// Bonus if a medikit sits near this perch when carrier is damaged
		if carrier_hp < 120.0 {
			for &th in w.things {
				if th.kind != .Medical_Kit || th.holder != nil do continue
				if utils.length(th.points[0] - spot) < 180.0 {
					score += 180.0
					break
				}
			}
		}
		if score > best_score {
			best_score = score
			best_pos = spot
		}
	}
	return best_pos
}

@(private = "file")
pick_pole_blocker :: proc(
	b: ^Bots,
	g: ^game.Game,
	alive_slots: []game.Soldier_Id,
	assigned: ^[game.MAX_PLAYERS]bool,
	own_flag_mid: Vec2,
	have_carrier: bool,
	carrier_home_ticks: f32,
) -> (slot: i32, hold_pole: bool) {
	w := &g.world
	min_enemy_ticks: f32 = NAV_UNREACHABLE
	need_blocker := false

	for &e in w.soldiers {
		if !e.active || e.vitals.dead || e.team == b.team || e.team == .Spectator do continue
		d := utils.length(e.body.pos - own_flag_mid)
		e_ticks := nav_travel_ticks(b, FIELD_OWN_BASE_NORMAL, e.body.pos, false)
		if e_ticks >= NAV_UNREACHABLE * 0.5 {
			e_ticks = d / 4.2
		}
		if e_ticks < min_enemy_ticks {
			min_enemy_ticks = e_ticks
		}
		if have_carrier {
			if d < 360.0 || e_ticks < 88.0 || (carrier_home_ticks < 95.0 && e_ticks < 135.0) {
				need_blocker = true
			}
		} else if e.vitals.cease_fire <= 10 {
			if d < 165.0 && e_ticks < 34.0 {
				need_blocker = true
			}
		}
	}
	if !need_blocker do return -1, false

	best_slot: i32 = -1
	best_ticks: f32 = NAV_UNREACHABLE
	for s_id in alive_slots {
		if assigned[s_id] do continue
		s := &w.soldiers[s_id]
		t := nav_travel_ticks(b, FIELD_OWN_BASE_NORMAL, s.body.pos, false)
		if t >= NAV_UNREACHABLE * 0.5 {
			t = utils.length(s.body.pos - own_flag_mid) / 4.2
		}
		if t < best_ticks {
			best_ticks = t
			best_slot = i32(s_id)
		}
	}

	if best_slot < 0 do return -1, false
	if have_carrier {
		if best_ticks > min_enemy_ticks + 12.0 || best_ticks > carrier_home_ticks + 10.0 {
			return -1, false
		}
	} else {
		if best_ticks > min_enemy_ticks + 4.0 {
			return -1, false
		}
	}

	b_sol := &w.soldiers[best_slot]
	hold := utils.length(b_sol.body.pos - own_flag_mid) < 12.0 && b_sol.body.on_ground
	return best_slot, hold
}

@(private = "file")
evaluate_flag_relay :: proc(
	b: ^Bots,
	g: ^game.Game,
	carrier_id: game.Soldier_Id,
	ours: lib.Flag_View,
	my_home_ticks: f32,
	order: ^Tactical_Order,
) {
	w := &g.world
	me := &w.soldiers[carrier_id]
	if me.pose.body.id == .Roll || me.pose.body.id == .Roll_Back do return
	if w.tick < b.macro.last_pass_tick + 20 && b.macro.last_pass_tick > 0 do return

	eff_hp := me.vitals.health - b.combat.incoming_damage[carrier_id]
	imminent_death := eff_hp < 38.0 && has_clear_enemy_within(g, b.team, me, 360.0)
	hand_pos := me.body.pos + {0, -10}

	best_mate: i32 = -1
	best_score: f32 = -1e9
	best_aim: Vec2

	for k in 0 ..< b.my_count {
		mate_id := b.my_slots[k]
		if mate_id == carrier_id || !lib.alive(w, mate_id) do continue
		mate := &w.soldiers[mate_id]
		if mate.vitals.cease_fire > 0 || mate.carrying.flag_grab_cooldown > 0 || mate.carrying.held != nil do continue

		mate_chest := lib.chest(mate)
		dist := utils.length(mate_chest - hand_pos)
		if dist < 45.0 || dist > 130.0 do continue

		_, blocked := res.ray_cast(&g.polymap, hand_pos, mate_chest, 140.0, res.Ray_Filter{flag = true})
		if blocked do continue

		mate_home_ticks := nav_travel_ticks(b, FIELD_OWN_BASE_FLAGGER, mate.body.pos, true)
		if mate_home_ticks >= NAV_UNREACHABLE * 0.5 {
			mate_home_ticks = utils.length(mate.body.pos - lib.base_of(g, b.team)) / 4.2
		}

		e_near_mate := nearest_enemy_dist(w, b.team, mate.body.pos)
		valid := false
		score: f32 = 0
		cap_assist := ours.home && ours.found && utils.length(mate.body.pos - ours.pos) < 22.0 && dist <= 130.0 && e_near_mate > 100.0
		if cap_assist {
			valid = true
			score = 400.0 - dist
		} else if imminent_death && dist <= 115.0 && mate.vitals.health > 80.0 && mate_home_ticks + 10.0 < my_home_ticks && e_near_mate > 120.0 {
			valid = true
			score = e_near_mate - mate_home_ticks * 2.0
		}

		if valid && score > best_score {
			best_score = score
			best_mate = i32(mate_id)
			dt := clamp(dist / game.FLAG_THROW_POWER, f32(8.0), f32(22.0))
			lead_target := mate_chest + mate.body.velocity * dt
			// Compensate for carrier's own velocity and slight gravity arc
			rel := (lead_target - hand_pos) - me.body.velocity * dt
			rel.y -= 0.25 * w.gravity * dt * dt
			if utils.length(rel) > 1.0 {
				best_aim = hand_pos + utils.normalize(rel) * 200.0
			} else {
				best_aim = mate_chest
			}
		}
	}

	if best_mate >= 0 {
		order.want_flag_throw = true
		order.flag_throw_aim = best_aim
	}
}

@(private = "file")
has_clear_enemy_within :: proc(g: ^game.Game, my_team: res.Team, me: ^game.Soldier, max_dist: f32) -> bool {
	my_chest := lib.chest(me)
	for &e in g.world.soldiers {
		if !e.active || e.vitals.dead || e.team == my_team || e.team == .Spectator do continue
		if utils.length(e.body.pos - me.body.pos) < max_dist && lib.shot_clear(g, my_chest, lib.chest(&e)) {
			return true
		}
	}
	return false
}

@(private = "file")
apply_kit_detours :: proc(b: ^Bots, g: ^game.Game, alive_slots: []game.Soldier_Id, ours: lib.Flag_View, standoff: bool) {
	w := &g.world
	enemy_base := lib.base_of(g, lib.enemy_of(b.team))
	for slot in alive_slots {
		order := &b.macro.orders[slot]
		if order.role == .Blocker do continue
		me := &w.soldiers[slot]

		// Never detour a carrier who is right next to scoring
		if order.role == .Carrier && ours.home && ours.found && utils.length(me.body.pos - ours.pos) < 150.0 {
			continue
		}

		// 1. Medikit detour
		want_med := false
		max_detour: f32 = 0
		if me.carrying.medikit_cooldown <= 0 {
			if order.role == .Carrier {
				if me.vitals.health < (120.0 if standoff else 95.0) {
					want_med = true
					max_detour = 130.0 if standoff else 32.0
				}
			} else if me.vitals.health < 105.0 {
				want_med = true
				max_detour = 50.0
			}
		}

		if want_med {
			direct_ticks := est_ticks_to_pos(b, order.field_idx, me.body.pos, order.goal_pos, order.carrying_flag)
			best_net := max_detour
			best_kit: Vec2
			found_kit := false

			for &th in w.things {
				if th.kind != .Medical_Kit || th.holder != nil do continue
				kpos := th.points[0]
				if order.role == .Carrier && utils.length(kpos - enemy_base) < 280.0 do continue
				d_kit := utils.length(kpos - me.body.pos)
				kit_ticks := d_kit / 4.0
				if kit_ticks > max_detour + 40.0 do continue
				kit_to_goal := est_ticks_to_pos(b, order.field_idx, kpos, order.goal_pos, order.carrying_flag)
				if order.role == .Carrier && !standoff && kit_to_goal > direct_ticks + 10.0 do continue
				net_detour := kit_ticks + kit_to_goal - direct_ticks
				if net_detour >= best_net do continue

				if d_kit >= 220.0 || abs(kpos.y - me.body.pos.y) >= 70.0 || !lib.walk_clear(g, b.team, me.body.pos + {0, -8}, kpos + {0, -8}, order.carrying_flag) {
					continue
				}

				best_net = net_detour
				best_kit = kpos
				found_kit = true
			}

			if found_kit {
				order.goal_kind = .Hold_Point
				order.goal_pos = best_kit
				order.goal_radius = 9.0
				order.hold_ground = false
				continue
			}
		}

		// 2. Opportunistic Grenade-Kit detour for non-carriers with 0 grenades
		if order.role != .Carrier && me.arsenal.grenades == 0 && nearest_enemy_dist(w, b.team, me.body.pos) > 220.0 {
			best_d: f32 = 90.0
			best_kit: Vec2
			found_gkit := false
			for &th in w.things {
				if th.kind != .Grenade_Kit || th.holder != nil do continue
				kpos := th.points[0]
				if abs(kpos.y - me.body.pos.y) >= 55.0 do continue
				d := utils.length(kpos - me.body.pos)
				if d < best_d && lib.walk_clear(g, b.team, me.body.pos + {0, -8}, kpos + {0, -8}, false) {
					best_d = d
					best_kit = kpos
					found_gkit = true
				}
			}
			if found_gkit {
				order.goal_kind = .Hold_Point
				order.goal_pos = best_kit
				order.goal_radius = 9.0
				order.hold_ground = false
			}
		}
	}
}
