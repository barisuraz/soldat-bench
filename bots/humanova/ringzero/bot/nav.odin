package bot

// Navigation: getting a soldier from where it is to a goal, on any map, with buttons.
//
// The interface the rest of the bot uses (keep these signatures):
//
//   nav_new_round(n, g)                       the map is loaded: build whatever is needed
//   nav_move(n, g, id, goal, aim_lock)        this tick's movement buttons toward `goal`
//   nav_eta(n, g, team, from, to)             ticks a soldier of `team` needs from `from` to `to`
//
// How (notes/nav.md): nav_grid.odin turns the map into 8 px cells and the moves between
// them; nav_field.odin runs a Dijkstra from each goal over them, a travel-time field;
// nav_plan.odin rolls out candidate button sequences with the exact forward model
// (sim.odin) and keeps the one that gets furthest down the field soonest without dying.

import "core:mem"

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

FAST_SIM :: #config(H_FAST_SIM, true)

Nav :: struct {
	fast_map: Fast_Map,
	team:     res.Team,
	grids:   ^Grid_Set,
	fields:  ^Field_Cache,
	sim:     Sim,
	pilots:  ^[game.MAX_PLAYERS]Pilot,
	rng:     game.Rng,
	ready:   bool,
	eta_tick:     u32, // the tick the eta budget is counted for
	eta_computed: int, // fields nav_eta computed in that tick
	stats:   Nav_Stats,
	cfg:     Nav_Config,
	round_tick: u32, // the view's tick at the round's start
	delay:      int, // ticks the view is late, as measured
	budget_tick:  u32, // the tick budget_steps counts for
	budget_steps: int, // sim steps spent in it
	boost:        [game.MAX_PLAYERS]bool, // strategy's say: this soldier's moves matter most, search harder
	exit:         [game.MAX_PLAYERS]Maybe(Vec2), // strategy's say: after reaching its goal (their flag) it runs on to here
	meter:        ^Meter, // the team's compute (bot.odin)
	// the budget (BUDGET_STEPS > 0): each soldier's credit of steps, this tick's share
	sched_tick:   u32,
	credit:       [game.MAX_PLAYERS]f32,
	alloc:        [game.MAX_PLAYERS]int,  // reserved this tick for a soldier still to move
	alive:        [game.MAX_PLAYERS]bool, // ours and alive this tick
	limit_at:     int,  // the meter's `used` at which the replan running must stop (0: none)
	pattern_at:   int,  // and at which it stops trying patterns
	out:          bool, // the replan running hit limit_at
	// the carrier's way home, around the enemies where they are now (nav_dyn.odin), per team
	dyn:          [2]Field,
	dyn_tick:     [2]u32,
	dyn_pen:      []u16,
}

// The team's compute budget: sim steps (and grenade bullet steps) a tick, all soldiers,
// never exceeded (notes/budget.md). 0: no budget (flagrun-v2's fixed search).
BUDGET_STEPS :: 9000 // baked in for this frozen tier
NAV_SHARE :: 0.92      // of the budget, for navigation; the rest is combat's
COMBAT_RESERVE :: 40   // steps kept for each later soldier's combat in the tick

// The search the budget buys: horizon and replan interval by size (the rest, how many
// patterns and mutations, is whatever the steps allow).
budget_settings :: proc(cap: int) -> (horizon, replan_every: int) {
	switch {
	case cap <= 750:   return 70, 6
	case cap <= 1500:  return 85, 5
	case cap <= 3000:  return 100, 4
	case cap <= 6000:  return 110, 3
	case cap <= 12000: return 120, 2
	}
	return 120, 1
}

// The harder search a boosted soldier gets (measured in mirror matches: notes/strategy.md).
BOOST_ROTA :: #config(T3000_NAV_BOOST_ROTA, 1)
BOOST_MUTATE :: #config(T3000_NAV_BOOST_MUTATE, 32)
BOOST_HORIZON :: #config(T3000_NAV_BOOST_HORIZON, 110)

Nav_Stats :: struct {
	replans:    int,
	rollouts:   int,
	sim_steps:  int,
	moves:      int,
	stuck_replans: int,
	light_replans: int,
	pattern_wins:  [2 * N_PATTERNS]int, // which pattern won, when one did (the other way after N_PATTERNS)
	wins:       [5]int, // which candidates won a replan: old plan, patterns, back patterns, random, mutations
}

// The movement half of a command.
Move :: struct {
	buttons: game.Buttons, // Left, Right, Jump, Crouch, Prone, Jet only
	aim:     Vec2,         // where to point when nothing else needs the aim
}

nav_new_round :: proc(n: ^Nav, g: ^game.Game) {
	if n.grids != nil {
		grid_set_destroy(n.grids)
		free(n.grids)
	}
	if n.fields != nil {
		field_cache_destroy(n.fields)
		free(n.fields)
	}
	for &f in n.dyn {
		delete(f.dist)
		delete(f.climb)
	}
	delete(n.dyn_pen)
	world := n.sim.world
	fast_map := n.fast_map
	team := n.team
	rng := n.rng
	pilots := n.pilots
	if pilots == nil do pilots = new([game.MAX_PLAYERS]Pilot)
	mem.zero(pilots, size_of(pilots^))
	cfg := n.cfg if n.cfg.horizon > 0 else DEFAULT_CONFIG
	boost := n.boost
	n^ = {}
	n.boost = boost
	n.fast_map = fast_map
	n.team = team
	n.cfg = cfg
	n.cfg.horizon = clamp(n.cfg.horizon, 16, HORIZON)
	n.pilots = pilots
	n.sim.world = world
	if n.sim.world == nil do sim_init(&n.sim)
	n.rng = rng if rng.state != 0 else game.Rng{0x5DEECE66D}
	n.round_tick = g.world.tick
	if n.fast_map.built do fast_map_free(&n.fast_map)
	if FAST_SIM {
		fast_map_build(&n.fast_map, &g.polymap, n.team)
		n.sim.fm = &n.fast_map
	}
	n.grids = new(Grid_Set)
	grid_set_build(n.grids, &g.polymap, n.cfg.speeds)
	n.fields = new(Field_Cache)
	field_cache_init(n.fields, n.grids.nx * n.grids.ny)
	if DYN_DANGER > 0 {
		cells := n.grids.nx * n.grids.ny
		for &f in n.dyn {
			f.dist = make([]u16, cells)
			f.climb = make([]u16, cells)
		}
		n.dyn_pen = make([]u16, cells)
	}
	// the bases' fields for both teams, so the first ticks find them ready
	for team in ([]res.Team{.Alpha, .Bravo}) {
		for kind in ([]game.Thing_Kind{.Alpha_Flag, .Bravo_Flag}) {
			base := game.flag_base(&g.polymap, kind)
			field_get(n.fields, grid_of(n.grids, team, false), base)
		}
	}
	n.ready = true
}

// This tick's movement toward `goal`. With `aim_lock` set the aim is combat's and stays
// there (the soldier faces the aim, so moves that need a facing must work around it);
// without it the returned aim is free for navigation to use (facing, backflips).
nav_move :: proc(n: ^Nav, g: ^game.Game, id: game.Soldier_Id, goal: Vec2, aim_lock: Maybe(Vec2)) -> (move: Move) {
	if !n.ready do return
	n.stats.moves += 1
	return pilot_move(n, g, id, goal, aim_lock)
}

// How long, in ticks, a soldier of `team` needs to get from `from` to `to`: what
// strategy compares to decide who goes where. From the travel-time field toward `to`
// (computed and cached on first use); a huge number when `to` cannot be reached.
nav_eta :: proc(n: ^Nav, g: ^game.Game, team: res.Team, from, to: Vec2) -> f32 {
	straight := utils.length(to - from) / 3.0
	if !n.ready do return straight
	grid := grid_of(n.grids, team, false)
	f := field_find(n.fields, grid, to, ETA_NEAR)
	if f == nil {
		// a new field: at most a few a tick, else the straight line
		if n.eta_tick != g.world.tick {
			n.eta_tick = g.world.tick
			n.eta_computed = 0
		}
		if n.eta_computed >= ETA_FIELDS_PER_TICK do return straight + 60
		n.eta_computed += 1
		f = field_get(n.fields, grid, to, ETA_NEAR)
		if f == nil do return straight + 600
	}
	v := field_at(f, from)
	if v >= INF_TICKS do return INF_TICKS
	v += utils.length(to - f.goal) / V_FLAT
	// measured (scratch/nav robust, random goals on 12 maps): a soldier from rest takes
	// about 0.73 times the field's value plus 96 ticks (residual sd 68)
	return ETA_SCALE * v + min(v, ETA_START)
}

ETA_NEAR :: 32.0
ETA_SCALE :: 0.73
ETA_START :: 96.0
ETA_FIELDS_PER_TICK :: 2

// Once a tick, at the first soldier: each of ours earns its share of the budget (kept
// for a few ticks, so a replan every few ticks can spend them at once), and the steps
// left are reserved for those that will replan now: off their plan first (twice the
// weight), then those due, in proportion to their credit.
budget_schedule :: proc(n: ^Nav, g: ^game.Game, team: res.Team) {
	w := &g.world
	cap := BUDGET_STEPS
	count := 0
	for i in 0 ..< game.MAX_PLAYERS {
		s := &w.soldiers[i]
		n.alive[i] = s.active && !s.vitals.dead && s.team == team
		n.alloc[i] = 0
		if n.alive[i] do count += 1
	}
	rate := f32(cap) * NAV_SHARE / f32(max(count, 1))
	r := n.cfg.replan_every
	weights: [game.MAX_PLAYERS]f32
	total: f32
	for i in 0 ..< game.MAX_PLAYERS {
		if !n.alive[i] {
			n.credit[i] = rate * f32(r) // ready for the first plan of the next life
			continue
		}
		n.credit[i] = min(n.credit[i] + rate, rate * f32(r + 2))
		p := &n.pilots[i]
		s := &w.soldiers[i]
		best := &p.runs[p.best]
		urgent := !p.have || p.life != s.vitals.life || p.age >= best.length - 2
		if !urgent && n.delay == 0 {
			want := best.states[p.age]
			urgent = utils.length(want.pos - s.body.pos) > 0.5 || utils.length(want.vel - s.body.velocity) > 0.3
		}
		// due: its interval is up, or its credit is full (spend it rather than lose it)
		due := p.age >= r || n.credit[i] >= rate * (f32(r) + 1.5)
		p.due = due
		if urgent do weights[i] = 2 * n.credit[i]
		else if due do weights[i] = n.credit[i]
		total += weights[i]
	}
	left := f32(meter_left(n.meter) - COMBAT_RESERVE * count)
	if total <= 0 || left <= 0 do return
	for i in 0 ..< game.MAX_PLAYERS {
		if weights[i] <= 0 do continue
		n.alloc[i] = int(min(n.credit[i], left * weights[i] / total))
	}
}
