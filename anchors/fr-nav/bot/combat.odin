package fr_nav

// Combat: whom to shoot, where to point, and the buttons that are not movement.
//
// The interface the rest of the bot uses (keep these signatures):
//
//   combat_new_round(c, g)
//   combat_loadout(c, g, sense, id)           the guns for the soldier's next life
//   combat_think(c, g, sense, id, intent)     this tick's Order for one soldier
//   combat_hear(c, g, sense)                  after the tick: g.output is that tick's
//
// This file is the placeholder: it points at the nearest enemy it has a clear line to
// and holds Fire. The real one replaces it.

import "sr:core/game"
import "sr:core/utils"

Combat :: struct {
	_: u8,
}

// What strategy wants of a soldier's fighting this tick.
Intent :: struct {
	goal:        Vec2, // where it is heading
	carrying:    bool, // it has their flag: getting home matters more than a kill
	must_kill:   Maybe(game.Soldier_Id), // an enemy that matters most (their flag carrier)
	hold_fire:   bool,
}

// The fighting half of a command.
Order :: struct {
	engaged:  bool,          // the aim is needed for a target now; navigation must leave it alone
	aim:      Vec2,          // where to point, when engaged
	buttons:  game.Buttons,  // Fire, Throw, Reload, Change, Drop, Flag_Throw only
	target:   Maybe(game.Soldier_Id),
	// where combat would rather stand (cover, range), if it has a view; strategy may use it
	position: Maybe(Vec2),
	// a stance it asks of navigation while engaged: Crouch steadies the aim
	crouch:   bool,
}

combat_new_round :: proc(c: ^Combat, g: ^game.Game) {
}

combat_loadout :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense, id: game.Soldier_Id) -> game.Loadout {
	return {primary = .Desert_Eagles, secondary = .USSOCOM}
}

combat_think :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense, id: game.Soldier_Id, intent: Intent) -> (order: Order) {
	w := &g.world
	me := &w.soldiers[id]
	best: f32 = 700
	for other in sense.theirs {
		if !alive(w, other) do continue
		them := &w.soldiers[other]
		d := utils.length(them.body.pos - me.body.pos)
		if d >= best || !clear_shot(g, chest(me), chest(them)) do continue
		best = d
		order.engaged = true
		order.target = other
		order.aim = chest(them) + them.body.velocity * (d / 20)
	}
	if order.engaged && !intent.hold_fire do order.buttons += {.Fire}
	return
}

combat_hear :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense) {
}
