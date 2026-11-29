package flagrun_v2_3000

// What every part of the bot reads off the world each tick: the flags, the bases, who is
// on which team, who can see whom. Filled once a tick by sense_update, before anything
// thinks. (notes/ctf.md, section 2, is where these come from.)

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

Vec2 :: utils.Vec2

Flag_View :: struct {
	found:   bool,
	id:      game.Thing_Id,
	pos:     Vec2,                   // the pole's foot; a carried flag's is the carrier's hand
	holder:  Maybe(game.Soldier_Id), // the carrier, always of the other team
	in_base: bool,                   // within 75 of its base, carried or not
	home:    bool,                   // in base and loose: what a capture needs of one's own flag
	timeout: i32,                    // ticks until a loose flag outside its base goes home
}

Sense :: struct {
	team:      res.Team,
	enemy:     res.Team,
	mine:      [dynamic; game.MAX_PLAYERS]game.Soldier_Id, // our soldiers, alive or dead
	theirs:    [dynamic; game.MAX_PLAYERS]game.Soldier_Id,
	my_flag:   Flag_View,
	their_flag: Flag_View,
	my_base:   Vec2, // fixed for the round
	their_base: Vec2,
}

enemy_of :: proc(team: res.Team) -> res.Team {
	return .Bravo if team == .Alpha else .Alpha
}

flag_kind_of :: proc(team: res.Team) -> game.Thing_Kind {
	return .Alpha_Flag if team == .Alpha else .Bravo_Flag
}

flag_of :: proc(w: ^game.World, team: res.Team) -> (f: Flag_View) {
	kind := flag_kind_of(team)
	for &th, i in w.things {
		if th.kind != kind do continue
		f = {found = true, id = game.Thing_Id(i), pos = th.points[0], holder = th.holder, in_base = th.in_base, timeout = th.timeout}
		f.home = th.in_base && th.holder == nil
		return
	}
	return
}

sense_new_round :: proc(s: ^Sense, g: ^game.Game, team: res.Team) {
	s.team, s.enemy = team, enemy_of(team)
	s.my_base = game.flag_base(&g.polymap, flag_kind_of(s.team))
	s.their_base = game.flag_base(&g.polymap, flag_kind_of(s.enemy))
}

sense_update :: proc(s: ^Sense, g: ^game.Game) {
	w := &g.world
	clear(&s.mine)
	clear(&s.theirs)
	for &soldier, i in w.soldiers {
		if !soldier.active do continue
		if soldier.team == s.team do append(&s.mine, game.Soldier_Id(i))
		if soldier.team == s.enemy do append(&s.theirs, game.Soldier_Id(i))
	}
	s.my_flag = flag_of(w, s.team)
	s.their_flag = flag_of(w, s.enemy)
}

alive :: proc(w: ^game.World, id: game.Soldier_Id) -> bool {
	s := &w.soldiers[id]
	return s.active && !s.vitals.dead
}

// Whether a bullet could fly straight from a to b: nothing that stops bullets between.
clear_shot :: proc(g: ^game.Game, a, b: Vec2, meter: ^Meter = nil) -> bool {
	if meter != nil do meter.rays += 1
	_, blocked := res.ray_cast(&g.polymap, a, b, 100000)
	return !blocked
}

// About the middle of a standing soldier, for sight lines and crude aim.
chest :: proc(s: ^game.Soldier) -> Vec2 {
	return s.body.pos + {0, -9}
}
