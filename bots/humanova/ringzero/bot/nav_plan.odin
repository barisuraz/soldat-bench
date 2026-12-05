package bot

// The planner. Each soldier keeps a plan, a button sequence for the next PLAN_LEN ticks,
// and the states the forward model says it will pass through. While the soldier is
// where the plan said it would be, it plays the plan; every `replan_every` ticks, or at
// once when it is off the plan (a shove, a respawn, a new goal), it plans again: it rolls
// out candidates with the exact forward model (the old plan, fixed patterns such as
// runs, hops, backflips and jet climbs, and mutations of the best so far) and keeps the
// best. A rollout scores the tick it arrives at the goal or, not arriving within the
// horizon, horizon + the field's ticks-to-go from where it ends, less a credit for the
// speed it carries down the field, plus the fuel it burnt; dying or leaving the map is
// out. A mutation changes the plan from some tick on, so its rollout starts from the
// best rollout's saved state at that tick (snapshots every SNAP_EVERY ticks).

import "core:fmt"
import "core:mem"

import "sr:core/game"
import "sr:core/utils"

HORIZON :: 120   // the most ticks a rollout looks ahead (Nav_Config.horizon)
PLAN_LEN :: 160  // ticks a plan holds (the rest of a shifted plan comes from here)
SNAP_EVERY :: 8
N_SNAPS :: HORIZON / SNAP_EVERY + 1

Nav_Config :: struct {
	horizon:      int, // ticks a rollout looks ahead
	replan_every: int, // ticks between plans while on the plan
	n_mutate:     int,
	pattern_rota: int,  // on the plan, each replan tries one pattern in this many
	back:         bool, // the simple patterns the other way too
	w_fuel:       f32, // ticks a unit of fuel spent is worth
	w_speed:      f32, // ticks a px/tick of speed down the field is worth at the end
	w_short:      f32, // ticks a unit of fuel short of the climb ahead costs
	speeds:       Speeds, // the field's
}

DEFAULT_CONFIG :: Nav_Config {
	horizon      = #config(T3000_NAV_HORIZON, 90),
	replan_every = #config(T3000_NAV_REPLAN, 5),
	n_mutate     = #config(T3000_NAV_MUTATE, 20),
	pattern_rota = #config(T3000_NAV_ROTA, 2),
	back         = true,
	w_fuel       = 0.05,
	w_speed      = 0,
	w_short      = 1.0,
	speeds       = DEFAULT_SPEEDS,
}

W_HURT :: 3.0  // ticks a point of wound is worth
ABORTED :: 1e9 // a rollout the budget stopped
DEATH :: 1e6

Step :: struct {
	buttons: game.Buttons,
	face:    i8, // +1 aim right, -1 aim left
}

Plan :: [PLAN_LEN]Step

State :: struct {
	pos, vel: Vec2,
}

// A rollout: the plan, the states it passes through, snapshots along it, how it scored.
Run :: struct {
	plan:    Plan,
	states:  [HORIZON + 1]State, // states[t]: after t steps
	snaps:   [N_SNAPS]Sim_Snap,  // snaps[k]: after k * SNAP_EVERY steps
	pens:    [N_SNAPS]f32,       // the danger penalty summed by then
	length:  int,                // steps simulated (less than the horizon if it ended)
	score:   f32,
}

Pilot :: struct {
	runs:   [2]Run, // the best and the candidate
	best:   int,    // which of runs is the plan
	have:   bool,
	age:    int,  // steps played since it was made
	life:   u8,
	goal:   Vec2,
	locked: bool,
	plan_gvel: Vec2, // the goal's motion the plan assumed
	seen_goal: Vec2, // the goal asked last, and when
	seen_tick: u32,
	gvel:      Vec2,
	replans:   int,
	due:       bool, // the budget's schedule says replan now
	// a stand-in for a goal that cannot be reached
	sub_valid: bool,
	sub_grid:  ^Grid,
	sub_for:   Vec2,
	sub_goal:  Vec2,
	sub_life:  u8,
	// the view's lateness: commands sent, by the tick they act at, and the state now
	hist:        [HIST]Hist,
	start_count: int, // calls while the view still showed the round's first tick
	base:        Sim_Snap,
	use_base:    bool,
	// progress, to tell when it is stuck
	prog_best: f32,
	prog_tick: u32,
	prog_goal: Vec2,
	prog_life: u8,
	stuck:     bool,
	light:     bool, // this replan is over the tick's budget: a smaller search
}

W_EXIT :: f32(#config(H_W_EXIT, 3)) // ticks a px/tick of speed toward home at a grab is worth

TICK_BUDGET_STEPS :: 6000 // sim steps a tick, all soldiers (about 2 ms)
FULL_REPLAN_STEPS :: 3000 // about what a full replan takes

HIST :: 64

Hist :: struct {
	tick:    u32,
	buttons: game.Buttons,
	aim:     Vec2,
}

// The tick the command asked now will act at. The harness's late view shows the round's
// first tick for delay + 1 calls, then runs `delay` ticks behind: count those calls.
pilot_clock :: proc(n: ^Nav, p: ^Pilot, tick: u32) -> u32 {
	if tick == n.round_tick {
		p.start_count += 1
		n.delay = clamp(p.start_count - 1, n.delay, HIST - 2)
		return tick + u32(p.start_count - 1)
	}
	return tick + u32(n.delay)
}

LEAD_FRACTION :: 0.6 // of the field's ticks to the goal
LEAD_MAX :: 45.0     // ticks
STUCK_TICKS :: 45 // no progress for this long: search harder
N_STUCK_RANDOM :: 12
N_STUCK_MUTATE :: 20

button_of :: proc(d: int) -> game.Button {
	return .Right if d > 0 else .Left
}

// The field value of a position for this goal, in ticks (the cached field may be for a
// goal a few px away: the difference is added, and near the goal the straight line).
goal_value :: proc(f: ^Field, goal: Vec2, pos: Vec2) -> f32 {
	v := field_at(f, pos)
	off := utils.length(f.goal - goal)
	if off > 0.5 {
		v += off / V_FLAT
		d := utils.length(pos - goal)
		if d < 64 do v = min(v, d / V_FLAT)
	}
	return v
}

// The way down the field at pos (a unit vector), by differences.
field_descent :: proc(f: ^Field, goal: Vec2, pos: Vec2, v: f32) -> Vec2 {
	H :: 6.0
	vx0 := goal_value(f, goal, pos - {H, 0})
	vx1 := goal_value(f, goal, pos + {H, 0})
	vy0 := goal_value(f, goal, pos - {0, H})
	vy1 := goal_value(f, goal, pos + {0, H})
	// a side that is unknown (solid): use the other side's difference alone
	gx, gy: f32
	switch {
	case vx0 < INF_TICKS && vx1 < INF_TICKS: gx = (vx1 - vx0) / (2 * H)
	case vx1 < INF_TICKS:                    gx = (vx1 - v) / H
	case vx0 < INF_TICKS:                    gx = (v - vx0) / H
	}
	switch {
	case vy0 < INF_TICKS && vy1 < INF_TICKS: gy = (vy1 - vy0) / (2 * H)
	case vy1 < INF_TICKS:                    gy = (vy1 - v) / H
	case vy0 < INF_TICKS:                    gy = (v - vy0) / H
	}
	return utils.normalize(Vec2{-gx, -gy})
}

pilot_move :: proc(n: ^Nav, g: ^game.Game, id: game.Soldier_Id, goal_asked: Vec2, aim_lock: Maybe(Vec2)) -> (move: Move) {
	goal := goal_asked
	// (defer is per scope in Odin: the restore is set here, at the procedure's level)
	saved_cfg := n.cfg
	defer n.cfg = saved_cfg
	if BUDGET_STEPS > 0 {
		n.cfg.horizon, n.cfg.replan_every = budget_settings(BUDGET_STEPS)
	} else if n.boost[id] {
		n.cfg.pattern_rota = BOOST_ROTA
		n.cfg.n_mutate = BOOST_MUTATE
		n.cfg.horizon = clamp(BOOST_HORIZON, 16, HORIZON)
	}
	s := &g.world.soldiers[id]
	p := &n.pilots[id]
	carry := s.carrying.held != nil
	grid := grid_of(n.grids, s.team, carry)
	_, locked := aim_lock.?
	tick := g.world.tick

	// the view may be some ticks late: then where the soldier is now comes from the view
	// stepped on through the commands sent since
	now := pilot_clock(n, p, tick)
	pos, vel := s.body.pos, s.body.velocity
	p.use_base = false
	if now > tick {
		sim := &n.sim
		sim_load(sim, &g.world, id)
		for r in tick ..< now {
			h := &p.hist[r % HIST]
			cmd := game.Command{sequence = r + 1}
			if h.tick == r do cmd.buttons, cmd.aim = h.buttons, h.aim
			sim_step(sim, &g.resources, id, cmd)
		}
		if !sim.died && !sim.lost {
			sim_save(sim, id, &p.base)
			p.use_base = true
			pos, vel = p.base.soldier.body.pos, p.base.soldier.body.velocity
		}
	}
	defer {
		h := &p.hist[now % HIST]
		h.tick, h.buttons, h.aim = now, move.buttons, move.aim
	}

	// the goal's motion, from the last ticks' goals
	if p.seen_tick + 1 == tick {
		step := goal_asked - p.seen_goal
		if utils.length(step) < 20 {
			p.gvel = p.gvel * 0.6 + step * 0.4
		} else {
			p.gvel = {}
		}
	} else {
		p.gvel = {}
	}
	p.seen_tick, p.seen_goal = tick, goal
	speed := utils.length(p.gvel)
	moving := speed > 0.3
	near := 24 + min(speed * 10, 48)
	// a moving goal is headed for where it will be when the soldier can get there
	lead: Vec2
	if moving {
		if fc := field_find(n.fields, grid, goal, near); fc != nil {
			lead = p.gvel * clamp(goal_value(fc, goal, pos) * LEAD_FRACTION, 0, LEAD_MAX)
		}
	}
	f := field_get(n.fields, grid, goal + lead, near)
	if carry && DYN_DANGER > 0 && f != nil {
		if here := field_at(f, pos); here < INF_TICKS {
			if df := dyn_field(n, g, s.team, grid, goal, here); df != nil do f = df
		}
	}
	if f == nil || field_at(f, pos) >= INF_TICKS {
		lead = {}
		// the goal cannot be reached from here (in the solid, outside the map's shell,
		// too high): go to the nearest place that can be
		if !(p.sub_valid && p.sub_grid == grid && utils.length(goal - p.sub_for) < near && p.sub_life == s.vitals.life) {
			p.sub_valid = false
			if c := nearest_reachable(n.fields, grid, pos, goal); c >= 0 {
				p.sub_valid, p.sub_grid, p.sub_for, p.sub_life = true, grid, goal, s.vitals.life
				p.sub_goal = cell_centre(grid.origin, c % grid.nx, c / grid.nx) - TORSO
			}
		}
		if p.sub_valid {
			goal = p.sub_goal
			f = field_get(n.fields, grid, goal, 8)
			moving = false
		}
	}

	if f == nil {
		// no field (the goal is inside the solid, or off the grid): head straight for it
		to := goal - pos
		if abs(to.x) > 6 do move.buttons += {button_of(1 if to.x > 0 else -1)}
		if to.y < -30 do move.buttons += {.Jet}
		move.aim = aim_lock.? or_else pos + {200 if to.x >= 0 else -200, -20}
		p.have = false
		return
	}

	// progress: the lowest field value reached for this goal, and when
	here := goal_value(f, goal, pos)
	if p.prog_life != s.vitals.life || utils.length(goal - p.prog_goal) > 24 || here < p.prog_best - 2 {
		p.prog_best, p.prog_tick, p.prog_goal, p.prog_life = here, tick, goal, s.vitals.life
	}
	was_stuck := p.stuck; _ = was_stuck
	p.stuck = tick - p.prog_tick > STUCK_TICKS && here > 15
	when ODIN_DEBUG {
		if p.stuck && !was_stuck do fmt.printfln("stuck %d at (%.0f,%.0f) goal (%.0f,%.0f) value %.0f carry %v locked %v", id, pos.x, pos.y, goal.x, goal.y, here, carry, locked)
	}

	best := &p.runs[p.best]
	on_plan := p.have && p.life == s.vitals.life && p.age < best.length - 2 && p.locked == locked
	if on_plan {
		want := best.states[p.age]
		if utils.length(want.pos - pos) > 0.5 || utils.length(want.vel - vel) > 0.3 do on_plan = false
		if utils.length(goal - (p.goal + p.plan_gvel * f32(p.age))) > 8 do on_plan = false
	}
	if BUDGET_STEPS > 0 {
		// the budget: what this soldier may spend now is its credit, less what is kept for
		// the soldiers still to move this tick
		if n.sched_tick != tick {
			n.sched_tick = tick
			budget_schedule(n, g, s.team)
		}
		n.alloc[id] = 0
		if !on_plan || p.age >= n.cfg.replan_every || p.due {
			reserve := 0
			for j in int(id) + 1 ..< game.MAX_PLAYERS do if n.alive[j] do reserve += n.alloc[j] + COMBAT_RESERVE
			limit := min(int(n.credit[id]), meter_left(n.meter) - reserve)
			// a replan only due waits for enough steps to be worth it; one off its plan
			// takes what there is
			if limit > 0 && (!on_plan || limit >= 2 * n.cfg.horizon) {
				used0 := n.meter.used
				n.limit_at = used0 + limit
				n.pattern_at = used0 + limit / 2
				n.out = false
				tg := Target{f = f, goal = goal, aim = goal + lead, gvel = p.gvel, moving = moving, pos = pos, fuel0 = f32(p.base.soldier.body.jet_fuel if p.use_base else s.body.jet_fuel)}
		if e, ok := n.exit[id].?; ok && !carry {
			tg.exit_goal = e
			tg.exit_f = field_get(n.fields, grid_of(n.grids, s.team, true), e, 8)
		}
				if p.use_base do tg.base = &p.base
				pilot_replan(n, g, id, p, &tg, aim_lock, on_plan)
				p.plan_gvel = p.gvel if moving else {}
				best = &p.runs[p.best]
				n.limit_at, n.pattern_at = 0, 0
				n.credit[id] -= f32(n.meter.used - used0)
			}
		}
		step := best.plan[min(p.age, PLAN_LEN - 1)]
		p.age += 1
		move.buttons = step.buttons
		move.aim = aim_lock.? or_else pos + {f32(step.face) * 200, -20}
		return
	}
	// the tick's budget: past it, a soldier on its plan keeps it, and one off it plans lightly
	if n.budget_tick != tick {
		n.budget_tick = tick
		n.budget_steps = 0
	}
	over := n.budget_steps > TICK_BUDGET_STEPS - FULL_REPLAN_STEPS
	if !on_plan || (p.age >= n.cfg.replan_every && !(over && p.age < best.length - 8)) {
		steps0 := n.stats.sim_steps
		p.light = over
		if over do n.stats.light_replans += 1
		defer n.budget_steps += n.stats.sim_steps - steps0
		tg := Target{f = f, goal = goal, aim = goal + lead, gvel = p.gvel, moving = moving, pos = pos, fuel0 = f32(p.base.soldier.body.jet_fuel if p.use_base else s.body.jet_fuel)}
		if e, ok := n.exit[id].?; ok && !carry {
			tg.exit_goal = e
			tg.exit_f = field_get(n.fields, grid_of(n.grids, s.team, true), e, 8)
		}
		if p.use_base do tg.base = &p.base
		pilot_replan(n, g, id, p, &tg, aim_lock, on_plan)
		p.plan_gvel = p.gvel if moving else {}
		best = &p.runs[p.best]
	}
	step := best.plan[min(p.age, PLAN_LEN - 1)]
	p.age += 1
	move.buttons = step.buttons
	move.aim = aim_lock.? or_else pos + {f32(step.face) * 200, -20}
	return
}

Target :: struct {
	f:      ^Field,
	goal:   Vec2,
	aim:    Vec2, // the point the field is for (a moving goal's lead)
	gvel:   Vec2, // the goal's motion a tick, as seen
	moving: bool,
	pos:    Vec2,       // where the soldier is now
	fuel0:  f32,        // and its fuel
	base:   ^Sim_Snap,  // its state now, when the view is late (else the view's)
	exit_f:    ^Field, // the way on from the goal (a grab's way home), nil if none
	exit_goal: Vec2,
}

// Whether the rollout's soldier is there: a carrier's hand (the flag's pole) at the
// goal (a capture needs 28 px), anyone else's body (a grab needs 19).
arrived :: proc(g: ^game.Game, s: ^game.Soldier, carrier: bool, goal: Vec2) -> bool {
	d := s.body.pos - goal
	dd := d.x * d.x + d.y * d.y
	if !carrier do return dd < 16 * 16
	if dd > 45 * 45 do return false
	hand := game.soldier_pose(g.resources.animations, s, s.body.pos)[7]
	h := hand - goal
	return h.x * h.x + h.y * h.y < 25 * 25
}

// Roll out run.plan from the soldier's present state, or from `from`'s snapshot at tick
// `start` (a multiple of SNAP_EVERY, at most from.length) when the two plans agree
// before it. Fills run's states, snapshots and score (lower is better).
rollout :: proc(n: ^Nav, g: ^game.Game, id: game.Soldier_Id, run: ^Run, tg: ^Target, aim_lock: Maybe(Vec2), from: ^Run = nil, start := 0) -> f32 {
	f := tg.f
	sim := &n.sim
	H := n.cfg.horizon
	t0 := 0
	penalty: f32
	if from != nil && start > 0 {
		t0 = start
		k := start / SNAP_EVERY
		mem.copy_non_overlapping(&run.states[0], &from.states[0], (start + 1) * size_of(State))
		mem.copy_non_overlapping(&run.snaps[0], &from.snaps[0], (k + 1) * size_of(Sim_Snap))
		mem.copy_non_overlapping(&run.pens[0], &from.pens[0], (k + 1) * size_of(f32))
		sim_restore(sim, id, &from.snaps[k])
		penalty = from.pens[k]
	} else {
		if tg.base != nil {
			sim_restore(sim, id, tg.base)
		} else {
			sim_load(sim, &g.world, id)
		}
		sim_save(sim, id, &run.snaps[0])
		run.pens[0] = 0
	}
	s := &sim.world.soldiers[id]
	if t0 == 0 do run.states[0] = {s.body.pos, s.body.velocity}
	fuel0 := tg.fuel0
	grid := f.grid
	n.stats.rollouts += 1
	carrier := false
	if held, ok := s.carrying.held.?; ok do carrier = game.thing_is_flag(sim.world.things[held].kind)
	plan := &run.plan
	for t in t0 ..< H {
		if t > 0 && t % SNAP_EVERY == 0 {
			sim_save(sim, id, &run.snaps[t / SNAP_EVERY])
			run.pens[t / SNAP_EVERY] = penalty
		}
		if n.limit_at > 0 && n.meter.used >= n.limit_at {
			// the budget is spent: this rollout counts for nothing
			n.out = true
			run.length = t
			run.score = ABORTED
			return run.score
		}
		step := plan[t]
		aim := aim_lock.? or_else s.body.pos + {f32(step.face) * 200, -20}
		sim_step(sim, &g.resources, id, {sequence = u32(t + 1), buttons = step.buttons, aim = aim})
		run.states[t + 1] = {s.body.pos, s.body.velocity}
		n.stats.sim_steps += 1
		if sim.died || sim.lost {
			run.length = t + 1
			run.score = DEATH + f32(H - t)
			return run.score
		}
		// danger the field knows of: a hurting or deadly cell
		ci, cj := cell_of(grid.origin, s.body.pos + TORSO)
		if ci >= 0 && cj >= 0 && ci < grid.nx && cj < grid.ny {
			if grid.flags[cj * grid.nx + ci] & (C_HURT | C_DEADLY) != 0 do penalty += 1
		}
		danger := W_HURT * sim.hurt + penalty
		goal := tg.goal + tg.gvel * f32(t + 1) if tg.moving else tg.goal
		if arrived(g, s, carrier, goal) {
			// there: the sooner the better
			run.length = t + 1
			run.score = f32(t + 1) + danger
			// a grab: the speed it carries on toward home counts, as the carrier's escape
			// starts with it (most carriers die near their base, to respawners)
			if tg.exit_f != nil {
				ev := goal_value(tg.exit_f, tg.exit_goal, s.body.pos)
				if ev < INF_TICKS {
					u := field_descent(tg.exit_f, tg.exit_goal, s.body.pos, ev)
					along := s.body.velocity.x * u.x + s.body.velocity.y * u.y
					run.score -= W_EXIT * clamp(along, -3, 8)
				}
			}
			return run.score
		}
		if t == H - 1 {
			// not there: how far down the field, with the speed it carries down it
			v := goal_value(f, tg.aim, s.body.pos)
			u := field_descent(f, tg.aim, s.body.pos, v)
			along := s.body.velocity.x * u.x + s.body.velocity.y * u.y
			run.length = H
			// fuel short of the climb ahead is time spent refuelling on a floor
			fuel := f32(s.body.jet_fuel)
			short := max(0, field_climb_at(f, s.body.pos) / CLIMB_PX_PER_FUEL - fuel)
			run.score = f32(H) + v - n.cfg.w_speed * clamp(along, -3, 8) + n.cfg.w_fuel * max(0, fuel0 - fuel) + n.cfg.w_short * short + danger
		}
	}
	return run.score
}

pilot_replan :: proc(n: ^Nav, g: ^game.Game, id: game.Soldier_Id, p: ^Pilot, tg: ^Target, aim_lock: Maybe(Vec2), on_plan: bool) {
	f, goal := tg.f, tg.aim
	n.stats.replans += 1
	s := &g.world.soldiers[id]
	_, locked := aim_lock.?
	free_aim := !locked
	rng := &n.rng

	// which way the field falls here
	pos := tg.pos
	vr := goal_value(f, goal, pos + {12, 0})
	vl := goal_value(f, goal, pos - {12, 0})
	d := 1 if vr <= vl else -1
	if vr >= INF_TICKS && vl >= INF_TICKS do d = 1 if goal.x >= pos.x else -1

	have_best := false
	winner := -1
	winner_pattern := -1
	// the candidate is runs[1 - best]: rolled out, it becomes the best if it beats it
	try :: proc(n: ^Nav, g: ^game.Game, id: game.Soldier_Id, p: ^Pilot, tg: ^Target, aim_lock: Maybe(Vec2), have_best: ^bool, winner: ^int, source: int, start := 0) -> bool {
		cand := &p.runs[1 - p.best]
		from: ^Run = &p.runs[p.best] if have_best^ else nil
		sc := rollout(n, g, id, cand, tg, aim_lock, from, start if from != nil else 0)
		if sc >= ABORTED do return false
		when ODIN_DEBUG {
			if start > 0 && from != nil {
				check := new(Run, context.temp_allocator)
				mem.copy_non_overlapping(&check.plan, &cand.plan, size_of(Plan))
				sc2 := rollout(n, g, id, check, tg, aim_lock)
				if sc2 != sc do fmt.printfln("MISMATCH start %d: %f vs %f (len %d vs %d)", start, sc, sc2, cand.length, check.length)
			}
		}
		if !have_best^ || sc < p.runs[p.best].score {
			winner^ = source
			p.best = 1 - p.best
			have_best^ = true
			return true
		}
		return false
	}
	cand :: proc(p: ^Pilot) -> ^Plan {return &p.runs[1 - p.best].plan}

	// 1. the old plan, from where it has got to
	if p.have && p.life == s.vitals.life {
		old := &p.runs[p.best].plan
		c := cand(p)
		shift := min(p.age, PLAN_LEN)
		for t in 0 ..< PLAN_LEN do c[t] = old[min(t + shift, PLAN_LEN - 1)]
		try(n, g, id, p, tg, aim_lock, &have_best, &winner, 0)
	}
	// 2. the patterns, both ways
	near_goal := utils.length(pos - goal) < 60
	// all of them when the old plan went wrong, else a few in turn
	rota := n.cfg.pattern_rota if on_plan && n.cfg.pattern_rota > 1 else 1
	if p.light do rota = 4
	p.replans += 1
	if BUDGET_STEPS > 0 do rota = 1
	turn := (p.replans * 7) % N_PATTERNS
	patterns: for dir in ([]int{d, -d}) {
		for kk in 0 ..< N_PATTERNS {
			k := (kk + turn) % N_PATTERNS if BUDGET_STEPS > 0 else kk
			if BUDGET_STEPS > 0 && (n.out || n.meter.used >= n.pattern_at) && have_best do break patterns
			if (k + p.replans + (0 if dir == d else 1)) % rota != 0 do continue
			// the other way only the simple ones; crouching only at the goal
			skip := (dir != d && (k >= 6 || !n.cfg.back)) || ((k == 14 || k == 15) && !near_goal)
			if skip && BUDGET_STEPS > 0 do continue
			if skip do break
			if !pattern(cand(p), k, dir, free_aim) do continue
			if try(n, g, id, p, tg, aim_lock, &have_best, &winner, 1 if dir == d else 2) do winner_pattern = k + (0 if dir == d else N_PATTERNS)
		}
	}
	// 3. stuck: random sequences too, and more mutations
	n_mutate := n.cfg.n_mutate / 3 if p.light else n.cfg.n_mutate
	if BUDGET_STEPS > 0 do n_mutate = 0 if n.out else 100_000 // as many as the steps allow
	if p.stuck && !p.light && (!n.out if BUDGET_STEPS > 0 else n.budget_steps < TICK_BUDGET_STEPS / 3) {
		n.stats.stuck_replans += 1
		n_mutate += N_STUCK_MUTATE
		for _ in 0 ..< N_STUCK_RANDOM {
			if n.out do break
			random_plan(rng, cand(p), d if game.rng_below(rng, 3) > 0 else -d, free_aim)
			try(n, g, id, p, tg, aim_lock, &have_best, &winner, 3)
		}
	}
	// 4. mutations of the best, rolled out from where they change it
	for _ in 0 ..< n_mutate {
		if n.out do break
		b := &p.runs[p.best]
		c := cand(p)
		mem.copy_non_overlapping(c, &b.plan, size_of(Plan))
		t_mod := mutate_plan(rng, c, d, free_aim, n.cfg.horizon)
		if t_mod >= b.length do continue // after the best ended: changes nothing
		start := min(t_mod / SNAP_EVERY, (b.length - 1) / SNAP_EVERY) * SNAP_EVERY
		try(n, g, id, p, tg, aim_lock, &have_best, &winner, 4, start)
	}
	if winner >= 0 do n.stats.wins[winner] += 1
	if winner >= 0 && winner_pattern >= 0 && (winner == 1 || winner == 2) do n.stats.pattern_wins[winner_pattern] += 1
	if !have_best do return // nothing rolled out to the end: the old plan stays
	p.have = have_best
	p.age = 0
	p.life = s.vitals.life
	p.goal = tg.goal
	p.locked = locked
}

// ---------------------------------------------------------------------------------
// Candidates

fill :: proc(plan: ^Plan, from, to: int, buttons: game.Buttons, face: int) {
	for t in max(from, 0) ..< min(to, PLAN_LEN) do plan[t] = {buttons, i8(face)}
}

// A cycle of (buttons, ticks, face) laid out from tick 0, starting `phase` ticks in.
Cyc :: struct {
	buttons: game.Buttons,
	ticks:   int,
	face:    int,
}

lay_cycle :: proc(plan: ^Plan, cyc: []Cyc, phase := 0) {
	total := 0
	for c in cyc do total += c.ticks
	for t in 0 ..< PLAN_LEN {
		k := (t + phase) % total
		for c in cyc {
			if k < c.ticks {
				plan[t] = {c.buttons, i8(c.face)}
				break
			}
			k -= c.ticks
		}
	}
}

N_PATTERNS :: 18

// Fixed pattern k toward d; false when it needs a free aim and has none.
pattern :: proc(plan: ^Plan, k: int, d: int, free_aim: bool) -> bool {
	R := button_of(d)
	switch k {
	case 0: fill(plan, 0, PLAN_LEN, {R}, d)                                    // run
	case 1: fill(plan, 0, PLAN_LEN, {R, .Jet}, d)                              // jet across
	case 2: fill(plan, 0, 15, {.Jump}, d); fill(plan, 15, PLAN_LEN, {.Jet}, d)  // straight up
	case 3: fill(plan, 0, 12, {R, .Jump}, d); fill(plan, 12, PLAN_LEN, {R, .Jet}, d)
	case 4: lay_cycle(plan, {{{R, .Jump}, 18, d}, {{R}, 31, d}})              // bunny hop
	case 5: fill(plan, 0, PLAN_LEN, {}, d)                                      // stand, fall
	case 6: fill(plan, 0, 15, {.Jump}, d); fill(plan, 15, PLAN_LEN, {R, .Jet}, d)
	case 7: lay_cycle(plan, {{{R, .Jump}, 14, d}, {{R}, 22, d}})
	case 8: lay_cycle(plan, {{{R, .Jet}, 6, d}, {{R}, 6, d}})                    // hover across
	case 9: fill(plan, 0, PLAN_LEN, {.Jet}, d)
	case 10:
		if !free_aim do return false
		// backflip cycle, from the side jump
		lay_cycle(plan, {{{R, .Jump}, 12, d}, {{.Left, .Right, .Jet}, 1, -d}, {{R}, 30, -d}, {{R}, 8, d}})
	case 11:
		if !free_aim do return false
		lay_cycle(plan, {{{R}, 8, d}, {{R, .Jump}, 12, d}, {{.Left, .Right, .Jet}, 1, -d}, {{R}, 30, -d}})
	case 12:
		if !free_aim do return false
		lay_cycle(plan, {{{R}, 20, d}, {{R, .Jump}, 12, d}, {{.Left, .Right, .Jet}, 1, -d}, {{R}, 18, -d}, {{R}, 8, d}}, 20)
	case 13: fill(plan, 0, 8, {R}, d); fill(plan, 8, 20, {R, .Jump}, d); fill(plan, 20, PLAN_LEN, {R, .Jet}, d)
	case 14: fill(plan, 0, PLAN_LEN, {.Crouch}, d)
	case 15: fill(plan, 0, 6, {R}, d); fill(plan, 6, PLAN_LEN, {.Crouch}, d)
	case 16: // superman: lying down in the air, the jets push the way it faces
		fill(plan, 0, 12, {R, .Jump}, d); fill(plan, 12, 13, {.Prone}, d); fill(plan, 13, PLAN_LEN, {.Jet}, d)
	case 17: // a jet climb, then the superman
		fill(plan, 0, 12, {R, .Jump}, d); fill(plan, 12, 40, {R, .Jet}, d); fill(plan, 40, 41, {.Prone}, d); fill(plan, 41, PLAN_LEN, {.Jet}, d)
	}
	return true
}

LIB_SIZE :: 13

lib_buttons :: proc(k: int, d: int) -> game.Buttons {
	R, B := button_of(d), button_of(-d)
	switch k {
	case 0:  return {R}
	case 1:  return {R, .Jump}
	case 2:  return {R, .Jet}
	case 3:  return {.Jet}
	case 4:  return {.Jump}
	case 5:  return {}
	case 6:  return {B}
	case 7:  return {B, .Jet}
	case 8:  return {.Left, .Right, .Jet}
	case 9:  return {R}
	case 10: return {B, .Jump}
	case 11: return {R, .Jump, .Jet}
	case 12: return {.Crouch}
	}
	return {}
}

random_plan :: proc(rng: ^game.Rng, plan: ^Plan, d: int, free_aim: bool) {
	t := 0
	segs := 1 + game.rng_below(rng, 5)
	for k in 0 ..< segs {
		b := lib_buttons(game.rng_below(rng, LIB_SIZE), d)
		length := 1 + game.rng_below(rng, 30)
		if k == segs - 1 do length = PLAN_LEN
		face := d
		if free_aim && game.rng_below(rng, 4) == 0 do face = -d
		if .Left in b && .Right in b do face = -d
		fill(plan, t, t + length, b, face)
		t += length
		if t >= PLAN_LEN do break
	}
}

// Changes the plan from some tick on; returns the first tick changed.
mutate_plan :: proc(rng: ^game.Rng, plan: ^Plan, d: int, free_aim: bool, horizon: int) -> int {
	// where: often early (the next ticks are what is played), else anywhere
	pick :: proc(rng: ^game.Rng, horizon: int) -> int {
		if game.rng_below(rng, 2) == 0 do return game.rng_below(rng, 24)
		return game.rng_below(rng, horizon * 3 / 4)
	}
	switch game.rng_below(rng, 7) {
	case 6:
		// lie down (a one-tick Prone: down in the air, or up again), then jets or nothing
		t0 := pick(rng, horizon)
		length := game.rng_below(rng, 40)
		face := int(plan[t0].face)
		fill(plan, t0, t0 + 1, {.Prone}, face)
		fill(plan, t0 + 1, t0 + 1 + length, {.Jet} if game.rng_below(rng, 3) > 0 else {}, face)
		return t0
	case 0, 1:
		// a stretch set to some buttons
		t0 := pick(rng, horizon)
		length := 1 + game.rng_below(rng, 24)
		b := lib_buttons(game.rng_below(rng, LIB_SIZE), d)
		face := int(plan[t0].face)
		if .Left in b && .Right in b do face = -d
		fill(plan, t0, t0 + length, b, face)
		return t0
	case 2:
		// a boundary moved: find a change and stretch one side over the other
		t0 := 1 + pick(rng, horizon)
		for t0 < horizon && plan[t0] == plan[t0 - 1] do t0 += 1
		if t0 >= horizon do return PLAN_LEN
		k := 1 + game.rng_below(rng, 6)
		if game.rng_below(rng, 2) == 0 {
			fill(plan, t0, t0 + k, plan[t0 - 1].buttons, int(plan[t0 - 1].face)) // earlier part longer
			return t0
		}
		s := plan[t0]
		fill(plan, t0 - k, t0, s.buttons, int(s.face)) // later part earlier
		return max(t0 - k, 0)
	case 3:
		// a button toggled over a stretch
		t0 := pick(rng, horizon)
		length := 1 + game.rng_below(rng, 20)
		bts := [4]game.Button{.Jet, .Jump, .Left, .Right}
		bt := bts[game.rng_below(rng, 4)]
		for t in t0 ..< min(t0 + length, PLAN_LEN) do plan[t].buttons ~= {bt}
		return t0
	case 4:
		// the facing flipped over a stretch
		if !free_aim do return PLAN_LEN
		t0 := pick(rng, horizon)
		length := 1 + game.rng_below(rng, 30)
		for t in t0 ..< min(t0 + length, PLAN_LEN) do plan[t].face = -plan[t].face
		return t0
	case 5:
		// all of it sooner or later
		k := 1 + game.rng_below(rng, 6)
		if game.rng_below(rng, 2) == 0 {
			for t in 0 ..< PLAN_LEN do plan[t] = plan[min(t + k, PLAN_LEN - 1)]
		} else {
			for t := PLAN_LEN - 1; t >= k; t -= 1 do plan[t] = plan[t - k]
		}
		return 0
	}
	return PLAN_LEN
}

_ :: fmt // the debug checks (when ODIN_DEBUG) print
