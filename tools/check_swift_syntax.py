"""Parse changed Swift files; this is not an Apple SDK typecheck or an XCTest run.

Install tree-sitter and tree-sitter-swift in an isolated environment first.
Usage: python tools/check_swift_syntax.py [--base main] [path.swift ...]
"""
import argparse
from pathlib import Path
import subprocess
import sys

try:
    from tree_sitter import Language, Parser
    import tree_sitter_swift
except ImportError:
    sys.exit("Install tree-sitter and tree-sitter-swift; no syntax check was performed.")

ROOT = Path(__file__).resolve().parents[1]


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT).decode("utf-8").splitlines()


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--base", default="main")
    args.add_argument("paths", nargs="*")
    options = args.parse_args()
    paths = options.paths or (
        git("diff", "--name-only", "--diff-filter=ACMR", options.base, "--", "*.swift")
        + git("ls-files", "--others", "--exclude-standard", "--", "NeiroApp/**/*.swift")
    )
    parser = Parser(Language(tree_sitter_swift.language()))
    checked = 0
    failures = []
    for name in sorted(set(paths)):
        path = ROOT / name
        if path.suffix != ".swift" or not path.is_file():
            continue
        checked += 1
        source = path.read_bytes()
        root = parser.parse(source).root_node
        nodes = [root]
        while nodes:
            node = nodes.pop()
            if node.type == "ERROR" or node.is_missing:
                failures.append((name, node.start_point.row + 1, node.type))
            nodes.extend(reversed(node.children))
    for name, line, kind in failures:
        print(f"{name}:{line}: {kind}")
    print(f"Swift syntax: {checked} files, {len(failures)} parser errors; Apple typecheck not performed.")
    return 1 if failures or not checked else 0


if __name__ == "__main__":
    raise SystemExit(main())
