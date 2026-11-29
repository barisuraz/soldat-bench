package flagrun_sdk

// The debug record: what a bot says about its soldiers, for the workshop's tick inspector
// (notes/modules.md). Three calls:
//
//   role(slot, name, goal)              who the soldier is now and what it is after ("Carry",
//                                       "bring their flag home"); kept until the next call
//   plan(slot, buttons, aim, path)      the buttons it means to hold over the next ticks, one
//                                       entry a tick from the next; optionally the aim point and
//                                       the position it expects for each of those ticks
//   say(slot, format, args..)           a line of text for this tick, with the source line of
//                                       the call (#caller_location)
//
// In a bot module (modules/build-bot.sh) the record is a buffer in the module's memory that
// the host reads after every tick; it is cleared before each tick's bots_commands. The calls
// cost the bot's own instructions, like anything else it runs. Anywhere else (the native
// harness, the linked arena) no buffer is open and every call returns at once, so a bot that
// uses them plays exactly as before.

import "core:fmt"

import "sr:core/game"

DEBUG_BYTES :: 32768 // a tick's record; what does not fit is dropped (and counted)
PLAN_MAX :: 240      // ticks of plan kept (4 s)

Debug_Kind :: enum u8 {
	None,
	Role, // u16 name length, u16 goal length, the name, the goal
	Plan, // u16 ticks, u16 flags (1: aim, 2: path), u16 buttons a tick (padded to 4), then f32 x, y a tick for each of aim and path
	Say,  // u32 source line, the text
}

// An entry: u8 kind, u8 slot, u16 payload bytes, the payload, padded to 4 bytes.
Debug_Buffer :: struct {
	used:    u32, // bytes of data used
	dropped: u32, // entries that did not fit
	data:    [DEBUG_BYTES]u8,
}

@(private)
debug_buffer: ^Debug_Buffer // nil but in a bot module

// For the module's shim: where the record goes.
debug_open :: proc(b: ^Debug_Buffer) {
	debug_buffer = b
}

debug_clear :: proc() {
	if b := debug_buffer; b != nil {
		b.used = 0
		b.dropped = 0
	}
}

// Is anything listening (a bot module)? A bot may skip building its debug text when not.
debug_on :: proc() -> bool {
	return debug_buffer != nil
}

@(private)
debug_entry :: proc(kind: Debug_Kind, slot: game.Soldier_Id, payload: int) -> []u8 {
	b := debug_buffer
	n := (4 + payload + 3) &~ 3
	if payload > 0xffff || int(b.used) + n > DEBUG_BYTES {
		b.dropped += 1
		return nil
	}
	at := int(b.used)
	b.data[at] = u8(kind)
	b.data[at + 1] = u8(slot)
	put_u16(b.data[at + 2:], u16(payload))
	b.used += u32(n)
	return b.data[at + 4:at + 4 + payload]
}

@(private)
put_u16 :: #force_inline proc(p: []u8, v: u16) {
	p[0] = u8(v)
	p[1] = u8(v >> 8)
}

@(private)
put_u32 :: #force_inline proc(p: []u8, v: u32) {
	p[0] = u8(v)
	p[1] = u8(v >> 8)
	p[2] = u8(v >> 16)
	p[3] = u8(v >> 24)
}

@(private)
put_f32 :: #force_inline proc(p: []u8, v: f32) {
	put_u32(p, transmute(u32)v)
}

role :: proc(slot: game.Soldier_Id, name: string, goal: string = "") {
	if debug_buffer == nil do return
	nl, gl := min(len(name), 255), min(len(goal), 1024)
	p := debug_entry(.Role, slot, 4 + nl + gl)
	if p == nil do return
	put_u16(p, u16(nl))
	put_u16(p[2:], u16(gl))
	copy(p[4:], name[:nl])
	copy(p[4 + nl:], goal[:gl])
}

plan :: proc(slot: game.Soldier_Id, buttons: []game.Buttons, aim: []Vec2 = nil, path: []Vec2 = nil) {
	if debug_buffer == nil do return
	n := min(len(buttons), PLAN_MAX)
	has_aim := len(aim) >= n && aim != nil
	has_path := len(path) >= n && path != nil
	bytes := 4 + (2 * n + 3) &~ 3
	if has_aim do bytes += 8 * n
	if has_path do bytes += 8 * n
	p := debug_entry(.Plan, slot, bytes)
	if p == nil do return
	put_u16(p, u16(n))
	put_u16(p[2:], u16(1 if has_aim else 0) | u16(2 if has_path else 0))
	for i in 0 ..< n do put_u16(p[4 + 2 * i:], transmute(u16)buttons[i])
	at := 4 + (2 * n + 3) &~ 3
	if has_aim {
		for i in 0 ..< n {
			put_f32(p[at:], aim[i].x)
			put_f32(p[at + 4:], aim[i].y)
			at += 8
		}
	}
	if has_path {
		for i in 0 ..< n {
			put_f32(p[at:], path[i].x)
			put_f32(p[at + 4:], path[i].y)
			at += 8
		}
	}
}

SAY_MAX :: 512 // bytes of text a line

say :: proc(slot: game.Soldier_Id, format: string, args: ..any, loc := #caller_location) {
	b := debug_buffer
	if b == nil do return
	at := int(b.used)
	room := DEBUG_BYTES - at - 8
	if room <= 0 {
		b.dropped += 1
		return
	}
	text := fmt.bprintf(b.data[at + 8:at + 8 + min(room, SAY_MAX)], format, ..args)
	p := debug_entry(.Say, slot, 4 + len(text))
	if p == nil do return
	put_u32(p, u32(loc.line))
}
