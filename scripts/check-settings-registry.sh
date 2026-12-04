#!/usr/bin/env bash
#
# Guard: newly added `UserDefaults.standard` or `@AppStorage` lines in
# `NotchGlass/Sources/` must either belong to a key registered in
# `SettingsRegistry.swift` or carry an inline `// internal-state: <reason>`
# comment on the same line.
#
# Only inspects added lines in the current working tree (staged + unstaged
# against HEAD) so existing internal-state keys don't create false positives.
#
set -euo pipefail

cd "$(dirname "$0")/.."

python3 - <<'PY'
import re, subprocess, sys
from pathlib import Path

registry_path = Path("NotchGlass/Sources/SettingsRegistry.swift")
if not registry_path.exists():
    print("✗ SettingsRegistry.swift not found.", file=sys.stderr)
    sys.exit(1)

registry_text = registry_path.read_text(encoding="utf-8")
# Collect all string literals inside `defaultsKeys: [...]` declarations.
registered_keys = set()
for m in re.finditer(r'defaultsKeys\s*:\s*\[([^\]]*)\]', registry_text):
    for key in re.findall(r'"([^"]+)"', m.group(1)):
        registered_keys.add(key)

# Inspect added lines in tracked files (staged + unstaged vs HEAD) plus any
# untracked Swift files under NotchGlass/Sources/.
diff = subprocess.run(
    ["git", "diff", "-U0", "HEAD", "--", "NotchGlass/Sources/"],
    capture_output=True, text=True, check=False
).stdout

pattern = re.compile(r'(\bUserDefaults\.standard\b|@AppStorage\b)')
literal_key = re.compile(r'(?:forKey:\s*|@AppStorage\(\s*)"([^"]+)"')

violations = []
current_file = None
current_line = 0

def check_line(path, lineno, line):
    if path == "NotchGlass/Sources/SettingsRegistry.swift":
        return
    stripped = line.lstrip()
    if stripped.startswith("//") or stripped.startswith("/*") or stripped.startswith("*"):
        return
    code_part = line.split("//", 1)[0]
    if not pattern.search(code_part):
        return
    if "internal-state:" in line:
        return
    m = literal_key.search(code_part)
    if m and m.group(1) in registered_keys:
        return
    violations.append(f"  {path}:{lineno}: {stripped.rstrip()}")

for raw in diff.splitlines():
    if raw.startswith("+++ b/"):
        current_file = raw[6:]
    elif raw.startswith("@@ "):
        m = re.search(r'\+(\d+)', raw)
        if m:
            current_line = int(m.group(1))
    elif raw.startswith("+") and not raw.startswith("+++"):
        if current_file and current_file.endswith(".swift"):
            check_line(current_file, current_line, raw[1:])
        current_line += 1

untracked = subprocess.run(
    ["git", "ls-files", "--others", "--exclude-standard", "--", "NotchGlass/Sources/"],
    capture_output=True, text=True, check=False
).stdout.splitlines()

for path in untracked:
    if not path.endswith(".swift") or path == "NotchGlass/Sources/SettingsRegistry.swift":
        continue
    for lineno, line in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
        check_line(path, lineno, line)

if violations:
    print("✗ Unregistered `UserDefaults.standard` / `@AppStorage` found in new changes:", file=sys.stderr)
    for v in violations:
        print(v, file=sys.stderr)
    print("  Register the setting's key in SettingsRegistry.swift (`defaultsKeys`), or add `// internal-state: <reason>` on that line.", file=sys.stderr)
    sys.exit(1)

print(f"✓ Settings registry guard passed ({len(registered_keys)} registered defaults keys).")
PY
