#!/usr/bin/env bash
#
# Guard: forbid raw SwiftUI `ScrollView` in NotchGlass/Sources/.
#
# Every scrolling viewport must go through `NotchScrollView` (in
# DesignSystem.swift) so all clipped scroll edges share the same cubic
# `ScrollEdgeFade` dissolve by default.
#
# Genuine low-level exceptions (such as `NotchScrollView`'s own body or a
# custom pulled-height container that owns its fade mask) must carry an
# inline `// raw-scrollview: <reason>` comment on the same line.
#
set -euo pipefail

cd "$(dirname "$0")/.."

python3 - <<'PY'
import glob, re, sys

pattern = re.compile(r'\bScrollView\s*(\(|\{)')
violations = []

for path in sorted(glob.glob("NotchGlass/Sources/*.swift")):
    with open(path, encoding="utf-8") as f:
        for lineno, line in enumerate(f, 1):
            stripped = line.lstrip()
            if stripped.startswith("//") or stripped.startswith("/*") or stripped.startswith("*"):
                continue
            code_part = line.split("//", 1)[0]
            if not pattern.search(code_part):
                continue
            if "raw-scrollview:" in line:
                continue
            violations.append(f"  {path}:{lineno}: {stripped.rstrip()}")

if violations:
    print("✗ Raw `ScrollView` found — use `NotchScrollView` instead so edge fade stays unified:", file=sys.stderr)
    for v in violations:
        print(v, file=sys.stderr)
    print("  (If a low-level exception is truly required, add `// raw-scrollview: <reason>` on that line.)", file=sys.stderr)
    sys.exit(1)

print("✓ ScrollView guard passed (all scrolling viewports use NotchScrollView).")
PY
