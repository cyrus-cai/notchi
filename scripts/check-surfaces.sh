#!/usr/bin/env bash
#
# Guard: the island, the menu bar card and the Notchi window draw one
# conversation from one model. Three rules keep them from drifting apart:
#
# 1. A message row is drawn by `ChatRow` (MenuBarChat.swift) and nowhere
#    else outside the island's own page. The card and the window share it, so
#    a fix to a row reaches both.
# 2. `MenuBarChat` is built only by the card (ContentView.swift) and the
#    window (WorkspaceWindow.swift).
# 3. A new open/show flag for a menu or picker on `NotchModel` is seen by
#    every mounted surface at once (0.9.28's model menu opened in the notch and
#    in the hidden card). New ones belong to the view that opens them, as
#    `@State`. A flag that really is shared needs `// surface-shared: <reason>`
#    on its line, and `NotchBody` must gate it with `ownsSharedMenus`.
#
set -euo pipefail

cd "$(dirname "$0")/.."

python3 - <<'PY'
import glob, re, sys

violations = []

def code_lines(path):
    with open(path, encoding="utf-8") as f:
        for lineno, line in enumerate(f, 1):
            stripped = line.lstrip()
            if stripped.startswith("//") or stripped.startswith("*") or stripped.startswith("/*"):
                continue
            yield lineno, line, line.split("//", 1)[0]

row = re.compile(r'\bChatRow\s*\(')
chat = re.compile(r'\bMenuBarChat\s*\(\s*model\s*:')
for path in sorted(glob.glob("NotchGlass/Sources/*.swift")):
    name = path.rsplit("/", 1)[-1]
    for lineno, line, code in code_lines(path):
        if row.search(code) and name != "MenuBarChat.swift":
            violations.append(f"  {path}:{lineno}: ChatRow is built only in MenuBarChat.swift: {line.strip()}")
        if chat.search(code) and name not in ("ContentView.swift", "WorkspaceWindow.swift"):
            violations.append(f"  {path}:{lineno}: MenuBarChat is built only by the card and the window: {line.strip()}")

# The menu and picker flags that were on the model before this guard. Each is
# gated by `ownsSharedMenus` or owned by one surface's code path.
known = {
    "isModelPickerOpen", "showModelPicker", "showAgentPicker", "showAskModelPicker",
    "showAgentFolderPicker", "showLoopIntervalPicker", "isResultMetadataMenuOpen",
    "isAttachMenuOpen", "isCardMoreMenuOpen", "isResultMoreMenuOpen", "isOpen",
    "isFolderPickerOpen", "isScreenCaptureOpen", "isCardPositionMenuOpen",
}
flag = re.compile(r'@Published\s+(?:private\(set\)\s+)?var\s+((?:show|is)\w*(?:Menu|Picker|Open))\b')
for lineno, line, code in code_lines("NotchGlass/Sources/NotchModel.swift"):
    m = flag.search(code)
    if m and m.group(1) not in known and "surface-shared:" not in line:
        violations.append(f"  NotchGlass/Sources/NotchModel.swift:{lineno}: new shared menu flag `{m.group(1)}`: "
                          "keep it as @State in the view that opens it, or mark `// surface-shared: <reason>`")

# The window keeps its own menu state: binding a model menu flag there opens
# the same menu in the card or the island too.
bound = re.compile(r'\$model\.(?:show|is)\w*(?:Menu|Picker)\w*')
for lineno, line, code in code_lines("NotchGlass/Sources/WorkspaceWindow.swift"):
    if bound.search(code):
        violations.append(f"  NotchGlass/Sources/WorkspaceWindow.swift:{lineno}: the window binds a shared model menu flag: {line.strip()}")

if violations:
    print("✗ Surface guard failed:", file=sys.stderr)
    for v in violations:
        print(v, file=sys.stderr)
    sys.exit(1)
print("✓ Surface guard passed (one row, one chat, no new shared menu flags).")
PY
