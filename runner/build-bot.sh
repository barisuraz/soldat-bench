#!/bin/bash
# Builds one bot as its own sandboxed, metered WebAssembly module (notes/modules.md).
#
#   runner/build-bot.sh <bot.odin | package dir> <out.wasm>
#
#   <bot.odin>     one file (its package is the bot; `package bot` by convention)
#   <package dir>  a bot package, e.g. bots/flagrun-v2/bot
#
# Steps: the shim (runner/shim.odin + abi.odin + a hook) around the bot's seven procedures,
# Odin for wasi_wasm32 (-build-mode:obj, -o:speed), wasm-ld with wasi-libc as a reactor,
# wasm-opt -O3, the meter (runner/meter.mjs), the checks (imports, exports, memory, size).
# Errors go to stderr as `file:line:col: message`; the exit code is non-zero on failure.
#
# The toolchain, from the environment (defaults: this Mac's):
#   FLAGRUN_ODIN_ROOT  the web port's Odin root with the WASI overlay (its `odin` binary inside)
#   WASI_SDK           wasi-sdk (bin/wasm-ld, share/wasi-sysroot, lib/clang/*/lib/...)
#   BINARYEN           binaryen (bin/wasm-opt)
#   NODE               node (for runner/meter.mjs)
#   FLAGRUN_ROOT       this repository (game/, sdk/, modules/); default: the script's parent
# Options, also from the environment:
#   HOOK=<name>        a debug hook from runner/hooks/<name>.odin (the anchors': flagrun-v2)
#   KEEP=1             keep the work directory (printed)
#   METER=0            no meter (for measuring its cost; such a module is refused by the host)
#   OPT=0              no wasm-opt
#   VERBOSE=1          say what it does and how long each step takes
set -uo pipefail

die() { echo "$*" >&2; exit 1; }
[ $# -eq 2 ] || die "usage: runner/build-bot.sh <bot.odin | package dir> <out.wasm>"
IN="$1"
OUTW="$2"
case "$OUTW" in /*) ;; *) OUTW="$PWD/$OUTW" ;; esac
case "$IN" in /*) ;; *) IN="$PWD/$IN" ;; esac

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${FLAGRUN_ROOT:-$(cd "$HERE/.." && pwd)}"
OR="${FLAGRUN_ODIN_ROOT:?set FLAGRUN_ODIN_ROOT to the WASI Odin (tools/ci-build.sh does)}"
W="${WASI_SDK:-$HOME/sdk/wasi}"
BINARYEN="${BINARYEN:-$HOME/sdk/binaryen}"
NODE="${NODE:-node}"
SYS="$W/share/wasi-sysroot"
HOOK="${HOOK:-none}"

[ -x "$OR/odin" ] || die "build-bot.sh:1:1: no Odin at $OR/odin (set FLAGRUN_ODIN_ROOT)"
[ -x "$W/bin/wasm-ld" ] || die "build-bot.sh:1:1: no wasm-ld at $W/bin (set WASI_SDK)"
[ -f "$HERE/hooks/$HOOK.odin" ] || die "build-bot.sh:1:1: no hook runner/hooks/$HOOK.odin"
RT="$(ls "$W"/lib/clang/*/lib/wasm32-unknown-wasip1/libclang_rt.builtins.a 2>/dev/null | head -1 || true)"
[ -n "$RT" ] || RT="$(ls "$W"/lib/clang/*/lib/wasip1/libclang_rt.builtins-wasm32.a 2>/dev/null | head -1 || true)"
[ -n "$RT" ] || die "build-bot.sh:1:1: no libclang_rt.builtins for wasm32 under $W/lib/clang"
COMMIT="$(cat "$ROOT/game/COMMIT" 2>/dev/null | tr -d '[:space:]')"
[ -n "$COMMIT" ] || COMMIT=unknown

now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000' 2>/dev/null || echo 0; }
T0=$(now_ms)
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/flagrun-bot.XXXXXX")" && pwd -P)" # the physical path, as Odin prints it
cleanup() { if [ "${KEEP:-0}" = 1 ]; then echo "kept $WORK" >&2; else rm -rf "$WORK"; fi; }
trap cleanup EXIT
say() { [ "${VERBOSE:-0}" = 1 ] && echo "[$(( $(now_ms) - T0 )) ms] $*" >&2; return 0; }

# the bot as the collection botsrc, package directory `bot`; a file's errors are told by its own path
mkdir -p "$WORK/botsrc/bot" "$WORK/main"
if [ -d "$IN" ]; then
  SRCDIR="$(cd "$IN" && pwd)"
  ls "$SRCDIR"/*.odin >/dev/null 2>&1 || die "$IN:1:1: no .odin files in this directory"
  cp "$SRCDIR"/*.odin "$WORK/botsrc/bot/"
elif [ -f "$IN" ]; then
  SRCDIR="$(cd "$(dirname "$IN")" && pwd)"
  case "$IN" in *.odin) ;; *) die "$IN:1:1: a bot is an .odin file or a package directory" ;; esac
  cp "$IN" "$WORK/botsrc/bot/$(basename "$IN")"
else
  die "$IN:1:1: no such file or directory"
fi
cp "$HERE/shim.odin" "$HERE/abi.odin" "$WORK/main/"
cp "$HERE/hooks/$HOOK.odin" "$WORK/main/hook.odin"

# Odin's errors, `path(line:col) Error: message`, as `path:line:col: error: message`, with the
# copied bot's paths given back as the caller's. An error in the shim means the bot lacks one of
# the seven procedures or has another signature: it is told at the bot's first line. The lines
# after each (the source and a caret, a suggestion) are kept, indented with a tab.
BOTREF="$IN"; [ -d "$IN" ] && BOTREF="$(ls "$SRCDIR"/*.odin | head -1)"
errors() {
  sed -E \
    -e "s#$WORK/botsrc/bot/#$SRCDIR/#g" \
    -e 's#^([^ 	(][^(]*)\(([0-9]+):([0-9]+)\) (Syntax )?Error: *#\1:\2:\3: error: #' \
    -e 's#^([^ 	(][^(]*)\(([0-9]+):([0-9]+)\) Warning: *#\1:\2:\3: warning: #' \
    -e "s#^$WORK/main/shim.odin:[0-9]+:[0-9]+: error: '([a-z_]+)' is not declared by 'bot'.*#$BOTREF:1:1: error: the bot does not declare \1 (the seven procedures: sdk/README.md)#" \
    -e "s#^$WORK/main/[a-z]+.odin:[0-9]+:[0-9]+: error: (.*)#$BOTREF:1:1: error: \1 (in the module's shim: are the seven procedures' signatures those of sdk/README.md?)#" \
    -e "s#$WORK/#build/#g" >&2
}

# The WebAssembly features, named rather than left to the LLVM Odin was built with: without
# bulk-memory (LLVM 18's default) every copy and fill is a loop the meter charges instruction by
# instruction, and a bot that copies the game world to look ahead costs three to four times as much
ODIN_FEATURES="bulk-memory,nontrapping-fptoint,sign-ext,mutable-globals,multivalue,reference-types"
say "compile"
[ -d "$ROOT/game/core/game" ] || die "build-bot.sh:1:1: no game source at $ROOT/game/core (set FLAGRUN_ROOT)"
cd "$WORK"
ODIN_ROOT="$OR" PATH="$W/bin:$PATH" "$OR/odin" build "$WORK/main" \
  "-collection:sr=$ROOT/game" "-collection:sdk=$ROOT/sdk" "-collection:botsrc=$WORK/botsrc" \
  -define:GAME_COMMIT="$COMMIT" -o:speed -target:wasi_wasm32 -build-mode:obj \
  -target-features:"$ODIN_FEATURES" \
  -out:"$WORK/bot.o" > "$WORK/odin.log" 2>&1
code=$?
if [ $code -ne 0 ] || [ ! -f "$WORK/bot.o" ]; then
  errors < "$WORK/odin.log"
  exit 1
fi
[ -s "$WORK/odin.log" ] && errors < "$WORK/odin.log"

say "link"
EXPORTS=(_initialize _start abi_version abi_hash view_layout view_ptr debug_ptr debug_len debug_dropped
  input_ptr init attach new_round loadout commands hear debug_hook)
EX=(); for e in "${EXPORTS[@]}"; do EX+=("--export=$e"); done
"$W/bin/wasm-ld" -o "$WORK/linked.wasm" "$SYS/lib/wasm32-wasip1/crt1-reactor.o" "$WORK/bot.o" \
  -L"$SYS/lib/wasm32-wasip1" -lc -lm "$RT" "${EX[@]}" --export=__stack_pointer \
  --stack-first -z stack-size=8388608 --initial-memory=33554432 --max-memory=268435456 --gc-sections \
  > "$WORK/ld.log" 2>&1 || { sed -E 's#^wasm-ld: (error|warning): #build-bot.sh:1:1: link: #' "$WORK/ld.log" >&2; exit 1; }

FEAT=(--enable-bulk-memory --enable-nontrapping-float-to-int --enable-sign-ext --enable-mutable-globals --enable-multivalue --enable-reference-types)
# -O3, written in tree form (--no-stack-ir): the meter counts binaryen's instructions, and a
# StackIR binary would not read back as the same tree (see runner/meter.mjs); OPT=0 only
# rewrites it in that form
PASSES=(-O3); [ "${OPT:-1}" = 0 ] && PASSES=()
say "wasm-opt ${PASSES[*]+"${PASSES[*]}"}"
"$BINARYEN/bin/wasm-opt" ${PASSES[@]+"${PASSES[@]}"} --no-stack-ir "${FEAT[@]}" "$WORK/linked.wasm" -o "$WORK/opt.wasm" > "$WORK/opt.log" 2>&1 \
  || { sed 's#^#build-bot.sh:1:1: wasm-opt: #' "$WORK/opt.log" >&2; exit 1; }

say "meter and check"
MOPT=(); [ "${METER:-1}" = 0 ] && MOPT=(--no-meter)
"$NODE" "$HERE/meter.mjs" "$WORK/opt.wasm" "$WORK/out.wasm" --check ${MOPT[@]+"${MOPT[@]}"} > "$WORK/meter.log" 2>&1 \
  || { sed 's#^#build-bot.sh:1:1: #' "$WORK/meter.log" >&2; exit 1; }
mkdir -p "$(dirname "$OUTW")"
cp "$WORK/out.wasm" "$OUTW"
say "done: $(wc -c < "$OUTW" | tr -d ' ') bytes; $(cat "$WORK/meter.log")"
exit 0
