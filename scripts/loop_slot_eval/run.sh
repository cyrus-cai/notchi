#!/bin/sh
# Runs the real chat loop manager (LoopService.swift up to its views) on a
# simulated clock, over simulated days. The clock is the only thing replaced:
# every Date() reads it, and the test calls `fire` when a round is due.
#   scripts/loop_slot_eval/run.sh [folder with LoopService.swift]
set -e
here="$(cd "$(dirname "$0")" && pwd)"; src="${1:-$here/../../NotchGlass/Sources}"
resume="$(cd "$here/../../NotchGlass/Sources" 2>/dev/null && pwd || echo "$2")"
dir=$(mktemp -d)
trap 'rm -rf "$dir"; defaults delete notchi-slot-check >/dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/notchi-slot-check.plist"' EXIT
sed -e '/^\/\/ MARK: - Interval card/,$d' -e 's/Date()/Clock.now/g' -e 's/due\.timeIntervalSinceNow/due.timeIntervalSince(Clock.now)/' \
    -e 's/try await LoopInterval\.wait(until: next)/try await Task.sleep(for: .seconds(1e6))/' \
    -e 's/private func fire(/func fire(/' -e 's/private init()/init()/' -e 's/NetworkReachability\.shared\.isOnline ?/Clock.online ?/' \
    "$src/LoopService.swift" > "$dir/LoopService.swift"
swiftc -swift-version 5 -o "$dir/notchi-slot-check" "$here/main.swift" "$dir/LoopService.swift" "$resume/LoopResume.swift" 2>&1 | grep -A3 'error' || true
export CFFIXED_USER_HOME="$dir/home"; mkdir -p "$CFFIXED_USER_HOME/Library/Preferences"
TZ=America/New_York "$dir/notchi-slot-check"
