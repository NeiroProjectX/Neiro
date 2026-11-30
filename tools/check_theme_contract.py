#!/usr/bin/env python3
"""Check explicit shared-theme references without an Apple SDK or third-party packages.

This is a narrow source check, not Swift type checking or a substitute for xcodebuild.
"""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parent.parent
TYPES = {
    "NeiroTheme": "NeiroApp/Sources/DesignSystem/Theme.swift",
    "FloatingPanelTheme": "NeiroApp/Sources/DesignSystem/Components/FloatingPanel.swift",
    "NeiroLayout": "NeiroApp/Sources/DesignSystem/Components/AestheticStyles.swift",
}


def declared_members(type_name, relative):
    source = (ROOT / relative).read_text(encoding="utf-8")
    start = source.index("{", source.index("enum " + type_name)) + 1
    end, depth = start, 1
    while depth:
        if source[end] == "{":
            depth += 1
        elif source[end] == "}":
            depth -= 1
        end += 1
    return set(re.findall(r"static\s+(?:let|var|func)\s+(\w+)", source[start:end - 1]))


def main():
    members = {name: declared_members(name, path) for name, path in TYPES.items()}
    counts = dict.fromkeys(TYPES, 0)
    failures = []
    pattern = re.compile(r"\b(" + "|".join(TYPES) + r")\.(\w+)")
    paths = sorted((ROOT / "NeiroApp/Sources").rglob("*.swift"))
    paths += sorted((ROOT / "NeiroApp/Tests").rglob("*.swift"))
    for path in paths:
        for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if line.lstrip().startswith("//"):
                continue
            for type_name, member in pattern.findall(line):
                counts[type_name] += 1
                if member not in members[type_name]:
                    failures.append(f"{path.relative_to(ROOT)}:{line_number}: missing {type_name}.{member}")
    for name, count in counts.items():
        print(f"{name}: {count} explicit references checked")
    for failure in failures:
        print(failure)
    print(f"Missing shared-theme members: {len(failures)}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
