#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${NEIRO_ARCHIVE_TEST_BUILD:-$ROOT/build/archive-native-tests}"
STAMP_FILE="$BUILD/.native_tests.stamp"
EXPECTED_STAMP="$(python3 - "$ROOT" <<'PY'
import hashlib, pathlib, sys
root = pathlib.Path(sys.argv[1])
h = hashlib.sha256()
targets = [
    root / "tools/test_archive_native.sh",
    *sorted((root / "NeiroApp/NativeArchive").rglob("*")),
    *sorted((root / "NeiroApp/Tests/Resources/SubtitleArchives").rglob("*")),
]
for p in targets:
    if p.is_file():
        h.update(str(p.relative_to(root)).encode("utf-8"))
        h.update(b"\0")
        h.update(p.read_bytes())
        h.update(b"\0")
print(h.hexdigest())
PY
)"
if [[ "${FORCE_NATIVE_CHECKS:-0}" != 1 && -x "$BUILD/neiro_archive_tests" && -f "$STAMP_FILE" ]] && [[ "$(cat "$STAMP_FILE")" == "$EXPECTED_STAMP" ]]; then
  echo "Skipping unchanged native archive tests (cache stamp match)."
  exit 0
fi
cmake -S "$ROOT/NeiroApp/NativeArchive" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Debug -DENABLE_WERROR=OFF -DNEIRO_ARCHIVE_BUILD_TESTS=ON
cmake --build "$BUILD" --target neiro_archive_tests --parallel "${NEIRO_ARCHIVE_BUILD_JOBS:-4}"
"$BUILD/neiro_archive_tests" "$ROOT/NeiroApp/Tests/Resources/SubtitleArchives" "$BUILD/fixtures-output"
mkdir -p "$BUILD"
printf '%s\n' "$EXPECTED_STAMP" > "$STAMP_FILE"
