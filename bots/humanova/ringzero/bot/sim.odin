package bot

// The forward model: one soldier stepped alone in a scratch world, with chosen buttons,
// by the game's own soldier_update. This file is meant to be copied into the bot.
//
//   sim: Sim
//   sim_init(&sim)                          once (allocates one World, 161 KB)
//   sim_load(&sim, &g.world, id)            per rollout: copies one Soldier (+ its parachute)
//   for t in 0 ..< n do sim_step(&sim, &g.resources, id, cmd)
//   sim.world.soldiers[id].body.pos ...     read the result
//
// What it leaves out (notes/movement.md): bullets, other soldiers, the things' turn (only
// the parachute's release is copied), the referee (the map's wounds come out as Hit
// events on the soldier itself, summed into `hurt`, and are not applied).


import "sr:core/game"

Sim :: struct {
	world:  ^game.World,
	out:    game.Tick_Output,
	hurt:   f32,  // the map's wounds since the load (Hit events on itself), not applied
	died:   bool, // they would have killed it
	health: f32,  // at the load
	lost:   bool, // went off the map (soldier_out_of_bounds): the server respawns it
	last:   Maybe(game.Soldier_Id), // the soldier loaded last: put away when another is
	meter:  ^Meter, // the team's compute count (bot.odin points it), nil: not counted
	combat: bool,   // combat's (counted apart as well)
	fm:     ^Fast_Map,  // when built: the soldier stepped by fast_sim (not parachuting)
	fs:     Fast_State,
	fast:   bool,       // the loaded soldier is in fs (synced into world.soldiers[id] each step)
}

// fs's state into the scratch world's soldier: what the planner reads
sim_sync :: #force_inline proc(s: ^Sim, id: game.Soldier_Id) {
	so := &s.world.soldiers[id]
	so.body = s.fs.body
	so.controls.stance = s.fs.stance
	so.controls.buttons = s.fs.buttons
	so.controls.aim = s.fs.aim
	so.controls.was_running_left = s.fs.was_running_left
	so.controls.was_jumping = s.fs.was_jumping
	so.pose.legs = s.fs.legs
	so.pose.body = s.fs.body_anim
	so.vitals.cease_fire = s.fs.cease_fire
	s.world.tick = s.fs.tick
	s.hurt = s.fs.hurt
	s.died = s.fs.died
	s.lost = s.fs.lost
}

// The bot's compute, counted (scratch/budget, notes/budget.md). Totals since the round
// began; the budget is in sim_steps.
Meter :: struct {
	sim_steps:    int, // sim_step calls: one soldier, one tick, by soldier_update
	bullet_steps: int, // bullet_update calls in the scratch world (grenade flights)
	rays:         int, // res.ray_cast calls while playing
	field_cells:  int, // cells settled by field builds and reachability searches
	combat_steps: int, // of sim_steps, combat's (tracks, the late view's present)
	// the budget (BUDGET_STEPS): this tick's sim and bullet steps against the cap
	tick:         u32,
	used:         int,
	cap:          int, // 0: no cap
}

// Steps left in this tick's budget (a large number when there is no cap).
meter_left :: proc(m: ^Meter) -> int {
	if m == nil || m.cap <= 0 do return max(int) / 4
	return m.cap - m.used
}

sim_init :: proc(s: ^Sim) {
	s.world = new(game.World)
}

// The scratch world made to look like `from` around soldier `id`: the map, gravity, the
// tick (the jets refill on even ticks in the air, regeneration every 12th), the rules
// (frozen), the world's rng (only lava and hurting polygons roll it), and the soldier;
// the parachute it hangs from, if any, so parachute_of finds it. Every other soldier of
// the scratch world stays inactive.
sim_load :: proc(s: ^Sim, from: ^game.World, id: game.Soldier_Id) {
	w := s.world
	// one scratch world serves several soldiers: only the one loaded may be in it, or the
	// cover check would find the others
	if last, ok := s.last.?; ok && last != id do w.soldiers[last].active = false
	s.last = id
	w.polymap = from.polymap
	w.gravity = from.gravity
	w.tick = from.tick
	w.rules = from.rules
	w.rng = from.rng
	w.soldiers[id] = from.soldiers[id]
	if held, ok := from.soldiers[id].carrying.held.?; ok {
		w.things[held] = from.things[held]
	}
	s.hurt = 0
	s.died = false
	s.lost = false
	s.health = from.soldiers[id].vitals.health
	s.fast = s.fm != nil && s.fm.built && fast_sim_can_use(&from.soldiers[id])
	if s.fast do fast_state_load(&s.fs, from, id)
}

// One tick of the soldier, as world_step and round_update would do it for it alone.
sim_step :: proc(s: ^Sim, resources: ^game.Resources, id: game.Soldier_Id, command: game.Command) {
	w := s.world
	if s.meter != nil {
		s.meter.sim_steps += 1
		s.meter.used += 1
		if s.combat do s.meter.combat_steps += 1
	}
	if s.fast {
		fast_sim_step(s.fm, resources.animations, &s.fs, command.buttons, command.aim)
		sim_sync(s, id)
		return
	}
	s.out.events.len = 0
	game.soldier_update(w, resources, id, command, nil, &s.out)
	soldier := &w.soldiers[id]

	// the parachute's own turn, as world_step's things' turn: its steers, then its tick
	// (canopy physics, the flip that catches the fall, the release on the ground or
	// jetting). Without authority both touch nothing else. Anything else asked (a flag
	// throw, a gun drop) is the referee's and is dropped.
	if held, ok := soldier.carrying.held.?; ok && w.things[held].kind == .Parachute {
		game.things_take_requests(w, resources, nil, &s.out)
		game.thing_update(w, resources, held, nil, &s.out)
	} else {
		w.things_asked.len = 0
	}
	// judge_lives: the spawn protection runs down; off the map the server would place it
	// again (soldier_update stops moving it there): count it as a death
	if soldier.vitals.cease_fire > -1 do soldier.vitals.cease_fire -= 1
	if game.soldier_out_of_bounds(w.polymap, soldier.body.pos) do s.lost = true
	w.tick += 1

	// what the map did to it: Hit events on itself (deadly, hurts, lava, explodes...)
	for e in s.out.events.data[:s.out.events.len] {
		if hit, is_hit := e.(game.Hit); is_hit && hit.target == id {
			s.hurt += hit.amount
			if s.health - s.hurt <= 0 do s.died = true
		}
	}
}

// A saved state of the scratch world's soldier, to roll out again from part way.
Sim_Snap :: struct {
	soldier: game.Soldier,
	thing:   game.Thing, // what it holds (its parachute), if anything
	tick:    u32,
	rng:     game.Rng,
	hurt:    f32,
	fast:    bool,
	fs:      Fast_State,
}

sim_save :: proc(s: ^Sim, id: game.Soldier_Id, snap: ^Sim_Snap) {
	w := s.world
	snap.fast = s.fast
	if s.fast {
		snap.fs = s.fs
		return
	}
	snap.soldier = w.soldiers[id]
	if held, ok := w.soldiers[id].carrying.held.?; ok do snap.thing = w.things[held]
	snap.tick = w.tick
	snap.rng = w.rng
	snap.hurt = s.hurt
}

// Back to a saved state; the rest of the scratch world is as the last sim_load left it.
sim_restore :: proc(s: ^Sim, id: game.Soldier_Id, snap: ^Sim_Snap) {
	w := s.world
	if last, ok := s.last.?; ok && last != id do w.soldiers[last].active = false
	s.last = id
	s.fast = snap.fast
	if s.fast {
		s.fs = snap.fs
		sim_sync(s, id)
		return
	}
	w.soldiers[id] = snap.soldier
	if held, ok := snap.soldier.carrying.held.?; ok do w.things[held] = snap.thing
	w.tick = snap.tick
	w.rng = snap.rng
	s.hurt = snap.hurt
	s.died = false
	s.lost = false
}
