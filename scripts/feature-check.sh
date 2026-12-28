#!/bin/sh
# Runs `FeatureSelfCheck` (retry with pictures, keys while composing, long
# proactive messages) in a copy of the app with a bundle id and a home of its
# own, against a model server on this Mac that refuses every question. Quit
# Notchi first: two copies are not to run at once.
#   scripts/feature-check.sh <out-dir> <Notchi.app>
# CHECK_ONLY="jobs,loops" runs only those parts (`FeatureSelfCheck.run`).
set -e
out="${1:?usage: feature-check.sh <out-dir> <Notchi.app>}"; app="${2:?usage: feature-check.sh <out-dir> <Notchi.app>}"
if pgrep -x Notchi >/dev/null; then echo "Notchi is running" >&2; exit 2; fi
mkdir -p "$out"; out="$(cd "$out" && pwd)"; rm -f "$out"/request-*.json "$out/reply.json"
here="$(cd "$(dirname "$0")" && pwd)"
dir=$(mktemp -d); id=notchi-feature-check; server=
trap '[ -z "$server" ] || kill "$server" 2>/dev/null; rm -rf "$dir"; defaults delete $id >/dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$id.plist"' EXIT
python3 "$here/feature-check-server.py" "$out" > "$dir/port" & server=$!
while [ ! -s "$dir/port" ]; do sleep 0.1; done
ditto --norsrc --noextattr "$app" "$dir/Check.app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $id" "$dir/Check.app/Contents/Info.plist"
codesign --force --sign - "$dir/Check.app"
mkdir "$dir/home"
port="$(cat "$dir/port")"
# Nothing but the model server on this Mac can be reached: a view that asks an
# account or a page list for its state gets no answer.
wall='(version 1)(allow default)(deny network-outbound (remote ip "*:*"))(allow network-outbound (remote ip "localhost:'"$port"'"))'
CFFIXED_USER_HOME="$dir/home" perl -e 'alarm 900; exec @ARGV' sandbox-exec -p "$wall" "$dir/Check.app/Contents/MacOS/Notchi" --check-features "$out" "$port"
