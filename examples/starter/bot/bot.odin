package bot

// The workshop's starter: the least that plays capture the flag, in one file, and says what
// it is doing. Every soldier runs at the enemy flag, whoever takes it runs home, and each
// shoots the nearest enemy it has a clear line to. Each tick it also tells the inspector who
// each soldier is (lib.role), what it means to do for the next second and where that takes
// it (lib.plan, from the game's own forward model: lib.sim_*), and a line of why (lib.say).
// It loses to anything that navigates: change it. sdk/README.md is the guide.
//
//   modules/build-bot.sh modules/examples/starter.odin starter.wasm

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

import lib "sdk:lib"

PLAN_TICKS :: 60 // how far ahead the plan is shown

Bots :: struct {
	team:  res.Team,
	mine:  [game.MAX_PLAYERS]bool,
	stuck: [game.MAX_PLAYERS]i32, // ticks each soldier has hardly moved
	sim:   lib.Sim,               // a scratch world for the plans
}

bots_init :: proc(b: ^Bots, seed: u64) {
	lib.sim_init(&b.sim)
}

bots_attach :: proc(b: ^Bots, slot: game.Soldier_Id, team: res.Team) {
	b.mine[slot] = true
	b.team = team
}

bots_new_round :: proc(b: ^Bots, g: ^game.Game) {
	b.stuck = {}
}

bots_loadout :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {
	return {primary = .Desert_Eagles, secondary = .USSOCOM}
}

bots_commands :: proc(b: ^Bots, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command) {
	w := &g.world
	ours := lib.flag_of(w, b.team)
	theirs := lib.flag_of(w, lib.enemy_of(b.team))
	for mine, i in b.mine {
		id := game.Soldier_Id(i)
		if !mine || !lib.alive(w, id) do continue
		me := &w.soldiers[i]

		// where to: their flag; with it, our own flag, which is where a capture happens
		goal := theirs.pos
		carrying := false
		if holder, held := theirs.holder.?; held && holder == id {
			carrying = true
			goal = ours.pos if ours.home else lib.base_of(g, b.team)
		}
		if carrying {
			lib.role(id, "Carrier", "bring their flag home")
		} else {
			lib.role(id, "Runner", "take their flag")
		}

		// how: run at it, jet when it is above or we are stuck
		move: game.Buttons
		to := goal - me.body.pos
		if abs(to.x) > 6 do move += {.Right} if to.x > 0 else {.Left}
		b.stuck[i] = b.stuck[i] + 1 if utils.length(me.body.velocity) < 0.5 else 0
		if to.y < -30 || b.stuck[i] > 20 do move += {.Jet}
		if b.stuck[i] > 40 && b.stuck[i] % 40 < 10 do move += {.Jump}
		aim := me.body.pos + {120 * (1 if to.x >= 0 else -1), -10}

		// whom: the nearest enemy with a clear line, led by a guess at the bullet's flight
		buttons := move
		nearest: f32 = 700
		target := -1
		for &them, k in w.soldiers {
			if !them.active || them.team == b.team || !lib.alive(w, game.Soldier_Id(k)) do continue
			d := utils.length(them.body.pos - me.body.pos)
			if d >= nearest || !lib.shot_clear(g, lib.chest(me), lib.chest(&them)) do continue
			nearest = d
			target = k
			aim = lib.chest(&them) + them.body.velocity * (d / 20)
			buttons += {.Fire}
		}
		commands[i] = {buttons = buttons, aim = aim}

		if target >= 0 {
			lib.say(id, "firing at slot %d, %.0f px away", target, nearest)
		} else {
			lib.say(id, "%.0f px to go%s", utils.length(to), ", stuck" if b.stuck[i] > 20 else "")
		}
		plan_ahead(b, g, id, move, aim)
	}
}

bots_hear :: proc(b: ^Bots, g: ^game.Game) {
}

// The plan the inspector draws: the same movement held for the next second, stepped in the
// scratch world to see where it goes. (This bot does not use it to choose; a better one would
// try several and keep the best: that is what the forward model is for.)
plan_ahead :: proc(b: ^Bots, g: ^game.Game, id: game.Soldier_Id, move: game.Buttons, aim: lib.Vec2) {
	buttons: [PLAN_TICKS]game.Buttons
	path: [PLAN_TICKS]lib.Vec2
	lib.sim_load(&b.sim, &g.world, id)
	for t in 0 ..< PLAN_TICKS {
		buttons[t] = move
		lib.sim_step(&b.sim, &g.resources, id, {buttons = move, aim = aim})
		path[t] = b.sim.world.soldiers[id].body.pos
		if b.sim.died || b.sim.lost {
			lib.plan(id, buttons[:t + 1], nil, path[:t + 1])
			return
		}
	}
	lib.plan(id, buttons[:], nil, path[:])
}
