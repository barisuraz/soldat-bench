package bot

import "core:math"
import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"
import lib "sdk:lib"

NAV_PLAN_MAX_LEN :: 112
NAV_MAX_CKPTS :: 14

@(private = "file")
NAV_MAX_CELLS :: 160_000

@(private = "file")
NO_FLOOR :: u16(60000)

@(private = "file")
Nav_Cell_Flag :: enum u16 {
	Pass_Normal,
	Pass_Flagger,
	Grounded_Normal,
	Grounded_Flagger,
	Hazard_Lava,
	Hazard_Lava_Flag,
	Deadly_Cell,
	Edge_Cell,
	Cover_Near,
}

@(private = "file")
Nav_Cell_Flags :: bit_set[Nav_Cell_Flag; u16]

@(private = "file")
Nav_Heap_Node :: struct {
	cell: i32,
	cost: f32,
}

@(private = "file")
Nav_Dyn_Cache :: struct {
	valid:         bool,
	goal_pos:      Vec2,
	carrying_flag: bool,
	last_tick:     u32,
}

Soldier_Plan :: struct {
	btns:        [NAV_PLAN_MAX_LEN]game.Buttons,
	aims:        [NAV_PLAN_MAX_LEN]Vec2,
	aim_locks:   [NAV_PLAN_MAX_LEN]bool,
	aim_stricts: [NAV_PLAN_MAX_LEN]bool,
	exp_pos:     [NAV_PLAN_MAX_LEN]Vec2,
	tick0_pos:   Vec2,
	tick0_vel:   Vec2,
	len:         i32,
	age:         i32,
	goal_pos:    Vec2,
	field_idx:   i32,
	life:        u8,
	last_pos:    Vec2,
	stuck_ticks: i32,
}

Nav_Ckpt_Meta :: struct {
	hazard_cost:  f32,
	touched_goal: bool,
	touch_tick:   i32,
}

Nav_State :: struct {
	metrics:       Map_Metrics,
	dyn_req:       [NAV_DYN_FIELDS]Dyn_Field_Req,
	sim:           lib.Sim,
	fast_map:      Fast_Map,

	// Grid geometry
	initialized:   bool,
	min_x:         f32,
	min_y:         f32,
	cell_size:     f32,
	inv_cell:      f32,
	cols:          i32,
	rows:          i32,
	max_climb:     f32,

	// Heap-allocated tables (allocated once per round in nav_new_round)
	flags:         []Nav_Cell_Flags,
	height_normal: []u16,
	height_flag:   []u16,
	edges_normal:  [][8]u8,
	edges_flag:    [][8]u8,
	edges_shared:  bool,
	fields:        [NAV_TOTAL_FIELDS][]f32,
	climbs:        [NAV_TOTAL_FIELDS][]u16,
	field_valid:   [NAV_TOTAL_FIELDS]bool,
	field_goals:   [NAV_TOTAL_FIELDS]Vec2,

	// Reusable Dijkstra binary min-heap (zero per-tick allocations)
	heap:          []Nav_Heap_Node,
	heap_len:      i32,

	// Dynamic field cache metadata
	dyn_cache:     [NAV_DYN_FIELDS]Nav_Dyn_Cache,

	// Persistent receding-horizon plans & heap-resident rollout scratch (keeps WASM stack tiny)
	plans:         [game.MAX_PLAYERS]Soldier_Plan,
	best_plan_buf: Soldier_Plan,
	cand_plan_buf: Soldier_Plan,
	best_snaps:      [NAV_MAX_CKPTS]lib.Sim_Snap,
	cand_snaps:      [NAV_MAX_CKPTS]lib.Sim_Snap,
	best_fast_snaps: [NAV_MAX_CKPTS]Fast_State,
	cand_fast_snaps: [NAV_MAX_CKPTS]Fast_State,
	best_ckpts:      [NAV_MAX_CKPTS]Nav_Ckpt_Meta,
	cand_ckpts:      [NAV_MAX_CKPTS]Nav_Ckpt_Meta,
}

nav_init :: proc(b: ^Bots) {
	lib.sim_init(&b.nav.sim)
	b.nav.initialized = false
}

@(private = "file")
nav_free_tables :: proc(n: ^Nav_State) {
	if n.flags != nil {
		delete(n.flags)
		n.flags = nil
	}
	if n.height_normal != nil {
		delete(n.height_normal)
		n.height_normal = nil
	}
	if n.height_flag != nil {
		delete(n.height_flag)
		n.height_flag = nil
	}
	if !n.edges_shared && n.edges_flag != nil {
		delete(n.edges_flag)
	}
	n.edges_flag = nil
	if n.edges_normal != nil {
		delete(n.edges_normal)
		n.edges_normal = nil
	}
	n.edges_shared = false

	for i in 0 ..< NAV_TOTAL_FIELDS {
		if n.fields[i] != nil {
			delete(n.fields[i])
			n.fields[i] = nil
		}
		if n.climbs[i] != nil {
			delete(n.climbs[i])
			n.climbs[i] = nil
		}
		n.field_valid[i] = false
	}
	if n.heap != nil {
		delete(n.heap)
		n.heap = nil
	}
	n.heap_len = 0
	n.initialized = false
	fast_map_free(&n.fast_map)
}

@(private = "file")
poly_blocks_soldier :: proc(ptype: res.Polygon_Type, team: res.Team, carrying_flag: bool) -> bool {
	#partial switch ptype {
	case .Doesnt, .Only_Bullets, .Background, .Background_Transition,
	     .Red_Bullets, .Blue_Bullets, .Yellow_Bullets, .Green_Bullets,
	     .Non_Flagger_Collides:
		return false
	case .Red_Player:
		return team == .Alpha
	case .Blue_Player:
		return team == .Bravo
	case .Yellow_Player:
		return team == .Charlie
	case .Green_Player:
		return team == .Delta
	case .Only_Flaggers:
		return carrying_flag
	case .Not_Flaggers:
		return !carrying_flag
	}
	return true
}

@(private = "file")
pt_seg_dist_sq :: proc(p, a, b: Vec2) -> f32 {
	ab := b - a
	len_sq := ab.x * ab.x + ab.y * ab.y
	if len_sq < 0.0001 {
		d := p - a
		return d.x * d.x + d.y * d.y
	}
	t := ((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / len_sq
	if t < 0.0 do t = 0.0
	if t > 1.0 do t = 1.0
	dx := p.x - (a.x + ab.x * t)
	dy := p.y - (a.y + ab.y * t)
	return dx * dx + dy * dy
}

@(private = "file")
point_tri_dist_sq :: proc(p: Vec2, poly: ^res.Polygon) -> f32 {
	if res.point_in_polygon(p, poly) do return 0.0
	v := poly.vertices
	d0 := pt_seg_dist_sq(p, v[0], v[1])
	d1 := pt_seg_dist_sq(p, v[1], v[2])
	d2 := pt_seg_dist_sq(p, v[2], v[0])
	return min(d0, min(d1, d2))
}

@(private = "file")
seg_blocked :: proc(
	pm: ^res.Poly_Map,
	poly_lo: []Vec2,
	poly_hi: []Vec2,
	team: res.Team,
	carry: bool,
	a, b: Vec2,
) -> bool {
	lo_x := min(a.x, b.x)
	hi_x := max(a.x, b.x)
	lo_y := min(a.y, b.y)
	hi_y := max(a.y, b.y)

	inv_sec := 1.0 / f32(pm.sector_size)
	sx0 := utils.round_half_even(lo_x * inv_sec)
	sx1 := utils.round_half_even(hi_x * inv_sec)
	sy0 := utils.round_half_even(lo_y * inv_sec)
	sy1 := utils.round_half_even(hi_y * inv_sec)

	reach := int(pm.sector_reach)
	if sx0 < -reach do sx0 = -reach
	if sy0 < -reach do sy0 = -reach
	if sx1 > reach do sx1 = reach
	if sy1 > reach do sy1 = reach

	for sx in sx0 ..= sx1 {
		for sy in sy0 ..= sy1 {
			for idx in res.sector_polygons(pm, sx, sy) {
				p_lo := poly_lo[idx]
				p_hi := poly_hi[idx]
				if hi_x < p_lo.x || lo_x > p_hi.x || hi_y < p_lo.y || lo_y > p_hi.y do continue
				poly := &pm.polygons[idx]
				if !poly_blocks_soldier(poly.type, team, carry) do continue
				if res.point_in_polygon(a, poly) || res.point_in_polygon(b, poly) do return true
				if _, crosses := res.segment_crosses_polygon(a, b, poly); crosses do return true
			}
		}
	}
	return false
}

@(private = "file")
nav_world_to_cell :: proc(n: ^Nav_State, pos: Vec2) -> (cx, cy: i32) {
	cx = i32(math.floor((pos.x - n.min_x) * n.inv_cell))
	cy = i32(math.floor((pos.y - n.min_y) * n.inv_cell))
	if cx < 0 do cx = 0
	if cy < 0 do cy = 0
	if cx >= n.cols do cx = n.cols - 1
	if cy >= n.rows do cy = n.rows - 1
	return
}

@(private = "file")
nav_cell_center :: proc(n: ^Nav_State, cx, cy: i32) -> Vec2 {
	return {n.min_x + (f32(cx) + 0.5) * n.cell_size, n.min_y + (f32(cy) + 0.5) * n.cell_size}
}

@(private = "file")
heap_push :: proc(n: ^Nav_State, cell: i32, cost: f32) {
	if n.heap_len >= i32(len(n.heap)) do return
	idx := n.heap_len
	n.heap_len += 1
	for idx > 0 {
		parent := (idx - 1) >> 1
		if n.heap[parent].cost <= cost do break
		n.heap[idx] = n.heap[parent]
		idx = parent
	}
	n.heap[idx] = {cell = cell, cost = cost}
}

@(private = "file")
heap_pop :: proc(n: ^Nav_State) -> Nav_Heap_Node {
	top := n.heap[0]
	n.heap_len -= 1
	if n.heap_len > 0 {
		last := n.heap[n.heap_len]
		idx := i32(0)
		half := n.heap_len >> 1
		for idx < half {
			left := (idx << 1) + 1
			right := left + 1
			smallest := left
			if right < n.heap_len && n.heap[right].cost < n.heap[left].cost {
				smallest = right
			}
			if last.cost <= n.heap[smallest].cost do break
			n.heap[idx] = n.heap[smallest]
			idx = smallest
		}
		n.heap[idx] = last
	}
	return top
}

@(private = "file")
edge_cost_u8 :: proc(
	n: ^Nav_State,
	u, v: i32,
	dx, dy: i32,
	g_bit: Nav_Cell_Flag,
	lava_bit: Nav_Cell_Flag,
	heights: []u16,
) -> u8 {
	len_px := n.cell_size * (1.41421356 if (dx != 0 && dy != 0) else 1.0)
	u_g := g_bit in n.flags[u]
	v_g := g_bit in n.flags[v]
	vh := heights[v]

	t: f32
	if dy == 0 {
		t = len_px * (1.0 / 4.8)
		if !u_g && !v_g {
			t *= 1.38
		}
	} else if dy > 0 {
		t = len_px * (1.0 / 6.0 if dx == 0 else 1.0 / 4.8)
	} else {
		// Upward climb: forbid impossible climbs (NO_FLOOR or above max_climb)
		if vh >= NO_FLOOR || f32(vh) > n.max_climb {
			return 0
		}
		spd := f32(3.5) if (dx != 0 && u_g && v_g) else f32(3.0)
		t = (len_px / spd) * (1.0 + 0.5 * f32(vh) / n.max_climb)
	}

	if lava_bit in n.flags[v] || .Hazard_Lava in n.flags[v] {
		t *= 6.5
	}
	if vh >= NO_FLOOR {
		t *= 1.5
	}
	return u8(clamp(t * 8.0 + 0.5, 1.0, 254.0))
}

@(private = "file")
build_edge_table :: proc(
	n: ^Nav_State,
	pm: ^res.Poly_Map,
	poly_lo: []Vec2,
	poly_hi: []Vec2,
	team: res.Team,
	carry: bool,
	edges: [][8]u8,
) {
	pass_bit: Nav_Cell_Flag = .Pass_Flagger if carry else .Pass_Normal
	g_bit: Nav_Cell_Flag = .Grounded_Flagger if carry else .Grounded_Normal
	lava_bit: Nav_Cell_Flag = .Hazard_Lava_Flag if carry else .Hazard_Lava
	heights := n.height_flag if carry else n.height_normal

	DIR_DX := [8]i32{1, 1, 0, -1, -1, -1, 0, 1}
	DIR_DY := [8]i32{0, 1, 1, 1, 0, -1, -1, -1}

	cols := n.cols
	rows := n.rows

	// Test only k in 0..<4 (E, SE, S, SW) and populate both (u->v, k) and (v->u, k+4) symmetrically
	for cy in i32(0) ..< rows {
		for cx in i32(0) ..< cols {
			u := cy * cols + cx
			if pass_bit not_in n.flags[u] do continue
			ca := nav_cell_center(n, cx, cy) + {0, -6.0}

			for k in 0 ..< 4 {
				dx := DIR_DX[k]
				dy := DIR_DY[k]
				nx := cx + dx
				ny := cy + dy
				if nx < 0 || nx >= cols || ny < 0 || ny >= rows do continue
				v := ny * cols + nx
				if pass_bit not_in n.flags[v] do continue

				cb := nav_cell_center(n, nx, ny) + {0, -6.0}
				if seg_blocked(pm, poly_lo, poly_hi, team, carry, ca, cb) do continue

				edges[u][k] = edge_cost_u8(n, u, v, dx, dy, g_bit, lava_bit, heights)
				edges[v][k + 4] = edge_cost_u8(n, v, u, -dx, -dy, g_bit, lava_bit, heights)
			}
		}
	}
}

@(private = "file")
nav_build_field :: proc(
	n: ^Nav_State,
	pm: ^res.Poly_Map,
	team: res.Team,
	field_idx: i32,
	goal_pos: Vec2,
	carrying_flag: bool,
	hard_stop_fuel: i64,
) {
	if !n.initialized || field_idx < 0 || field_idx >= NAV_TOTAL_FIELDS do return
	dist := n.fields[field_idx]
	climb := n.climbs[field_idx]
	total := n.cols * n.rows
	for i in i32(0) ..< total {
		dist[i] = NAV_UNREACHABLE
		climb[i] = 0
	}
	n.field_goals[field_idx] = goal_pos
	n.field_valid[field_idx] = true

	pass_bit: Nav_Cell_Flag = .Pass_Flagger if carrying_flag else .Pass_Normal
	g_bit: Nav_Cell_Flag = .Grounded_Flagger if carrying_flag else .Grounded_Normal
	edges := n.edges_flag if carrying_flag else n.edges_normal

	seed_pt := goal_pos + Vec2{0, -6.0}
	gx, gy := nav_world_to_cell(n, seed_pt)
	n.heap_len = 0

	// Pass 1: Ray-checked seeding around torso height above goal_pos (prevents seeding under thin platforms)
	ray_filter := res.Ray_Filter{player = true, team = team, flag = carrying_flag}
	seeded := false
	for r in i32(0) ..= i32(3) {
		for dy in -r ..= r {
			for dx in -r ..= r {
				if r > 0 && abs(dx) != r && abs(dy) != r do continue
				sx := gx + dx
				sy := gy + dy
				if sx < 0 || sx >= n.cols || sy < 0 || sy >= n.rows do continue
				idx := sy * n.cols + sx
				if pass_bit not_in n.flags[idx] do continue
				c := nav_cell_center(n, sx, sy) + {0, -6.0}
				_, blocked := res.ray_cast(pm, seed_pt, c, 36.0, ray_filter)
				if blocked do continue
				d0 := utils.length(c - seed_pt) * (1.0 / 4.8)
				if d0 < dist[idx] {
					dist[idx] = d0
					climb[idx] = 0
					heap_push(n, idx, d0)
					seeded = true
				}
			}
		}
		if seeded do break
	}

	// Pass 2: Fallback to nearest un-raychecked passable ring only if seed_pt was trapped inside geometry
	if !seeded {
		for r in i32(0) ..= i32(4) {
			for dy in -r ..= r {
				for dx in -r ..= r {
					if r > 0 && abs(dx) != r && abs(dy) != r do continue
					sx := gx + dx
					sy := gy + dy
					if sx < 0 || sx >= n.cols || sy < 0 || sy >= n.rows do continue
					idx := sy * n.cols + sx
					if pass_bit in n.flags[idx] {
						c := nav_cell_center(n, sx, sy) + {0, -6.0}
						d0 := utils.length(c - seed_pt) * (1.0 / 4.8)
						if d0 < dist[idx] {
							dist[idx] = d0
							climb[idx] = 0
							heap_push(n, idx, d0)
							seeded = true
						}
					}
				}
			}
			if seeded do break
		}
	}
	if !seeded do return

	cols := n.cols
	rows := n.rows
	cs_i32 := i32(n.cell_size)

	// DIR_DX[k], DIR_DY[k] is the soldier's movement direction from predecessor v -> u
	DIR_DX := [8]i32{1, 1, 0, -1, -1, -1, 0, 1}
	DIR_DY := [8]i32{0, 1, 1, 1, 0, -1, -1, -1}

	pops := i32(0)
	for n.heap_len > 0 {
		pops += 1
		if (pops & 255) == 0 && hard_stop_fuel > 0 {
			if lib.instructions_left() <= hard_stop_fuel do break
		}

		cur := heap_pop(n)
		u := cur.cell
		if cur.cost > dist[u] do continue

		ux := u % cols
		uy := u / cols
		u_grounded := g_bit in n.flags[u]
		u_climb := i32(climb[u])

		for k in 0 ..< 8 {
			vx := ux - DIR_DX[k]
			vy := uy - DIR_DY[k]
			if vx < 0 || vx >= cols || vy < 0 || vy >= rows do continue
			v := vy * cols + vx
			c_u8 := edges[v][k]
			if c_u8 == 0 do continue

			nc := cur.cost + f32(c_u8) * 0.125
			if nc < dist[v] {
				dist[v] = nc
				on_floor := u_grounded && (g_bit in n.flags[v])
				cl := u_climb
				if DIR_DY[k] < 0 && !on_floor {
					cl += cs_i32
				} else if on_floor {
					cl = max(i32(0), cl - 4)
				}
				climb[v] = u16(clamp(cl, 0, i32(NO_FLOOR)))
				heap_push(n, v, nc)
			}
		}
	}
}

nav_new_round :: proc(b: ^Bots, g: ^game.Game) {
	n := &b.nav
	nav_free_tables(n)

	for i in 0 ..< game.MAX_PLAYERS {
		n.plans[i] = {}
	}

	pm := &g.polymap
	own_base := lib.base_of(g, b.team)
	enemy_base := lib.base_of(g, lib.enemy_of(b.team))

	bound := f32(pm.sector_reach * pm.sector_size - 50)
	if bound < 200.0 do bound = 2000.0

	min_x := min(own_base.x, enemy_base.x)
	max_x := max(own_base.x, enemy_base.x)
	min_y := min(own_base.y, enemy_base.y)
	max_y := max(own_base.y, enemy_base.y)

	poly_count := len(pm.polygons)
	poly_lo := make([]Vec2, poly_count)
	poly_hi := make([]Vec2, poly_count)
	defer delete(poly_lo)
	defer delete(poly_hi)

	has_flag_polys := false
	for &poly, k in pm.polygons {
		v0, v1, v2 := poly.vertices[0], poly.vertices[1], poly.vertices[2]
		lo := Vec2{min(v0.x, min(v1.x, v2.x)), min(v0.y, min(v1.y, v2.y))}
		hi := Vec2{max(v0.x, max(v1.x, v2.x)), max(v0.y, max(v1.y, v2.y))}
		poly_lo[k] = lo
		poly_hi[k] = hi
		if lo.x < min_x do min_x = lo.x
		if hi.x > max_x do max_x = hi.x
		if lo.y < min_y do min_y = lo.y
		if hi.y > max_y do max_y = hi.y
		if poly.type == .Only_Flaggers || poly.type == .Not_Flaggers || poly.type == .Hurts_Flaggers {
			has_flag_polys = true
		}
	}
	for &sp in pm.spawnpoints {
		if !sp.active do continue
		if sp.pos.x < min_x do min_x = sp.pos.x
		if sp.pos.x > max_x do max_x = sp.pos.x
		if sp.pos.y < min_y do min_y = sp.pos.y
		if sp.pos.y > max_y do max_y = sp.pos.y
	}

	min_x = max(min_x - 64.0, -bound)
	max_x = min(max_x + 64.0, bound)
	min_y = max(min_y - 64.0, -bound)
	max_y = min(max_y + 64.0, bound)

	width := max(max_x - min_x, 64.0)
	height := max(max_y - min_y, 64.0)

	cell_size := f32(8.0)
	cols := i32(math.ceil(width / cell_size))
	rows := i32(math.ceil(height / cell_size))
	for cols * rows > NAV_MAX_CELLS && cell_size < 16.0 {
		cell_size += 2.0
		cols = i32(math.ceil(width / cell_size))
		rows = i32(math.ceil(height / cell_size))
	}
	if cols < 4 do cols = 4
	if rows < 4 do rows = 4

	total := cols * rows
	n.min_x = min_x
	n.min_y = min_y
	n.cell_size = cell_size
	n.inv_cell = 1.0 / cell_size
	n.cols = cols
	n.rows = rows
	n.max_climb = clamp(f32(pm.jet_fuel) * 2.6, 150.0, 1200.0)

	n.flags = make([]Nav_Cell_Flags, total)
	n.height_normal = make([]u16, total)
	n.height_flag = make([]u16, total)
	n.edges_normal = make([][8]u8, total)
	if has_flag_polys {
		n.edges_flag = make([][8]u8, total)
		n.edges_shared = false
	} else {
		n.edges_flag = n.edges_normal
		n.edges_shared = true
	}

	for i in 0 ..< NAV_TOTAL_FIELDS {
		n.fields[i] = make([]f32, total)
		n.climbs[i] = make([]u16, total)
		n.field_valid[i] = false
	}
	n.heap = make([]Nav_Heap_Node, total * 2)
	n.heap_len = 0

	for k in 0 ..< NAV_DYN_FIELDS {
		n.dyn_req[k] = {}
		n.dyn_cache[k] = {}
	}

	// 1. Initialize passable interior cells (excluding outer 36 px map-edge kill margin)
	safe_bound := bound - 36.0
	for cy in i32(0) ..< rows {
		wy := min_y + (f32(cy) + 0.5) * cell_size
		if abs(wy) > safe_bound do continue
		row_off := cy * cols
		for cx in i32(0) ..< cols {
			wx := min_x + (f32(cx) + 0.5) * cell_size
			if abs(wx) > safe_bound do continue
			n.flags[row_off + cx] = {.Pass_Normal, .Pass_Flagger}
		}
	}

	// 2. Rasterize polygons onto torso grid (c = cell_center + {0, -6.0}) with deadly/lava margins
	for &poly, k in pm.polygons {
		ptype := poly.type
		#partial switch ptype {
		case .Doesnt, .Only_Bullets, .Background, .Background_Transition,
		     .Red_Bullets, .Blue_Bullets, .Yellow_Bullets, .Green_Bullets,
		     .Non_Flagger_Collides:
			continue
		}

		bn := poly_blocks_soldier(ptype, b.team, false)
		bf := poly_blocks_soldier(ptype, b.team, true)
		is_deadly := ptype == .Deadly || ptype == .Bloody_Deadly || ptype == .Explodes
		is_lava := ptype == .Lava || ptype == .Hurts
		is_hurts_flag := ptype == .Hurts_Flaggers
		if !bn && !bf && !is_deadly && !is_lava && !is_hurts_flag do continue

		pad := f32(12.5) if is_deadly else (f32(11.5) if (is_lava || is_hurts_flag) else f32(0.0))
		lo := poly_lo[k]
		hi := poly_hi[k]

		cx0 := clamp(i32(math.floor((lo.x - pad - min_x) * n.inv_cell)), 0, cols - 1)
		cx1 := clamp(i32(math.floor((hi.x + pad - min_x) * n.inv_cell)), 0, cols - 1)
		// Torso y is cell_center.y - 6.0, so cell_center.y = torso.y + 6.0
		cy0 := clamp(i32(math.floor((lo.y - pad + 6.0 - min_y) * n.inv_cell)), 0, rows - 1)
		cy1 := clamp(i32(math.floor((hi.y + pad + 6.0 - min_y) * n.inv_cell)), 0, rows - 1)

		for cy in cy0 ..= cy1 {
			wy := min_y + (f32(cy) + 0.5) * cell_size - 6.0
			row_off := cy * cols
			for cx in cx0 ..= cx1 {
				wx := min_x + (f32(cx) + 0.5) * cell_size
				idx := row_off + cx
				c := Vec2{wx, wy}

				if (bn || bf) && res.point_in_polygon(c, &poly) {
					if bn do n.flags[idx] -= {.Pass_Normal}
					if bf do n.flags[idx] -= {.Pass_Flagger}
				}
				if is_deadly && point_tri_dist_sq(c, &poly) <= 12.5 * 12.5 {
					n.flags[idx] += {.Deadly_Cell}
					n.flags[idx] -= {.Pass_Normal, .Pass_Flagger}
				}
				if is_lava && point_tri_dist_sq(c, &poly) <= 11.5 * 11.5 {
					n.flags[idx] += {.Hazard_Lava}
				}
				if is_hurts_flag && point_tri_dist_sq(c, &poly) <= 11.5 * 11.5 {
					n.flags[idx] += {.Hazard_Lava_Flag}
				}
			}
		}
	}

	// 3. Body-fit check & grounded floor detection on passable cells
	for cy in i32(0) ..< rows {
		wy := min_y + (f32(cy) + 0.5) * cell_size - 6.0
		row_off := cy * cols
		for cx in i32(0) ..< cols {
			idx := row_off + cx
			fl := n.flags[idx]
			if .Pass_Normal not_in fl && .Pass_Flagger not_in fl do continue
			c := Vec2{min_x + (f32(cx) + 0.5) * cell_size, wy}

			if .Pass_Normal in fl {
				fits_v := !seg_blocked(pm, poly_lo, poly_hi, b.team, false, c - {0, 6}, c + {0, 6}) ||
					!seg_blocked(pm, poly_lo, poly_hi, b.team, false, c - {0, 10}, c + {0, 2}) ||
					!seg_blocked(pm, poly_lo, poly_hi, b.team, false, c - {0, 2}, c + {0, 10})
				fits_h := fits_v && (
					!seg_blocked(pm, poly_lo, poly_hi, b.team, false, c - {3, 0}, c + {3, 0}) ||
					!seg_blocked(pm, poly_lo, poly_hi, b.team, false, c - {7, 0}, c - {1, 0}) ||
					!seg_blocked(pm, poly_lo, poly_hi, b.team, false, c + {1, 0}, c + {7, 0}))
				if !fits_h {
					fl -= {.Pass_Normal}
					if !has_flag_polys do fl -= {.Pass_Flagger}
				}
			}

			if has_flag_polys && .Pass_Flagger in fl {
				fits_v := !seg_blocked(pm, poly_lo, poly_hi, b.team, true, c - {0, 6}, c + {0, 6}) ||
					!seg_blocked(pm, poly_lo, poly_hi, b.team, true, c - {0, 10}, c + {0, 2}) ||
					!seg_blocked(pm, poly_lo, poly_hi, b.team, true, c - {0, 2}, c + {0, 10})
				fits_h := fits_v && (
					!seg_blocked(pm, poly_lo, poly_hi, b.team, true, c - {3, 0}, c + {3, 0}) ||
					!seg_blocked(pm, poly_lo, poly_hi, b.team, true, c - {7, 0}, c - {1, 0}) ||
					!seg_blocked(pm, poly_lo, poly_hi, b.team, true, c + {1, 0}, c + {7, 0}))
				if !fits_h {
					fl -= {.Pass_Flagger}
				}
			}

			n.flags[idx] = fl
		}
	}

	// Grounded floor classification (after body-fit pruning so neighbor Pass_* is final)
	for cy in i32(0) ..< rows {
		wy := min_y + (f32(cy) + 0.5) * cell_size - 6.0
		row_off := cy * cols
		for cx in i32(0) ..< cols {
			idx := row_off + cx
			fl := n.flags[idx]
			if .Deadly_Cell in fl do continue
			c := Vec2{min_x + (f32(cx) + 0.5) * cell_size, wy}

			if .Pass_Normal in fl && .Hazard_Lava not_in fl {
				below_solid := cy + 1 < rows && .Pass_Normal not_in n.flags[idx + cols] && .Deadly_Cell not_in n.flags[idx + cols]
				if below_solid || seg_blocked(pm, poly_lo, poly_hi, b.team, false, c, c + {0, 10.0}) {
					fl += {.Grounded_Normal}
				}
			}

			if !has_flag_polys {
				if .Grounded_Normal in fl && .Pass_Flagger in fl {
					fl += {.Grounded_Flagger}
				}
			} else if .Pass_Flagger in fl && .Hazard_Lava not_in fl && .Hazard_Lava_Flag not_in fl {
				below_solid := cy + 1 < rows && .Pass_Flagger not_in n.flags[idx + cols] && .Deadly_Cell not_in n.flags[idx + cols]
				if below_solid || seg_blocked(pm, poly_lo, poly_hi, b.team, true, c, c + {0, 10.0}) {
					fl += {.Grounded_Flagger}
				}
			}
			n.flags[idx] = fl
		}
	}

	// 4. Bottom-to-top NO_FLOOR (60000) height scan: solid walls/deadly pits ALWAYS reset to 60000, NEVER 0!
	cs_u16 := u16(cell_size)
	for cx in i32(0) ..< cols {
		hn := NO_FLOOR
		hf := NO_FLOOR
		for cy := rows - 1; cy >= 0; cy -= 1 {
			idx := cy * cols + cx
			fl := n.flags[idx]

			if .Pass_Normal not_in fl {
				hn = NO_FLOOR
			} else if .Grounded_Normal in fl {
				hn = 0
			} else if hn < NO_FLOOR {
				hn = min(hn + cs_u16, NO_FLOOR - 1)
			}
			n.height_normal[idx] = hn

			if .Pass_Flagger not_in fl {
				hf = NO_FLOOR
			} else if .Grounded_Flagger in fl {
				hf = 0
			} else if hf < NO_FLOOR {
				hf = min(hf + cs_u16, NO_FLOOR - 1)
			}
			n.height_flag[idx] = hf

			if .Pass_Flagger in fl {
				has_cover := false
				if cy >= 3 && .Pass_Normal not_in n.flags[(cy - 3) * cols + cx] {
					has_cover = true
				} else if cx >= 2 && .Pass_Normal not_in n.flags[cy * cols + (cx - 2)] {
					has_cover = true
				} else if cx + 2 < cols && .Pass_Normal not_in n.flags[cy * cols + (cx + 2)] {
					has_cover = true
				}
				if has_cover {
					n.flags[idx] += {.Cover_Near}
				}
			}
		}
	}

	// 1 horizontal height relaxation pass across passable non-NO_FLOOR neighbors only (never across walls)
	for cy in i32(0) ..< rows {
		row_off := cy * cols
		for cx in i32(1) ..< cols - 1 {
			idx := row_off + cx
			if .Pass_Normal in n.flags[idx] {
				best := n.height_normal[idx]
				if .Pass_Normal in n.flags[idx - 1] && n.height_normal[idx - 1] < NO_FLOOR {
					cand := min(n.height_normal[idx - 1] + cs_u16, NO_FLOOR - 1)
					if cand < best do best = cand
				}
				if .Pass_Normal in n.flags[idx + 1] && n.height_normal[idx + 1] < NO_FLOOR {
					cand := min(n.height_normal[idx + 1] + cs_u16, NO_FLOOR - 1)
					if cand < best do best = cand
				}
				n.height_normal[idx] = best
			}
			if .Pass_Flagger in n.flags[idx] {
				best := n.height_flag[idx]
				if .Pass_Flagger in n.flags[idx - 1] && n.height_flag[idx - 1] < NO_FLOOR {
					cand := min(n.height_flag[idx - 1] + cs_u16, NO_FLOOR - 1)
					if cand < best do best = cand
				}
				if .Pass_Flagger in n.flags[idx + 1] && n.height_flag[idx + 1] < NO_FLOOR {
					cand := min(n.height_flag[idx + 1] + cs_u16, NO_FLOOR - 1)
					if cand < best do best = cand
				}
				n.height_flag[idx] = best
			}
		}
	}

	// 5. Precompute segment-tested 8-dir edge cost tables (eliminates thin-wall leaks!)
	build_edge_table(n, pm, poly_lo, poly_hi, b.team, false, n.edges_normal)
	if has_flag_polys {
		build_edge_table(n, pm, poly_lo, poly_hi, b.team, true, n.edges_flag)
	}

	n.initialized = true

	// 6. Precompute the 3 static base travel-time + climb fields
	nav_build_field(n, pm, b.team, FIELD_OWN_BASE_FLAGGER, own_base, true, 0)
	nav_build_field(n, pm, b.team, FIELD_OWN_BASE_NORMAL, own_base, false, 0)
	nav_build_field(n, pm, b.team, FIELD_ENEMY_BASE_NORMAL, enemy_base, false, 0)

	// 7. Compute Map_Metrics & standoff_spots
	m := Map_Metrics {
		width  = width,
		height = height,
	}
	b2b := nav_travel_ticks(b, FIELD_ENEMY_BASE_NORMAL, own_base, false)
	if b2b >= NAV_UNREACHABLE * 0.5 {
		b2b = utils.length(enemy_base - own_base) * (1.0 / 4.5)
	}
	m.base_to_base_ticks = b2b

	step_x := max(cols / 8, i32(1))
	step_y := max(rows / 6, i32(1))
	rays_tested := i32(0)
	rays_clear := i32(0)
	for cy := step_y / 2; cy < rows && rays_tested < 80; cy += step_y {
		for cx := step_x / 2; cx < cols && rays_tested < 80; cx += step_x {
			idx := cy * cols + cx
			if .Pass_Normal not_in n.flags[idx] || .Grounded_Normal not_in n.flags[idx] do continue
			p := nav_cell_center(n, cx, cy) + {0, -9}
			rays_tested += 2
			if lib.shot_clear(g, p, p + {550, 0}) do rays_clear += 1
			if lib.shot_clear(g, p, p + {-550, 0}) do rays_clear += 1
		}
	}
	if rays_tested > 0 {
		m.openness = f32(rays_clear) / f32(rays_tested)
	} else {
		m.openness = 0.4
	}
	m.verticality = clamp(abs(own_base.y - enemy_base.y) / max(abs(own_base.x - enemy_base.x), 200.0) + (height / max(width, 400.0)) * 0.45, 0.0, 1.0)
	m.tight_corridors = m.openness < 0.35
	m.long_sightlines = m.openness > 0.52

	best_scores: [MAX_STANDOFF_SPOTS]f32
	for k in 0 ..< MAX_STANDOFF_SPOTS {
		best_scores[k] = -1e9
	}
	m.standoff_count = 0

	scan_step := max(i32(2), cols / 40)
	for cy := i32(1); cy < rows - 1; cy += scan_step {
		for cx := i32(1); cx < cols - 1; cx += scan_step {
			idx := cy * cols + cx
			fl := n.flags[idx]
			if .Pass_Flagger not_in fl || .Grounded_Flagger not_in fl || .Hazard_Lava in fl || .Hazard_Lava_Flag in fl do continue

			d_own := n.fields[FIELD_OWN_BASE_FLAGGER][idx]
			d_enemy := n.fields[FIELD_ENEMY_BASE_NORMAL][idx]
			if d_own >= NAV_UNREACHABLE * 0.5 || d_enemy >= NAV_UNREACHABLE * 0.5 do continue
			if d_own > 185.0 || d_own < 42.0 do continue
			if d_own > d_enemy + 15.0 do continue

			p := nav_cell_center(n, cx, cy)
			outward := (p.x - own_base.x) * (own_base.x - enemy_base.x)
			if outward > 0.0 do continue
			score := d_enemy * 1.15 - d_own * 0.35
			if .Cover_Near in fl do score += 35.0
			if !lib.shot_clear(g, p + {0, -9}, enemy_base + {0, -9}) do score += 20.0

			too_close := false
			for k in i32(0) ..< m.standoff_count {
				if utils.length(p - m.standoff_spots[k]) < 140.0 {
					too_close = true
					if score > best_scores[k] {
						best_scores[k] = score
						m.standoff_spots[k] = p
					}
					break
				}
			}
			if too_close do continue

			if m.standoff_count < MAX_STANDOFF_SPOTS {
				k := m.standoff_count
				m.standoff_spots[k] = p
				best_scores[k] = score
				m.standoff_count += 1
			} else {
				worst_k := i32(0)
				for k in i32(1) ..< i32(MAX_STANDOFF_SPOTS) {
					if best_scores[k] < best_scores[worst_k] do worst_k = k
				}
				if score > best_scores[worst_k] {
					m.standoff_spots[worst_k] = p
					best_scores[worst_k] = score
				}
			}
		}
	}
	if m.standoff_count == 0 {
		m.standoff_spots[0] = own_base
		m.standoff_count = 1
	}

	n.metrics = m

	if lib.instructions_left() > 1_000_000_000 {
		fast_map_build(&n.fast_map, pm, b.team)
	}
}

nav_update_fields :: proc(b: ^Bots, g: ^game.Game, hard_stop_fuel: i64) {
	n := &b.nav
	if !n.initialized do return

	tick := g.world.tick
	need: [NAV_DYN_FIELDS]bool
	for k in 0 ..< NAV_DYN_FIELDS {
		req := &n.dyn_req[k]
		if !req.active do continue
		cache := &n.dyn_cache[k]
		need[k] = !cache.valid ||
			cache.carrying_flag != req.carrying_flag ||
			utils.length(req.goal_pos - cache.goal_pos) > 20.0 ||
			(tick >= cache.last_tick && tick - cache.last_tick >= 8)
	}

	order := [NAV_DYN_FIELDS]i32{0, 1}
	if NAV_DYN_FIELDS == 2 && need[0] && need[1] {
		c0 := &n.dyn_cache[0]
		c1 := &n.dyn_cache[1]
		if (c0.valid && !c1.valid) || (c0.valid == c1.valid && c1.last_tick < c0.last_tick) {
			order = {1, 0}
		}
	}

	rebuilt := i32(0)
	for k in order {
		if !need[k] do continue
		if hard_stop_fuel > 0 && lib.instructions_left() <= hard_stop_fuel do break
		if rebuilt >= 1 && hard_stop_fuel > 0 && lib.instructions_left() <= hard_stop_fuel + 16_000_000 {
			break
		}

		req := &n.dyn_req[k]
		cache := &n.dyn_cache[k]
		field_idx := FIELD_DYN_0 + k
		nav_build_field(n, &g.polymap, b.team, field_idx, req.goal_pos, req.carrying_flag, hard_stop_fuel)
		cache.valid = true
		cache.goal_pos = req.goal_pos
		cache.carrying_flag = req.carrying_flag
		cache.last_tick = tick
		rebuilt += 1
	}
}

nav_climb_px :: proc(b: ^Bots, field_idx: i32, pos: Vec2) -> f32 {
	n := &b.nav
	if !n.initialized || field_idx < 0 || field_idx >= NAV_TOTAL_FIELDS do return 0.0
	if !n.field_valid[field_idx] do return 0.0
	cx, cy := nav_world_to_cell(n, pos + {0, -6.0})
	return f32(n.climbs[field_idx][cy * n.cols + cx])
}

nav_travel_ticks :: proc(b: ^Bots, field_idx: i32, pos: Vec2, carrying_flag: bool) -> f32 {
	n := &b.nav
	if !n.initialized || field_idx < 0 || field_idx >= NAV_TOTAL_FIELDS do return NAV_UNREACHABLE
	if !n.field_valid[field_idx] do return NAV_UNREACHABLE

	p := pos + Vec2{0, -6.0}
	dist := n.fields[field_idx]
	fx := (p.x - n.min_x) * n.inv_cell - 0.5
	fy := (p.y - n.min_y) * n.inv_cell - 0.5

	x0 := clamp(i32(math.floor(fx)), 0, n.cols - 1)
	y0 := clamp(i32(math.floor(fy)), 0, n.rows - 1)
	x1 := min(x0 + 1, n.cols - 1)
	y1 := min(y0 + 1, n.rows - 1)
	tx := clamp(fx - f32(x0), 0.0, 1.0)
	ty := clamp(fy - f32(y0), 0.0, 1.0)

	c00 := dist[y0 * n.cols + x0]
	c10 := dist[y0 * n.cols + x1]
	c01 := dist[y1 * n.cols + x0]
	c11 := dist[y1 * n.cols + x1]

	w00 := (1.0 - tx) * (1.0 - ty)
	w10 := tx * (1.0 - ty)
	w01 := (1.0 - tx) * ty
	w11 := tx * ty

	sum := f32(0.0)
	wsum := f32(0.0)
	limit := NAV_UNREACHABLE * 0.5
	if c00 < limit { sum += c00 * w00; wsum += w00 }
	if c10 < limit { sum += c10 * w10; wsum += w10 }
	if c01 < limit { sum += c01 * w01; wsum += w01 }
	if c11 < limit { sum += c11 * w11; wsum += w11 }

	if wsum > 0.0001 {
		return sum / wsum
	}

	// Scan 5x5 neighborhood so soldiers hugging walls/ledges never see NAV_UNREACHABLE
	best := NAV_UNREACHABLE
	for dy in i32(-2) ..= i32(2) {
		sy := y0 + dy
		if sy < 0 || sy >= n.rows do continue
		for dx in i32(-2) ..= i32(2) {
			sx := x0 + dx
			if sx < 0 || sx >= n.cols do continue
			v := dist[sy * n.cols + sx]
			if v < limit {
				c := nav_cell_center(n, sx, sy) + {0, -6.0}
				cand := v + utils.length(p - c) * (1.0 / 4.0)
				if cand < best do best = cand
			}
		}
	}
	if best < limit do return best

	return utils.length(pos - n.field_goals[field_idx]) * (1.0 / 4.2) + 40.0
}
