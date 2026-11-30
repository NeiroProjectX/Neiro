import XCTest
@testable import Neiro

/// 音轨标题显示层的纯函数测试。
/// 仅验证显示层剥离行为：扩展名剥离、复合后缀、未知后缀保留、空/空白回退、前缀不清理。
/// 不涉及 AudioTrack.title、文件树、字幕匹配或持久化。
final class TrackTitleFormatterTests: XCTestCase {
    // MARK: - 样例契约

    func testSingleAudioExtensionStripped() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "Track02_标题.mp3"), "Track02_标题")
    }

    func testCompoundSubtitleOverAudioStripped() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "Track02_标题.wav.vtt"), "Track02_标题")
    }

    func testUnknownMiddleSegmentPreserved() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "voice.final.mp3"), "voice.final")
    }

    func testUnknownExtensionPreserved() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "archive.part1"), "archive.part1")
    }

    func testExtensionOnlyNameFallsBackToOriginal() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: ".mp3"), ".mp3")
    }

    // MARK: - 单一扩展名全覆盖

    func testAllKnownAudioExtensionsStripped() {
        for ext in ["mp3", "m4a", "flac", "wav", "aac", "ogg", "opus", "wma"] {
            XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "song.\(ext)"), "song", "未剥离 \(ext)")
        }
    }

    func testAllKnownSubtitleExtensionsStripped() {
        for ext in ["vtt", "srt", "lrc"] {
            XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "song.\(ext)"), "song", "未剥离 \(ext)")
        }
    }

    // MARK: - 大小写不敏感

    func testUppercaseExtensionStripped() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "Song.MP3"), "Song")
    }

    func testMixedCaseExtensionStripped() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "Song.WaV"), "Song")
    }

    // MARK: - 复合后缀

    func testTripleCompoundSuffixStripped() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "title.mp3.vtt.srt"), "title")
    }

    func testCompoundExtensionOnlyFallsBackToOriginal() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: ".wav.vtt"), ".wav.vtt")
    }

    // MARK: - 未知后缀与点号名保留

    func testNoExtensionPreserved() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "Track02_标题"), "Track02_标题")
    }

    func testUnknownExtensionNotStripped() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "report.pdf"), "report.pdf")
    }

    func testDotPrefixedNameWithoutKnownExtPreserved() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: ".gitignore"), ".gitignore")
    }

    func testTrailingDotPreserved() {
        // 末尾点号后无内容 → 不视为扩展名，原样保留。
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "Song."), "Song.")
    }

    // MARK: - 前缀不清理

    func testTrackPrefixPreserved() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "Track02_intro.mp3"), "Track02_intro")
    }

    func testUnderscoreSuffixAfterStripPreserved() {
        // 剥离 .mp3 后剩 "Track02_"（下划线非空白）→ 不回退，保留。
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "Track02_.mp3"), "Track02_")
    }

    // MARK: - 空/空白回退

    func testEmptyInputReturnsEmpty() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: ""), "")
    }

    func testWhitespaceOnlyAfterStripFallsBackToOriginal() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "   .mp3"), "   .mp3")
    }

    func testWhitespaceOnlyInputPreserved() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "   "), "   ")
    }

    // MARK: - 多扩展名混合（已知+未知）

    func testKnownThenUnknownStopsAtUnknown() {
        // 剥离 .mp3 → "archive.part1" → .part1 未知，停止。
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "archive.part1.mp3"), "archive.part1")
    }

    func testUnknownThenKnownOnlyStripsKnownTail() {
        // 末尾 .mp3 已知剥离 → "data.final" → .final 未知停止。
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "data.final.mp3"), "data.final")
    }

    // MARK: - 特殊字符与 CJK

    func testCJKTitleWithExtensionStripped() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "日本語タイトル.flac"), "日本語タイトル")
    }

    func testMultipleDotsInBasenamePreserved() {
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: "2026.01.01.rec.mp3"), "2026.01.01.rec")
    }

    // MARK: - 恒等性（纯函数）

    func testPureFunctionIdempotence() {
        let once = TrackTitleFormatter.displayTitle(from: "Track02_标题.wav.vtt")
        let twice = TrackTitleFormatter.displayTitle(from: once)
        XCTAssertEqual(once, "Track02_标题")
        XCTAssertEqual(twice, "Track02_标题")
    }

    func testPureFunctionDeterministic() {
        let input = "voice.final.mp3"
        XCTAssertEqual(TrackTitleFormatter.displayTitle(from: input),
                       TrackTitleFormatter.displayTitle(from: input))
    }
}
