#!/bin/bash
# The Odin root bots are built with: a stock Odin release (dev-2026-09, Soldat Reloaded's own release) with the
# WASI overlay (odin-overlay/, ten files) put over a copy of it. The release is not changed.
#
#   ./setup-odin.sh <odin release folder> <new root folder>
#   export FLAGRUN_ODIN_ROOT=<new root folder>
#
# The copy is a clone on macOS (APFS: no space used) and hard links on Linux when the two
# folders share a file system; the overlay's files replace links of their own, so nothing is
# written through into the release.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <odin release folder> <new root folder>" >&2; exit 2; }
HERE="$(cd "$(dirname "$0")" && pwd)"
OVERLAY="$HERE/odin-overlay"
[ -d "$OVERLAY" ] || OVERLAY="$HERE/kit/odin-overlay"
REL="$(cd "$1" && pwd)"
OUT="$2"
WANT="dev-2026-09-nightly:a2fb372"   # the dev-2026-09 release (Soldat Reloaded's); identical modules to the web port's dev-2026-10 nightly (28 Nov)
[ -x "$REL/odin" ] || { echo "no odin in $REL" >&2; exit 1; }
v="$("$REL/odin" version | awk '{print $NF}')"
[ "$v" = "$WANT" ] || echo "warning: this is Odin $v; bots are built with $WANT (another release may not build the game, or may build it differently)" >&2
[ ! -e "$OUT" ] || { echo "$OUT exists: give a new folder" >&2; exit 1; }
mkdir -p "$OUT"
case "$(uname)" in
  Darwin) cp -Rc "$REL"/. "$OUT"/ 2>/dev/null || cp -R "$REL"/. "$OUT"/ ;;
  *)      cp -al "$REL"/. "$OUT"/ 2>/dev/null || cp -a "$REL"/. "$OUT"/ ;;
esac
(cd "$OVERLAY" && find . -type f -name '*.odin') | while read -r f; do
  rm -f "$OUT/$f"
  mkdir -p "$(dirname "$OUT/$f")"
  cp "$OVERLAY/$f" "$OUT/$f"
done
echo "Odin root ready: $OUT ($("$OUT/odin" version))"
echo "export FLAGRUN_ODIN_ROOT=$(cd "$OUT" && pwd)"
