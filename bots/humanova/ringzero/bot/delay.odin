package bot

// What is true now, when the view is late.
//
// The harness hands the bot the game as it was `delay` ticks ago; only its commands reach
// the present. The delay is measured as navigation measures it (the round's first view is
// shown for delay + 1 calls). Every command we send is recorded (delay_record, from the
// tick); at each call our soldiers are stepped from the view through the commands sent
// since, with Fire and all, by the forward model: their position, velocity, pose, jets,
// gun timers, ammo and shot count (the spread hash) as they are now, and the shots they
// fired meanwhile, which the view does not hold yet. Enemies are not stepped here: combat
// predicts them from the view `delay` ticks further on (track_point's offset).
//
// With the view current (delay 0) nothing is stepped: the present is the view.


import "sr:core/game"

DELAY_COMP :: #config(T3000_FR_DELAY_COMP, true) // off: aim from the view as if it were now
DELAY_HIST :: 64

Sent :: struct {
	tick:    u32, // the tick it acts at
	command: game.Command,
}

// A shot of ours fired in the ticks the view has not caught up with.
Late_Shot :: struct {
	at:       int, // view-relative tick it was fired at (0: the view's own next step)
	owner:    game.Soldier_Id,
	weapon:   game.Bullet_Style,
	pos, vel: Vec2,
	damage:   f32,
}

Delay :: struct {
	round_tick:  u32,
	start_calls: int,
	delay:       int, // ticks the view is late, as measured
	now:         u32, // the tick this call's commands act at
	call:        int, // calls since the round began
	last_id:     int, // to tell a new call from the next soldier of the same one
	sent:        [game.MAX_PLAYERS][DELAY_HIST]Sent,
	present:     [game.MAX_PLAYERS]game.Soldier, // our soldiers now
	present_ok:  [game.MAX_PLAYERS]bool,
	late:        struct { data: [64]Late_Shot, len: int }, // small_array.Small_Array(64, Late_Shot), inlined: the bench allows no core:container
}

delay_new_round :: proc(d: ^Delay, g: ^game.Game) {
	d^ = {round_tick = g.world.tick, last_id = max(int)}
}

// Whether this is the first soldier of a new call (they come in ascending order).
delay_new_call :: proc(d: ^Delay, id: game.Soldier_Id) -> bool {
	first := int(id) <= d.last_id
	d.last_id = int(id)
	return first
}

// The clock and our soldiers' present states, once a call.
delay_update :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense) {
	d := &c.delay
	w := &g.world
	d.call += 1
	tick := w.tick
	if tick == d.round_tick {
		d.start_calls += 1
		d.delay = clamp(d.start_calls - 1, d.delay, DELAY_HIST - 2)
		d.now = tick + u32(d.start_calls - 1)
	} else {
		d.now = tick + u32(d.delay)
	}
	when !DELAY_COMP do d.now = tick
	d.late.len = 0
	for id in sense.mine {
		d.present_ok[id] = false
		if !alive(w, id) do continue
		d.present[id] = w.soldiers[id]
		if d.now == tick do continue
		sim := &c.sim
		sim_load(sim, w, id)
		for r in tick ..< d.now {
			h := &d.sent[id][r % DELAY_HIST]
			cmd := game.Command{sequence = r + 1}
			if h.tick == r do cmd = h.command
			sim_step(sim, &g.resources, id, cmd)
			for e in sim.out.events.data[:sim.out.events.len] {
				if f, ok := e.(game.Shot_Fired); ok && f.shot.owner == id {
					if d.late.len < len(d.late.data) { d.late.data[d.late.len] = Late_Shot{at = int(r - tick), owner = id, weapon = g.resources.weapons[f.shot.weapon].bullet_style, pos = f.shot.pos, vel = f.shot.velocity, damage = f.shot.damage}; d.late.len += 1 }
				}
			}
		}
		// the shots it fired stay in the scratch world: put them away
		for &b in sim.world.bullets do b.active = false
		if sim.died || sim.lost do continue
		d.present[id] = sim.world.soldiers[id]
		d.present_ok[id] = true
	}
}

// Our soldier as it is now.
present_of :: proc(c: ^Combat, g: ^game.Game, id: game.Soldier_Id) -> ^game.Soldier {
	return &c.delay.present[id]
}

// The ticks between the view and now.
delay_offset :: proc(c: ^Combat, g: ^game.Game) -> int {
	// (as u32: when the view is ahead of `now` the difference wraps, and on a 32-bit build
	// int() of it would be negative; capped, every caller clamps it to the track's end)
	return int(min(c.delay.now - g.world.tick, 1 << 20))
}

// A command sent: remembered by the tick it will act at.
delay_record :: proc(c: ^Combat, id: game.Soldier_Id, command: game.Command) {
	d := &c.delay
	d.sent[id][d.now % DELAY_HIST] = {tick = d.now, command = command}
}
