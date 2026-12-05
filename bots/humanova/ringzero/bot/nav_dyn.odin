package bot

// The carrier's way home around the enemies where they are now: most carriers die to
// enemies met on the way (fresh respawners from their base, and whoever comes the other
// way), and a map often has two ways home. Every DYN_EVERY ticks the carrier's field to
// its goal is computed again with each cell within DYN_PX of a living enemy dearer by up
// to DYN_DANGER eighths of a tick, the more the nearer.

import "core:math"

import "sdk:lib"
import "sr:core/game"
import res "sr:core/resources"

DYN_DANGER :: #config(H_DYN_DANGER, 20) // eighths of a tick a cell, at an enemy (0: off)
DYN_PX :: f32(#config(H_DYN_PX, 350))
DYN_EVERY :: u32(#config(H_DYN_EVERY, 20))
// The field is computed again only while the tick's balance (the bank included) is above
// DYN_RESERVE instructions, and only as far as DYN_SLACK ticks beyond the carrier's own
// distance: a field over a whole large map costs tens of millions of instructions.
DYN_RESERVE :: i64(#config(H_DYN_RESERVE, 300_000_000))
DYN_SLACK :: f32(#config(H_DYN_SLACK, 240))

dyn_field :: proc(n: ^Nav, g: ^game.Game, team: res.Team, grid: ^Grid, goal: Vec2, here: f32) -> ^Field {
	k := team_index(team)
	f := &n.dyn[k]
	if f.dist == nil do return nil
	tick := g.world.tick
	d := f.goal - goal
	same := f.valid && f.grid == grid && d.x * d.x + d.y * d.y < 16 * 16
	if same && tick - n.dyn_tick[k] < DYN_EVERY do return f
	if lib.instructions_left() < DYN_RESERVE do return f if same else nil
	cell := goal_cell(grid, goal)
	if cell < 0 do return nil
	f.grid, f.goal, f.cell = grid, goal, cell
	n.dyn_tick[k] = tick
	// the danger: a disc around each living enemy
	pen := n.dyn_pen
	px := DYN_PX
	R := int(px / CELL) + 1
	Box :: struct { i0, j0, i1, j1: int }
	boxes: [game.MAX_PLAYERS]Box
	nb := 0
	for &e in g.world.soldiers {
		if !e.active || e.team == team || e.vitals.dead do continue
		p := e.body.pos + TORSO
		ci, cj := cell_of(grid.origin, p)
		b := Box{max(ci - R, 0), max(cj - R, 0), min(ci + R, grid.nx - 1), min(cj + R, grid.ny - 1)}
		if b.i0 > b.i1 || b.j0 > b.j1 do continue
		for j in b.j0 ..= b.j1 {
			for i in b.i0 ..= b.i1 {
				c := cell_centre(grid.origin, i, j)
				dd := (c.x - p.x) * (c.x - p.x) + (c.y - p.y) * (c.y - p.y)
				if dd >= DYN_PX * DYN_PX do continue
				x := f32(DYN_DANGER) * (1 - math.sqrt(dd) / DYN_PX)
				idx := j * grid.nx + i
				pen[idx] = u16(min(f32(pen[idx]) + x + 0.5, 200))
			}
		}
		boxes[nb] = b
		nb += 1
	}
	field_compute_pen(n.fields, f, pen, u32((here + DYN_SLACK) * COST_SCALE))
	f.valid = true
	for b in boxes[:nb] {
		for j in b.j0 ..= b.j1 do for i in b.i0 ..= b.i1 do pen[j * grid.nx + i] = 0
	}
	return f
}
