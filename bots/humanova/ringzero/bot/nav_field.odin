package bot

// Travel-time fields: for a goal, the estimated ticks from every cell of a grid to it, by
// a Dijkstra run backwards from the goal over the grid's moves (Dial's buckets: the costs
// are small integers). Fields are cached by grid and goal cell, least recently used out.

import "core:math"

import "sr:core/game"
import res "sr:core/resources"

FIELD_INF :: u16(0xFFFF)
FLOOR_REFUEL_PX :: 4 // a floor cell walked refuels about this much climb (1.6 ticks at 1 a tick, 2.8 px a unit)
CLIMB_PX_PER_FUEL :: 2.8
FIELD_CACHE :: 12
GOAL_REACH :: 14.0 // cells whose centre is this near the goal's point start at 0

Field :: struct {
	grid:   ^Grid,
	goal:   Vec2, // the goal as asked (a world point: a soldier's body.pos or a flag's foot)
	cell:   int,  // the goal's cell
	dist:   []u16,
	climb:  []u16, // px of jet climb the way from each cell needs before a floor refuels it
	used:   u64,  // the last use, for eviction
	valid:  bool,
}

Field_Cache :: struct {
	fields:  [FIELD_CACHE]Field,
	clock:   u64,
	buckets: [256][dynamic]i32,
	computed: int, // how many fields were computed (statistics)
	meter:    ^Meter, // the team's compute (bot.odin)
	seen:     []u32, // nearest_reachable's marks
	seen_mark: u32,
}

field_cache_init :: proc(fc: ^Field_Cache, n: int) {
	for &f in fc.fields {
		f.dist = make([]u16, n)
		f.climb = make([]u16, n)
		f.valid = false
	}
	for &b in fc.buckets do b = make([dynamic]i32, 0, 256)
}

field_cache_destroy :: proc(fc: ^Field_Cache) {
	for &f in fc.fields {
		delete(f.dist)
		delete(f.climb)
	}
	for &b in fc.buckets do delete(b)
	delete(fc.seen)
	fc^ = {}
}

// The goal's point in the grid: a soldier standing on it has its torso this much above.
goal_point :: proc(goal: Vec2) -> Vec2 {
	return goal + TORSO
}

// The free cell nearest the goal's point (within a few cells), -1 if none.
goal_cell :: proc(g: ^Grid, goal: Vec2) -> int {
	p := goal_point(goal)
	ci, cj := cell_of(g.origin, p)
	best, best_d := -1, f32(1e18)
	for dj in -3 ..= 3 {
		for di in -3 ..= 3 {
			i, j := ci + di, cj + dj
			if i < 0 || j < 0 || i >= g.nx || j >= g.ny do continue
			idx := j * g.nx + i
			if g.flags[idx] & (C_SOLID | C_DEADLY) != 0 do continue
			c := cell_centre(g.origin, i, j)
			d := (c.x - p.x) * (c.x - p.x) + (c.y - p.y) * (c.y - p.y)
			if d < best_d do best, best_d = idx, d
		}
	}
	return best
}

// The field toward `goal` on grid g: a cached one for the same goal cell, or a new one.
// `near`: a cached field whose goal is within this many px of `goal` will do.
field_get :: proc(fc: ^Field_Cache, g: ^Grid, goal: Vec2, near: f32 = 0) -> ^Field {
	if f := field_find(fc, g, goal, near); f != nil do return f
	cell := goal_cell(g, goal)
	if cell < 0 do return nil
	slot := -1
	for &h, k in fc.fields do if !h.valid {slot = k; break}
	if slot < 0 {
		slot = 0
		for &h, k in fc.fields do if h.used < fc.fields[slot].used do slot = k
	}
	f := &fc.fields[slot]
	f.grid, f.goal, f.cell, f.used, f.valid = g, goal, cell, fc.clock, true
	field_compute(fc, f)
	fc.computed += 1
	return f
}

// A cached field for this goal (its cell, or a goal within `near` px), nil if none.
field_find :: proc(fc: ^Field_Cache, g: ^Grid, goal: Vec2, near: f32 = 0) -> ^Field {
	fc.clock += 1
	ci, cj := cell_of(g.origin, goal_point(goal))
	nearest: ^Field
	nearest_d := near * near
	for &f in fc.fields {
		if !f.valid || f.grid != g do continue
		fi, fj := cell_of(g.origin, goal_point(f.goal))
		if fi == ci && fj == cj {
			f.used = fc.clock
			return &f
		}
		if near > 0 {
			d := f.goal - goal
			dd := d.x * d.x + d.y * d.y
			if dd <= nearest_d {
				nearest_d = dd
				nearest = &f
			}
		}
	}
	if nearest != nil do nearest.used = fc.clock
	return nearest
}

field_compute :: proc(fc: ^Field_Cache, f: ^Field) {
	g := f.grid
	dist := f.dist
	climb := f.climb
	flags := g.flags
	for &d in dist do d = FIELD_INF
	for &b in fc.buckets do clear(&b)
	nx := g.nx
	p := goal_point(f.goal)
	// the seeds: the goal cell, and free cells around it whose centre is in reach
	gi, gj := f.cell % nx, f.cell / nx
	pending := 0
	for dj in -2 ..= 2 {
		for di in -2 ..= 2 {
			i, j := gi + di, gj + dj
			if i < 0 || j < 0 || i >= g.nx || j >= g.ny do continue
			idx := j * nx + i
			if g.flags[idx] & (C_SOLID | C_DEADLY) != 0 do continue
			c := cell_centre(g.origin, i, j)
			d := math.sqrt((c.x - p.x) * (c.x - p.x) + (c.y - p.y) * (c.y - p.y))
			if idx != f.cell && d > GOAL_REACH do continue
			v := u16(d / V_FLAT * COST_SCALE * 0.5) if idx != f.cell else 0
			if v < dist[idx] {
				dist[idx] = v
				climb[idx] = 0
				append(&fc.buckets[v & 255], i32(idx))
				pending += 1
			}
		}
	}
	// neighbour offsets in the flat array
	dxs, dys := DIR_DX, DIR_DY
	offs: [8]int
	for k in 0 ..< 8 do offs[k] = dys[k] * nx + dxs[k]
	cur := u32(0)
	for pending > 0 {
		b := &fc.buckets[cur & 255]
		for len(b) > 0 {
			v := int(pop(b))
			pending -= 1
			if u32(dist[v]) != cur do continue
			if fc.meter != nil do fc.meter.field_cells += 1
			// every u with a move u -> v: u = v - offs[k], the move's direction k from u
			vi := v % nx
			for k in 0 ..< 8 {
				ui := vi - dxs[k]
				if ui < 0 || ui >= nx do continue
				u := v - offs[k]
				if u < 0 || u >= len(dist) do continue
				c := g.cost[u][k]
				if c == 0 do continue
				nd := cur + u32(c)
				if nd >= u32(FIELD_INF) do continue
				if nd < u32(dist[u]) {
					dist[u] = u16(nd)
					// the climb ahead: an up move in the air adds a cell, a step along a
					// floor gives back what it refuels
					cl := u32(climb[v])
					on_floor := flags[u] & C_GROUND != 0 && flags[v] & C_GROUND != 0
					if dys[k] < 0 && !on_floor {
						cl += CELL
					} else if on_floor {
						cl = cl - FLOOR_REFUEL_PX if cl > FLOOR_REFUEL_PX else 0
					}
					climb[u] = u16(min(cl, 0xFFFF))
					append(&fc.buckets[nd & 255], i32(u))
					pending += 1
				}
			}
		}
		cur += 1
	}
}

// field_compute with a cost for leaving each cell (pen, eighths of a tick): nav_dyn.odin
field_compute_pen :: proc(fc: ^Field_Cache, f: ^Field, pen: []u16, stop_at: u32) {
	g := f.grid
	dist := f.dist
	climb := f.climb
	flags := g.flags
	for &d in dist do d = FIELD_INF
	for &b in fc.buckets do clear(&b)
	nx := g.nx
	p := goal_point(f.goal)
	// the seeds: the goal cell, and free cells around it whose centre is in reach
	gi, gj := f.cell % nx, f.cell / nx
	pending := 0
	for dj in -2 ..= 2 {
		for di in -2 ..= 2 {
			i, j := gi + di, gj + dj
			if i < 0 || j < 0 || i >= g.nx || j >= g.ny do continue
			idx := j * nx + i
			if g.flags[idx] & (C_SOLID | C_DEADLY) != 0 do continue
			c := cell_centre(g.origin, i, j)
			d := math.sqrt((c.x - p.x) * (c.x - p.x) + (c.y - p.y) * (c.y - p.y))
			if idx != f.cell && d > GOAL_REACH do continue
			v := u16(d / V_FLAT * COST_SCALE * 0.5) if idx != f.cell else 0
			if v < dist[idx] {
				dist[idx] = v
				climb[idx] = 0
				append(&fc.buckets[v & 255], i32(idx))
				pending += 1
			}
		}
	}
	// neighbour offsets in the flat array
	dxs, dys := DIR_DX, DIR_DY
	offs: [8]int
	for k in 0 ..< 8 do offs[k] = dys[k] * nx + dxs[k]
	cur := u32(0)
	for pending > 0 {
		if cur > stop_at {
			for &b in fc.buckets do clear(&b)
			break
		}
		b := &fc.buckets[cur & 255]
		for len(b) > 0 {
			v := int(pop(b))
			pending -= 1
			if u32(dist[v]) != cur do continue
			if fc.meter != nil do fc.meter.field_cells += 1
			// every u with a move u -> v: u = v - offs[k], the move's direction k from u
			vi := v % nx
			for k in 0 ..< 8 {
				ui := vi - dxs[k]
				if ui < 0 || ui >= nx do continue
				u := v - offs[k]
				if u < 0 || u >= len(dist) do continue
				c := g.cost[u][k]
				if c == 0 do continue
				nd := cur + min(u32(c) + u32(pen[u]), 255)
				if nd >= u32(FIELD_INF) do continue
				if nd < u32(dist[u]) {
					dist[u] = u16(nd)
					// the climb ahead: an up move in the air adds a cell, a step along a
					// floor gives back what it refuels
					cl := u32(climb[v])
					on_floor := flags[u] & C_GROUND != 0 && flags[v] & C_GROUND != 0
					if dys[k] < 0 && !on_floor {
						cl += CELL
					} else if on_floor {
						cl = cl - FLOOR_REFUEL_PX if cl > FLOOR_REFUEL_PX else 0
					}
					climb[u] = u16(min(cl, 0xFFFF))
					append(&fc.buckets[nd & 255], i32(u))
					pending += 1
				}
			}
		}
		cur += 1
	}
}

// The field's value at a soldier's position (body.pos), in ticks; INF_TICKS where unknown.
INF_TICKS :: f32(1e5)

field_at :: proc(f: ^Field, pos: Vec2) -> f32 {
	g := f.grid
	p := pos + TORSO
	// bilinear over the four nearest cell centres, unknown corners left out
	fx := (p.x - g.origin.x) / CELL - 0.5
	fy := (p.y - g.origin.y) / CELL - 0.5
	i0 := int(math.floor(fx))
	j0 := int(math.floor(fy))
	tx := fx - f32(i0)
	ty := fy - f32(j0)
	sum, wsum: f32
	for dj in 0 ..< 2 {
		for di in 0 ..< 2 {
			i, j := i0 + di, j0 + dj
			if i < 0 || j < 0 || i >= g.nx || j >= g.ny do continue
			d := f.dist[j * g.nx + i]
			if d == FIELD_INF do continue
			w := (tx if di == 1 else 1 - tx) * (ty if dj == 1 else 1 - ty) + 1e-4
			sum += w * f32(d)
			wsum += w
		}
	}
	if wsum == 0 {
		// nothing around: the nearest known cell within two, plus the way to it
		best := INF_TICKS
		ci, cj := int(math.floor(fx + 0.5)), int(math.floor(fy + 0.5))
		for dj in -2 ..= 2 {
			for di in -2 ..= 2 {
				i, j := ci + di, cj + dj
				if i < 0 || j < 0 || i >= g.nx || j >= g.ny do continue
				d := f.dist[j * g.nx + i]
				if d == FIELD_INF do continue
				v := f32(d) / COST_SCALE + f32(abs(di) + abs(dj)) * 4
				best = min(best, v)
			}
		}
		return best
	}
	return sum / wsum / COST_SCALE
}

_ :: game
_ :: res

// The cell nearest `goal` (straight line) that a soldier at `from` can get to by the
// grid's moves: where to go when the goal itself cannot be reached. -1 if none.
nearest_reachable :: proc(fc: ^Field_Cache, g: ^Grid, from: Vec2, goal: Vec2) -> int {
	nx := g.nx
	fi, fj := cell_of(g.origin, from + TORSO)
	if fi < 0 || fj < 0 || fi >= nx || fj >= g.ny do return -1
	start := fj * nx + fi
	if g.flags[start] & C_SOLID != 0 {
		// standing in a solid cell (a slope's corner): the nearest free neighbour
		start = -1
		for k in 0 ..< 8 {
			dxs, dys := DIR_DX, DIR_DY
			i, j := fi + dxs[k], fj + dys[k]
			if i < 0 || j < 0 || i >= nx || j >= g.ny do continue
			if g.flags[j * nx + i] & C_SOLID == 0 {start = j * nx + i; break}
		}
		if start < 0 do return -1
	}
	// a breadth-first search over the moves, in the scratch of the buckets
	seen := &fc.seen
	if len(seen) != len(g.flags) {
		delete(seen^)
		seen^ = make([]u32, len(g.flags))
	}
	fc.seen_mark += 1
	mark := fc.seen_mark
	queue := &fc.buckets[0]
	clear(queue)
	append(queue, i32(start))
	seen[start] = mark
	dxs, dys := DIR_DX, DIR_DY
	best, best_d := -1, f32(1e18)
	for head := 0; head < len(queue); head += 1 {
		u := int(queue[head])
		if fc.meter != nil do fc.meter.field_cells += 1
		ui, uj := u % nx, u / nx
		c := cell_centre(g.origin, ui, uj) - TORSO
		d := (c.x - goal.x) * (c.x - goal.x) + (c.y - goal.y) * (c.y - goal.y)
		if d < best_d do best, best_d = u, d
		for k in 0 ..< 8 {
			if g.cost[u][k] == 0 do continue
			vi, vj := ui + dxs[k], uj + dys[k]
			if vi < 0 || vj < 0 || vi >= nx || vj >= g.ny do continue
			v := vj * nx + vi
			if seen[v] == mark do continue
			seen[v] = mark
			append(queue, i32(v))
		}
	}
	clear(queue)
	return best
}

// The jet climb (px) the way from pos needs before a floor refuels the soldier.
field_climb_at :: proc(f: ^Field, pos: Vec2) -> f32 {
	g := f.grid
	i, j := cell_of(g.origin, pos + TORSO)
	if i < 0 || j < 0 || i >= g.nx || j >= g.ny do return 0
	idx := j * g.nx + i
	if f.dist[idx] == FIELD_INF {
		// a solid cell (standing on a slope's corner): the one above
		if j > 0 && f.dist[idx - g.nx] != FIELD_INF do return f32(f.climb[idx - g.nx])
		return 0
	}
	return f32(f.climb[idx])
}
