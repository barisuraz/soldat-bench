#!/bin/bash
# The WebAssembly side, as CI runs it (and anyone on Linux x86_64 or macOS who wants the exact
# modules the website plays):
#
#   tools/ci-build.sh setup                 wasi-sdk 34, binaryen 133 into ~/.cache/soldat-bench,
#                                           and Odin's WASI root from the `odin` on the PATH (dev-2026-09)
#   tools/ci-build.sh bot <folder> <out>    bots/<login>/<name> -> a metered module
#   tools/ci-build.sh house                 house/ -> site/arena/modules/<name>.wasm
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TC="${SOLDAT_BENCH_TOOLCHAIN:-$HOME/.cache/soldat-bench}"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) WS=x86_64-linux; BY=x86_64-linux ;;
  Linux-aarch64) WS=arm64-linux; BY=aarch64-linux ;;
  Darwin-arm64) WS=arm64-macos; BY=arm64-macos ;;
  Darwin-x86_64) WS=x86_64-macos; BY=x86_64-macos ;;
  *) echo "no toolchain for $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
export WASI_SDK="$TC/wasi-sdk-34.0-$WS" BINARYEN="$TC/binaryen-version_133" FLAGRUN_ODIN_ROOT="$TC/odin-wasi" FLAGRUN_ROOT="$ROOT"
setup() {
  mkdir -p "$TC"
  [ -x "$WASI_SDK/bin/wasm-ld" ] || curl -fsSL "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-34/wasi-sdk-34.0-$WS.tar.gz" | tar -xz -C "$TC"
  [ -x "$BINARYEN/bin/wasm-opt" ] || curl -fsSL "https://github.com/WebAssembly/binaryen/releases/download/version_133/binaryen-version_133-$BY.tar.gz" | tar -xz -C "$TC"
  if [ ! -x "$FLAGRUN_ODIN_ROOT/odin" ]; then
    local o; o="$(dirname "$(readlink -f "$(command -v odin)" 2>/dev/null || command -v odin)")"
    bash "$ROOT/runner/setup-odin.sh" "$o" "$FLAGRUN_ODIN_ROOT"
  fi
  "$FLAGRUN_ODIN_ROOT/odin" version
  # the website's modules are built with LLVM 20 (Odin's dev-2026-09 release): an Odin built
  # against an older LLVM makes modules that cost far more instructions, and the bots run out
  local llvm; llvm="$("$FLAGRUN_ODIN_ROOT/odin" report 2>/dev/null | sed -n 's/.*Backend: *LLVM \([0-9][0-9]*\).*/\1/p' | head -1)"
  echo "LLVM ${llvm:-unknown}"
  [ "${llvm:-0}" -ge 20 ] || { echo "this Odin is built with LLVM ${llvm:-unknown}: use the dev-2026-09 release (LLVM 20)" >&2; exit 1; }
}
case "${1:-}" in
  setup) setup ;;
  bot) [ -x "$FLAGRUN_ODIN_ROOT/odin" ] || setup >&2; "$ROOT/runner/build-bot.sh" "$2/bot" "$3" ;;
  house)
    [ -x "$FLAGRUN_ODIN_ROOT/odin" ] || setup >&2
    for a in fr-nav flagrun-v2 flagrun-v2-mid flagrun-v2-max; do
      HOOK=flagrun "$ROOT/runner/build-bot.sh" "$ROOT/house/$a/bot" "$ROOT/site/arena/modules/$a.wasm" &
    done; wait ;;
  *) sed -n '2,10p' "$0"; exit 2 ;;
esac
