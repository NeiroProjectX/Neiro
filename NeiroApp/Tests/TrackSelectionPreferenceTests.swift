import XCTest
@testable import Neiro

/// F04 弱网"秒开脱水优先"选轨顺序策略测试。
final class TrackSelectionPreferenceTests: XCTestCase {

    private let defaultOrder = TrackSelectionPolicy.defaultAudioFormatOrderStorageValue

    /// 开关关闭时必须与既有规范化顺序逐项一致（零回归）。
    func testDisabledKeepsStoredOrderUnchanged() {
        let effective = TrackSelectionPolicy.effectiveAudioFormatOrder(
            storedValue: defaultOrder, preferLossyFormats: false)
        XCTAssertEqual(effective, TrackSelectionPolicy.audioFormatOrder(from: defaultOrder))
        XCTAssertEqual(effective.first, "flac")
    }

    /// 开关开启后所有有损格式必须排在所有无损格式之前。
    func testEnabledPutsEveryLossyFormatBeforeLossless() {
        let effective = TrackSelectionPolicy.effectiveAudioFormatOrder(
            storedValue: defaultOrder, preferLossyFormats: true)
        let lossyIndices = effective.enumerated()
            .filter { TrackSelectionPolicy.lossyAudioFormats.contains($0.element) }
            .map(\.offset)
        let losslessIndices = effective.enumerated()
            .filter { !TrackSelectionPolicy.lossyAudioFormats.contains($0.element) }
            .map(\.offset)
        XCTAssertEqual(lossyIndices.count, 4)
        XCTAssertEqual(losslessIndices.count, 2)
        XCTAssertLessThan(lossyIndices.max() ?? -1, losslessIndices.min() ?? Int.max)
    }

    /// 分组内部必须保持用户拖拽出来的相对顺序（稳定分区）。
    func testEnabledIsStableWithinEachGroup() {
        // 用户把顺序调成 opus → mp3 → wav → flac → aac → m4a
        let custom = "opus,mp3,wav,flac,aac,m4a"
        let effective = TrackSelectionPolicy.effectiveAudioFormatOrder(
            storedValue: custom, preferLossyFormats: true)
        XCTAssertEqual(effective, ["opus", "mp3", "aac", "m4a", "wav", "flac"])
    }

    /// 开关反复启停不得丢项或产生重复。
    func testTogglingNeverLosesOrDuplicatesFormats() {
        let enabled = TrackSelectionPolicy.effectiveAudioFormatOrder(
            storedValue: defaultOrder, preferLossyFormats: true)
        let disabledAgain = TrackSelectionPolicy.effectiveAudioFormatOrder(
            storedValue: enabled.joined(separator: ","), preferLossyFormats: false)
        XCTAssertEqual(Set(disabledAgain), Set(TrackSelectionPolicy.defaultAudioFormats))
        XCTAssertEqual(disabledAgain.count, TrackSelectionPolicy.defaultAudioFormats.count)
        // 关闭后被提升过的有损组内部顺序被保留下来。
        XCTAssertEqual(disabledAgain, ["mp3", "opus", "m4a", "aac", "flac", "wav"])
    }

    /// 存储值缺失、含非法项或全为非法时必须回落默认顺序。
    func testInvalidStoredValueFallsBackToDefaults() {
        for stored in [nil, "", "   ", "xyz,flac,flac,FLAC", "flac,wav"] {
            let effective = TrackSelectionPolicy.effectiveAudioFormatOrder(
                storedValue: stored, preferLossyFormats: true)
            XCTAssertEqual(effective.count, TrackSelectionPolicy.defaultAudioFormats.count,
                           "stored=\(stored as Any)")
            XCTAssertEqual(Set(effective), Set(TrackSelectionPolicy.defaultAudioFormats))
        }
    }

    /// 大小写与空白必须被规范化，不允许漏判成"无损"。
    func testCaseAndWhitespaceAreNormalized() {
        let effective = TrackSelectionPolicy.effectiveAudioFormatOrder(
            storedValue: " MP3 , FLAC , Opus ", preferLossyFormats: true)
        XCTAssertEqual(effective.prefix(2).map { $0 }, ["mp3", "opus"])
    }

    /// 有损集合与默认格式表必须自洽（防止后续新增格式时忘记归类）。
    func testLossySetIsSubsetOfSupportedFormats() {
        XCTAssertTrue(TrackSelectionPolicy.lossyAudioFormats
            .isSubset(of: Set(TrackSelectionPolicy.defaultAudioFormats)))
    }
}
