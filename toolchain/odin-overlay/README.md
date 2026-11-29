# The WASI overlay for Odin

Bots are compiled with Odin **dev-2026-10-nightly:84bc3fc** for `wasi_wasm32`. That release's
own library lacks a few pieces for WASI (a terminal, threads, the time zone, virtual memory, and
`os` directory reading). These ten files are what the game's web build adds or replaces
(`soldat-web-reloaded/reloaded/web/odin-overlay`, copied here unchanged):

| file | over the release |
|---|---|
| `core/terminal/terminal_wasi.odin` | added: no terminal |
| `core/thread/thread_wasi.odin` | added: no threads |
| `core/thread/thread_other.odin` | replaced: its build tag leaves WASI out (4 lines) |
| `core/time/timezone/tz_wasi.odin` | added: UTC only |
| `core/mem/virtual/virtual_wasi.odin` | added: virtual memory over the heap |
| `core/mem/virtual/virtual_other.odin` | replaced: its build tag leaves WASI out (2 lines) |
| `core/os/dir_wasi.odin` | replaced: directory reading fixed (5 lines) |
| `vendor/stb/{image,truetype,rect_pack}/stb_*_wasm.odin` | replaced: keep Odin's libc shim out (bots cannot import vendor: kept for an identical root) |

`kit/setup-odin.sh <release> <root>` makes the root: a copy of the release (cloned on APFS,
hard-linked on Linux where it can, so it costs almost nothing) with these files in place. Never
write them into the release itself. Without the overlay a bot does not build:
`core/terminal/terminal.odin: Undeclared name: _is_terminal`.
