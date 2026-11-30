import XCTest
@testable import Neiro

/// 直接验证缓存设置展示逻辑的容量、保留期及策略文案，避免复制实现自证。
/// 容量与持久化契约分别由 AudioCacheContractsTests、AudioCacheSettingsTests 覆盖。
final class AudioCacheSettingsViewLogicTests: XCTestCase {

    // MARK: - 容量文案（十进制 1000 进位）

    func testAudioSettingsCapacityTextMB() {
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(100_000_000), "100 MB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(500_000_000), "500 MB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(900_000_000), "900 MB")
    }

    func testAudioSettingsCapacityTextIntegerGB() {
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(1_000_000_000), "1 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(2_000_000_000), "2 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(3_000_000_000), "3 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(5_000_000_000), "5 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(10_000_000_000), "10 GB")
    }

    func testAudioSettingsCapacityTextFractionalGB() {
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(1_250_000_000), "1.25 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(1_500_000_000), "1.5 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(1_750_000_000), "1.75 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(2_250_000_000), "2.25 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(2_500_000_000), "2.5 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(2_750_000_000), "2.75 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(3_500_000_000), "3.5 GB")
        XCTAssertEqual(AudioCacheSettingsPresentation.capacityText(4_500_000_000), "4.5 GB")
    }

    /// 全部 27 档 capacityText 不出现 "1000 MB"/"1000 GB" 之类跨档错配。
    func testAudioSettingsCapacityTextAllOptionsNoThousandUnit() {
        for option in AudioCacheCapacity.optionsBytes {
            let text = AudioCacheSettingsPresentation.capacityText(option)
            XCTAssertFalse(text.contains("1000 "), "档位 \(option) 文案不应出现 1000 单位：\(text)")
        }
    }

    // MARK: - 默认容量低水位（消费合同）

    func testAudioSettingsDefaultCapacityLowWatermarkValue() {
        XCTAssertEqual(AudioCacheCapacity.defaultCapacity.lowWatermarkBytes(), 1_700_000_000,
                       "2000MB × 0.85 floor = 1_700_000_000")
    }

    // MARK: - 保留期 Picker（验证构造与非法防护）

    /// 保留期选项顺序与合同白名单一致，且全部经 init?(days:) 验证合法。
    func testAudioSettingsRetentionOptionsOrderAndValidity() {
        let options = AudioCacheSettingsPresentation.retentionOptions
        XCTAssertEqual(options, [.unlimited, .days(1), .days(3), .days(7),
                                  .days(14), .days(30), .days(90)])
        XCTAssertTrue(options.allSatisfy { $0.isValid }, "所有 Picker 选项须合同有效")
    }

    /// 保留期文案：不限 / N 天。
    func testAudioSettingsRetentionText() {
        XCTAssertEqual(AudioCacheSettingsPresentation.retentionText(.unlimited), "不限")
        XCTAssertEqual(AudioCacheSettingsPresentation.retentionText(.days(1)), "1 天")
        XCTAssertEqual(AudioCacheSettingsPresentation.retentionText(.days(3)), "3 天")
        XCTAssertEqual(AudioCacheSettingsPresentation.retentionText(.days(90)), "90 天")
    }

    /// 非法 `.days(2)`（非白名单）文案显示「无效设置」，不伪装成有效策略。
    func testAudioSettingsRetentionTextIllegalShowsInvalid() {
        XCTAssertEqual(AudioCacheSettingsPresentation.retentionText(.days(2)), "无效设置")
        XCTAssertEqual(AudioCacheSettingsPresentation.retentionText(.days(100)), "无效设置")
    }

    /// 非法 `.days(d)` 的 `isValid` 为 false、`days` 为 nil。
    func testAudioSettingsRetentionIllegalContractSemantics() {
        XCTAssertFalse(AudioCacheRetention.days(2).isValid, "非白名单 days(2) isValid=false")
        XCTAssertNil(AudioCacheRetention.days(2).days, "非白名单 days(2).days=nil")
        XCTAssertTrue(AudioCacheRetention.unlimited.isValid, "unlimited isValid=true")
        XCTAssertTrue(AudioCacheRetention.days(3).isValid, "白名单 days(3) isValid=true")
    }

    // MARK: - 策略说明固定文案（保留语义：任一条件触发，超容清到 85%）

    /// 策略说明含触发条件与 85% 低水位（字面值，非计算）。
    func testAudioSettingsPolicyInfoText() {
        let text = AudioCacheSettingsPresentation.policyInfoText()
        XCTAssertTrue(text.contains("容量超限或保留期到期"), "含触发条件")
        XCTAssertTrue(text.contains("85%"), "含 85% 低水位")
        XCTAssertTrue(text.contains("超容后清理至设定容量的 85%"), "保留完整语义")
    }

    /// 自动清理时机脚注含四个触发时机。
    func testAudioSettingsPolicyFootNote() {
        let foot = AudioCacheSettingsPresentation.policyFootNote()
        XCTAssertTrue(foot.contains("App 启动"), "含启动时机")
        XCTAssertTrue(foot.contains("缓存写入"), "含写入时机")
        XCTAssertTrue(foot.contains("播放结束"), "含播放结束时机")
        XCTAssertTrue(foot.contains("打开本页"), "含打开本页时机")
    }
}
