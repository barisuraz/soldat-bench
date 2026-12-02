package bot

import "sr:core/game"
import res "sr:core/resources"
import "sr:core/utils"

Vec2 :: utils.Vec2

TEAM_SLOTS :: 3

// Navigation travel-time field indices in Nav_State
FIELD_OWN_BASE_FLAGGER  :: i32(0) // goal = own flag base, carrying_flag = true  (Only_Flaggers / Not_Flaggers / Hurts_Flaggers aware)
FIELD_OWN_BASE_NORMAL   :: i32(1) // goal = own flag base, carrying_flag = false (Blocker / Retriever / Escort)
FIELD_ENEMY_BASE_NORMAL :: i32(2) // goal = enemy flag base, carrying_flag = false (Breaker)
FIELD_DYN_0             :: i32(3) // dynamic goal 0 (e.g. enemy carrier / loose enemy flag / standoff perch)
FIELD_DYN_1             :: i32(4) // dynamic goal 1 (e.g. loose own flag / medikit / intercept point)
NAV_TOTAL_FIELDS        :: 5
NAV_DYN_FIELDS          :: 2      // dyn_req[0] -> FIELD_DYN_0, dyn_req[1] -> FIELD_DYN_1
NAV_UNREACHABLE         :: f32(1e8)
MAX_STANDOFF_SPOTS      :: 4
MAX_HAZARDS             :: 32

// Deterministic SplitMix64 RNG (fast, 0-dependency, bit-identical across native & wasm32)
Bot_Rng :: struct {
	state: u64,
}

rng_seed :: proc(r: ^Bot_Rng, seed: u64) {
	r.state = seed if seed != 0 else 0x9E3779B97F4A7C15
}

rng_u64 :: proc(r: ^Bot_Rng) -> u64 {
	r.state += 0x9E3779B97F4A7C15
	z := r.state
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

rng_u32 :: proc(r: ^Bot_Rng) -> u32 {
	return u32(rng_u64(r) >> 32)
}

rng_f32 :: proc(r: ^Bot_Rng) -> f32 {
	return f32(rng_u32(r) >> 8) * (1.0 / f32(1 << 24))
}

rng_int :: proc(r: ^Bot_Rng, n: i32) -> i32 {
	if n <= 1 do return 0
	return i32(rng_u32(r) % u32(n))
}

Dyn_Field_Req :: struct {
	active:        bool,
	goal_pos:      Vec2,
	carrying_flag: bool,
}

Map_Metrics :: struct {
	width:              f32,
	height:             f32,
	base_to_base_ticks: f32,
	openness:           f32, // [0..1] fraction of long sightlines (>550 px)
	verticality:        f32, // [0..1] vertical span / climb ratio between bases
	tight_corridors:    bool,
	long_sightlines:    bool,
	standoff_spots:     [MAX_STANDOFF_SPOTS]Vec2, // safe perches in own half for carrier kiting
	standoff_count:     i32,
}

Hazard_Kind :: enum u8 {
	Frag_Grenade,
	Rocket_M79,  // LAW or M79 explosive in flight
	Fast_Bullet, // dangerous enemy bullet ray
}

Hazard :: struct {
	kind:         Hazard_Kind,
	owner:        game.Soldier_Id,
	pos:          Vec2,
	vel:          Vec2,
	explode_pos:  Vec2, // predicted detonation point for Frag_Grenade / Rocket_M79
	ticks_left:   i32,  // ticks until detonation or impact
	blast_radius: f32,  // 85 Frag, 64 LAW/M79, ~18 bullet corridor
	peak_damage:  f32,
}

Enemy_Sight :: struct {
	active:       bool,
	slot:         game.Soldier_Id,
	pos:          Vec2,
	vel:          Vec2,
	weapon:       res.Weapon,
	ammo_est:     i32,
	reloading:    bool,
	cease_fire:   i32,
	health:       f32,
	danger_score: f32, // [0..2] elevated for ready Barrett / LAW / Minigun / Ruger77
}

Threat_Map :: struct {
	hazards:      [MAX_HAZARDS]Hazard,
	hazard_count: i32,
	enemies:      [game.MAX_PLAYERS]Enemy_Sight,
}

Role :: enum u8 {
	Breaker,   // offensive base-breaker / primary flag grabber
	Carrier,   // carrying enemy flag: score, kite in standoff, take medikit, or relay pass
	Blocker,   // body-blocking own home flag pole (<4 px) to physically deny enemy grabs
	Hunter,    // intercepting enemy flag carrier along their return path
	Retriever, // rushing our loose dropped flag to touch-return it
	Escort,    // clearing ahead of carrier / holding pass-receive lane / standoff bodyguard
}

Goal_Kind :: enum u8 {
	Base_Field,    // follow static field_idx (0..2) + terminal goal_pos
	Dynamic_Field, // follow dynamic field_idx (3..4) + terminal goal_pos
	Hold_Point,    // micro-camp exact goal_pos (e.g. flag-pole block or standoff perch)
}

Tactical_Order :: struct {
	role:            Role,
	goal_kind:       Goal_Kind,
	field_idx:       i32,
	goal_pos:        Vec2,
	goal_vel:        Vec2, // velocity of moving target for rollout lead
	goal_radius:     f32,
	carrying_flag:   bool,
	hold_ground:     bool, // penalize drifting off goal_pos unless dodging lethal blast
	prefer_crouch:   bool,
	urgency:         f32,  // [0.5 .. 2.5] travel-time progress weight
	safety_weight:   f32,  // [0.0 .. 2.5] enemy LOS & hazard avoidance weight
	focus_target:    i32,  // preferred enemy slot (-1 = any)
	want_flag_throw: bool, // execute Flag_Throw this tick if clear
	flag_throw_aim:  Vec2, // world aim point for Flag_Throw
	step_budget:     i32,  // max lib.sim_step calls for this soldier this tick
	hard_stop_fuel:  i64,  // lib.instructions_left() floor for this soldier
}

Position_Hint :: struct {
	active:             bool,
	anchor_pos:         Vec2,
	ideal_dist:         f32,
	weight:             f32,  // [0.0 .. 1.5]
	want_cover:         bool, // break LOS while reloading / cycling bolt / critical HP
	must_ground_crouch: bool, // grounded crouch/prone required to wind up & fire LAW
	crouch_duel:        bool, // crouch in mid-range duel (smaller profile, less spread/bink, melee immunity)
	evade_melee:        bool,
	evade_melee_pos:    Vec2,
	combat_aim_active:  bool, // enemy shootable now -> pin rollout aim & never block gunfire with backward backflip
	combat_aim:         Vec2, // world aim point toward active combat target
}

Move_Plan :: struct {
	buttons:         game.Buttons, // movement buttons: Left, Right, Jump, Crouch, Prone, Jet
	aim_lock:        bool,         // rollout wants specific facing (backflip trigger / Roll_Back)
	aim_lock_strict: bool,         // true during Roll_Back (weapon cannot fire anyway) or mandatory backflip start
	locked_aim:      Vec2,
	next_pos:        Vec2,         // exact post-soldier_integrate body.pos this tick
	next_vel:        Vec2,         // exact post-soldier_integrate body.velocity this tick
	steps_spent:     i32,
	expected_hurt:   f32,
}

Budget_State :: struct {
	virtual_bank:    i64, // deterministic bank [0 .. 2_400_000_000], starts full, keeps native == WASM
	last_tick:       u32,
	tick_fuel_start: i64,
	tick_step_pool:  i32,
	high_leverage:   bool,
}

Macro_State :: struct {
	orders:              [game.MAX_PLAYERS]Tactical_Order,
	prev_roles:          [game.MAX_PLAYERS]Role,
	slot_index:          [game.MAX_PLAYERS]i32, // 0..2 for our 3 slots; -1 for others
	enemy_respawn_ticks: [game.MAX_PLAYERS]i32,
	standoff_ticks:      i32,
	last_pass_tick:      u32,
}

Bots :: struct {
	team:     res.Team,
	mine:     [game.MAX_PLAYERS]bool,
	my_slots: [TEAM_SLOTS]game.Soldier_Id,
	my_count: i32,
	rng:      Bot_Rng,
	budget:   Budget_State,
	macro:    Macro_State,
	threat:   Threat_Map,
	nav:      Nav_State,
	combat:   Combat_State,
}
