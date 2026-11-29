package flagrun_sdk

// Questions about the map, answered by the game's own procedures. (notes/movement.md,
// section 2, lists the polygon types and what each does.)

import "sr:core/game"
import res "sr:core/resources"

// Whether `pos` is inside something this soldier collides with (team-coloured polygons
// differ by team, and three types by whether it holds a flag). About 40 ns.
solid_at :: proc(g: ^game.Game, soldier: ^game.Soldier, pos: Vec2) -> bool {
	for index in res.polygons_near(&g.polymap, pos) {
		polygon := &g.polymap.polygons[index]
		if game.soldier_collides_with(soldier, polygon.type) && res.point_in_polygon(pos, polygon) do return true
	}
	return false
}

// Whether a soldier of `team` could move in a straight line from a to b: nothing it
// collides with in between.
walk_clear :: proc(g: ^game.Game, team: res.Team, a, b: Vec2, carrying := false) -> bool {
	_, blocked := res.ray_cast(&g.polymap, a, b, 100000, res.Ray_Filter{player = true, team = team, flag = carrying})
	return !blocked
}

// Whether a bullet could fly straight from a to b: nothing that stops bullets between.
// (A bullet's real path curves under gravity; this is the straight line.)
shot_clear :: proc(g: ^game.Game, a, b: Vec2) -> bool {
	_, blocked := res.ray_cast(&g.polymap, a, b, 100000)
	return !blocked
}

// Whether the soldier would be put back at a spawn point for being here: off the map.
off_map :: proc(g: ^game.Game, pos: Vec2) -> bool {
	return game.soldier_out_of_bounds(&g.polymap, pos)
}
