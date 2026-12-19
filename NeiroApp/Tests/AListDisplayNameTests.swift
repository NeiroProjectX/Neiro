import XCTest
@testable import Neiro

/// 已知分片、语言与年份别名映射为可读标题；普通目录名完整保留。
final class AListDisplayNameTests: XCTestCase {

    // MARK: - 分片目录

    func testNumberedShardFolderBecomesCollectionWithIndex() {
        let presented = AListDisplayName.presented(rawName: "asmr1")
        XCTAssertTrue(presented.contains("合集"), "分片目录映射为合集")
        XCTAssertTrue(presented.contains("1"), "保留分片序号")
        XCTAssertNotEqual(presented, "asmr1", "不直接展示站点目录名")
    }

    func testUnnumberedShardFolderBecomesCollection() {
        let presented = AListDisplayName.presented(rawName: "asmr")
        XCTAssertTrue(presented.contains("合集"), "无序号分片仍映射为合集")
        XCTAssertNotEqual(presented, "asmr", "不直接展示站点目录名")
        XCTAssertFalse(presented.contains("asmr"), "不残留站点目录名")
    }

    func testDashedShardFolderKeepsIndex() {
        let presented = AListDisplayName.presented(rawName: "asmr-3")
        XCTAssertTrue(presented.contains("合集"), "带连字符的分片目录同样映射")
        XCTAssertTrue(presented.contains("3"), "保留分片序号")
        XCTAssertNotEqual(presented, "asmr-3", "不直接展示站点目录名")
    }

    // MARK: - 语言目录

    func testLanguageFoldersBecomeChineseLabels() {
        for (raw, label) in [("中文音声", "中文"), ("日韩音声", "日韩"), ("English", "英语"), ("japanese", "日语")] {
            let presented = AListDisplayName.presented(rawName: raw)
            XCTAssertTrue(presented.contains(label), "\(raw) 应含标签 \(label)")
            XCTAssertTrue(presented.contains("音声"), "\(raw) 归类为音声目录")
        }
        XCTAssertNotEqual(AListDisplayName.presented(rawName: "English"), "English", "不展示原始英文标签")
        XCTAssertNotEqual(AListDisplayName.presented(rawName: "japanese"), "japanese", "不展示原始英文标签")
    }

    // MARK: - 年份与番号

    func testYearFolderKeepsYear() {
        let presented = AListDisplayName.presented(rawName: "2024")
        XCTAssertTrue(presented.contains("2024"), "年份保留在展示名中")
        XCTAssertTrue(presented.contains("年"), "年份补充可读后缀")
    }

    func testOnlyExplicitYearAliasesAreRewritten() {
        XCTAssertEqual(AListDisplayName.presented(rawName: "asmr2024"), "2024 年")
        XCTAssertEqual(AListDisplayName.presented(rawName: "ASMR2026"), "2026 年")
        for raw in ["artist2026", "合集2026", "archive-2026", "2_0_2_6", "20%2F6", "asmr-2024", "2026mix"] {
            XCTAssertEqual(AListDisplayName.presented(rawName: raw), raw)
        }
    }

    func testShardAliasesRequireTheirCompleteNumericSuffix() {
        XCTAssertEqual(AListDisplayName.presented(rawName: "asmr_3"), "音声合集 3")
        XCTAssertEqual(AListDisplayName.presented(rawName: "asmr 3"), "音声合集 3")
        for raw in ["asmr1-", "asmr-", "asmr3extra", "myasmr3"] {
            XCTAssertEqual(AListDisplayName.presented(rawName: raw), raw)
        }
    }

    func testCatalogFolderIsAlreadyReadableTitle() {
        XCTAssertEqual(AListDisplayName.presented(rawName: "RJ01482492"), "RJ01482492", "番号目录原样展示")
        XCTAssertEqual(AListDisplayName.presented(rawName: "rj01482492"), "RJ01482492", "小写番号规范为大写")
    }

    func testOrdinaryTitleIsUnchanged() {
        XCTAssertEqual(AListDisplayName.presented(rawName: "晚晚 老婆系列"), "晚晚 老婆系列", "普通作品名原样返回")
        XCTAssertEqual(AListDisplayName.presented(rawName: "  晚晚 老婆系列  "), "  晚晚 老婆系列  ", "合法空格是名字的一部分")
    }

    func testEmptyAndWhitespaceOnlyNamesArePreserved() {
        XCTAssertEqual(AListDisplayName.presented(rawName: ""), "", "空输入返回空串")
        XCTAssertEqual(AListDisplayName.presented(rawName: "   "), "   ")
        XCTAssertEqual(AListDisplayName.presented(rawName: " "), " ")
    }

    func testOrdinaryNamesPreserveLiteralEncodingUnicodeAndAliasWhitespace() {
        for raw in ["100%2F", "100%20 #?&+", "  asmr1  ", " English ", "2026 ", " rj01482492 ",
                    "caf\u{00E9}", "cafe\u{0301}", "\u{200D}emoji-👩🏽\u{200D}🚀", "  ＡＢＣ  "] {
            XCTAssertEqual(Data(AListDisplayName.presented(rawName: raw).utf8), Data(raw.utf8),
                           "显示名保留原始字节，不URI解码或裁剪合法空白")
        }
    }

    // MARK: - 元数据目录

    func testMetadataDirectoriesAreRecognized() {
        for raw in ["README.md", "readme", "更新日志", "使用说明", "sitemap", "  README.md  ", "README.MD"] {
            XCTAssertTrue(AListDisplayName.isMetadataDirectory(raw), "\(raw) 是站点元数据目录")
        }
    }

    func testWorkDirectoriesAreNotMetadata() {
        for raw in ["asmr1", "中文音声", "RJ01482492", "晚晚 老婆系列", "2024"] {
            XCTAssertFalse(AListDisplayName.isMetadataDirectory(raw), "\(raw) 是作品目录")
        }
    }

    // MARK: - 录播日期与水印清洗

    func testLeadingBracketDateParsesValidArchivePrefixesOnly() {
        XCTAssertEqual(AListDisplayName.leadingBracketDate(in: "[2026-08-08] 标题.m4a"), "2026-08-08")
        XCTAssertEqual(AListDisplayName.leadingBracketDate(in: " [2026-12-01]标题"), "2026-12-01")
        XCTAssertNil(AListDisplayName.leadingBracketDate(in: "[2026-13-01] 无效月份"))
        XCTAssertNil(AListDisplayName.leadingBracketDate(in: "[2026-00-10] 无效月份"))
        XCTAssertNil(AListDisplayName.leadingBracketDate(in: "[2026-08-32] 无效日期"))
        XCTAssertNil(AListDisplayName.leadingBracketDate(in: "2026-08-08 无括号"))
    }

    func testCleanedArchiveTrackTitleStripsDateAndChannelWatermarkAndKeepsFallback() {
        XCTAssertEqual(
            AListDisplayName.cleanedArchiveTrackTitle(
                rawName: "[2026-08-08] HENTAI NIGHT 08.08_100019 #Fansly TG@rainingASMR.m4a"
            ),
            "HENTAI NIGHT 08.08_100019 #Fansly.m4a"
        )
        XCTAssertEqual(
            AListDisplayName.cleanedArchiveTrackTitle(
                rawName: "[2026-06-14] [러벤스] 그래비티.. 06.14_210503 #RPLAY #tg@rainingasmr.m4a"
            ),
            "[러벤스] 그래비티.. 06.14_210503 #RPLAY.m4a"
        )
        XCTAssertEqual(
            AListDisplayName.cleanedArchiveTrackTitle(rawName: "  普通文件名.m3u8 "),
            "  普通文件名.m3u8 "
        )
        XCTAssertEqual(
            AListDisplayName.cleanedArchiveTrackTitle(rawName: "[2026-08-08] TG@rainingASMR.m4a"),
            "[2026-08-08] TG@rainingASMR.m4a"
        )
    }
}
