package fr_nav

// Flagrun's bot: three soldiers played as one team. Each tick: read the world (sense),
// decide what each soldier is for (strategy), then for each soldier let combat say where
// to point and what to fire, and navigation which way to move, and put the two halves
// together as its command.
//
//   bot.odin       the entry points and the tick
//   sense.odin     the flags, the bases, the teams
//   strategy.odin  roles and goals
//   nav.odin       movement to a goal
//   combat.odin    targets, aim, fire, guns
//   sim.odin       the forward model: one soldier stepped alone in a scratch world

import "sr:core/game"
import res "sr:core/resources"

MOVE_BUTTONS :: game.Buttons{.Left, .Right, .Jump, .Crouch, .Prone, .Jet}

Bots :: struct {
	seed:     u64,
	team:     res.Team,
	mine:     [game.MAX_PLAYERS]bool,
	sense:    Sense,
	strategy: Strategy,
	nav:      Nav,
	combat:   Combat,
	ready:    bool, // a round has begun
}

bots_init :: proc(b: ^Bots, seed: u64) {
	b.seed = seed
}

bots_attach :: proc(b: ^Bots, slot: game.Soldier_Id, team: res.Team) {
	b.mine[slot] = true
	b.team = team
}

bots_new_round :: proc(b: ^Bots, g: ^game.Game) {
	sense_new_round(&b.sense, g, b.team)
	sense_update(&b.sense, g)
	nav_new_round(&b.nav, g)
	combat_new_round(&b.combat, g)
	strategy_new_round(&b.strategy, g, &b.sense, &b.nav)
	b.ready = true
}

bots_loadout :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {
	return combat_loadout(&b.combat, g, &b.sense, slot)
}

bots_commands :: proc(b: ^Bots, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command) {
	if !b.ready do return
	sense_update(&b.sense, g)
	strategy_update(&b.strategy, g, &b.sense, &b.nav)
	for mine, i in b.mine {
		if !mine do continue
		id := game.Soldier_Id(i)
		if !alive(&g.world, id) do continue
		task := &b.strategy.tasks[id]
		order := combat_think(&b.combat, g, &b.sense, id, task.intent)
		lock: Maybe(Vec2)
		if order.engaged do lock = order.aim
		move := nav_move(&b.nav, g, id, task.goal, lock)
		buttons := (move.buttons & MOVE_BUTTONS) + (order.buttons - MOVE_BUTTONS)
		if order.crouch do buttons += {.Crouch}
		commands[i] = {buttons = buttons, aim = order.aim if order.engaged else move.aim}
	}
}

bots_hear :: proc(b: ^Bots, g: ^game.Game) {
	if !b.ready do return
	combat_hear(&b.combat, g, &b.sense)
}
