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
# 若前置构建阶段已生成工程并写入 $RUNNER_TEMP/project.log，仅当工程缺失或落后于 project.yml 时重新生成，避免反复刷新时间戳触发增量重编。
if [[ "${CI_SKIP_XCODEGEN:-0}" != 1 ]]; then
  if [[ -n "${RUNNER_TEMP:-}" && -f "${RUNNER_TEMP}/project.log" && -f Neiro.xcodeproj/project.pbxproj && ! project.yml -nt Neiro.xcodeproj/project.pbxproj ]] && grep -q 'Created project' "${RUNNER_TEMP}/project.log"; then
    echo "Skipping redundant xcodegen generate (prepared earlier in CI job)."
  else
    xcodegen generate
  fi
fi
export NEIRO_ARCHIVE_CACHE_DIR="${NEIRO_ARCHIVE_CACHE_DIR:-$ROOT/build/DerivedData/ArchiveNativeCache}"
mkdir -p build
case "${TEST_RESULT_BUNDLE_PREFIX:-Tests}" in
  Tests|UIRegression) ;;
  *) echo 'Unsupported test result bundle prefix.' >&2; exit 2 ;;
esac
only_count=0
has_skip=0
for arg in "$@"; do
  case "$arg" in
    -only-testing:*)
      only_count=$((only_count + 1))
      ;;
    -skip-testing:*)
      has_skip=1
      ;;
  esac
done
# 标准 3 核 CI 虚拟机并发双模拟器易触发 CPU/IO/UI 渲染超时，默认单模拟器串行；高配环境可传 NEIRO_PARALLEL_WORKERS=2。
parallel_workers="${NEIRO_PARALLEL_WORKERS:-1}"
parallel_args=(-parallel-testing-enabled NO)
if [[ "$TEST_DESTINATION" == *"iOS Simulator"* && "$has_skip" -eq 0 && ( "$only_count" -eq 0 || "$only_count" -ge 2 ) && "$parallel_workers" =~ ^[0-9]+$ && "$parallel_workers" -gt 1 ]]; then
  parallel_args=(-parallel-testing-enabled YES -parallel-testing-worker-count "$parallel_workers")
fi
RESULT_BUNDLE="build/${TEST_RESULT_BUNDLE_PREFIX:-Tests}-$(date +%Y%m%d-%H%M%S)-$$.xcresult"
xcodebuild test \
  -project Neiro.xcodeproj -scheme Neiro -configuration Debug \
  -destination "$TEST_DESTINATION" \
  -derivedDataPath build/DerivedData \
  -resultBundlePath "$RESULT_BUNDLE" \
  "${parallel_args[@]}" \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 180 -maximum-test-execution-time-allowance 300 \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  SWIFT_STRICT_CONCURRENCY=complete "$@"
