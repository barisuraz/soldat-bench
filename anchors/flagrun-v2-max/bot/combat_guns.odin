package flagrun_v2_3000

// The guns: the loadout of each life, reloading, switching to the secondary.

import "core:fmt"

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

// Build-time overrides for measuring (scratch/duel/mirror.py): a weapon's enum name.
FR_PRIMARY :: #config(T3000_FR_PRIMARY, "")
FR_SECONDARY :: #config(T3000_FR_SECONDARY, "")

weapon_named :: proc(name: string, fallback: res.Weapon) -> res.Weapon {
	if name == "" do return fallback
	for w in res.Weapon {
		n, _ := fmt.enum_value_to_string(w)
		if n == name do return w
	}
	return fallback
}

combat_loadout :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense, id: game.Soldier_Id) -> game.Loadout {
	if l, ok := c.force_loadout.?; ok do return l
	return {primary = weapon_named(FR_PRIMARY, .Desert_Eagles), secondary = weapon_named(FR_SECONDARY, .USSOCOM)}
}

// Reloads and changes, pressed one tick at a time (pulse), when no fight needs the gun.
gun_upkeep :: proc(c: ^Combat, g: ^game.Game, sense: ^Sense, id: game.Soldier_Id, order: ^Order, pulse: ^game.Buttons, nearest: Maybe(game.Soldier_Id), nearest_d: f32) {
	w := &g.world
	me := present_of(c, g, id)
	mind := &c.mine[id]
	weapon := &me.arsenal.primary
	other := &me.arsenal.secondary
	info := &g.resources.weapons[weapon.weapon]
	body := me.pose.body.id
	if body == .Change || body == .Throw || body == .Throw_Weapon || body == .Roll || body == .Roll_Back do return
	if .Fire in order.buttons do return

	// how near the nearest enemy is in ticks of its running at us
	danger := nearest_d / 4.0 // ticks for it to close at a bunny hop's ~5 px a tick
	fighting := nearest != nil && nearest_d < 700

	in_hand_main := weapon.weapon == mind.main
	if in_hand_main {
		// empty in a fight with a long reload left: the secondary is quicker
		if weapon.ammo == 0 && fighting do c.stats.empty_fights += 1
		if weapon.ammo == 0 && fighting && other.ammo > 0 && game.weapon_is_secondary(other.weapon) {
			left := weapon.reload_count
			if left > 45 && other.weapon != .LAW do pulse^ += {.Change}
			return
		}
		// a partial clip topped up while nobody is near
		if weapon.ammo > 0 && weapon.ammo < info.stats.ammo && weapon.fire_count == 0 {
			share := f32(weapon.ammo) / f32(info.stats.ammo)
			reload := f32(info.stats.reload_time)
			if nearest == nil || danger > reload * 1.2 {
				if share < 0.5 do pulse^ += {.Reload}
			}
		}
	} else {
		// the secondary in hand: back to the main gun when the fight is over or it is dry
		if !fighting || weapon.ammo == 0 {
			if nearest == nil || nearest_d > 500 || weapon.ammo == 0 do pulse^ += {.Change}
		}
	}
	_ :: utils
	_ :: res
}
