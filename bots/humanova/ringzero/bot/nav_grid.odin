package bot

// The navigation grid: the map's free space in 8 px cells, built once a round from the
// polygons, and the moves a soldier can make between neighbouring cells with what each
// costs in ticks. The cells are of the soldier's "torso" point, body.pos + TORSO: a cell
// is free when that point is outside everything the soldier collides with.
//
// One grid per variant: the team (team-coloured player polygons differ) and whether the
// soldier holds something (Only_Flaggers / Not_Flaggers / Hurts_Flaggers). Variants that
// would be identical on a map share one grid.

import "core:math"

import res "sr:core/resources"
import "sr:core/utils"

CELL :: 8
TORSO :: Vec2{0, -6} // the grid's point, relative to body.pos

// cell flags
C_SOLID    :: u8(1)
C_DEADLY   :: u8(2)  // within reach of a deadly polygon: never enter
C_HURT     :: u8(4)  // within reach of a hurting polygon: dear
C_GROUND   :: u8(8)  // a floor right below: the soldier can stand (and refuel) here
C_NOFLOOR  :: u8(16) // nothing to land on below, down to the map's edge
C_EDGE     :: u8(32) // too near the map's edge
C_TIGHT    :: u8(64) // free but too narrow for a soldier (counted solid too)

// The eight directions, y down: E SE S SW W NW N NE.
DIR_DX :: [8]int{1, 1, 0, -1, -1, -1, 0, 1}
DIR_DY :: [8]int{0, 1, 1, 1, 0, -1, -1, -1}

// Costs are in eighths of a tick (Field values too).
COST_SCALE :: 8.0

Grid :: struct {
	nx, ny:     int,
	origin:     Vec2, // the corner of cell (0, 0)
	bound:      f32,  // soldier_out_of_bounds beyond |x| or |y| > bound
	team:       res.Team,
	carry:      bool,
	flags:      []u8,
	ground:     []u16,   // px from the cell's centre down to the floor (0xFFFF none)
	cost:       [][8]u8, // the cost of leaving the cell in each direction, 0 = no move
	jet_height: f32,     // the highest climb the field allows above a floor
	speeds:     Speeds,
}

Grid_Set :: struct {
	grids:   [4]^Grid, // [team_index * 2 + carry]
	owned:   [4]bool,
	nx, ny:  int,
	origin:  Vec2,
	bound:   f32,
	poly_lo: []Vec2, // each polygon's bounding box
	poly_hi: []Vec2,
}

team_index :: proc(team: res.Team) -> int {
	return 1 if team == .Bravo else 0
}

// Whether a soldier of `team`, holding something or not, is stopped by this type
// (soldier_collides_with, with the background polygons passable).
type_solid :: proc(type: res.Polygon_Type, team: res.Team, carry: bool) -> bool {
	#partial switch type {
	case .Only_Flaggers:                         return carry
	case .Not_Flaggers:                          return !carry
	case .Doesnt, .Only_Bullets:                 return false
	case .Background, .Background_Transition:    return false
	}
	return res.object_collides(type, team)
}

type_deadly :: proc(type: res.Polygon_Type) -> bool {
	#partial switch type {
	case .Deadly, .Bloody_Deadly, .Explodes: return true
	}
	return false
}

type_hurts :: proc(type: res.Polygon_Type, carry: bool) -> bool {
	#partial switch type {
	case .Hurts, .Lava:      return true
	case .Hurts_Flaggers:    return carry
	}
	return false
}

grid_index :: proc(gs: ^Grid_Set, i, j: int) -> int {
	return j * gs.nx + i
}

cell_of :: proc(origin: Vec2, p: Vec2) -> (i, j: int) {
	return int(math.floor((p.x - origin.x) / CELL)), int(math.floor((p.y - origin.y) / CELL))
}

cell_centre :: proc(origin: Vec2, i, j: int) -> Vec2 {
	return origin + {(f32(i) + 0.5) * CELL, (f32(j) + 0.5) * CELL}
}

grid_set_build :: proc(gs: ^Grid_Set, m: ^res.Poly_Map, speeds: Speeds) {
	gs.bound = f32(m.sector_reach * m.sector_size - 50)
	n := int(math.ceil(2 * gs.bound / CELL))
	gs.nx, gs.ny = n, n
	gs.origin = {-gs.bound, -gs.bound}
	gs.poly_lo = make([]Vec2, len(m.polygons))
	gs.poly_hi = make([]Vec2, len(m.polygons))
	has_team, has_carry := false, false
	for &p, k in m.polygons {
		v := p.vertices
		gs.poly_lo[k] = {min(v[0].x, v[1].x, v[2].x), min(v[0].y, v[1].y, v[2].y)}
		gs.poly_hi[k] = {max(v[0].x, v[1].x, v[2].x), max(v[0].y, v[1].y, v[2].y)}
		#partial switch p.type {
		case .Red_Player, .Blue_Player, .Yellow_Player, .Green_Player: has_team = true
		case .Only_Flaggers, .Not_Flaggers, .Hurts_Flaggers:           has_carry = true
		}
	}
	for t in 0 ..< 2 {
		for c in 0 ..< 2 {
			k := t * 2 + c
			src := -1
			if t == 1 && !has_team do src = c
			if c == 1 && !has_carry && CARRY_DANGER <= 0 do src = t * 2
			if t == 1 && c == 1 && CARRY_DANGER > 0 do src = -1 // each team runs from the other's spawns
			if src >= 0 {
				gs.grids[k] = gs.grids[src]
				continue
			}
			gs.grids[k] = new(Grid)
			gs.owned[k] = true
			gs.grids[k].speeds = speeds
			grid_build(gs, gs.grids[k], m, .Bravo if t == 1 else .Alpha, c == 1)
		}
	}
}

grid_set_destroy :: proc(gs: ^Grid_Set) {
	for k in 0 ..< 4 {
		if !gs.owned[k] do continue
		g := gs.grids[k]
		delete(g.flags)
		delete(g.ground)
		delete(g.cost)
		free(g)
	}
	delete(gs.poly_lo)
	delete(gs.poly_hi)
	gs^ = {}
}

grid_of :: proc(gs: ^Grid_Set, team: res.Team, carry: bool) -> ^Grid {
	return gs.grids[team_index(team) * 2 + (1 if carry else 0)]
}

// Whether segment a-b meets anything solid for this grid's soldier (or a is inside).
seg_blocked :: proc(gs: ^Grid_Set, g: ^Grid, m: ^res.Poly_Map, a, b: Vec2) -> bool {
	lo := Vec2{min(a.x, b.x), min(a.y, b.y)}
	hi := Vec2{max(a.x, b.x), max(a.y, b.y)}
	size := f32(m.sector_size)
	x0, x1 := utils.round_half_even(lo.x / size), utils.round_half_even(hi.x / size)
	y0, y1 := utils.round_half_even(lo.y / size), utils.round_half_even(hi.y / size)
	for sx in x0 ..= x1 {
		for sy in y0 ..= y1 {
			for index in res.sector_polygons(m, sx, sy) {
				k := int(index)
				if gs.poly_hi[k].x < lo.x || gs.poly_lo[k].x > hi.x || gs.poly_hi[k].y < lo.y || gs.poly_lo[k].y > hi.y do continue
				p := &m.polygons[k]
				if !type_solid(p.type, g.team, g.carry) do continue
				if res.point_in_polygon(a, p) || res.point_in_polygon(b, p) do return true
				if _, crosses := res.segment_crosses_polygon(a, b, p); crosses do return true
			}
		}
	}
	return false
}

// The squared distance from p to triangle v.
point_tri_dist2 :: proc(p: Vec2, v: [3]Vec2, poly: ^res.Polygon) -> f32 {
	if res.point_in_polygon(p, poly) do return 0
	best := f32(1e18)
	for k in 0 ..< 3 {
		a, b := v[k], v[(k + 1) % 3]
		d := b - a
		u := clamp(((p.x - a.x) * d.x + (p.y - a.y) * d.y) / max(d.x * d.x + d.y * d.y, 1e-9), 0, 1)
		q := a + d * u - p
		best = min(best, q.x * q.x + q.y * q.y)
	}
	return best
}

DEADLY_MARGIN :: 13.0 // torso within this of a deadly polygon: a foot or the head may touch
HURT_MARGIN :: 12.0
EDGE_MARGIN :: 40.0

grid_build :: proc(gs: ^Grid_Set, g: ^Grid, m: ^res.Poly_Map, team: res.Team, carry: bool) {
	g.nx, g.ny, g.origin, g.bound = gs.nx, gs.ny, gs.origin, gs.bound
	g.team, g.carry = team, carry
	n := g.nx * g.ny
	g.flags = make([]u8, n)
	g.ground = make([]u16, n)
	g.cost = make([][8]u8, n)
	g.jet_height = clamp(f32(m.jet_fuel) * 2.6, 150, 1400)

	// solid cells, by rasterizing each polygon over the cell centres in its box
	for &p, k in m.polygons {
		solid := type_solid(p.type, team, carry)
		deadly := type_deadly(p.type)
		hurts := type_hurts(p.type, carry)
		if !solid && !deadly && !hurts do continue
		margin: f32 = 0
		if deadly do margin = DEADLY_MARGIN
		else if hurts do margin = HURT_MARGIN
		lo, hi := gs.poly_lo[k] - margin, gs.poly_hi[k] + margin
		i0, j0 := cell_of(g.origin, lo)
		i1, j1 := cell_of(g.origin, hi)
		i0, j0 = max(i0, 0), max(j0, 0)
		i1, j1 = min(i1, g.nx - 1), min(j1, g.ny - 1)
		for j in j0 ..= j1 {
			for i in i0 ..= i1 {
				c := cell_centre(g.origin, i, j)
				idx := j * g.nx + i
				if solid && res.point_in_polygon(c, &p) do g.flags[idx] |= C_SOLID
				if margin > 0 {
					if point_tri_dist2(c, p.vertices, &p) <= margin * margin {
						g.flags[idx] |= C_DEADLY if deadly else C_HURT
					}
				}
			}
		}
	}
	// room for a soldier: a free cell in a gap too thin for its body is solid to it
	// (14 px from head to feet, 7 px across; the torso may be anywhere in the cell)
	for j in 0 ..< g.ny {
		for i in 0 ..< g.nx {
			idx := j * g.nx + i
			if g.flags[idx] & C_SOLID != 0 do continue
			c := cell_centre(g.origin, i, j)
			fits_v := !seg_blocked(gs, g, m, c - {0, 6}, c + {0, 6}) || !seg_blocked(gs, g, m, c - {0, 10}, c + {0, 2}) || !seg_blocked(gs, g, m, c - {0, 2}, c + {0, 10})
			fits_h := fits_v && (!seg_blocked(gs, g, m, c - {3, 0}, c + {3, 0}) || !seg_blocked(gs, g, m, c - {7, 0}, c - {1, 0}) || !seg_blocked(gs, g, m, c + {1, 0}, c + {7, 0}))
			if !fits_v || !fits_h do g.flags[idx] |= C_SOLID | C_TIGHT
		}
	}
	// the map's edge
	for j in 0 ..< g.ny {
		for i in 0 ..< g.nx {
			c := cell_centre(g.origin, i, j) - TORSO
			if abs(c.x) > g.bound - EDGE_MARGIN || abs(c.y) > g.bound - EDGE_MARGIN do g.flags[j * g.nx + i] |= C_EDGE
		}
	}
	// floors: a free cell whose centre has a floor within FLOOR_REACH below
	FLOOR_REACH :: 10.0 // torso is 7 above the floor when standing
	for j in 0 ..< g.ny {
		for i in 0 ..< g.nx {
			idx := j * g.nx + i
			if g.flags[idx] & C_SOLID != 0 do continue
			below_solid := j + 1 < g.ny && g.flags[idx + g.nx] & C_SOLID != 0
			c := cell_centre(g.origin, i, j)
			if below_solid || seg_blocked(gs, g, m, c, c + {0, FLOOR_REACH}) {
				// standing there must not be deadly
				if g.flags[idx] & (C_DEADLY | C_HURT) == 0 do g.flags[idx] |= C_GROUND
			}
		}
	}
	// distance down to a floor (a GROUND cell: not a deadly or hurting one), per column
	// from the bottom
	for i in 0 ..< g.nx {
		d := u32(0xFFFF)
		for j := g.ny - 1; j >= 0; j -= 1 {
			idx := j * g.nx + i
			f := g.flags[idx]
			if f & C_SOLID != 0 {
				d = 0xFFFF // nothing yet: a free cell right above becomes GROUND or not
				continue
			}
			if f & C_GROUND != 0 {
				d = 0
			} else if d != 0xFFFF {
				d += CELL
				if d > 0xFFF0 do d = 0xFFFF
			}
			g.ground[idx] = u16(d)
			if d == 0xFFFF do g.flags[idx] |= C_NOFLOOR
			else do g.flags[idx] &= ~C_NOFLOOR
		}
	}

	// the moves
	dxs, dys := DIR_DX, DIR_DY
	for j in 0 ..< g.ny {
		for i in 0 ..< g.nx {
			idx := j * g.nx + i
			f := g.flags[idx]
			if f & C_SOLID != 0 do continue
			a := cell_centre(g.origin, i, j)
			for k in 0 ..< 8 {
				ni, nj := i + dxs[k], j + dys[k]
				if ni < 0 || nj < 0 || ni >= g.nx || nj >= g.ny do continue
				nidx := nj * g.nx + ni
				nf := g.flags[nidx]
				if nf & (C_SOLID | C_DEADLY | C_EDGE) != 0 do continue
				// symmetric blocking: test each pair once (k < 4) and mirror
				blocked := false
				if k < 4 {
					blocked = seg_blocked(gs, g, m, a, cell_centre(g.origin, ni, nj))
				} else {
					// the reverse move was tested from the neighbour (k-4); 255 marks blocked
					back := g.cost[nidx][k - 4]
					blocked = back == 255
					if back == 0 {
						// the neighbour could not leave toward us for another reason (we are
						// deadly or edge): test the segment
						blocked = seg_blocked(gs, g, m, a, cell_centre(g.origin, ni, nj))
					}
				}
				if blocked {
					g.cost[idx][k] = 255
					continue
				}
				g.cost[idx][k] = move_cost(g, idx, nidx, dxs[k], dys[k])
			}
		}
	}
	// 255 meant "blocked" while building: make it 0
	for idx in 0 ..< n {
		for k in 0 ..< 8 do if g.cost[idx][k] == 255 do g.cost[idx][k] = 0
	}
	if carry && CARRY_DANGER > 0 do carry_danger(g, m, team)
}

// The carrier's grid, dearer near the enemy's respawn points: most carriers die to soldiers
// just respawned there (notes/strategy.md), so a way home that keeps away from them is worth
// some ticks. A move out of a cell within CARRY_DANGER_PX of an enemy spawn costs up to
// 1 + CARRY_DANGER times as much, the more the nearer.
CARRY_DANGER :: f32(#config(H_CARRY_DANGER, 2.0))
CARRY_DANGER_PX :: f32(#config(H_CARRY_DANGER_PX, 400))

carry_danger :: proc(g: ^Grid, m: ^res.Poly_Map, team: res.Team) {
	enemy := res.Spawn_Kind.Bravo if team == .Alpha else res.Spawn_Kind.Alpha
	buf: [64]Vec2
	ns := 0
	for sp in m.spawnpoints do if sp.active && sp.kind == enemy && ns < len(buf) {
		buf[ns] = sp.pos
		ns += 1
	}
	if ns == 0 do return
	spawns := buf[:ns]
	r2 := CARRY_DANGER_PX * CARRY_DANGER_PX
	for j in 0 ..< g.ny {
		for i in 0 ..< g.nx {
			idx := j * g.nx + i
			if g.flags[idx] & C_SOLID != 0 do continue
			c := cell_centre(g.origin, i, j) - TORSO
			best := r2
			for p in spawns {
				d := (c.x - p.x) * (c.x - p.x) + (c.y - p.y) * (c.y - p.y)
				if d < best do best = d
			}
			if best >= r2 do continue
			f := 1 + CARRY_DANGER * (1 - math.sqrt(best) / CARRY_DANGER_PX)
			for k in 0 ..< 8 {
				c0 := g.cost[idx][k]
				if c0 == 0 do continue
				g.cost[idx][k] = u8(clamp(f32(c0) * f + 0.5, 1, 254))
			}
		}
	}
}

// Speeds the field assumes, px a tick.
V_FLAT :: 5.0   // along a floor or level in the air (hops, backflips: 5-6.5)

Speeds :: struct {
	flat:  f32, // along a floor or level in the air (hops, backflips: 5-6.5)
	down:  f32, // falling
	up:    f32, // jet climb
	slope: f32, // walking up a slope
	air:   f32, // level flight costs this much more than along a floor (fuel)
}

DEFAULT_SPEEDS :: Speeds{flat = 4, down = 6, up = 3, slope = 3.5, air = 1.4}

// The cost of the move from cell idx to its neighbour nidx, offset (dx, dy) in cells, in
// eighths of a tick; 0 = impossible.
move_cost :: proc(g: ^Grid, idx, nidx: int, dx, dy: int) -> u8 {
	f, nf := g.flags[idx], g.flags[nidx]
	length := f32(CELL) * (1.41421356 if dx != 0 && dy != 0 else 1)
	t: f32
	sp := &g.speeds
	switch {
	case dy == 0:
		t = length / sp.flat
		if f & C_GROUND == 0 && nf & C_GROUND == 0 do t *= sp.air // flying level costs fuel
	case dy > 0:
		t = length / (sp.down if dx == 0 else sp.flat)
	case:
		// up: a jet climb, possible only within reach of a floor below
		h := f32(g.ground[nidx])
		if g.ground[nidx] == 0xFFFF || h > g.jet_height do return 0
		if dx != 0 && f & C_GROUND != 0 && nf & C_GROUND != 0 {
			t = length / sp.slope
		} else {
			t = length / sp.up
		}
		// the higher above the floor, the dearer (fuel runs short)
		t *= 1 + 0.5 * h / g.jet_height
	}
	if nf & C_HURT != 0 do t *= 6
	if nf & C_NOFLOOR != 0 do t *= 1.5
	c := t * COST_SCALE
	return u8(clamp(c + 0.5, 1, 254))
}
