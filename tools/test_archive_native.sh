#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${NEIRO_ARCHIVE_TEST_BUILD:-$ROOT/build/archive-native-tests}"
cmake -S "$ROOT/NeiroApp/NativeArchive" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Debug -DENABLE_WERROR=OFF -DNEIRO_ARCHIVE_BUILD_TESTS=ON
cmake --build "$BUILD" --target neiro_archive_tests --parallel "${NEIRO_ARCHIVE_BUILD_JOBS:-4}"
"$BUILD/neiro_archive_tests" "$ROOT/NeiroApp/Tests/Resources/SubtitleArchives" "$BUILD/fixtures-output"
