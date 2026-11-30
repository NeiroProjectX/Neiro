import XCTest
@testable import Neiro

final class SubtitleParserTests: XCTestCase {
    func testPlainTextPreservesOriginalWithoutInventingTimestamps() throws {
        let text = "  第一行\r\n\r\n第二行\n  末行  "
        let document = try SubtitleTextDecoder.document(from: Data(text.utf8), fileExtension: "txt")
        XCTAssertEqual(document.rawText, text)
        XCTAssertFalse(document.isSynchronized)
        XCTAssertTrue(document.entries.isEmpty)
        XCTAssertNil(document.index(at: 1))
    }

    func testLRCOffsetIsGlobalAndAppliedOnceWithLongMinutesAndMultipleTags() {
        let text = """
        [offset:1000]
        [00:03.00][00:05.00]第一句
        [120:00.50]长音轨
        [offset:2000]
        [offset:NaN]
        [00:04.00]第二句
        """
        let document = SubtitleParser.parse(text)
        XCTAssertTrue(document.isSynchronized)
        XCTAssertEqual(document.entries.map(\.start), [1, 2, 3, 7198.5])
        XCTAssertEqual(document.entries.map(\.text), ["第一句", "第二句", "第一句", "长音轨"])
        XCTAssertEqual(document.rawText, text)
        XCTAssertEqual(SubtitleParser.parse(document.rawText).entries, document.entries)
        XCTAssertTrue(document.diagnostics.contains(where: { $0.contains("重复声明") }))
        XCTAssertTrue(document.diagnostics.contains(where: { $0.contains("毫秒整数") }))
    }

    func testLRCPositiveOffsetAdvancesAndNegativeOffsetDelays() {
        let early = SubtitleParser.parseLRC("[offset:+500]\n[00:00.25]开头\n[00:02.25]随后")
        XCTAssertEqual(early.entries.map(\.start), [0, 1.75])
        let late = SubtitleParser.parseLRC("[offset:-1250]\n[00:01.00]延后")
        XCTAssertEqual(late.entries.first?.start, 2.25)
    }

    func testLRCHourTimestampsImportThroughDecoderAndAutomaticDetection() throws {
        let text = """
        [01:02:16.14]较晚的一句
        [01:02:17.00]
        [01:00:00.08]较早的一句
        [01:00:01.08]
        """
        let data = Data(text.utf8)
        let document = try SubtitleTextDecoder.document(from: data, fileExtension: "lrc")
        XCTAssertEqual(document.entries.map(\.start), [3600.08, 3736.14])
        XCTAssertEqual(document.entries.map(\.end), [3601.08, 3737])
        XCTAssertEqual(document.entries.map(\.text), ["较早的一句", "较晚的一句"])
        XCTAssertTrue(document.diagnostics.isEmpty)
        XCTAssertEqual(document.rawText, text)
        XCTAssertEqual(try SubtitleTextDecoder.document(from: data), document)
    }

    func testLRCHourTimestampsCoexistWithLegacyFormatsOffsetAndBracketedBody() {
        let text = """
        [offset:250]
        [00:03:25]旧式小数
        [00:00:03.25][00:05.25] [角色:甲]
        [00:00:06.25]
        [120:00.50]长分钟
        [02:00:01.00]
        """
        let document = SubtitleParser.parseLRC(text)
        XCTAssertEqual(document.entries.map(\.start), [3, 3, 5, 7200.25])
        XCTAssertEqual(document.entries.map(\.end), [5, 5, 6, 7200.75])
        XCTAssertEqual(document.entries.map(\.text), ["旧式小数", "[角色:甲]", "[角色:甲]", "长分钟"])
        XCTAssertTrue(document.diagnostics.isEmpty)
    }

    func testLRCRejectsMalformedHourTimestampsWithoutSwallowingBody() {
        let huge = String(repeating: "9", count: 350)
        let invalidTags = [
            "01:60:00.00", "01:02:60.00", "-01:02:03.00", "01:02:NaN",
            "01:02:03.", "01:02:03.14.15", "01:2:03.00", "1e2:02:03.00", "\(huge):02:03.00"
        ]
        let text = (invalidTags.map { "[\($0)]坏时间" } + [
            "[00:00:02.00][角色:甲] [01:60:00.00]正文中的字面文本",
            "[00:00:03.00][01:60:00.00]保留并提示",
            "[00:00:04.00]"
        ]).joined(separator: "\n")
        let document = SubtitleParser.parseLRC(text)
        XCTAssertEqual(document.entries.map(\.start), [2, 3, 62, 62.03, 3723, 3780, 7200, 7200])
        XCTAssertEqual(document.entries.map(\.end), [3, 4, 62.03, 3723, 3780, 7200, 7205, 7205])
        XCTAssertEqual(document.entries.map(\.text), [
            "[角色:甲] [01:60:00.00]正文中的字面文本",
            "保留并提示",
            "NaN 坏时间",
            "坏时间",
            "坏时间",
            "坏时间",
            "坏时间",
            "保留并提示"
        ])
        XCTAssertEqual(document.diagnostics.count, 4)
        XCTAssertTrue(document.diagnostics.allSatisfy { $0.contains("无效时间戳") })
        XCTAssertEqual(document.rawText, text)
    }

    func testLRCDoesNotAssignAnUntimedIntroductionOrEmptyCueToZero() {
        let document = SubtitleParser.parseLRC("说明文字\n[ar:作者]\n[00:01.00]\n[00:02.00]正文")
        XCTAssertEqual(document.entries.map(\.text), ["正文"])
        XCTAssertEqual(document.entries.map(\.start), [2])
        XCTAssertTrue(document.rawText.hasPrefix("说明文字"))
        XCTAssertTrue(document.diagnostics.isEmpty)
    }

    func testLRCEmptyTimestampMarksThePreviousCueEndWithoutWarningsOrBlankRows() {
        let text = "[00:01.00]Synthetic A\n[00:02.00]\n[00:04.00]Synthetic B\n[00:06.00]"
        let document = SubtitleParser.parseLRC(text)
        XCTAssertEqual(document.entries.map(\.text), ["Synthetic A", "Synthetic B"])
        XCTAssertEqual(document.entries.map(\.start), [1, 4])
        XCTAssertEqual(document.entries.map(\.end), [2, 6])
        XCTAssertTrue(document.diagnostics.isEmpty)
        XCTAssertEqual(document.rawText, text)
    }

    func testLRCBracketedBodySurvivesSingleAndMultipleTimestamps() {
        let text = """
        [00:01.00] [拍手]
        [00:02.00][1] 第一段
        [00:03.00] [角色:甲] 你好
        [00:04.00][00:05.00] [笑声][1]保留
        [00:06.00]
        """
        let document = SubtitleParser.parseLRC(text)
        XCTAssertEqual(document.entries.map(\.text), ["[拍手]", "[1] 第一段", "[角色:甲] 你好", "[笑声][1]保留", "[笑声][1]保留"])
        XCTAssertEqual(document.entries.map(\.start), [1, 2, 3, 4, 5])
        XCTAssertEqual(document.entries.map(\.end), [2, 3, 4, 5, 6])
        XCTAssertTrue(document.diagnostics.isEmpty)
        XCTAssertEqual(document.rawText, text)
    }

    func testLRCMalformedTimeDiagnosticsKeepTheBodyAndOffsetBoundaries() {
        let text = """
        [00:NaN]非法时间
        [offset:500]
        [00:02.00] [1] [00:NaN]正文中的字面文本
        [00:03.00][00:NaN]保留并提示
        [00:04.00]
        """
        let document = SubtitleParser.parseLRC(text)
        XCTAssertEqual(document.entries.map(\.text), ["[1] [00:NaN]正文中的字面文本", "[00:NaN]保留并提示"])
        XCTAssertEqual(document.entries.map(\.start), [1.5, 2.5])
        XCTAssertEqual(document.entries.map(\.end), [2.5, 3.5])
        XCTAssertEqual(document.diagnostics.count, 2)
        XCTAssertTrue(document.diagnostics.allSatisfy { $0.contains("无效时间戳") })
        XCTAssertEqual(document.rawText, text)
    }

    func testManyLRCClosingMarkersDoNotGenerateDiagnosticFlood() {
        let text = (0..<60).map { index in
            String(format: "[%02d:%02d.00]Synthetic\n[%02d:%02d.50]", index / 60, index % 60,
                   index / 60, index % 60)
        }.joined(separator: "\n")
        let document = SubtitleParser.parseLRC(text)
        XCTAssertEqual(document.entries.count, 60)
        XCTAssertTrue(document.diagnostics.isEmpty)
        XCTAssertTrue(document.entries.allSatisfy { abs($0.end - $0.start - 0.5) < 0.001 })
    }

    func testLRCRejectsInvalidNumbersAndKeepsDuplicateTimesInInputOrder() {
        let huge = String(repeating: "9", count: 350)
        let text = """
        [-01:02.00]负时间
        [00:NaN]非法值
        [00:60.00]秒溢出
        [1e2:01.00]指数
        [\(huge):01.00]溢出
        [00:03.25]第一句
        [00:03:25]第二句
        [00:05.00]下一组
        """
        let document = SubtitleParser.parseLRC(text)
        XCTAssertEqual(document.entries.map(\.text), ["第一句", "第二句", "下一组", "秒溢出"])
        XCTAssertEqual(document.entries.map(\.start), [3.25, 3.25, 5, 60])
        XCTAssertEqual(document.entries.prefix(2).map(\.end), [5, 5])
        XCTAssertTrue(document.entries.allSatisfy { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start })
        XCTAssertEqual(document.diagnostics.count, 4)
    }

    func testSRTSortsAndRejectsNegativeNonFiniteReversedEmptyAndMalformedCues() {
        let text = """
        2
        00:00:10,500 --> 00:00:12,000
        后一句
          \n
        1
        00:00:01,000 --> 00:00:03,000
        前一句

        3
        -01:00:00,000 --> 00:00:01,000
        负时间

        4
        00:00:NaN --> 00:00:01,000
        非数值

        5
        00:00:03,000 --> 00:00:02,000
        逆序

        6
        00:00:03,000 --> 00:00:03,000
        零时长

        7
        00:00:60,000 --> 00:01:02,000
        秒溢出

        8
        00:00:04,000 --> 00:00:05,000

        9
        inf:00:00,000 --> inf:00:01,000
        无穷
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let document = SubtitleParser.parseSRT(text)
        XCTAssertEqual(document.entries.map(\.start), [1, 3, 3, 10.5, 60])
        XCTAssertEqual(document.entries.map(\.end), [3, 5.5, 5.5, 12, 62])
        XCTAssertEqual(document.entries.map(\.text), ["前一句", "逆序", "零时长", "后一句", "秒溢出"])
        XCTAssertEqual(document.entries.map(\.id), [0, 1, 2, 3, 4])
        XCTAssertEqual(document.entries.map(\.index), [0, 1, 2, 3, 4])
        XCTAssertEqual(document.rawText, text)
        XCTAssertEqual(document.diagnostics.count, 6)
    }

    func testVTTIgnoresMetadataAndParsesCueIdentifiersSettingsAndOutOfOrderTimes() {
        let text = """
        \u{FEFF}WEBVTT

        NOTE 这不是字幕
        00:01.000 --> 00:02.000
        注释内容

        STYLE
        ::cue { color: red }

        later-cue
        00:10.000 --> 00:12.000 align:start position:0%
        后一句

        earlier-cue
        00:01.000 --> 00:03.000
        前一句
        第二行
        """
        let document = SubtitleParser.parse(text)
        XCTAssertEqual(document.entries.map(\.start), [1, 10])
        XCTAssertEqual(document.entries.map(\.text), ["前一句\n第二行", "后一句"])
        XCTAssertTrue(document.diagnostics.isEmpty)
        XCTAssertEqual(document.rawText, text)
    }

    func testInvalidTimedFileRetainsRawTextAndReportsNoSynchronization() throws {
        let text = "[00:99.00]坏时间\n没有时间的说明"
        let document = try SubtitleTextDecoder.document(from: Data(text.utf8), fileExtension: "LRC")
        XCTAssertFalse(document.isSynchronized)
        XCTAssertTrue(document.entries.isEmpty)
        XCTAssertFalse(document.diagnostics.isEmpty)
        XCTAssertEqual(document.rawText, text)
    }

    func testDocumentLookupPreservesExistingConstructionAndRejectsInvalidMediaTime() {
        let document = SubtitleDocument(entries: [
            TimedSubtitle(id: 0, index: 0, start: 1, end: 2, text: "一句"),
            TimedSubtitle(id: 1, index: 1, start: 4, end: 5, text: "二句")
        ])
        XCTAssertTrue(document.isSynchronized)
        XCTAssertEqual(document.rawText, "一句\n二句")
        XCTAssertNil(document.index(at: 0))
        XCTAssertEqual(document.index(at: 3), 0)
        XCTAssertEqual(document.index(at: 4), 1)
        XCTAssertNil(document.index(at: .nan))
        XCTAssertNil(document.index(at: .infinity))
    }

    func testBOMTakesPriorityIncludingUTF32BeforeUTF16() throws {
        let text = "[00:01.00]字幕"
        let encodings: [([UInt8], String.Encoding)] = [
            ([0xEF, 0xBB, 0xBF], .utf8),
            ([0xFF, 0xFE], .utf16LittleEndian),
            ([0xFE, 0xFF], .utf16BigEndian),
            ([0xFF, 0xFE, 0x00, 0x00], .utf32LittleEndian),
            ([0x00, 0x00, 0xFE, 0xFF], .utf32BigEndian)
        ]
        for (bom, encoding) in encodings {
            let data = Data(bom) + (try XCTUnwrap(text.data(using: encoding)))
            XCTAssertEqual(try SubtitleTextDecoder.decode(data, encoding: .shiftJIS), text)
            XCTAssertEqual(try SubtitleTextDecoder.document(from: data).entries.first?.text, "字幕")
        }
    }

    func testOldEncodingsRequireAnExplicitChoiceWithoutMutatingOriginalBytes() throws {
        let samples: [(Data, SubtitleTextEncoding, String)] = [
            (Data([0xD6, 0xD0, 0xCE, 0xC4]), .gb18030, "中文"),
            (Data([0x82, 0xA0]), .shiftJIS, "あ"),
            (Data([0x41, 0x00, 0x42, 0x00]), .utf16LittleEndian, "AB")
        ]
        for (data, encoding, expected) in samples {
            let original = data
            XCTAssertThrowsError(try SubtitleTextDecoder.decode(data)) {
                XCTAssertEqual($0 as? SubtitleTextDecodingError, .encodingRequired)
            }
            XCTAssertEqual(try SubtitleTextDecoder.decode(data, encoding: encoding), expected)
            XCTAssertEqual(data, original)
        }
    }

    func testMalformedUnicodeAndEmptyDocumentsNeverSucceedViaAnotherEncoding() {
        let malformedUnicode: [[UInt8]] = [[0xEF, 0xBB, 0xBF, 0xC3, 0x28], [0xFF, 0xFE, 0x00, 0xD8]]
        for bytes in malformedUnicode {
            XCTAssertThrowsError(try SubtitleTextDecoder.decode(Data(bytes))) {
                XCTAssertEqual($0 as? SubtitleTextDecodingError, .invalidByteOrderMark)
            }
        }
        XCTAssertThrowsError(try SubtitleTextDecoder.decode(Data([0xF0, 0x28, 0x8C, 0x28]), encoding: .utf8)) {
            XCTAssertEqual($0 as? SubtitleTextDecodingError, .invalidEncoding(.utf8))
        }
        for text in ["", " \r\n\t"] {
            XCTAssertThrowsError(try SubtitleTextDecoder.document(from: Data(text.utf8))) {
                XCTAssertEqual($0 as? SubtitleTextDecodingError, .emptyContent)
            }
        }
    }

    func testSingleDigitSecondsAndSingleDigitMinutes() {
        let text = "[01:2]第二句\n[3:5.67]第三句"
        let doc = SubtitleParser.parseLRC(text)
        XCTAssertTrue(doc.isSynchronized)
        XCTAssertEqual(doc.entries.count, 2)
        XCTAssertEqual(doc.entries[0].start, 62.0)
        XCTAssertEqual(doc.entries[0].text, "第二句")
        XCTAssertEqual(doc.entries[1].start, 185.67)
        XCTAssertEqual(doc.entries[1].text, "第三句")
    }

    func testNegativeMillisecondWhisperClamping() {
        let text = "[21:00.-1]语音转录测试"
        let doc = SubtitleParser.parseLRC(text)
        XCTAssertTrue(doc.isSynchronized)
        XCTAssertEqual(doc.entries.count, 1)
        XCTAssertEqual(doc.entries[0].start, 1260.0)
    }

    func testTimestampWithEmbeddedTrailingLyrics() {
        let text = "[18:20.00 好熱、、]后面台词内容"
        let doc = SubtitleParser.parseLRC(text)
        XCTAssertTrue(doc.isSynchronized)
        XCTAssertEqual(doc.entries.count, 1)
        XCTAssertEqual(doc.entries[0].start, 1100.0)
        XCTAssertEqual(doc.entries[0].text, "好熱、、 后面台词内容")
    }

    func testVTTMinuteRolloverAndZeroDuration() {
        let text = """
        WEBVTT

        00:00:58.240 --> 00:00:02.200
        跨分钟台词

        00:01:20.000 --> 00:01:20.000
        零持续时间打点
        """
        let doc = SubtitleParser.parseVTT(text)
        XCTAssertTrue(doc.isSynchronized)
        XCTAssertEqual(doc.entries.count, 2)
        XCTAssertEqual(doc.entries[0].start, 58.24)
        XCTAssertEqual(doc.entries[0].end, 62.2)
        XCTAssertEqual(doc.entries[1].start, 80.0)
        XCTAssertEqual(doc.entries[1].end, 82.5)
    }

    func testIsolatedNullByteStripping() throws {
        var bytes = Array("[00:01.00]字幕行".utf8)
        bytes.append(0)
        bytes.append(contentsOf: "\r\n".utf8)
        let shortData = Data(bytes)
        XCTAssertThrowsError(try SubtitleTextDecoder.document(from: shortData, fileExtension: "lrc")) { error in
            XCTAssertEqual(error as? SubtitleTextDecodingError, .encodingRequired)
        }
        for index in 2...10 {
            bytes.append(contentsOf: String(format: "[00:%02d.00]正常字幕内容文本\r\n", index).utf8)
        }
        let data = Data(bytes)
        let doc = try SubtitleTextDecoder.document(from: data, fileExtension: "lrc")
        XCTAssertTrue(doc.isSynchronized)
        XCTAssertEqual(doc.entries.first?.text, "字幕行")
    }

    func testNonSpaceAdjacentTextAndSecondsNear60() {
        let text = """
        [06:18.19经纪人先生]还要照顾我的情绪
        [18:20.00好热，]飞机杯里
        [44:41.86(]已经不想起来啦)
        [11:60.00]其实只是咱的爱好
        """
        let doc = SubtitleParser.parseLRC(text)
        XCTAssertTrue(doc.isSynchronized)
        XCTAssertEqual(doc.entries.count, 4)
        XCTAssertEqual(doc.entries[0].start, 378.19)
        XCTAssertEqual(doc.entries[0].text, "经纪人先生 还要照顾我的情绪")
        XCTAssertEqual(doc.entries[1].start, 720.0)
        XCTAssertEqual(doc.entries[1].text, "其实只是咱的爱好")
        XCTAssertEqual(doc.entries[2].start, 1100.0)
        XCTAssertEqual(doc.entries[2].text, "好热， 飞机杯里")
        XCTAssertEqual(doc.entries[3].start, 2681.86)
        XCTAssertEqual(doc.entries[3].text, "( 已经不想起来啦)")
    }

    func testVTTSecondsBeyond60Boundary() {
        let text = """
        WEBVTT

        1:00:58.840 --> 1:00:61.840
        粉红色
        """
        let doc = SubtitleParser.parseVTT(text)
        XCTAssertTrue(doc.isSynchronized)
        XCTAssertEqual(doc.entries.count, 1)
        XCTAssertEqual(doc.entries[0].start, 3658.84)
        XCTAssertEqual(doc.entries[0].end, 3661.84)
        XCTAssertEqual(doc.entries[0].text, "粉红色")
    }

    func testVTTReversedCueKeepsDiagnosticAfterRepair() {
        let doc = SubtitleParser.parseVTT("""
        WEBVTT

        00:58.000 --> 00:01.000
        需要检查
        """)

        XCTAssertEqual(doc.entries.count, 1)
        XCTAssertEqual(doc.entries[0].start, 58.0)
        XCTAssertEqual(doc.entries[0].end, 61.0)
        XCTAssertGreaterThan(doc.entries[0].end, doc.entries[0].start)
        XCTAssertTrue(doc.diagnostics.contains { $0.contains("跨分钟") })
    }
}
