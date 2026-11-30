#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
command -v xcodebuild >/dev/null
command -v xcodegen >/dev/null
xcodebuild -version
xcodegen generate --spec project.yml
mkdir -p build
if [[ -z "${TEST_DESTINATION:-}" ]]; then
  SIMULATOR_ID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; data=json.load(sys.stdin); print(next(d["udid"] for ds in data["devices"].values() for d in ds if d["name"].startswith("iPhone") and d.get("isAvailable",False)))')"
  TEST_DESTINATION="platform=iOS Simulator,id=$SIMULATOR_ID"
fi
# A fixed result path makes CI artifact collection deterministic; never overwrite evidence.
if [[ -e build/WorkMenuSmoke.xcresult ]]; then
  echo 'build/WorkMenuSmoke.xcresult already exists; use a clean workspace.' >&2
  exit 2
fi
TEST_FILTER="${1:-NeiroInteractionUITests/WorkMenuTouchTests}"
xcodebuild test \
  -project Neiro.xcodeproj -scheme NeiroInteractions -configuration Debug \
  -destination "$TEST_DESTINATION" \
  -derivedDataPath build/WorkMenuSmokeDerivedData \
  -resultBundlePath build/WorkMenuSmoke.xcresult \
  "-only-testing:${TEST_FILTER}" \
  -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO SWIFT_STRICT_CONCURRENCY=complete \
  2>&1 | tee build/WorkMenuSmoke.log
