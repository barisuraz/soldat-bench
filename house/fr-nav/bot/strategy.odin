package fr_nav

// Strategy: what each of the three soldiers is for this tick: a place to go and what its
// fighting should serve.
//
// The interface the rest of the bot uses (keep these signatures):
//
//   strategy_new_round(st, g, sense, nav)
//   strategy_update(st, g, sense, nav)        once a tick: fills st.tasks for our soldiers
//
// This file is the placeholder: everyone runs at their flag, the carrier runs home, and
// whoever is nearest goes for our own flag when it is away.

import "sr:core/game"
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
}

Strategy :: struct {
	tasks: [game.MAX_PLAYERS]Task,
}

strategy_new_round :: proc(st: ^Strategy, g: ^game.Game, sense: ^Sense, nav: ^Nav) {
	st^ = {}
}

strategy_update :: proc(st: ^Strategy, g: ^game.Game, sense: ^Sense, nav: ^Nav) {
	w := &g.world
	their_carrier, ours_taken := sense.my_flag.holder.?
	our_carrier, theirs_taken := sense.their_flag.holder.?

	// the nearest of ours to our own flag, when it is away from home
	nearest: Maybe(game.Soldier_Id)
	if !sense.my_flag.home {
		best := max(f32)
		for id in sense.mine {
			if !alive(w, id) || (theirs_taken && id == our_carrier) do continue
			eta := nav_eta(nav, g, sense.team, w.soldiers[id].body.pos, sense.my_flag.pos)
			if eta < best do best, nearest = eta, id
		}
	}

	for id in sense.mine {
		task := Task{role = .Attack, goal = sense.their_flag.pos}
		task.intent.goal = task.goal
		if ours_taken do task.intent.must_kill = their_carrier
		switch {
		case theirs_taken && id == our_carrier:
			task.role = .Carry
			task.goal = sense.my_flag.pos if sense.my_flag.home else sense.my_base
			task.intent.carrying = true
		case nearest == id:
			task.role = .Hunt if ours_taken else .Return
			task.goal = sense.my_flag.pos
		case theirs_taken:
			task.role = .Escort
			task.goal = w.soldiers[our_carrier].body.pos
		}
		task.intent.goal = task.goal
		st.tasks[id] = task
	}
}
