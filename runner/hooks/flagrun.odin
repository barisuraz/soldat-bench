package main

// The debug hook of the flagrun anchors (flagrun-v1, flagrun-v2 and its tiers): after each
// bots_commands, the host of a trusted module calls this, unmetered, and it reads (never
// writes) the bot's own state into the debug record: each soldier's role and goal from its
// strategy, and the rest of its movement plan (buttons a tick, and the positions its rollout
// expects) from its pilot. So the anchors show their plans in the workshop's inspector while
// they play, and count, exactly as they always did.
//
//   HOOK=flagrun runner/build-bot.sh bots/flagrun-v2/bot site/arena/modules/flagrun-v2.wasm

import "core:fmt"

import "sr:core/game"
import "sr:core/utils"

import lib "sdk:lib"

import bot "botsrc:bot"

HOOK_PLAN :: 120 // ticks of plan shown at most

hook :: proc(b: ^bot.Bots, g: ^game.Game) {
	if !b.ready do return
	buf: [64]u8
	buttons: [HOOK_PLAN]game.Buttons
	path: [HOOK_PLAN]utils.Vec2
	for mine, i in b.mine {
		if !mine do continue
		id := game.Soldier_Id(i)
		t := &b.strategy.tasks[i]
		goal := "?"
		switch t.role {
		case .Attack: goal = "take their flag"
		case .Carry:  goal = "bring their flag home"
		case .Return: goal = "return our flag"
		case .Hunt:   goal = "kill their carrier"
		case .Defend: goal = "hold our base"
		case .Escort: goal = "stay with our carrier"
		}
		lib.role(id, fmt.bprintf(buf[:], "%v", t.role), goal)
		lib.say(id, "goal (%.0f, %.0f)", t.goal.x, t.goal.y)
		if b.nav.pilots == nil do continue
		p := &b.nav.pilots[i]
		if !p.have || p.life != g.world.soldiers[i].vitals.life do continue
		r := &p.runs[p.best]
		n := clamp(r.length - p.age, 0, HOOK_PLAN)
		for k in 0 ..< n {
			buttons[k] = r.plan[min(p.age + k, len(r.plan) - 1)].buttons
			path[k] = r.states[min(p.age + k + 1, len(r.states) - 1)].pos
		}
		lib.plan(id, buttons[:n], nil, path[:n])
	}
}
