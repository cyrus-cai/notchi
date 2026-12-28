#!/bin/sh
# Drops sample files on the Notchi window's real views, off every screen
# (`WindowFileDropCheck`), in a copy of the app with a bundle id and a home of
# its own, so the user's settings, history and loops are not touched.
#   scripts/window-drop-check.sh <out-dir> [Notchi.app]
set -e
out="${1:?usage: window-drop-check.sh <out-dir> [Notchi.app]}"; app="${2:-/Applications/Notchi.app}"
mkdir -p "$out"; out="$(cd "$out" && pwd)"
dir=$(mktemp -d); id=notchi-drop-check
trap 'rm -rf "$dir"; defaults delete $id >/dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$id.plist"' EXIT
ditto --norsrc --noextattr "$app" "$dir/Check.app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $id" "$dir/Check.app/Contents/Info.plist"
codesign --force --sign - "$dir/Check.app"
mkdir "$dir/home"
CFFIXED_USER_HOME="$dir/home" perl -e 'alarm 90; exec @ARGV' "$dir/Check.app/Contents/MacOS/Notchi" --check-window-drop "$out"
