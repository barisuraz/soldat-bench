#+private
#+build wasi
package mem_virtual

// Added for the web build (web/build.sh): the browser has no virtual memory, so what is
// reserved is had at once, zeroed, from the heap; committing and protecting do nothing.

import "base:runtime"

_reserve :: proc "contextless" (size: uint, address_hint: uintptr) -> (data: []byte, err: Allocator_Error) {
	context = runtime.default_context()
	return runtime.mem_alloc(int(size), 4096)
}

_commit :: proc "contextless" (data: rawptr, size: uint) -> Allocator_Error {
	return nil
}

_decommit :: proc "contextless" (data: rawptr, size: uint) {}

_release :: proc "contextless" (data: rawptr, size: uint) {
	context = runtime.default_context()
	runtime.mem_free(data)
}

_protect :: proc "contextless" (data: rawptr, size: uint, flags: Protect_Flags) -> bool {
	return true
}

_map_file :: proc "contextless" (f: any, size: i64, flags: Map_File_Flags) -> (data: []byte, error: Map_File_Error) {
	return nil, .Map_Failure
}

_unmap_file :: proc "contextless" (data: []byte) {}
