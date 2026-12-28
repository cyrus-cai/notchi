#!/bin/sh
# Builds the real loop manager (LoopService.swift up to its views) with stubs,
# and runs it twice in one throwaway home, the second run being the restart.
set -e
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
# Defaults go to the real home whatever CFFIXED_USER_HOME says: a name of its
# own, removed afterwards.
trap 'rm -rf "$dir"; defaults delete notchi-loop-check >/dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/notchi-loop-check.plist"' EXIT
sed '/^\/\/ MARK: - Interval card/,$d' NotchGlass/Sources/LoopService.swift > "$dir/LoopService.swift"
swiftc -swift-version 5 -o "$dir/notchi-loop-check" scripts/loop_resume_eval/main.swift "$dir/LoopService.swift" \
    NotchGlass/Sources/LoopResume.swift 2>&1 | grep 'error' || true
export CFFIXED_USER_HOME="$dir/home"
mkdir -p "$CFFIXED_USER_HOME/Library/Preferences"
"$dir/notchi-loop-check" one
sleep 2
"$dir/notchi-loop-check" two
