#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

STAMP_DIR="${NEIRO_NATIVE_STAMP_DIR:-$ROOT/build/DerivedData/NativeCheckStamps}"

# 基于输入文件与脚本内容生成 SHA-256 印章；当原生 C/C++ 文件未变化且缓存命中时跳过重复编测。
run_stamped_native_check() {
  local stamp_name="$1"
  local input_spec="$2"
  shift 2
  local stamp_file="$STAMP_DIR/${stamp_name}.stamp"
  local expected_stamp
  expected_stamp="$(python3 - "$ROOT" "$input_spec" <<'PY'
import hashlib, pathlib, sys
root = pathlib.Path(sys.argv[1])
paths = [p for p in sys.argv[2].split("|") if p]
h = hashlib.sha256()
for rel in sorted(paths):
    p = root / rel
    if p.is_file():
        h.update(rel.encode("utf-8"))
        h.update(b"\0")
        h.update(p.read_bytes())
        h.update(b"\0")
print(h.hexdigest())
PY
)"
  if [[ "${FORCE_NATIVE_CHECKS:-0}" != 1 && -f "$stamp_file" ]] && [[ "$(cat "$stamp_file")" == "$expected_stamp" ]]; then
    echo "Skipping unchanged native check ($stamp_name)."
    return 0
  fi
  if "$@"; then
    mkdir -p "$STAMP_DIR"
    printf '%s\n' "$expected_stamp" > "$stamp_file"
    return 0
  fi
  return $?
}

run_audio_dsp_suite() {
  bash tools/test_audio_dsp.sh
  NEIRO_DSP_SANITIZER=undefined bash tools/test_audio_dsp.sh
}

test_filter_args=()
if [[ -n "${TEST_FILTER:-}" ]]; then
  IFS=', ' read -r -a _raw_filters <<< "${TEST_FILTER}"
  for _item in "${_raw_filters[@]}"; do
    [[ -n "$_item" ]] || continue
    if [[ "$_item" == -only-testing:* || "$_item" == -skip-testing:* ]]; then
      test_filter_args+=("$_item")
    elif [[ "$_item" == */* ]]; then
      test_filter_args+=("-only-testing:$_item")
    else
      test_filter_args+=("-only-testing:NeiroTests/$_item")
    fi
  done
fi

if [[ "${REGRESSION_SCOPE:-ui}" == full ]]; then
  export NEIRO_ARCHIVE_CACHE_DIR="${NEIRO_ARCHIVE_CACHE_DIR:-$ROOT/build/DerivedData/ArchiveNativeCache}"
  if [[ -z "${TEST_FILTER:-}" || "${FORCE_NATIVE_CHECKS:-0}" == 1 ]]; then
    echo "=== Static checks & native C/C++ tests ==="
    python3 tools/check_localization_keys.py
    python3 tools/check_strings_and_dimensions.py
    python3 tools/check_theme_contract.py
    run_stamped_native_check \
      "archive_paths" \
      "NeiroApp/NativeArchive/NeiroArchive.cpp|tools/test_archive_paths.py" \
      python3 tools/test_archive_paths.py --compiler "$(xcrun --find clang++)"
    run_stamped_native_check \
      "audio_dsp" \
      "NeiroApp/Sources/Services/AudioDSPCore.h|NeiroApp/Sources/Services/AudioDSPCore.c|tools/audio_dsp_tests.c|tools/test_audio_dsp.sh" \
      run_audio_dsp_suite
    bash tools/test_archive_native.sh
  else
    echo "=== Skipping full native C/C++ checks for filtered run (TEST_FILTER=${TEST_FILTER}) ==="
  fi
  echo "=== Running iOS XCTest suite ==="
  export TEST_RESULT_BUNDLE_PREFIX=UIRegression
  exec bash tools/test_ios.sh "${test_filter_args[@]+"${test_filter_args[@]}"}"
fi
if [[ "${REGRESSION_SCOPE:-ui}" == integration ]]; then
  export TEST_RESULT_BUNDLE_PREFIX=UIRegression
  exec bash tools/test_integration.sh
fi
command -v xcodebuild >/dev/null
command -v xcodegen >/dev/null
xcodebuild -version

# 仅编译所选测试组；完整套件由 test_ios.sh 执行。
SPEC_PATH="$(mktemp "$ROOT/.ui-regression.XXXXXX")"
cleanup() {
  local result=$?
  trap - EXIT
  if ! rm -f -- "$SPEC_PATH"; then
    echo 'Failed to remove temporary regression spec.' >&2
    if [[ $result -eq 0 ]]; then result=1; fi
  fi
  if ! xcodegen generate --spec project.yml; then
    echo 'Failed to restore the complete project.' >&2
    if [[ $result -eq 0 ]]; then result=1; fi
  fi
  exit "$result"
}
trap cleanup EXIT
ruby -ryaml -rjson - "$SPEC_PATH" <<'RUBY'
spec = YAML.load_file('project.yml')
files = case ENV.fetch('REGRESSION_SCOPE', 'ui')
when 'core'
  Dir.glob('NeiroApp/Tests/**/*.swift').sort.filter_map do |path|
    rel = path.delete_prefix('NeiroApp/Tests/')
    next if File.read(path, encoding: 'UTF-8').include?('UIHostingController')
    rel
  end
when 'source-media'
  %w[
    ExternalSourceNativeMediaTests.swift
    Asmr18FansPlaybackTests.swift
  ]
when 'listening-player'
  integration = JSON.parse(File.read('tools/integration-tests.json'))
  %w[
    ListeningSessionMergeTests.swift
    ListeningStatisticsIntegrationTests.swift
    ListeningStatisticsRuntimeFixTests.swift
    ListeningSummaryHeroTests.swift
    ListeningSummaryPanelRegressionTests.swift
    BatchSessionDeletionTests.swift
    SessionDeletionTests.swift
    WindowMiniPlayerOverlayTests.swift
    WorkContextMenuTests.swift
    SortOptionsTests.swift
    SleepTimerDraftTests.swift
    SleepTimerIntegrationTests.swift
  ] + integration.fetch('suites').map { |name| "#{name}.swift" } + integration.fetch('supportFiles')
when 'ui'
  %w[
  AppearanceSettingsTests.swift
  AppearancePresentationTests.swift
  FloatingPanelLifecycleTests.swift
  SortOptionsTests.swift
  PageRequestGenerationTests.swift
  ClipboardFeedbackLayoutTests.swift
  MiniPlayerContentLayoutTests.swift
  NeiroMenuPresentationStateTests.swift
  WorkContextMenuTests.swift
  NeiroCompactMenuLayoutTests.swift
  NeiroAnchoredMenuLifecycleTests.swift
  NeiroRefreshableTests.swift
  SettingsSymbolTests.swift
  SettingsPresentationTests.swift
  InteractionPreferencesTests.swift
  ArtworkPaletteTests.swift
  NeiroTextActionLayoutTests.swift
  PlaylistMetadataEditSessionTests.swift
  PlayerTransitionVisibilityTests.swift
  PlayerDetailPresentationTests.swift
  ModalPlayerPresentationTests.swift
  LyricsPresentationTests.swift
  FloatingPanelFittingTests.swift
  PanelKeyboardGeometryTests.swift
  TagSubmissionStateTests.swift
  PlayerTransitionGeometryTests.swift
  PlayerVerticalDragTests.swift
  UIHardeningTests.swift
  AppPrivacyPresentationTests.swift
  TrackSelectionPolicyTests.swift
  WorkMenuPageBackdropTests.swift
  WorkRelatedCardsLayoutTests.swift
  AudioEffectsSettingsStoreTests.swift
  AudioEffectGraphTests.swift
  AudioEffectGraphHarnessTests.swift
  AudioDSPFormatTests.swift
  AudioEffectsPlaybackIntegrationTests.swift
  AudioEffectsControlTests.swift
  AudioEffectsPanelLayoutTests.swift
  AudioEffectPresetTests.swift
  AudioEffectFeatureToggleTests.swift
  MenuPlacementTests.swift
  ExternalSourceIdentityTests.swift
  ExternalPlayerIdentityTests.swift
  ExternalArtworkRequestTests.swift
  ExternalAudioTrackFactoryTests.swift
  ExternalModelConstructionTests.swift
  ExternalPlaybackQueueTests.swift
  ExternalPlaybackResolutionTests.swift
  ExternalFilePreviewTests.swift
  VideoPreviewPresentationTests.swift
  HLSPlaylistPlaybackTests.swift
  HLSAudioPreparationTests.swift
  MPEGTransportAudioExtractorTests.swift
  HLSAudioTestFixture.swift
  ExternalSourceNativeMediaTests.swift
  JapaneseAsmrSourceProviderTests.swift
  JapaneseAsmrVerificationTests.swift
  JapaneseAsmrVerificationViewTests.swift
  Asmr18FansSourceProviderTests.swift
  Asmr18FansPlaybackTests.swift
  ExternalSourceFilteringTests.swift
  SourceAudioChaptersTests.swift
  AsmrHentaiSourceProviderTests.swift
  ExternalSourcePaginationTests.swift
  ExternalSystemMediaPlaybackTests.swift
  ExternalAudioEffectsTests.swift
  FilePreviewAppearanceTests.swift
  ExternalSourceMetadataTests.swift
  ExternalSourcePresentationTests.swift
  HentaiAsmrSourceProviderTests.swift
  AListSourceProviderTests.swift
  AudioCacheExternalRouteTests.swift
  CachedWorksOfflineTests.swift
  AListDisplayNameTests.swift
  Support/FakeKeychain.swift
]
else
  raise 'REGRESSION_SCOPE must be core, ui, listening-player or source-media'
end
files = files.uniq
puts "Regression scope: #{ENV.fetch('REGRESSION_SCOPE', 'ui')} (#{files.length} test files)"
files.each { |name| raise "Missing test: #{name}" unless File.file?("NeiroApp/Tests/#{name}") }
resources = 'NeiroApp/Tests/Resources'
raise "Missing test resources: #{resources}" unless File.directory?(resources)
sources = files.map { |name| { 'path' => "NeiroApp/Tests/#{name}" } }
sources << { 'path' => resources, 'excludes' => ['SubtitleArchives'] }
archives = "#{resources}/SubtitleArchives"
sources << { 'path' => archives, 'type' => 'folder', 'buildPhase' => 'resources' } if File.directory?(archives)
spec.fetch('targets').fetch('NeiroTests')['sources'] = sources
File.write(ARGV.fetch(0), YAML.dump(spec))
RUBY
xcodegen generate --spec "$SPEC_PATH"
mkdir -p build
if [[ -z "${TEST_DESTINATION:-}" ]]; then
  SIMULATOR_ID="$(xcrun simctl list devices available -j | python3 -c 'import json,re,sys; devices=json.load(sys.stdin)["devices"]; runtimes=sorted(devices, key=lambda runtime: tuple(map(int,re.findall(r"\d+",runtime))), reverse=True); print(next(d["udid"] for runtime in runtimes for d in devices[runtime] if d["name"].startswith("iPhone") and d.get("isAvailable",False)))')"
  TEST_DESTINATION="platform=iOS Simulator,id=$SIMULATOR_ID"
fi
echo "Test destination: $TEST_DESTINATION"
regression_status=0
# Darwin 同时验证生产 DSP 与未定义行为，并在全部检查结束后返回非零退出码；DSP C 源码未变动时复用缓存印章。
run_stamped_native_check \
  "audio_dsp" \
  "NeiroApp/Sources/Services/AudioDSPCore.h|NeiroApp/Sources/Services/AudioDSPCore.c|tools/audio_dsp_tests.c|tools/test_audio_dsp.sh" \
  run_audio_dsp_suite || regression_status=$?

# 运行一个检查，把它自己的输出原样打出来；失败时额外用 `failed` 前缀重述一遍。
# 失败时额外输出 "failed" 前缀，确保仅筛选 error:|failed 的 CI 日志步骤能捕获具体失败键名。
run_visible_check() {
  local label="$1"
  shift
  local output
  if output="$("$@" 2>&1)"; then
    printf '%s\n' "$output"
    return 0
  fi
  printf '%s\n' "$output"
  printf '%s\n' "$label failed"
  printf '%s\n' "$output" | sed 's/^/  /'
  return 1
}

# 新增界面文案必须在 Base/en/ja 三张表里都存在且真被翻译过。
# 在构建前以纯文本核对 Base/en/ja 键集与译文，不依赖 Xcode 资源打包。
run_visible_check "localization key check failed" bash tools/test_localization_keys.sh || regression_status=$?

# 回显关键失败与崩溃行到标准输出，便于只抓取尾部摘要的 CI 日志步骤定位具体用例。
XCODE_LOG="$ROOT/build/ui-regression-xcodebuild.log"
mkdir -p "$ROOT/build"
only_count=0
has_skip=0
for arg in "${test_filter_args[@]+"${test_filter_args[@]}"}"; do
  case "$arg" in
    -only-testing:*) only_count=$((only_count + 1)) ;;
    -skip-testing:*) has_skip=1 ;;
  esac
done
# 标准 3 核 CI 虚拟机并发双模拟器易触发 CPU/IO/UI 渲染超时，默认单模拟器串行；高配环境可传 NEIRO_PARALLEL_WORKERS=2。
parallel_workers="${NEIRO_PARALLEL_WORKERS:-1}"
parallel_args=(-parallel-testing-enabled NO)
if [[ "$TEST_DESTINATION" == *"iOS Simulator"* && "$has_skip" -eq 0 && ( "$only_count" -eq 0 || "$only_count" -ge 2 ) && "$parallel_workers" =~ ^[0-9]+$ && "$parallel_workers" -gt 1 ]]; then
  parallel_args=(-parallel-testing-enabled YES -parallel-testing-worker-count "$parallel_workers")
fi
xcodebuild test \
  -project Neiro.xcodeproj -scheme Neiro -configuration Debug \
  -destination "$TEST_DESTINATION" \
  -derivedDataPath build/UIRegressionDerivedData \
  -resultBundlePath "build/UIRegression-$(date +%Y%m%d-%H%M%S)-$$.xcresult" \
  "${parallel_args[@]}" \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 180 -maximum-test-execution-time-allowance 300 \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO SWIFT_STRICT_CONCURRENCY=complete \
  "${test_filter_args[@]+"${test_filter_args[@]}"}" \
  2>&1 | tee "$XCODE_LOG" || regression_status=$?
grep -E "Fatal error|Test Case '.*' failed|error: -\[|Testing failed|TEST FAILED" "$XCODE_LOG" \
  | tail -20 | sed 's/^/  regression failure: /' || true

# 触摸测试按需启用，使用独立测试 App。
case "${RUN_INTERACTION_TESTS:-0}" in
  0) echo 'Interaction tests not requested; set RUN_INTERACTION_TESTS=1 when needed.' ;;
  1)
    xcodebuild test \
      -project Neiro.xcodeproj -scheme NeiroInteractions -configuration Debug \
      -destination "$TEST_DESTINATION" \
      -derivedDataPath build/UIRegressionDerivedData \
      -resultBundlePath "build/UIRegression-Interactions-$(date +%Y%m%d-%H%M%S)-$$.xcresult" \
      -parallel-testing-enabled NO \
      CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO SWIFT_STRICT_CONCURRENCY=complete || regression_status=$?
    ;;
  *) echo 'RUN_INTERACTION_TESTS must be 0 or 1.' >&2; exit 2 ;;
esac

# 所有已选择的测试均收集结果；任一失败仍阻止后续 Archive 与发布。
exit "$regression_status"
