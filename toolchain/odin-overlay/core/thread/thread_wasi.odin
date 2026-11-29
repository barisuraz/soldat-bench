#+build wasi
package thread

// Added for the web build (web/build.sh): the browser gives the game one thread, so a
// thread started runs to its end there and then, on the stack of the one starting it.
// What the game does on threads (a request, which fails at once there) is short.

import "base:runtime"
import "core:strings"

_IS_SUPPORTED :: false

Thread_Os_Specific :: struct {}

_thread_priority_map := [Thread_Priority]i32{
	.Normal = 0,
	.Low = -2,
	.High = +2,
}

_create :: proc(procedure: Thread_Proc, priority := Thread_Priority.Normal, name: Maybe(string) = nil) -> ^Thread {
	t := new(Thread)
	if t == nil do return nil
	t.creation_allocator = context.allocator
	t.procedure = procedure
	t.name = name
	return t
}

_start :: proc(t: ^Thread) {
	if .Started in t.flags do return
	t.flags += {.Started}
	{
		init_context := t.init_context
		context = _select_context_for_thread(init_context)
		defer _maybe_destroy_default_temp_allocator(init_context)
		t.procedure(t)
	}
	t.flags += {.Done}
	if .Self_Cleanup in t.flags {
		free(t, t.creation_allocator)
	}
}

_is_done :: proc(t: ^Thread) -> bool {
	return .Done in t.flags
}

_join :: proc(t: ^Thread) {
	if .Joined in t.flags do return
	_start(t)
	t.flags += {.Joined}
}

_join_multiple :: proc(threads: ..^Thread) {
	for t in threads do _join(t)
}

_destroy :: proc(t: ^Thread) {
	_join(t)
	free(t, t.creation_allocator)
}

_terminate :: proc(thread: ^Thread, exit_code: int) {}

_yield :: proc() {}

_get_name :: proc(thread: ^Thread, allocator: runtime.Allocator, loc: runtime.Source_Code_Location) -> (string, runtime.Allocator_Error) {
	name := thread.name.? or_else "" if thread != nil else "main"
	return strings.clone(name, allocator, loc)
}

_set_name :: proc(thread: ^Thread, name: string) {}
