package flagrun_sdk

// The instruction clock, from inside a bot module (notes/modules.md, "The time control"): what
// is left of this tick's balance (the tick's increment and the bank) for the call running now.
// An anytime search can stop on it instead of on a count of its own. Outside a module (the
// native harness, the linked arena) there is no clock and it says max(i64).

when ODIN_OS == .WASI {
	foreign import flagrun "flagrun"

	@(default_calling_convention = "c")
	foreign flagrun {
		@(link_name = "fuel_left")
		_fuel_left :: proc() -> i64 ---
	}

	instructions_left :: proc() -> i64 {
		return _fuel_left()
	}
} else {
	instructions_left :: proc() -> i64 {
		return max(i64)
	}
}
