#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Compile the complete test target, then run the source/subtitle integration boundaries.
suite_names="$(ruby -rjson -e 'puts JSON.parse(File.read("tools/integration-tests.json")).fetch("suites")')"
test -n "$suite_names"
filters=()
while IFS= read -r test; do
  test -f "NeiroApp/Tests/$test.swift"
  filters+=("-only-testing:NeiroTests/$test")
done <<< "$suite_names"
bash tools/test_ios.sh "${filters[@]}"
