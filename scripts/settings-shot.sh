#!/bin/bash
# Pictures of the Settings window's pages, drawn off screen by the running Debug
# Notchi (`OffscreenSettingsShot`): nothing is restarted, shown or brought
# forward, and the pointer and keyboard focus stay where they are.
#
#   scripts/settings-shot.sh <out-dir> [Page ...]
#
# Environment: LOOK=light|dark (default: the app's theme), WIDTH, HEIGHT.
set -u
OUT="${1:?usage: settings-shot.sh <out-dir> [Page ...]}"; shift
PAGES=("$@")
[ ${#PAGES[@]} -eq 0 ] && PAGES=(Model Chat Memories General Appearance Shortcuts Connect Channels Privacy About)
pgrep -x Notchi >/dev/null || { echo "Notchi is not running" >&2; exit 1; }
mkdir -p "$OUT"
HERE="$(cd "$(dirname "$0")" && pwd)"
POST="${TMPDIR:-/tmp}/notchi-settingsshot-post"
if [ ! -x "$POST" ] || [ "$HERE/settings-shot-post.swift" -nt "$POST" ]; then
  swiftc -O "$HERE/settings-shot-post.swift" -o "$POST" >/dev/null 2>&1 || { echo "could not build the poster" >&2; exit 1; }
fi
args=()
[ -n "${LOOK:-}" ] && args+=("look=$LOOK")
[ -n "${WIDTH:-}" ] && args+=("width=$WIDTH")
[ -n "${HEIGHT:-}" ] && args+=("height=$HEIGHT")
trap '"$POST" post close=1' EXIT
for page in "${PAGES[@]}"; do
  reply=$(mktemp); rm -f "$reply"
  "$POST" post open="$page" out="$reply" ${args[@]+"${args[@]}"}
  for _ in $(seq 1 40); do [ -s "$reply" ] && break; sleep 0.25; done
  [ -s "$reply" ] || { echo "$page: no reply (is the running Notchi a Debug build?)" >&2; exit 1; }
  read -r number rest < "$reply"; rm -f "$reply"
  "$POST" capture "$number" "$OUT/$page.png" && echo "$page $rest" || { echo "$page: capture failed" >&2; exit 1; }
done
