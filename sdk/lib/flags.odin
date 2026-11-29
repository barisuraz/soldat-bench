package flagrun_sdk

// The flags and the bases, read off the world a bot is handed. (notes/ctf.md, sections 1
// and 2, is the full account of the rules these stand on.)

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

enemy_of :: proc(team: res.Team) -> res.Team {
	return .Bravo if team == .Alpha else .Alpha
}

flag_kind_of :: proc(team: res.Team) -> game.Thing_Kind {
	return .Alpha_Flag if team == .Alpha else .Bravo_Flag
}

// `team`'s flag as it is now. Read the flag's holder, not soldier.carrying.held: that one
// is a tick late, and a parachute sets it too.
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

// Where `team`'s flag stands when it is home: fixed for the round.
base_of :: proc(g: ^game.Game, team: res.Team) -> Vec2 {
	return game.flag_base(&g.polymap, flag_kind_of(team))
}

// Whether the soldier is in the game and alive.
alive :: proc(w: ^game.World, id: game.Soldier_Id) -> bool {
	s := &w.soldiers[id]
	return s.active && !s.vitals.dead
}

// About the middle of a standing soldier, for sight lines and crude aim.
chest :: proc(s: ^game.Soldier) -> Vec2 {
	return s.body.pos + {0, -9}
}
