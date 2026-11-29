package starter

// The Open Class starter bot: the least that plays capture the flag, in one file. Every
// soldier runs at the enemy flag, whoever takes it runs home, and each shoots the
// nearest enemy it has a clear line to. It loses to anything that navigates; it is here
// to be read and replaced. sdk/README.md is the guide.

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

import sdk "sdk:lib"

Bots :: struct {
	team:  res.Team,
	mine:  [game.MAX_PLAYERS]bool,
	stuck: [game.MAX_PLAYERS]i32, // ticks each soldier has hardly moved
}

bots_init :: proc(b: ^Bots, seed: u64) {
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
	ours := sdk.flag_of(w, b.team)
	theirs := sdk.flag_of(w, sdk.enemy_of(b.team))
	for mine, i in b.mine {
		id := game.Soldier_Id(i)
		if !mine || !sdk.alive(w, id) do continue
		me := &w.soldiers[i]

		// where to: their flag; with it, our own flag, which is where a capture happens
		goal := theirs.pos
		if holder, held := theirs.holder.?; held && holder == id do goal = ours.pos if ours.home else sdk.base_of(g, b.team)

		// how: run at it, jet when it is above or we are stuck
		buttons: game.Buttons
		to := goal - me.body.pos
		if abs(to.x) > 6 do buttons += {.Right} if to.x > 0 else {.Left}
		b.stuck[i] = b.stuck[i] + 1 if utils.length(me.body.velocity) < 0.5 else 0
		if to.y < -30 || b.stuck[i] > 20 do buttons += {.Jet}
		if b.stuck[i] > 40 && b.stuck[i] % 40 < 10 do buttons += {.Jump}
		aim := me.body.pos + {120 * (1 if to.x >= 0 else -1), -10}

		// whom: the nearest enemy with a clear line, led by a guess at the bullet's flight
		nearest: f32 = 700
		for &them, k in w.soldiers {
			if !them.active || them.team == b.team || !sdk.alive(w, game.Soldier_Id(k)) do continue
			d := utils.length(them.body.pos - me.body.pos)
			if d >= nearest || !sdk.shot_clear(g, sdk.chest(me), sdk.chest(&them)) do continue
			nearest = d
			aim = sdk.chest(&them) + them.body.velocity * (d / 20)
			buttons += {.Fire}
		}
		commands[i] = {buttons = buttons, aim = aim}
	}
}

bots_hear :: proc(b: ^Bots, g: ^game.Game) {
}
