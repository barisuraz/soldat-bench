package stock

// The game's own bots behind Flagrun's bot interface, at difficulty 10 with their
// original aim: the ladder's bottom rung, and the smallest example of the interface.
// bots/stock-aimbot is the same with aimbot_bots.

import stock "sr:core/bots"
import "sr:core/game"
import res "sr:core/resources"

Bots :: struct {
	inner:    stock.Bots,
	profiles: []res.Bot_Profile,
	rng:      game.Rng,
	loadouts: [game.MAX_PLAYERS]game.Loadout,
}

// The stock bots write a thing's interest into the world they read, so they are handed
// the game itself (the build defines CAND_SHARED or OPP_SHARED for a package with this).
SHARED_WORLD :: true

DIFFICULTY :: 10
AIMBOT :: false

bots_init :: proc(b: ^Bots, seed: u64) {
	b.rng = {seed if seed != 0 else 1}
	b.profiles = res.bot_profiles_load(game.DATA_DIR)
	stock.bots_init(&b.inner, {difficulty = DIFFICULTY, aimbot = AIMBOT, miss_chance = 5}, nil, nil)
}

bots_attach :: proc(b: ^Bots, slot: game.Soldier_Id, team: res.Team) {
	profile := &b.profiles[game.rng_below(&b.rng, len(b.profiles))]
	b.loadouts[slot] = {primary = profile.favourite, secondary = profile.secondary}
	stock.bots_attach(&b.inner, slot, profile, game.rng_next(&b.rng))
}

bots_new_round :: proc(b: ^Bots, g: ^game.Game) {
	stock.bots_new_round(&b.inner)
}

bots_loadout :: proc(b: ^Bots, g: ^game.Game, slot: game.Soldier_Id) -> game.Loadout {
	return b.loadouts[slot]
}

bots_commands :: proc(b: ^Bots, g: ^game.Game, names: ^[game.MAX_PLAYERS]string, commands: ^[game.MAX_PLAYERS]game.Command) {
	stock.bots_commands(&b.inner, g, names, commands)
}

bots_hear :: proc(b: ^Bots, g: ^game.Game) {
	stock.bots_hear(&b.inner, g)
}
