package main

// A bot module's shim (notes/modules.md): the seven procedures of sdk/README.md behind the
// module ABI. modules/build-bot.sh compiles it with the bot as the package "botsrc:bot",
// modules/abi.odin and one hook file (modules/hooks/), for WASI as a reactor, and meters it.
//
// The host (web/arena/host.js) calls, in this order:
//   _initialize(); _start()             the runtime; main keeps its context
//   abi_version(), abi_hash()           checked against the runner's
//   init(seed_lo, seed_hi)              bots_init, with a new Bots
//   attach(slot, team)                  bots_attach, for each of its three soldiers
//   input_ptr(n) -> ptr                 n bytes the host fills before new_round: the game's
//                                       settings (size_of(Game_Settings) bytes, the runner's),
//                                       then a u32 length and that many bytes of text: the map's
//                                       name, then the six players' names, a line each
//   view_ptr() -> ptr                   the View below: the host copies the runner's view of
//                                       the game (World, Round, Tick_Output) there, and sets
//                                       `fresh`, whenever the runner's view changes
//   new_round() -> 1|0                  loads the game (game_init, game_start_round on the
//                                       map, through WASI's files), takes the view, bots_new_round
//   loadout(slot) -> ptr                bots_loadout; a Loadout
//   commands() -> ptr                   bots_commands; MAX_PLAYERS Commands (the host reads its
//                                       own soldiers')
//   hear()                              bots_hear (the view taken first if fresh)
//   debug_ptr(), debug_len()            this tick's debug record (sdk/lib/debug.odin), cleared
//                                       at the start of each commands()
//   view_layout() -> ptr                i32s: View's offsets of world, round, output, and the sizes
//
// Every call but the first two runs under the meter (modules/meter.mjs): the host sets the
// global `fuel` before it, and a call that spends it all traps.

import "base:runtime"
import "core:mem"
import "core:strings"

import "sr:core/game"
import res "sr:core/resources"

import lib "sdk:lib"

import bot "botsrc:bot"

View :: struct {
	fresh:  u32, // set by the host when it has written the rest
	_:      u32,
	world:  game.World,
	round:  game.Round,
	output: game.Tick_Output,
}

@(private = "file")
st: struct {
	ctx:      runtime.Context,
	b:        ^bot.Bots,
	g:        ^game.Game,
	view:     ^View,
	loaded:   bool,
	input:    []u8,
	names:    [game.MAX_PLAYERS]string,
	commands: [game.MAX_PLAYERS]game.Command,
	loadout:  game.Loadout,
	debug:    ^lib.Debug_Buffer,
	layout:   [8]i32,
}

main :: proc() {
	st.ctx = context
	st.view = new(View)
	st.g = new(game.Game)
	st.debug = new(lib.Debug_Buffer)
	lib.debug_open(st.debug)
	st.layout = {
		i32(offset_of(View, world)),
		i32(offset_of(View, round)),
		i32(offset_of(View, output)),
		i32(size_of(game.World)),
		i32(size_of(game.Round)),
		i32(size_of(game.Tick_Output)),
		i32(size_of(game.Command)),
		i32(size_of(game.Game_Settings)),
	}
}

// the view, into the game the bot is handed, if the host wrote a new one
@(private = "file")
take_view :: proc() {
	v := st.view
	if v.fresh == 0 do return
	v.fresh = 0
	g := st.g
	mem.copy_non_overlapping(&g.world, &v.world, size_of(game.World))
	mem.copy_non_overlapping(&g.round, &v.round, size_of(game.Round))
	mem.copy_non_overlapping(&g.output, &v.output, size_of(game.Tick_Output))
	g.world.polymap = &g.polymap // the runner's pointer, made ours
}

@(export)
abi_version :: proc "c" () -> i32 {
	return ABI_VERSION
}

@(export)
abi_hash :: proc "c" () -> i32 {
	return i32(abi_compute_hash())
}

@(export)
view_layout :: proc "c" () -> [^]i32 {
	return &st.layout[0]
}

@(export)
view_ptr :: proc "c" () -> rawptr {
	return st.view
}

@(export)
debug_ptr :: proc "c" () -> rawptr {
	return &st.debug.data[0]
}

@(export)
debug_len :: proc "c" () -> i32 {
	return i32(st.debug.used)
}

@(export)
debug_dropped :: proc "c" () -> i32 {
	return i32(st.debug.dropped)
}

@(export)
input_ptr :: proc "c" (n: i32) -> rawptr {
	context = st.ctx
	if st.input != nil do delete(st.input)
	st.input = make([]u8, int(max(n, 1)))
	return raw_data(st.input)
}

@(export)
init :: proc "c" (seed_lo, seed_hi: u32) {
	context = st.ctx
	st.b = new(bot.Bots)
	bot.bots_init(st.b, u64(seed_lo) | u64(seed_hi) << 32)
}

@(export)
attach :: proc "c" (slot, team: i32) {
	context = st.ctx
	bot.bots_attach(st.b, game.Soldier_Id(slot), res.Team(team))
}

@(export)
new_round :: proc "c" () -> i32 {
	context = st.ctx
	g := st.g
	lib.debug_clear()
	n := size_of(game.Game_Settings)
	if len(st.input) < n + 4 do return 0
	settings: game.Game_Settings
	mem.copy_non_overlapping(&settings, raw_data(st.input), n)
	k := int(u32(st.input[n]) | u32(st.input[n + 1]) << 8 | u32(st.input[n + 2]) << 16 | u32(st.input[n + 3]) << 24)
	if n + 4 + k > len(st.input) do return 0
	text := strings.clone(string(st.input[n + 4:n + 4 + k]))
	lines := strings.split_lines(text)
	if len(lines) < 1 do return 0
	if !st.loaded {
		if !game.game_init(g, settings, authority = false) do return 0
		st.loaded = true
	}
	if !game.game_start_round(g, lines[0], 0) do return 0
	for i in 0 ..< game.MAX_PLAYERS do st.names[i] = lines[i + 1] if i + 1 < len(lines) else ""
	take_view()
	bot.bots_new_round(st.b, g)
	return 1
}

@(export)
loadout :: proc "c" (slot: i32) -> ^game.Loadout {
	context = st.ctx
	take_view()
	st.loadout = bot.bots_loadout(st.b, st.g, game.Soldier_Id(slot))
	return &st.loadout
}

@(export)
commands :: proc "c" () -> ^game.Command {
	context = st.ctx
	take_view()
	lib.debug_clear()
	st.commands = {}
	bot.bots_commands(st.b, st.g, &st.names, &st.commands)
	return &st.commands[0]
}

@(export)
hear :: proc "c" () {
	context = st.ctx
	take_view()
	bot.bots_hear(st.b, st.g)
}

// the anchors' debug hook (modules/hooks/): read only, run by a trusted host unmetered
@(export)
debug_hook :: proc "c" () {
	context = st.ctx
	hook(st.b, st.g)
}
