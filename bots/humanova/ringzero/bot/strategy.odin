package bot

// Strategy: what each of the three soldiers is for this tick: a place to go and what its
// fighting should serve.
//
// The interface the rest of the bot uses (keep these signatures):
//
//   strategy_new_round(st, g, sense, nav)
//   strategy_update(st, g, sense, nav)        once a tick: fills st.tasks for our soldiers
//
// Roles are handed out each tick in order of urgency, by travel time (nav_eta):
//   1. Carry   the one holding their flag: home to score, or to a hiding place while our
//              flag is away (we cannot score then)
//   2. Return  our flag lies loose: the soonest there touches it home
//   3. Hunt    their carrier holds our flag: kill it
//   4. Defend  our flag is home: stand on it. The game gives a flag to the nearest
//              soldier in reach before it looks at teams, so a living defender on the
//              flag blocks every grab (notes/ctf.md section 1)
//   5. Attack / Escort  the rest: get their flag, or stay by our carrier

import "core:fmt"

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

Role :: enum {
	Attack,  // get their flag
	Carry,   // has it: bring it home
	Return,  // our flag is loose: touch it
	Hunt,    // their carrier has our flag: kill it
	Defend,  // hold our base
	Escort,  // stay with our carrier
}

Task :: struct {
	role:   Role,
	goal:   Vec2,
	intent: Intent,
	hold:   bool, // there already: stand still (a blocker on the flag)
	throw:  Maybe(Vec2), // the carrier passes the flag: Flag_Throw aimed here
}

// knobs, for measuring (scratch/team/run.py -D ...)
TEAM_DEFENDERS :: #config(T3000_TEAM_DEFENDERS, 0)   // blockers while our flag is home
TEAM_HOLD_PX :: f32(#config(T3000_TEAM_HOLD_PX, 8))   // a blocker this near the flag stands still
TEAM_GROUP_GAP :: #config(T3000_TEAM_GROUP_GAP, 0)    // ticks: an attacker this far ahead of the last waits for it
TEAM_MEDI :: #config(T3000_TEAM_MEDI, 0)              // below this health a soldier detours for a medikit (0: never)
TEAM_NADE_KIT :: #config(T3000_TEAM_NADE_KIT, 0)      // ticks of detour worth a grenade kit (0: never)

TEAM_ESCAPE :: #config(T3000_TEAM_ESCAPE, 0)          // ticks no enemy may be able to fire near their flag for a grab (0: grab at once)
TEAM_STAGE_PX :: f32(#config(T3000_TEAM_STAGE_PX, 220)) // an attacker this near their flag waits there for the moment
TEAM_WAIT_MAX :: #config(T3000_TEAM_WAIT_MAX, 300)     // ticks it waits at most
TEAM_DENY :: #config(T3000_TEAM_DENY, 1)               // grab at once when their carrier has our flag
TEAM_GUARD_CARRY :: #config(T3000_TEAM_GUARD_CARRY, 0) // a blocker on our flag while our carrier comes home
TEAM_HUNT_NEAR :: #config(T3000_TEAM_HUNT_NEAR, 0)     // ticks: anyone this near their carrier hunts it too
TEAM_CARRY_RETURN :: #config(T3000_TEAM_CARRY_RETURN, 0) // ticks sooner than any other our carrier must be to return our loose flag itself (0: never)
TEAM_ESCORTS :: #config(T3000_TEAM_ESCORTS, 0)         // escorts of our carrier; the rest wait at their base
// roles whose navigation searches harder, a bit per Role (Attack 1, Carry 2, Return 4, Hunt 8, Defend 16, Escort 32)
TEAM_BOOST :: #config(T3000_TEAM_BOOST, 63)
TEAM_HUNTERS :: #config(T3000_TEAM_HUNTERS, 1)          // hunters of their carrier while their flag is not ours
TEAM_STANDOFF_HUNTERS :: #config(T3000_TEAM_STANDOFF_HUNTERS, 1) // and while both flags are taken

Strategy :: struct {
	tasks:  [game.MAX_PLAYERS]Task,
	role:   [game.MAX_PLAYERS]Role, // last tick's, for some stickiness
	waited: [game.MAX_PLAYERS]int,  // ticks an attacker has waited by their flag
	threat: f32,                    // ticks until an enemy can shoot near their flag
	threw:  [game.MAX_PLAYERS]u32,  // the tick Flag_Throw was last pressed, plus one
	stage:  [game.MAX_PLAYERS]Vec2, // where an attacker waits for its moment
	staged: [game.MAX_PLAYERS]bool,
	stage_life: [game.MAX_PLAYERS]u8,
	// the carrier's perch while our flag is away (strategy_perch)
	perches:    [PERCH_N]Vec2,
	perch_eta:  [PERCH_N]f32,
	n_perch:    int,
	perch_done: bool,
	perch:      Vec2,
	perch_tick: u32,
	perch_have: bool,
}

// Ticks until some enemy can fire near their flag: the dead from their respawn and
// protection, the protected from theirs, the living from their travel time to it, less
// what they cover with their guns from afar.
threat_ticks :: proc(g: ^game.Game, sense: ^Sense, nav: ^Nav) -> f32 {
	w := &g.world
	worst := f32(1e9)
	for e in sense.theirs {
		s := &w.soldiers[e]
		t: f32
		if s.vitals.dead {
			t = f32(max(s.vitals.respawn_counter, 0)) + f32(game.DEFAULT_CEASE_FIRE)
		} else {
			// near: as soon as its protection is over; far: once it has come back near
			d := utils.length(s.body.pos - sense.their_flag.pos)
			t = 0
			if d > TEAM_COVER do t = max(nav_eta(nav, g, sense.enemy, s.body.pos, sense.their_flag.pos) * (1 - TEAM_COVER / d), 0)
			if s.vitals.cease_fire > 0 do t = max(t, f32(s.vitals.cease_fire))
		}
		worst = min(worst, t)
	}
	return worst
}
TEAM_COVER :: f32(#config(T3000_TEAM_COVER, 700)) // px from their flag inside which a living enemy is a threat at once

strategy_new_round :: proc(st: ^Strategy, g: ^game.Game, sense: ^Sense, nav: ^Nav) {
	st^ = {}
}

// The point the game measures a flag's reach from: between the pole's foot and the cloth.
flag_mid :: proc(w: ^game.World, f: ^Flag_View) -> Vec2 {
	th := &w.things[f.id]
	return (th.points[0] + th.points[1]) * 0.5
}

strategy_update :: proc(st: ^Strategy, g: ^game.Game, sense: ^Sense, nav: ^Nav) {
	w := &g.world
	their_carrier, ours_taken := sense.my_flag.holder.?
	our_carrier, theirs_taken := sense.their_flag.holder.?
	ours_loose := !sense.my_flag.home && !ours_taken

	// who is free to be given a role
	free: [dynamic; game.MAX_PLAYERS]game.Soldier_Id
	for id in sense.mine {
		if !alive(w, id) do continue
		if theirs_taken && id == our_carrier do continue
		append(&free, id)
	}
	assigned: [game.MAX_PLAYERS]bool
	set :: proc(st: ^Strategy, assigned: ^[game.MAX_PLAYERS]bool, id: game.Soldier_Id, role: Role, goal: Vec2) {
		st.tasks[id] = Task{role = role, goal = goal}
		st.tasks[id].intent.goal = goal
		assigned[id] = true
	}
	// the free soldier soonest at `to`, by travel time (a little stickiness for the one
	// that had `role` last tick)
	soonest :: proc(st: ^Strategy, g: ^game.Game, sense: ^Sense, nav: ^Nav, free: []game.Soldier_Id, assigned: ^[game.MAX_PLAYERS]bool, to: Vec2, role: Role) -> (best: game.Soldier_Id, ok: bool) {
		best_t := max(f32)
		for id in free {
			if assigned[id] do continue
			t := nav_eta(nav, g, sense.team, g.world.soldiers[id].body.pos, to)
			if st.role[id] == role do t -= 30
			if t < best_t do best, best_t, ok = id, t, true
		}
		return
	}

	// 1. the carrier
	if theirs_taken && alive(w, our_carrier) {
		goal := sense.my_flag.pos if sense.my_flag.home else sense.my_base
		if !sense.my_flag.home && PERCH_N > 0 do goal = strategy_perch(st, g, sense, nav)
		set(st, &assigned, our_carrier, .Carry, goal)
		st.tasks[our_carrier].intent.carrying = true
	}
	// 2. our flag loose: return it
	if ours_loose {
		carrier_first := false
		if TEAM_CARRY_RETURN > 0 && theirs_taken && alive(w, our_carrier) {
			// our carrier may touch it too (a flag held by nobody goes home at a touch by
			// anyone of its team), and then it can score
			ct := nav_eta(nav, g, sense.team, w.soldiers[our_carrier].body.pos, sense.my_flag.pos)
			best := f32(INF_TICKS)
			for id in free do best = min(best, nav_eta(nav, g, sense.team, w.soldiers[id].body.pos, sense.my_flag.pos))
			if ct < best - f32(TEAM_CARRY_RETURN) {
				carrier_first = true
				st.tasks[our_carrier].goal = sense.my_flag.pos
				st.tasks[our_carrier].intent.goal = sense.my_flag.pos
			}
		}
		if !carrier_first {
			if id, ok := soonest(st, g, sense, nav, free[:], &assigned, sense.my_flag.pos, .Return); ok {
				set(st, &assigned, id, .Return, sense.my_flag.pos)
			}
		}
	}
	// 3. our flag carried: hunt the carrier, everyone left
	// (Only some: while their flag is home, grabbing it is the better defence, as a team
	// cannot score while its own flag is away.)
	if ours_taken {
		goal := w.soldiers[their_carrier].body.pos
		n_hunt := TEAM_STANDOFF_HUNTERS if theirs_taken else TEAM_HUNTERS
		for k := 0; k < n_hunt; k += 1 {
			id, ok := soonest(st, g, sense, nav, free[:], &assigned, goal, .Hunt)
			if !ok do break
			set(st, &assigned, id, .Hunt, goal)
		}
		// and whoever is close to it anyway
		if TEAM_HUNT_NEAR > 0 && !theirs_taken {
			for id in free {
				if assigned[id] do continue
				if nav_eta(nav, g, sense.team, w.soldiers[id].body.pos, goal) < f32(TEAM_HUNT_NEAR) do set(st, &assigned, id, .Hunt, goal)
			}
		}
	}
	// 4. our flag home: blockers on it
	if sense.my_flag.home {
		mid := flag_mid(w, &sense.my_flag)
		n_def := TEAM_DEFENDERS
		// while our carrier is on its way home, our flag must still be there when it arrives
		if theirs_taken && TEAM_GUARD_CARRY > 0 do n_def = max(n_def, 1)
		for k in 0 ..< n_def {
			id, ok := soonest(st, g, sense, nav, free[:], &assigned, sense.my_flag.pos, .Defend)
			if !ok do break
			if TEAM_DEFENDERS == 0 && theirs_taken {
				// only one already nearer home than the carrier
				mine := nav_eta(nav, g, sense.team, w.soldiers[id].body.pos, sense.my_flag.pos)
				theirs := nav_eta(nav, g, sense.team, w.soldiers[our_carrier].body.pos, sense.my_flag.pos)
				if mine > theirs do break
			}
			set(st, &assigned, id, .Defend, sense.my_flag.pos)
			me := &w.soldiers[id]
			if k == 0 && utils.length(me.body.pos - mid) < TEAM_HOLD_PX + 8 && me.body.on_ground do st.tasks[id].hold = true
		}
	}
	// 5. the rest: attack, or escort our carrier
	attackers: [dynamic; game.MAX_PLAYERS]game.Soldier_Id
	if theirs_taken {
		for k := 0; k < TEAM_ESCORTS; k += 1 {
			// the nearest (straight line: the carrier moves, its fields would not last)
			best: game.Soldier_Id
			best_d := max(f32)
			for id in free {
				if assigned[id] do continue
				d := utils.length(w.soldiers[id].body.pos - w.soldiers[our_carrier].body.pos)
				if d < best_d do best, best_d = id, d
			}
			if best_d == max(f32) do break
			set(st, &assigned, best, .Escort, escort_point(g, sense, nav, our_carrier))
		}
	}
	for id in free {
		if assigned[id] do continue
		if theirs_taken {
			{
				// wait at their base: their flag comes back there after a capture, and a
				// carrier killed near it drops it there
				set(st, &assigned, id, .Attack, sense.their_base)
			}
		} else {
			set(st, &assigned, id, .Attack, sense.their_flag.pos)
			append(&attackers, id)
		}
	}
	// attack together: one far ahead of the others goes back to meet the last
	if TEAM_GROUP_GAP > 0 && len(attackers) >= 2 {
		etas: [game.MAX_PLAYERS]f32
		last: game.Soldier_Id
		last_t: f32 = -1
		for id in attackers {
			etas[id] = nav_eta(nav, g, sense.team, w.soldiers[id].body.pos, sense.their_flag.pos)
			if etas[id] > last_t do last, last_t = id, etas[id]
		}
		for id in attackers {
			if id == last do continue
			if etas[id] < last_t - f32(TEAM_GROUP_GAP) {
				st.tasks[id].goal = w.soldiers[last].body.pos
				st.tasks[id].intent.goal = st.tasks[id].goal
			}
		}
	}

	// the grab, timed: most carriers die to soldiers just respawned at their base (their
	// protection over), so an attacker at their flag waits until no enemy can shoot near it
	// for a while, unless the grab is needed now (their carrier is going home to score)
	if TEAM_ESCAPE > 0 do st.threat = threat_ticks(g, sense, nav)
	if TEAM_ESCAPE > 0 && sense.their_flag.home && !(ours_taken && sense.their_flag.home && TEAM_DENY > 0) {
		safe := st.threat >= f32(TEAM_ESCAPE)
		fp := sense.their_flag.pos
		for id in attackers {
			me := &w.soldiers[id]
			d := utils.length(me.body.pos - fp)
			when TEAM_DEBUG < 0 {
				if d < 30 do fmt.printfln("near t=%d id=%d d=%.0f threat=%.0f waited=%d safe=%v", w.tick, id, d, st.threat, st.waited[id], safe)
			}
			if safe || d > TEAM_STAGE_PX + 60 || st.stage_life[id] != me.vitals.life {
				st.waited[id] = 0
				st.staged[id] = false
				st.stage_life[id] = me.vitals.life
				continue
			}
			if !st.staged[id] {
				if d > TEAM_STAGE_PX do continue
				// where it came within reach: it waits there
				st.staged[id] = true
				st.stage[id] = me.body.pos
			}
			st.waited[id] += 1
			if st.waited[id] > TEAM_WAIT_MAX do continue
			t := &st.tasks[id]
			t.goal = st.stage[id]
			t.intent.goal = t.goal
		}
	}

	// a hurt soldier near a medikit takes it on the way (a fresh life wants grenades too)
	if TEAM_MEDI > 0 {
		for id in sense.mine {
			if !alive(w, id) do continue
			t := &st.tasks[id]
			me := &w.soldiers[id]
			want_med := me.vitals.health < f32(TEAM_MEDI) && me.carrying.medikit_cooldown <= 0
			want_nade := me.arsenal.grenades < 2 && TEAM_NADE_KIT > 0
			if !want_med && !want_nade do continue
			// how far out of its way it may go, by role
			slack: f32 = 120
			#partial switch t.role {
			case .Carry:  slack = 60
			case .Return, .Hunt: slack = 40
			case .Defend: slack = 90
			}
			if !want_med do slack = f32(TEAM_NADE_KIT)
			best_t := max(f32)
			best: Vec2
			for &th in w.things {
				if !(th.kind == .Medical_Kit && want_med) && !(th.kind == .Grenade_Kit && want_nade) do continue
				kp := th.points[0]
				if utils.length(kp - me.body.pos) > 400 do continue
				to_kit := nav_eta(nav, g, sense.team, me.body.pos, kp)
				// the detour: to the kit and on to the goal, against straight to the goal
				via := to_kit + utils.length(t.goal - kp) / 3
				direct := utils.length(t.goal - me.body.pos) / 3
				if via - direct < slack && to_kit < best_t do best_t, best = to_kit, kp
			}
			if best_t < max(f32) {
				t.goal = best
				t.intent.goal = best
				t.hold = false
			}
		}
	}

	// a hurt carrier under fire hands the flag to a healthy teammate beside it
	if TEAM_HANDOFF > 0 && theirs_taken && alive(w, our_carrier) {
		handoff(st, g, sense, our_carrier)
	}

	when TEAM_DEBUG > 0 {
		if w.tick % 10 == 0 && int(w.tick) >= TEAM_DEBUG && int(w.tick) < TEAM_DEBUG + 300 {
			for id in sense.mine {
				if !alive(w, id) do continue
				t := st.tasks[id]
				fmt.printfln("dbg t=%d id=%d role=%v pos=(%.0f,%.0f) goal=(%.0f,%.0f)", w.tick, id, t.role, w.soldiers[id].body.pos.x, w.soldiers[id].body.pos.y, t.goal.x, t.goal.y)
			}
		}
	}
	for id in sense.mine {
		nav.boost[id] = alive(w, id) && (TEAM_BOOST & (1 << uint(st.tasks[id].role))) != 0
		nav.exit[id] = nil
		if st.tasks[id].role == .Attack && sense.their_flag.home && W_EXIT > 0 {
			nav.exit[id] = sense.my_flag.pos if sense.my_flag.home else sense.my_base
		}
	}
	for id in sense.mine {
		if !alive(w, id) do continue
		if ours_taken do st.tasks[id].intent.must_kill = their_carrier
		st.role[id] = st.tasks[id].role
	}
}

// Where an escort stands: by the carrier, between it and the enemy most able to shoot
// it soon (a Deagles round that has flown a while stops in a teammate).
escort_point :: proc(g: ^game.Game, sense: ^Sense, nav: ^Nav, carrier: game.Soldier_Id) -> Vec2 {
	w := &g.world
	c := w.soldiers[carrier].body.pos
	if TEAM_SCREEN <= 0 do return c
	best_t := f32(1e9)
	threat: Vec2
	found := false
	for e in sense.theirs {
		s := &w.soldiers[e]
		if s.vitals.dead do continue
		d := utils.length(s.body.pos - c)
		if d > 900 do continue
		t := d / 4
		if s.vitals.cease_fire > 0 do t = max(t, f32(s.vitals.cease_fire))
		if t < best_t do best_t, threat, found = t, s.body.pos, true
	}
	if !found do return c
	dir := threat - c
	l := utils.length(dir)
	if l < 1 do return c
	return c + dir / l * f32(TEAM_SCREEN)
}
TEAM_DEBUG :: #config(T3000_TEAM_DEBUG, 0) // print the roles for 300 ticks from this tick
TEAM_SCREEN :: #config(T3000_TEAM_SCREEN, 0) // px an escort stands off the carrier toward the threat (0: on it)

TEAM_HANDOFF :: #config(T3000_TEAM_HANDOFF, 0) // carrier health under which it passes the flag to a teammate close by (0: never)

handoff :: proc(st: ^Strategy, g: ^game.Game, sense: ^Sense, carrier: game.Soldier_Id) {
	w := &g.world
	c := &w.soldiers[carrier]
	if c.vitals.health >= f32(TEAM_HANDOFF) do return
	if st.threw[carrier] == w.tick do return // pressed last tick: a held button counts once
	// under fire: an enemy that can shoot it near
	danger := false
	for e in sense.theirs {
		s := &w.soldiers[e]
		if s.vitals.dead || s.vitals.cease_fire > 0 do continue
		if utils.length(s.body.pos - c.body.pos) < 450 && clear_shot(g, s.body.pos + {0, -12}, c.body.pos + {0, -12}) {
			danger = true
			break
		}
	}
	if !danger do return
	hand := c.body.pos + {0, -11}
	best: f32 = 0
	to: game.Soldier_Id
	for o in sense.mine {
		if o == carrier || !alive(w, o) do continue
		m := &w.soldiers[o]
		if m.vitals.cease_fire > 0 || m.vitals.health < c.vitals.health + 50 do continue
		d := utils.length(m.body.pos - c.body.pos)
		if d > 40 || d < 8 do continue
		if m.vitals.health > best do best, to = m.vitals.health, o
	}
	if best == 0 do return
	m := &w.soldiers[to]
	aim := m.body.pos + {0, -8}
	// past the receiver, so the throw is not short
	dir := aim - hand
	st.tasks[carrier].throw = hand + dir * 20
	st.threw[carrier] = w.tick + 1
}

// While our flag is away our carrier cannot score: it waits where the living enemies are
// farthest, among reachable floor cells within PERCH_TICKS of our base (a carrier waiting on
// our base is where their hunters look for it). Chosen again every PERCH_EVERY ticks, kept
// unless another is clearly better.
PERCH_N :: #config(H_PERCH_N, 48)
PERCH_TICKS :: f32(#config(H_PERCH_TICKS, 180))
PERCH_EVERY :: u32(30)

strategy_perch :: proc(st: ^Strategy, g: ^game.Game, sense: ^Sense, nav: ^Nav) -> Vec2 {
	w := &g.world
	if !st.perch_done {
		st.perch_done = true
		grid := grid_of(nav.grids, sense.team, true)
		f := field_get(nav.fields, grid, sense.my_base)
		if f != nil {
			// the candidates: floor cells near enough, spread over the grid
			count := 0
			for idx in 0 ..< len(f.dist) {
				if grid.flags[idx] & C_GROUND == 0 || f.dist[idx] == FIELD_INF do continue
				if f32(f.dist[idx]) / COST_SCALE > PERCH_TICKS do continue
				count += 1
			}
			stride := max(1, count / PERCH_N)
			k := 0
			for idx in 0 ..< len(f.dist) {
				if grid.flags[idx] & C_GROUND == 0 || f.dist[idx] == FIELD_INF do continue
				t := f32(f.dist[idx]) / COST_SCALE
				if t > PERCH_TICKS do continue
				k += 1
				if k % stride != 0 || st.n_perch >= PERCH_N do continue
				st.perches[st.n_perch] = cell_centre(grid.origin, idx % grid.nx, idx / grid.nx) - TORSO
				st.perch_eta[st.n_perch] = t
				st.n_perch += 1
			}
		}
	}
	if st.n_perch == 0 do return sense.my_base
	score :: proc(w: ^game.World, team: res.Team, p: Vec2, eta: f32) -> f32 {
		near := f32(900)
		for &e in w.soldiers {
			if !e.active || e.team == team || e.vitals.dead do continue
			near = min(near, utils.length(e.body.pos - p))
		}
		return near - 1.5 * eta
	}
	if st.perch_have && w.tick - st.perch_tick < PERCH_EVERY do return st.perch
	best, best_s := -1, f32(-1e9)
	for k in 0 ..< st.n_perch {
		sc := score(w, sense.team, st.perches[k], st.perch_eta[k])
		if sc > best_s do best, best_s = k, sc
	}
	if !st.perch_have || best_s > score(w, sense.team, st.perch, 0) + 100 {
		st.perch = st.perches[best]
	}
	st.perch_have, st.perch_tick = true, w.tick
	return st.perch
}
