#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
if [[ "${REGRESSION_SCOPE:-ui}" == full ]]; then
  python3 tools/check_localization_keys.py
  python3 tools/check_strings_and_dimensions.py
  python3 tools/check_theme_contract.py
  python3 tools/test_archive_paths.py --compiler "$(xcrun --find clang++)"
  bash tools/test_audio_dsp.sh
  NEIRO_DSP_SANITIZER=undefined bash tools/test_audio_dsp.sh
  bash tools/test_archive_native.sh
  export TEST_RESULT_BUNDLE_PREFIX=UIRegression
  exec bash tools/test_ios.sh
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
  raise 'REGRESSION_SCOPE must be ui, listening-player or source-media'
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
# Darwin 同时验证生产 DSP 与未定义行为；失败仍保留到本轮最终退出码。
bash tools/test_audio_dsp.sh || regression_status=$?
NEIRO_DSP_SANITIZER=undefined bash tools/test_audio_dsp.sh || regression_status=$?

# 运行一个检查，把它自己的输出原样打出来；失败时额外用 `failed` 前缀重述一遍。
# 前缀是有意为之：本车道输出被重定向进 ui-tests.log，工作流的诊断步骤只 grep
# 含 "error:|failed" 的行，脚本自己的 FAIL 文本会被吞掉（本轮就因此只看到
# "41 项失败"却看不到是哪个键）。重述后诊断步骤能直接把原因显示出来。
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
# 放在脚本而不是单元测试：单元测试读本地化资源会在测试目标里因
# "文件存在但格式不可读"而失败，纯文本比对不依赖 bundle，才能稳定复现。
run_visible_check "localization key check failed" bash tools/test_localization_keys.sh || regression_status=$?

# 本步的输出会被工作流重定向进 ui-tests.log，而诊断步骤只 tail 最后 30 行 "Executed"，
# 于是"某个测试在跑的时候进程崩了"这种失败看不到**崩在哪个用例**，只能看到总计数
# 仍然是 0 failures（崩溃不计入失败计数）。这里额外把关键行回显到标准输出，
# 让下一次诊断直接显示崩溃点/失败用例名。
XCODE_LOG="$ROOT/build/ui-regression-xcodebuild.log"
mkdir -p "$ROOT/build"
xcodebuild test \
  -project Neiro.xcodeproj -scheme Neiro -configuration Debug \
  -destination "$TEST_DESTINATION" \
  -derivedDataPath build/UIRegressionDerivedData \
  -resultBundlePath "build/UIRegression-$(date +%Y%m%d-%H%M%S)-$$.xcresult" \
  -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO SWIFT_STRICT_CONCURRENCY=complete \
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
