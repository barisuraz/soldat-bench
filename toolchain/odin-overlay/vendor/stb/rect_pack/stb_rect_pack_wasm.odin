#+build wasm32, wasm64p32
package stb_rect_pack

// The web build (web/build.sh) links wasi-libc, the C library stb is given there: Odin's
// libc shim, which this file brought in, would be a second one.
