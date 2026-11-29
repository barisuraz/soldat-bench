package main

// Flagrun's match runner: one 3v3 capture-the-flag match under the Gather rules between
// two bots, the package at cand:bot and the package at opp:bot, with no clock. It prints
// one line of JSON: the captures, kills and each bot's thinking time.
//
//   cd game/assets
//   odin build ../../runner/native -collection:sr=.. -collection:cand=../../bots/<a> -collection:opp=../../bots/<b> -o:speed -out:<bin>
//   <bin> -map:ctf_Guardian -seed:1 -side:alpha -delay:0
//
// Neither bot touches the game: every tick each is handed its own copy of the world
// (`delay` ticks old for the candidate, `opp-delay` for the opponent), and only its own
// soldiers' commands are taken from it.
//
// A bot is a package with these procedures (bots/stock/bot is the smallest one):
//
//   Bots                                        its whole state; no package-level variables,
//                                               as a bot may play both sides of a match
//   bots_init(b, seed)                          once
//   bots_attach(b, slot, team)                  a soldier of its own, before the round
//   bots_new_round(b, g)                        the map is loaded: g.polymap, g.world
//   bots_loadout(b, g, slot) -> game.Loadout    the guns for that soldier's next life
//   bots_commands(b, g, names, commands)        before the tick: fills its soldiers' slots
//   bots_hear(b, g)                             after the tick: g.output is that tick's
//
// A package that declares SHARED_WORLD :: true is handed the game itself, not a copy:
// the game's stock bots alone, which write into the world they read.

import sa "core:container/small_array"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "sr:core/game"
import res "sr:core/resources"

import cand "cand:bot"
import opp "opp:bot"

TEAM_SIZE :: 3
MAX_DELAY :: 64

CAND_SHARED :: #config(CAND_SHARED, false)
OPP_SHARED :: #config(OPP_SHARED, false)

Options :: struct {
	map_name:  string,
	maps_dir:  string, // the folder holding maps/; the install's data by default
	seed:      u64,
	cand_team: res.Team,
	delay:     int, // ticks the candidate's view of the world is behind
	opp_delay: int, // and the opponent's
	minutes:   int,
	cand_name: string, // for the output alone
	opp_name:  string,
	trace:     string, // a file the match is written to, for viewer/index.html
}

// A bot as the runner drives it, whichever package it is.
Driver :: struct {
	name:       string,
	team:       res.Team,
	shared:     bool,
	delay:      int,
	state:      rawptr,
	attach:     proc(state: rawptr, slot: game.Soldier_Id, team: res.Team),
	new_round:  proc(state: rawptr, g: ^game.Game),
	loadout:    proc(state: rawptr, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout,
	commands:   proc(state: rawptr, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command),
	hear:       proc(state: rawptr, g: ^game.Game),
	view:       ^game.Game, // what it is handed: the game itself, or its copy
	ring:       []Snapshot,
	think:      time.Duration,
	think_max:  time.Duration,
	round_time: time.Duration, // bots_new_round's
}

Snapshot :: struct {
	world:  game.World,
	round:  game.Round,
	output: game.Tick_Output,
}

Team_Stats :: struct {
	captures: i32,
	kills:    i32,
	deaths:   i32,
	grabs:    i32,
	returns:  i32,
}

main :: proc() {
	opt := Options {
		map_name  = "ctf_Guardian",
		maps_dir  = game.DATA_DIR,
		seed      = 1,
		cand_team = .Alpha,
		minutes   = 10,
		cand_name = "cand",
		opp_name  = "opp",
	}
	for arg in os.args[1:] {
		key, _, value := strings.partition(arg, ":")
		switch key {
		case "-map":       opt.map_name = value
		case "-maps-dir":  opt.maps_dir = value
		case "-seed":      opt.seed = u64(strconv.parse_u64(value) or_else 1)
		case "-side":      opt.cand_team = .Bravo if value == "bravo" else .Alpha
		case "-delay":     opt.delay = clamp(strconv.parse_int(value) or_else 0, 0, MAX_DELAY)
		case "-opp-delay": opt.opp_delay = clamp(strconv.parse_int(value) or_else 0, 0, MAX_DELAY)
		case "-minutes":   opt.minutes = strconv.parse_int(value) or_else 10
		case "-cand-name": opt.cand_name = value
		case "-opp-name":  opt.opp_name = value
		case "-trace":     opt.trace = value
		case:
			fmt.eprintfln("unknown option %s", arg)
			os.exit(2)
		}
	}
	if !run(opt) do os.exit(1)
}

// The Gather servers' rules, as their recordings have them: 10 minutes, 10 captures, 2
// grenades, every gun on, the GatherWM weapons, waves of 2 to 4 seconds.
gather_settings :: proc(minutes: int) -> game.Game_Settings {
	s := game.DEFAULT_GAME_SETTINGS
	s.time_limit = i32(minutes) * 60 * game.TICK_RATE
	s.capture_limit = 10
	s.respawn_min_wave = 2 * game.TICK_RATE
	s.respawn_max_wave = 4 * game.TICK_RATE
	s.max_grenades = 2
	s.weapons = res.GATHER_WEAPONS
	return s
}

cand_driver :: proc(seed: u64) -> Driver {
	b := new(cand.Bots)
	cand.bots_init(b, seed)
	return {
		state = b,
		attach = proc(state: rawptr, slot: game.Soldier_Id, team: res.Team) {cand.bots_attach((^cand.Bots)(state), slot, team)},
		new_round = proc(state: rawptr, g: ^game.Game) {cand.bots_new_round((^cand.Bots)(state), g)},
		loadout = proc(state: rawptr, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {return cand.bots_loadout((^cand.Bots)(state), g, slot)},
		commands = proc(state: rawptr, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command) {cand.bots_commands((^cand.Bots)(state), g, names, commands)},
		hear = proc(state: rawptr, g: ^game.Game) {cand.bots_hear((^cand.Bots)(state), g)},
	}
}

opp_driver :: proc(seed: u64) -> Driver {
	b := new(opp.Bots)
	opp.bots_init(b, seed)
	return {
		state = b,
		attach = proc(state: rawptr, slot: game.Soldier_Id, team: res.Team) {opp.bots_attach((^opp.Bots)(state), slot, team)},
		new_round = proc(state: rawptr, g: ^game.Game) {opp.bots_new_round((^opp.Bots)(state), g)},
		loadout = proc(state: rawptr, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {return opp.bots_loadout((^opp.Bots)(state), g, slot)},
		commands = proc(state: rawptr, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command) {opp.bots_commands((^opp.Bots)(state), g, names, commands)},
		hear = proc(state: rawptr, g: ^game.Game) {opp.bots_hear((^opp.Bots)(state), g)},
	}
}

// What the driver is handed from now: the game as it was `delay` ticks ago. (Copied
// with mem.copy: assigning a 160 KB struct by value takes LLVM two minutes to optimise.)
see :: proc(d: ^Driver, g: ^game.Game, first_tick: u32) {
	if d.shared do return
	now := g.world.tick
	slot := &d.ring[int(now) % len(d.ring)]
	mem.copy_non_overlapping(&slot.world, &g.world, size_of(game.World))
	mem.copy_non_overlapping(&slot.round, &g.round, size_of(game.Round))
	mem.copy_non_overlapping(&slot.output, &g.output, size_of(game.Tick_Output))
	late := int(now - first_tick) >= d.delay
	past := &d.ring[(int(now) - d.delay) % len(d.ring)] if late else &d.ring[int(first_tick) % len(d.ring)]
	mem.copy_non_overlapping(&d.view.world, &past.world, size_of(game.World))
	mem.copy_non_overlapping(&d.view.round, &past.round, size_of(game.Round))
	if late {
		mem.copy_non_overlapping(&d.view.output, &past.output, size_of(game.Tick_Output))
	} else {
		sa.clear(&d.view.output.events)
		sa.clear(&d.view.output.rulings)
		d.view.output.judged = 0
	}
}

run :: proc(opt: Options) -> bool {
	g := new(game.Game)
	if !game.game_init(g, gather_settings(opt.minutes), authority = true) do return false
	if !game.game_start_round(g, opt.map_name, opt.seed, opt.maps_dir) do return false

	rng := game.Rng{opt.seed * 0x9E3779B97F4A7C15 + 0x1234567}
	if rng.state == 0 do rng.state = 1

	drivers := new([2]Driver)
	drivers[0] = cand_driver(game.rng_next(&rng))
	drivers[1] = opp_driver(game.rng_next(&rng))
	c, o := &drivers[0], &drivers[1]
	c.name, c.team, c.shared, c.delay = opt.cand_name, opt.cand_team, CAND_SHARED, opt.delay
	o.name, o.team, o.shared, o.delay = opt.opp_name, .Bravo if opt.cand_team == .Alpha else .Alpha, OPP_SHARED, opt.opp_delay
	for &d in drivers {
		d.view = g
		if !d.shared {
			d.view = new(game.Game)
			mem.copy_non_overlapping(d.view, g, size_of(game.Game))
			d.view.authority = nil
			d.ring = make([]Snapshot, d.delay + 1)
		}
	}

	// the seats: alpha on the even slots, bravo on the odd, so neither team moves first
	// as a block
	names: [game.MAX_PLAYERS]string
	owner: [game.MAX_PLAYERS]^Driver
	for i in 0 ..< 2 * TEAM_SIZE {
		team: res.Team = .Alpha if i % 2 == 0 else .Bravo
		d := c if team == c.team else o
		owner[i] = d
		names[i] = fmt.aprintf("%s %d", d.name, i / 2 + 1)
		g.world.soldiers[i].player.bot = true
		d.attach(d.state, game.Soldier_Id(i), team)
	}

	first_tick := g.world.tick
	for &d in drivers {
		see(&d, g, first_tick)
		t0 := time.tick_now()
		d.new_round(d.state, d.view)
		d.round_time = time.tick_since(t0)
	}
	for i in 0 ..< 2 * TEAM_SIZE {
		d := owner[i]
		slot := game.Soldier_Id(i)
		g.world.soldiers[i].loadout = d.loadout(d.state, d.view, slot)
		game.soldier_place(g, slot, d.team, remote = false)
	}
	for &d in drivers do see(&d, g, first_tick)

	tracing := opt.trace != ""
	trace: strings.Builder
	if tracing do trace_begin(&trace, g, opt, names[:2 * TEAM_SIZE], owner[:2 * TEAM_SIZE], c)

	stats: [res.Team]Team_Stats
	first_capture: i32 = -1
	started := time.tick_now()
	ticks := 0
	for {
		if _, playing := g.round.phase.(game.Playing); !playing do break
		commands: [game.MAX_PLAYERS]game.Command
		thought: [2]time.Duration
		for &d, k in drivers {
			theirs: [game.MAX_PLAYERS]game.Command
			t0 := time.tick_now()
			d.commands(d.state, d.view, &names, &theirs)
			thought[k] = time.tick_since(t0)
			for i in 0 ..< 2 * TEAM_SIZE {
				if owner[i] != &d do continue
				commands[i] = theirs[i]
				commands[i].sequence = g.world.tick + 1
				if g.world.soldiers[i].vitals.dead do g.world.soldiers[i].loadout = d.loadout(d.state, d.view, game.Soldier_Id(i))
			}
		}

		game.game_tick(g, &commands)
		ticks += 1

		for ruling in sa.slice(&g.output.rulings) {
			#partial switch r in ruling {
			case game.Flag_Capture:
				stats[g.world.soldiers[r.soldier].team].captures += 1
				if first_capture < 0 do first_capture = i32(ticks)
			case game.Flag_Grab:
				// a grab of the other team's flag, not a touch of one's own
				soldier := &g.world.soldiers[r.soldier]
				if flag_team(g.world.things[r.flag].kind) != soldier.team do stats[soldier.team].grabs += 1
			case game.Flag_Return:
				if who, by_someone := r.returner.?; by_someone do stats[g.world.soldiers[who].team].returns += 1
			case game.Kill:
				if r.killer != r.target do stats[g.world.soldiers[r.killer].team].kills += 1
				stats[g.world.soldiers[r.target].team].deaths += 1
			}
		}
		if tracing do trace_frame(&trace, g, ticks)

		for &d, k in drivers {
			see(&d, g, first_tick)
			t0 := time.tick_now()
			d.hear(d.state, d.view)
			thought[k] += time.tick_since(t0)
			d.think += thought[k]
			d.think_max = max(d.think_max, thought[k])
		}
	}
	wall := time.tick_since(started)
	if tracing {
		strings.write_string(&trace, "]}\n")
		if err := os.write_entire_file(opt.trace, trace.buf[:]); err != nil do fmt.eprintfln("could not write %s", opt.trace)
	}

	cs, os_ := stats[c.team], stats[o.team]
	// the round's own count is the one that decides
	cs.captures, os_.captures = g.round.captures[c.team], g.round.captures[o.team]
	result := "draw"
	if cs.captures > os_.captures do result = "win"
	if cs.captures < os_.captures do result = "loss"
	n := f64(max(ticks, 1))
	fmt.printfln(
		`{{"bot":"%s","opp":"%s","map":"%s","seed":%d,"side":"%s","delay":%d,"opp_delay":%d,"result":"%s",` +
		`"caps":%d,"opp_caps":%d,"kills":%d,"opp_kills":%d,"deaths":%d,"opp_deaths":%d,"grabs":%d,"opp_grabs":%d,` +
		`"returns":%d,"opp_returns":%d,"ticks":%d,"first_capture_tick":%d,"wall_ms":%.1f,` +
		`"think_us_per_tick":%.2f,"think_us_max":%.1f,"round_ms":%.1f,"opp_think_us_per_tick":%.2f,"opp_think_us_max":%.1f,"opp_round_ms":%.1f}}`,
		c.name, o.name, opt.map_name, opt.seed, "alpha" if c.team == .Alpha else "bravo", c.delay, o.delay, result,
		cs.captures, os_.captures, cs.kills, os_.kills, cs.deaths, os_.deaths, cs.grabs, os_.grabs,
		cs.returns, os_.returns, ticks, first_capture, time.duration_milliseconds(wall),
		time.duration_microseconds(c.think) / n, time.duration_microseconds(c.think_max), time.duration_milliseconds(c.round_time),
		time.duration_microseconds(o.think) / n, time.duration_microseconds(o.think_max), time.duration_milliseconds(o.round_time),
	)
	return true
}

flag_team :: proc(kind: game.Thing_Kind) -> res.Team {
	#partial switch kind {
	case .Alpha_Flag: return .Alpha
	case .Bravo_Flag: return .Bravo
	}
	return .None
}

// ---------------------------------------------------------------------------------
// The trace: the map's polygons and every other tick's soldiers, flags and bullets, as
// JSON, for viewer/index.html.

TRACE_EVERY :: 2

trace_begin :: proc(b: ^strings.Builder, g: ^game.Game, opt: Options, names: []string, owner: []^Driver, cand_driver: ^Driver) {
	fmt.sbprintf(b, `{{"map":"%s","seed":%d,"cand_team":"%s","every":%d,"players":[`, opt.map_name, opt.seed, "alpha" if opt.cand_team == .Alpha else "bravo", TRACE_EVERY)
	for name, i in names {
		fmt.sbprintf(b, `%s{{"name":"%s","team":%d,"cand":%v}}`, "," if i > 0 else "", name, 1 + i % 2, owner[i] == cand_driver)
	}
	strings.write_string(b, `],"polygons":[`)
	first := true
	for &poly in g.polymap.polygons {
		if poly.type == .Background || poly.type == .Background_Transition do continue
		v := poly.vertices
		fmt.sbprintf(b, "%s[%d,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f]", "" if first else ",", int(poly.type), v[0].x, v[0].y, v[1].x, v[1].y, v[2].x, v[2].y)
		first = false
	}
	strings.write_string(b, `],"spawns":[`)
	first = true
	for &spawn in g.polymap.spawnpoints {
		if !spawn.active do continue
		fmt.sbprintf(b, "%s[%d,%.0f,%.0f]", "" if first else ",", int(spawn.kind), spawn.pos.x, spawn.pos.y)
		first = false
	}
	strings.write_string(b, `],"frames":[`)
}

trace_frame :: proc(b: ^strings.Builder, g: ^game.Game, ticks: int) {
	kills, caps: int
	for ruling in sa.slice(&g.output.rulings) {
		#partial switch r in ruling {
		case game.Kill:         kills += 1
		case game.Flag_Capture: caps += 1
		}
	}
	// a kill or a capture is never between two frames
	if ticks % TRACE_EVERY != 0 && kills == 0 && caps == 0 do return
	fmt.sbprintf(b, "%s[%d,%d,%d,[", "" if b.buf[len(b.buf) - 1] == '[' else ",\n", ticks, g.round.captures[.Alpha], g.round.captures[.Bravo])
	for i in 0 ..< 2 * TEAM_SIZE {
		s := &g.world.soldiers[i]
		carries := 0
		if held, holds := s.carrying.held.?; holds && flag_team(g.world.things[held].kind) != .None do carries = 1
		fmt.sbprintf(b, "%s[%.0f,%.0f,%.0f,%d,%d,%.0f,%.0f,%d]", "," if i > 0 else "", s.body.pos.x, s.body.pos.y, max(s.vitals.health, 0), 1 if s.vitals.dead else 0, carries, s.controls.aim.x, s.controls.aim.y, int(s.arsenal.primary.weapon))
	}
	strings.write_string(b, "],[")
	first := true
	for &thing in g.world.things {
		if flag_team(thing.kind) == .None do continue
		fmt.sbprintf(b, "%s[%d,%.0f,%.0f]", "" if first else ",", int(thing.kind), thing.points[0].x, thing.points[0].y)
		first = false
	}
	strings.write_string(b, "],[")
	first = true
	for &bullet in g.world.bullets {
		if !bullet.active do continue
		fmt.sbprintf(b, "%s%.0f,%.0f", "" if first else ",", bullet.pos.x, bullet.pos.y)
		first = false
	}
	strings.write_string(b, "]]")
}
