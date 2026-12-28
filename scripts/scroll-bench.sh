#!/bin/bash
# Scroll timing in the running Debug Notchi, off screen (`OffscreenScrollBench`):
# nothing is restarted, shown or brought forward. The app builds the Notchi
# window's conversation in a window it never orders in, scrolls it a step at a
# time and times each step's layout, drawing and commit on the main thread.
#
#   scripts/scroll-bench.sh                 # steady scroll and fast flicks
#   scripts/scroll-bench.sh steady flick    # the modes to run, in order
#   WIDTH=830 scripts/scroll-bench.sh sidebar  # the window's Threads column opening and closing
#   PUSH=resize scripts/scroll-bench.sh flick  # the window changing height while the list moves
#   PUSH=beside scripts/scroll-bench.sh sidebar  # a stroke on the blank window beside the messages
#   scripts/scroll-bench.sh island          # the island opening, pulling into the thread and closing (CYCLES, default 3)
#   SAMPLE=closeThread OUT=/tmp/x scripts/scroll-bench.sh island  # a call graph of that phase, at /tmp/x.<cycle>.sample
#   SET=pages scripts/scroll-bench.sh island  # the model menu, Settings and the side page opening and closing
#   FRAMES=<dir> SPAN=420 WIDTH=1080 SET=light scripts/scroll-bench.sh grow  # pictures of the Notchi window growing out of the card
#   scripts/scroll-bench.sh changes         # the model changing CHURN times a second (default 20) with nothing open
#   CHURN=30 scripts/scroll-bench.sh stream  # an answer arriving, written to the thread CHURN times a second (default 4)
#   scripts/scroll-bench.sh save            # one save of the archive with the main thread on screen, in ms (temporary folder)
#   scripts/scroll-bench.sh firstshow       # bubbles in view without their glass when the Notchi window first comes up
#   FRAMES=<dir> scripts/scroll-bench.sh shots  # pictures of the list at five places
#
# Environment: SURFACE=window|card|notch (default window; card is the same list
# at the card's size), SPAN=<pt> (steady: only the last that many points),
# SECS (default 8), TABLE=0 (the SwiftUI stack instead of the AppKit list),
# REST=<s> (seconds at rest before the scroll), CHURN=<n> (notch: redraws of the page a second while it scrolls),
# NATIVE=0 (SwiftUI rows only), TUCK=0 (the card composer never folds),
# NAP=1 (island: leave the system free to delay the app's timers),
# RUNS (default 1), FRAMES=<dir> (sidebar: pictures of the slide, which slow it).
# Reads the user's current thread only. Measures main-thread work a step, not
# frame pacing or the window server.
set -u
WAIT=$(( (${SECS:-8} + 22) * 4 ))
# A cycle of the island takes 8 s, and one of its pages 12.
case " $* " in *" island "*) WAIT=$(( (${CYCLES:-3} * 13 + 10) * 4 )) ;; esac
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
    out="${OUT:-$(mktemp)}"
    rm -f "$out"
    "$POST" out="$out" mode="$mode" surface="${SURFACE:-window}" span="${SPAN:-}" churn="${CHURN:-}" rest="${REST:-}" width="${WIDTH:-}" frames="${FRAMES:-}" secs="${SECS:-8}" cycles="${CYCLES:-}" set="${SET:-}" sample="${SAMPLE:-}" log="${LOG:-}" speed="${SPEED:-}" nap="${NAP:-}" push="${PUSH:-}" \
      table="${TABLE:-1}" native="${NATIVE:-1}" tuck="${TUCK:-1}"
    for _ in $(seq 1 "$WAIT"); do [ -s "$out" ] && break; sleep 0.25; done
    cat "$out" 2>/dev/null || echo "mode=$mode error=timeout (is the running Notchi a Debug build with OffscreenScrollBench?)"
    rm -f "$out"
  done
done
