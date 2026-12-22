#!/bin/bash
# Scroll timing in the running Debug Notchi, off screen (`OffscreenScrollBench`):
# nothing is restarted, shown or brought forward. The app builds the Notchi
# window's conversation in a window it never orders in, scrolls it a step at a
# time and times each step's layout, drawing and commit on the main thread.
#
#   scripts/scroll-bench.sh                 # steady scroll and fast flicks
#   scripts/scroll-bench.sh steady flick    # the modes to run, in order
#   WIDTH=830 scripts/scroll-bench.sh sidebar  # the window's Threads column opening and closing
#
# Environment: SPAN=<pt> (steady: only the last that many points),
# SECS (default 8), TABLE=0 (the SwiftUI stack instead of the AppKit list),
# NATIVE=0 (SwiftUI rows only), TUCK=0 (the card composer never folds),
# RUNS (default 1), FRAMES=<dir> (sidebar: pictures of the slide, which slow it).
# Reads the user's current thread only. Measures main-thread work a step, not
# frame pacing or the window server.
set -u
MODES=("$@")
[ ${#MODES[@]} -eq 0 ] && MODES=(steady flick)
pgrep -x Notchi >/dev/null || { echo "Notchi is not running" >&2; exit 1; }
POST="${TMPDIR:-/tmp}/notchi-scrollbench-post"
SRC="$(cd "$(dirname "$0")" && pwd)/scroll-bench-post.swift"
if [ ! -x "$POST" ] || [ "$SRC" -nt "$POST" ]; then
  swiftc -O "$SRC" -o "$POST" >/dev/null 2>&1 || { echo "could not build the poster" >&2; exit 1; }
fi
for _ in $(seq 1 "${RUNS:-1}"); do
  for mode in "${MODES[@]}"; do
    out=$(mktemp)
    rm -f "$out"
    "$POST" out="$out" mode="$mode" span="${SPAN:-}" width="${WIDTH:-}" frames="${FRAMES:-}" secs="${SECS:-8}" \
      table="${TABLE:-1}" native="${NATIVE:-1}" tuck="${TUCK:-1}"
    for _ in $(seq 1 120); do [ -s "$out" ] && break; sleep 0.25; done
    cat "$out" 2>/dev/null || echo "mode=$mode error=timeout (is the running Notchi a Debug build with OffscreenScrollBench?)"
    rm -f "$out"
  done
done
