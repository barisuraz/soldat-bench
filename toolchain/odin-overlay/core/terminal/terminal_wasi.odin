#+private
#+build wasi
package terminal

// Added for the web build (web/build.sh): the browser's console is no terminal.

_is_terminal :: proc "contextless" (handle: any) -> bool {
	return false
}

_init_terminal :: proc "contextless" () {
	color_depth = .None
	is_dumb     = true
}

_fini_terminal :: proc "contextless" () {}
