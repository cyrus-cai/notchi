#!/usr/bin/env python3
"""Fails when a language in Localization.swift lacks a key English has, or when
a translation's placeholders (%@, %lld, {bot}) differ from the English text.

    python3 scripts/check-translations.py [Localization.swift]
"""
import pathlib
import re
import sys

SOURCES = pathlib.Path(__file__).resolve().parent.parent / "NotchGlass" / "Sources"
LANGUAGES = ["en", "zhHans", "zhHant", "ja", "ko", "fr", "es"]
TABLE = re.compile(r"static (?:let|var) (" + "|".join(LANGUAGES) + r"): \[String: String\]")
STRING = r'"((?:[^"\\]|\\.)*)"'
ENTRY = re.compile(r"//[^\n]*|" + STRING + r"\s*:\s*" + STRING + r"|" + STRING)
PLACEHOLDER = re.compile(r"%(?:(\d+)\$)?(ll|l)?([@dufsx])|(\{[a-zA-Z]+\})|(%%)")

# Keys no code reads any more. They are not translated; using one again means
# taking it off this list and translating it.
UNUSED = set("""
about.discord
about.github
about.music
agent.followUp.interrupt.help
agent.picker.model
bubble.cancelQueued
bubble.queued
bubble.sendNow
detached.continueInNotch
detached.continueInNotch.help
detached.task.cancel
detached.thread.title
feishu.tag
general.shortcut.reserved
general.shortcut.reset
memory.delete
memory.empty
memory.enable
memory.forget.confirm
memory.instruct
memory.scanning
model.footer.openrouter.host
nono.balance
nono.empty
nono.more
nono.opening
notes.error.fallback
recent.filter.clear
recent.settings
result.copyToContinue
shortcuts.promptAction.more
shortcuts.promptAction.openIn.notch.short
shortcuts.promptAction.openIn.window.short
shortcuts.promptAction.window.context.drop
shortcuts.promptAction.window.noSelection
survey.source.bilibili
survey.source.xiaohongshu
""".split())

# Shown in English on purpose, or not decided yet.
ENGLISH = {("zhHans", "license.stamp.founding"), ("zhHans", "result.jevPinned")}


def tables(text):
    heads = list(TABLE.finditer(text))
    out = {}
    for head, following in zip(heads, heads[1:] + [None]):
        body = text[head.end() : following.start() if following else len(text)]
        out[head[1]] = {m[1]: m[2] for m in ENTRY.finditer(body) if m[1] is not None}
    return out


def placeholders(value):
    """Which argument each placeholder reads, and as what. Where the text does
    not number its arguments, the order counts. {bot} may be left out."""
    found, position = set(), 0
    for m in PLACEHOLDER.finditer(value):
        if m[3]:
            position += 1
            found.add((m[1] or str(position), (m[2] or "") + m[3]))
        elif m[4] and m[4] != "{bot}":
            found.add(m[4])
    return found


def main():
    path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else SOURCES / "Localization.swift"
    strings = tables(path.read_text())
    problems = [f"{name}: table not found" for name in LANGUAGES if name not in strings]
    english = strings.get("en", {})
    code = "".join(p.read_text() for p in SOURCES.glob("*.swift") if p.name != "Localization.swift")
    problems += [f"{key}: is used again, take it off UNUSED" for key in sorted(UNUSED) if f'"{key}"' in code]
    for name in LANGUAGES[1:]:
        table = strings.get(name, {})
        for key, value in english.items():
            if key not in table:
                if key not in UNUSED and (name, key) not in ENGLISH:
                    problems.append(f"{name}: {key} is missing")
            elif placeholders(table[key]) != placeholders(value):
                problems.append(f"{name}: {key} has other placeholders than English: {table[key]!r} / {value!r}")
        problems += [f"{name}: {key} is not in English" for key in table if key not in english]
    if problems:
        print("\n".join(problems), file=sys.stderr)
        print(f"check-translations: {len(problems)} problem(s)", file=sys.stderr)
        return 1
    print(f"check-translations: {len(english)} keys, {len(LANGUAGES)} languages, {len(UNUSED)} unused keys skipped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
