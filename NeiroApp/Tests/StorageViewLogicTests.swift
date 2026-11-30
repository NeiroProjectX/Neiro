import XCTest
@testable import Neiro

/// 直接测试 StoragePresentation 与 ByteFormatter 的派生状态、文案和边界格式化。
/// SwiftUI 渲染、确认框、无障碍与动态字号仍需真机验证。
final class StorageViewLogicTests: XCTestCase {

    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - ByteFormatter 跨单位进位

    /// 0/负数→「0 B」。
    func testByteFormatterZeroAndNegative() {
        XCTAssertEqual(ByteFormatter.humanReadable(0), "0 B")
        XCTAssertEqual(ByteFormatter.humanReadable(-1), "0 B")
        XCTAssertEqual(ByteFormatter.humanReadable(-1_000_000), "0 B")
    }

    /// 小于 1KB：原样 B。
    func testByteFormatterBytes() {
        XCTAssertEqual(ByteFormatter.humanReadable(1), "1 B")
        XCTAssertEqual(ByteFormatter.humanReadable(512), "512 B")
        XCTAssertEqual(ByteFormatter.humanReadable(999), "999 B")
    }

    /// KB：≥1000 进 KB，< 10 保留 1 位小数，≥ 10 取整。
    func testByteFormatterKB() {
        XCTAssertEqual(ByteFormatter.humanReadable(1_000), "1.0 KB")
        XCTAssertEqual(ByteFormatter.humanReadable(1_500), "1.5 KB")
        XCTAssertEqual(ByteFormatter.humanReadable(9_999), "10 KB")
        XCTAssertEqual(ByteFormatter.humanReadable(10_000), "10 KB")
    }

    /// 跨单位进位：999,999 B → 1.0 MB（不输出 1000 KB）；999,999,999 B → 1.0 GB。
    func testByteFormatterCrossUnitCarry() {
        XCTAssertEqual(ByteFormatter.humanReadable(999_999), "1.0 MB")
        XCTAssertEqual(ByteFormatter.humanReadable(999_999_999), "1.0 GB")
        XCTAssertEqual(ByteFormatter.humanReadable(1_000_000), "1.0 MB")
        XCTAssertEqual(ByteFormatter.humanReadable(1_000_000_000), "1.0 GB")
    }

    /// 进位边界：与显示精度一致，永不输出 1000 KB / 1000 MB。
    /// value>=10 取整显示，取整后达到 1000 才升一级；value<10 保留 1 位小数。
    func testByteFormatterNoThousandUnit() {
        // 999,499 B → 999.499 KB → value>=10 取整 999 → 999 KB
        XCTAssertEqual(ByteFormatter.humanReadable(999_499), "999 KB")
        // 999,500 B → 999.5 KB → 取整 1000 → 升 MB 1.0
        XCTAssertEqual(ByteFormatter.humanReadable(999_500), "1.0 MB")
        // 999,999 B → 999.999 KB → 取整 1000 → 升 MB 1.0
        XCTAssertEqual(ByteFormatter.humanReadable(999_999), "1.0 MB")
        // 999,499,999 B → 999.499999 MB → 取整 999 → 999 MB
        XCTAssertEqual(ByteFormatter.humanReadable(999_499_999), "999 MB")
        // 999,500,000 B → 999.5 MB → 取整 1000 → 升 GB 1.0
        XCTAssertEqual(ByteFormatter.humanReadable(999_500_000), "1.0 GB")
        // 999,999,999 B → 999.999999 MB → 取整 1000 → 升 GB 1.0
        XCTAssertEqual(ByteFormatter.humanReadable(999_999_999), "1.0 GB")
    }

    /// MB / GB 常规进位与小数规则。
    func testByteFormatterMBGB() {
        XCTAssertEqual(ByteFormatter.humanReadable(1_500_000), "1.5 MB")
        XCTAssertEqual(ByteFormatter.humanReadable(10_000_000), "10 MB")
        XCTAssertEqual(ByteFormatter.humanReadable(15_500_000_000), "16 GB")
    }

    /// 饱和后的最大字节值仍可安全格式化。
    func testByteFormatterInt64Max() {
        let text = ByteFormatter.humanReadable(Int64.max)
        // Int64.max ≈ 9.2 EB，落在 GB 分支，返回 GB 表示不崩溃即可。
        XCTAssertTrue(text.hasSuffix("GB"))
    }

    // MARK: - StoragePresentation.phase

    /// nil + 非 refreshing → unknown。
    func testPhaseUnknown() {
        XCTAssertEqual(StoragePresentation.phase(snapshot: nil, isRefreshing: false, isClearing: false), .unknown)
    }

    /// nil + refreshing → loading。
    func testPhaseLoading() {
        XCTAssertEqual(StoragePresentation.phase(snapshot: nil, isRefreshing: true, isClearing: false), .loading)
    }

    /// complete 快照 → success。
    func testPhaseSuccess() {
        let snap = makeSnapshot(all: .value(1000))
        XCTAssertEqual(StoragePresentation.phase(snapshot: snap, isRefreshing: false, isClearing: false), .success)
    }

    /// 任一 .failed 或缺 key → partial。
    func testPhasePartial() {
        let snap = makeSnapshot([
            .imageCache: .value(1000),
            .audioCache: .value(2000),
            .temporaryFiles: .failed("err"),
            .avatarUserData: .value(3000),
            .swiftDataHistory: .value(4000),
            .subtitleUserData: .missing,
        ])
        XCTAssertEqual(StoragePresentation.phase(snapshot: snap, isRefreshing: false, isClearing: false), .partial)
    }

    /// clearing 优先级最高，忽略快照与 refreshing。
    func testPhaseClearingOverrides() {
        XCTAssertEqual(StoragePresentation.phase(snapshot: nil, isRefreshing: true, isClearing: true), .clearing)
        let snap = makeSnapshot(all: .value(1000))
        XCTAssertEqual(StoragePresentation.phase(snapshot: snap, isRefreshing: false, isClearing: true), .clearing)
    }

    // MARK: - totalText / isPartial

    /// 无快照→「用量未知」；有快照→knownBytes 可读大小。
    func testTotalText() {
        XCTAssertEqual(StoragePresentation.totalText(snapshot: nil), "用量未知")
        let snap = makeSnapshot([
            .imageCache: .value(1_500_000),
            .audioCache: .missing,
            .temporaryFiles: .value(2_500_000),
            .avatarUserData: .missing,
            .swiftDataHistory: .missing,
            .subtitleUserData: .value(1_000_000),
        ])
        XCTAssertEqual(StoragePresentation.totalText(snapshot: snap), "5.0 MB")
    }

    /// partial→true；complete/nil→false。
    func testIsPartial() {
        XCTAssertTrue(StoragePresentation.isPartial(snapshot: makeSnapshot([
            .imageCache: .value(1), .audioCache: .value(1),
            .temporaryFiles: .failed("e"),
            .avatarUserData: .value(1), .swiftDataHistory: .value(1),
            .subtitleUserData: .missing,
        ])))
        XCTAssertFalse(StoragePresentation.isPartial(snapshot: makeSnapshot(all: .value(1))))
        XCTAssertFalse(StoragePresentation.isPartial(snapshot: nil))
    }

    // MARK: - 用量展示

    /// .value→可读；.missing→「0 B」；.failed→「用量未知」；nil→「用量未知」。
    func testMeasurementText() {
        XCTAssertEqual(StoragePresentation.measurementText(.value(1_500)), "1.5 KB")
        XCTAssertEqual(StoragePresentation.measurementText(.missing), "0 B")
        XCTAssertEqual(StoragePresentation.measurementText(.failed("err")), "用量未知")
        XCTAssertEqual(StoragePresentation.measurementText(nil), "用量未知")
    }

    /// isMeasurementUnknown：failed/nil→true；value/missing→false。
    func testIsMeasurementUnknown() {
        XCTAssertTrue(StoragePresentation.isMeasurementUnknown(.failed("err")))
        XCTAssertTrue(StoragePresentation.isMeasurementUnknown(nil))
        XCTAssertFalse(StoragePresentation.isMeasurementUnknown(.value(0)))
        XCTAssertFalse(StoragePresentation.isMeasurementUnknown(.missing))
    }

    // MARK: - 分类占比

    /// complete 且 knownBytes>0 且 .value → 百分比字符串。
    func testRatioTextComplete() {
        let snap = makeSnapshot([
            .imageCache: .value(2500), .audioCache: .value(2500),
            .temporaryFiles: .value(2500), .avatarUserData: .value(2500),
            .swiftDataHistory: .value(2500), .subtitleUserData: .value(2500),
        ])
        XCTAssertEqual(StoragePresentation.ratioText(snapshot: snap, category: .imageCache), "17%")
    }

    /// partial → nil（不画误导比例）。
    func testRatioTextNilOnPartial() {
        let snap = makeSnapshot([
            .imageCache: .value(1000), .audioCache: .value(500),
            .temporaryFiles: .failed("err"),
            .avatarUserData: .value(3000), .swiftDataHistory: .value(4000),
            .subtitleUserData: .missing,
        ])
        XCTAssertNil(StoragePresentation.ratioText(snapshot: snap, category: .imageCache))
        XCTAssertNil(StoragePresentation.ratioText(snapshot: snap, category: .temporaryFiles))
    }

    /// complete 但 knownBytes==0 → nil（避免除零）。
    func testRatioTextNilOnZeroTotal() {
        let snap = makeSnapshot(all: .missing)
        XCTAssertNil(StoragePresentation.ratioText(snapshot: snap, category: .imageCache))
    }

    /// 非 .value 类别 → nil（即使 complete）。
    func testRatioTextNilOnMissingCategory() {
        let snap = makeSnapshot([
            .imageCache: .value(1000), .audioCache: .missing,
            .temporaryFiles: .missing, .avatarUserData: .missing,
            .swiftDataHistory: .missing,
            .subtitleUserData: .missing,
        ])
        XCTAssertNil(StoragePresentation.ratioText(snapshot: snap, category: .temporaryFiles))
        XCTAssertEqual(StoragePresentation.ratioText(snapshot: snap, category: .imageCache), "100%")
    }

    /// 无快照 → nil。
    func testRatioTextNilOnNoSnapshot() {
        XCTAssertNil(StoragePresentation.ratioText(snapshot: nil, category: .imageCache))
    }

    // MARK: - 清理反馈

    /// 图片缓存反馈区分释放空间、已为空及失败重试。
    func testStorageFeedbackText() {
        XCTAssertEqual(StoragePresentation.feedbackText(.cleared(1_500_000)), "已清空图片缓存，释放 1.5 MB")
        XCTAssertEqual(StoragePresentation.feedbackText(.cleared(0)), "图片缓存已是空的")
        XCTAssertEqual(StoragePresentation.feedbackText(.failed), "清空图片缓存失败，请重试")
    }

    /// 带类别重载：音频缓存反馈文案。
    func testStorageFeedbackTextWithCategory() {
        XCTAssertEqual(StoragePresentation.feedbackText(.cleared(1_500_000), category: .audioCache),
                       "已清空音频缓存，释放 1.5 MB")
        XCTAssertEqual(StoragePresentation.feedbackText(.cleared(0), category: .audioCache),
                       "音频缓存已是空的")
        XCTAssertEqual(StoragePresentation.feedbackText(.failed, category: .audioCache),
                       "清空音频缓存失败，请重试")
    }

    // MARK: - 缓存与只读分类、清理确认

    /// 可清缓存包含受安全规则约束的网络与临时缓存。
    func testStorageClearableCategories() {
        XCTAssertEqual(StoragePresentation.clearableCategories, [.imageCache, .audioCache, .temporaryFiles])
    }

    /// 本地字幕、账户头像和收听历史不在缓存清理范围。
    func testStorageReadOnlyCategories() {
        XCTAssertEqual(StoragePresentation.readOnlyCategories,
                       [.subtitleUserData, .avatarUserData, .swiftDataHistory])
    }

    func testStoragePresentationCoversEveryCategoryExactlyOnce() {
        let clearable = Set(StoragePresentation.clearableCategories)
        let readOnly = Set(StoragePresentation.readOnlyCategories)
        XCTAssertTrue(clearable.intersection(readOnly).isEmpty)
        XCTAssertEqual(clearable.union(readOnly), Set(StorageCategory.allCases))
        XCTAssertEqual(StorageCategory.allCases.count, 6)
        XCTAssertFalse(clearable.contains(.subtitleUserData))
    }

    /// 清理确认标题区分图片/音频/临时缓存。
    func testStorageClearConfirmTitle() {
        XCTAssertTrue(StoragePresentation.clearConfirmTitle(.imageCache).contains("图片缓存"))
        XCTAssertTrue(StoragePresentation.clearConfirmTitle(.audioCache).contains("音频缓存"))
        XCTAssertTrue(StoragePresentation.clearConfirmTitle(.audioCache).contains("锁定保留"))
        XCTAssertTrue(StoragePresentation.clearConfirmTitle(.imageCache).contains("本地字幕"))
        XCTAssertTrue(StoragePresentation.clearConfirmTitle(.temporaryFiles).contains("本地字幕"))
    }

    /// 清理确认动作文案。
    func testStorageClearConfirmAction() {
        XCTAssertEqual(StoragePresentation.clearConfirmAction(.imageCache), "清空图片缓存")
        XCTAssertEqual(StoragePresentation.clearConfirmAction(.audioCache), "清空音频缓存")
    }

    /// 分类名称应明确统计的是网络与临时缓存，而非系统总占用。
    func testStorageCategoryIconAndLabel() {
        XCTAssertEqual(StoragePresentation.categoryIcon(.imageCache), "photo.stack")
        XCTAssertEqual(StoragePresentation.categoryIcon(.audioCache), "music.note")
        XCTAssertEqual(StoragePresentation.categoryLabel(.imageCache), "图片缓存")
        XCTAssertEqual(StoragePresentation.categoryLabel(.audioCache), "音频缓存")
        XCTAssertEqual(StoragePresentation.categoryLabel(.temporaryFiles), "临时缓存")
        XCTAssertEqual(StoragePresentation.categoryLabel(.swiftDataHistory), "收听历史")
        XCTAssertEqual(StoragePresentation.categoryLabel(.subtitleUserData), "本地字幕")
        XCTAssertEqual(StoragePresentation.categoryIcon(.subtitleUserData), "captions.bubble")
    }

    /// 收听历史提示管理入口，临时缓存解释保留规则。
    func testStorageCategoryHint() {
        XCTAssertEqual(StoragePresentation.categoryHint(.swiftDataHistory), "在收听统计页管理播放数据")
        XCTAssertEqual(StoragePresentation.categoryHint(.subtitleUserData), "在本地字幕中管理，清缓存时保留")
        XCTAssertNil(StoragePresentation.categoryHint(.imageCache))
        XCTAssertNil(StoragePresentation.categoryHint(.audioCache))
        XCTAssertNotNil(StoragePresentation.categoryHint(.temporaryFiles))
    }

    // MARK: - 动态字号下的布局密度

    /// 常规字号 → 横排紧凑。
    func testLayoutModeRegularForCommonSizes() {
        XCTAssertEqual(StoragePresentation.layoutMode(for: .xSmall), .regular)
        XCTAssertEqual(StoragePresentation.layoutMode(for: .medium), .regular)
        XCTAssertEqual(StoragePresentation.layoutMode(for: .xxLarge), .regular)
    }

    /// accessibility 字号 → 纵排可读。
    func testLayoutModeAccessibilityForAccessibilitySizes() {
        XCTAssertEqual(StoragePresentation.layoutMode(for: .accessibility1), .accessibility)
        XCTAssertEqual(StoragePresentation.layoutMode(for: .accessibility5), .accessibility)
    }

    // MARK: - 辅助构造

    private func makeSnapshot(_ measurements: [StorageCategory: CategoryMeasurement]) -> StorageSnapshot {
        StorageSnapshot(measuredAt: fixedNow, measurements: measurements)
    }

    private func makeSnapshot(all measurement: CategoryMeasurement) -> StorageSnapshot {
        StorageSnapshot(measuredAt: fixedNow, measurements: [
            .imageCache: measurement, .audioCache: measurement,
            .temporaryFiles: measurement, .avatarUserData: measurement,
            .swiftDataHistory: measurement, .subtitleUserData: measurement,
        ])
    }
}
