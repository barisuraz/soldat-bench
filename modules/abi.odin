package main

// The bot module ABI's layout check (notes/modules.md), one source compiled into both sides:
// the runner (arena/, built by arena/build.sh) and every bot module (modules/shim.odin, built
// by modules/build-bot.sh). Each side exports abi_hash(); the host refuses a bot whose hash is
// not the runner's. The hash covers the sizes and the field offsets of everything copied
// between the two memories (World, Round, Tick_Output, Game_Settings, Command, Loadout, and
// the soldier, bullet and thing records inside World), the pointer size, and the game commit
// (-define:GAME_COMMIT=<hash>, from GAME_COMMIT).

import "sr:core/game"
import res "sr:core/resources"

ABI_VERSION :: 1
GAME_COMMIT :: #config(GAME_COMMIT, "unknown")

abi_compute_hash :: proc "contextless" () -> u32 {
	h: u32 = 2166136261
	mix :: proc "contextless" (h: ^u32, v: uintptr) {
		x := u32(v)
		for _ in 0 ..< 4 {
			h^ = (h^ ~ (x & 0xff)) * 16777619
			x >>= 8
		}
	}
	mix(&h, ABI_VERSION)
	mix(&h, size_of(rawptr))
	mix(&h, size_of(int))
	mix(&h, size_of(game.World))
	mix(&h, offset_of(game.World, tick))
	mix(&h, offset_of(game.World, rng))
	mix(&h, offset_of(game.World, rules))
	mix(&h, offset_of(game.World, soldiers))
	mix(&h, offset_of(game.World, corpses))
	mix(&h, offset_of(game.World, bullets))
	mix(&h, offset_of(game.World, things))
	mix(&h, offset_of(game.World, things_asked))
	mix(&h, offset_of(game.World, gifts))
	mix(&h, offset_of(game.World, heard))
	mix(&h, offset_of(game.World, kills_asked))
	mix(&h, offset_of(game.World, placed))
	mix(&h, offset_of(game.World, spawns_set))
	mix(&h, size_of(game.Soldier))
	mix(&h, size_of(game.Corpse))
	mix(&h, size_of(game.Bullet))
	mix(&h, size_of(game.Thing))
	mix(&h, size_of(game.Round))
	mix(&h, offset_of(game.Round, time_left))
	mix(&h, offset_of(game.Round, captures))
	mix(&h, size_of(game.Tick_Output))
	mix(&h, offset_of(game.Tick_Output, rulings))
	mix(&h, offset_of(game.Tick_Output, judged))
	mix(&h, size_of(game.Event))
	mix(&h, size_of(game.Ruling))
	mix(&h, size_of(game.Game_Settings))
	mix(&h, offset_of(game.Game_Settings, weapons))
	mix(&h, size_of(res.Weapon_Table))
	mix(&h, size_of(game.Command))
	mix(&h, offset_of(game.Command, buttons))
	mix(&h, offset_of(game.Command, aim))
	mix(&h, size_of(game.Loadout))
	mix(&h, game.MAX_PLAYERS)
	commit := GAME_COMMIT
	for i in 0 ..< len(commit) do mix(&h, uintptr(commit[i]))
	return h
}
