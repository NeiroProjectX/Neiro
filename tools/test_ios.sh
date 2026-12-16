#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
command -v xcodebuild >/dev/null || { echo 'Xcode 16 or later is required.' >&2; exit 2; }
command -v xcodegen >/dev/null || { echo 'Install XcodeGen before testing.' >&2; exit 2; }
XCODE_MAJOR="$(xcodebuild -version | awk '/Xcode/{split($2,v,"."); print v[1]}')"
[[ "$XCODE_MAJOR" -ge 16 ]] || { echo 'Xcode 16 or later is required.' >&2; exit 2; }

if [[ -z "${TEST_DESTINATION:-}" ]]; then
  SIMULATOR_ID="$(xcrun simctl list devices available -j | python3 -c 'import json,sys; data=json.load(sys.stdin); print(next(d["udid"] for devices in data["devices"].values() for d in devices if d["name"].startswith("iPhone") and d.get("isAvailable", False)))')"
  TEST_DESTINATION="platform=iOS Simulator,id=$SIMULATOR_ID"
fi

xcodebuild -version
if [[ "${CI_SKIP_XCODEGEN:-0}" != 1 || ! -d Neiro.xcodeproj ]]; then
  xcodegen generate
fi
mkdir -p build
case "${TEST_RESULT_BUNDLE_PREFIX:-Tests}" in
  Tests|UIRegression) ;;
  *) echo 'Unsupported test result bundle prefix.' >&2; exit 2 ;;
esac
RESULT_BUNDLE="build/${TEST_RESULT_BUNDLE_PREFIX:-Tests}-$(date +%Y%m%d-%H%M%S)-$$.xcresult"
xcodebuild test \
  -project Neiro.xcodeproj -scheme Neiro -configuration Debug \
  -destination "$TEST_DESTINATION" \
  -derivedDataPath build/DerivedData \
  -resultBundlePath "$RESULT_BUNDLE" \
  -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 90 -maximum-test-execution-time-allowance 180 \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  SWIFT_STRICT_CONCURRENCY=complete "$@"
