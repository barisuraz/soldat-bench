package fr_nav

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

Nav :: struct {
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
}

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
	world := n.sim.world
	rng := n.rng
	pilots := n.pilots
	if pilots == nil do pilots = new([game.MAX_PLAYERS]Pilot)
	mem.zero(pilots, size_of(pilots^))
	cfg := n.cfg if n.cfg.horizon > 0 else DEFAULT_CONFIG
	n^ = {}
	n.cfg = cfg
	n.cfg.horizon = clamp(n.cfg.horizon, 16, HORIZON)
	n.pilots = pilots
	n.sim.world = world
	if n.sim.world == nil do sim_init(&n.sim)
	n.rng = rng if rng.state != 0 else game.Rng{0x5DEECE66D}
	n.round_tick = g.world.tick
	n.grids = new(Grid_Set)
	grid_set_build(n.grids, &g.polymap, n.cfg.speeds)
	n.fields = new(Field_Cache)
	field_cache_init(n.fields, n.grids.nx * n.grids.ny)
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
