import XCTest
@testable import Neiro

/// 缓存值类型契约测试：容量档位与遗留迁移、保留期、跨镜像身份、区间及淘汰条件。
/// 覆盖恶意解码、Int64 饱和边界及清单派生，防止绕过构造约束。
final class AudioCacheContractsTests: XCTestCase {

    private func decode<T: Decodable>(_ json: String, _ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    // MARK: - 容量合同（34 档十进制 MB 与遗留兼容）

    func testCapacityOptionsMatchContract() {
        XCTAssertEqual(AudioCacheCapacity.optionsBytes.count, 34, "34 个档位")
        XCTAssertEqual(AudioCacheCapacity.optionsBytes, [
            100, 200, 300, 400, 500, 600, 700, 800, 900, 1000,
            1250, 1500, 1750, 2000, 2250, 2500, 2750, 3000,
            3500, 4000, 4500, 5000,
            6000, 7000, 8000, 9000, 10000,
            12000, 15000, 20000, 25000, 30000, 40000, 50000
        ].map { $0 * 1_000_000 }, "档位与 fixed_policy.capacity_options_mb 对齐")
        XCTAssertEqual(AudioCacheCapacity.minimumOptionBytes, 100_000_000, "用户最小档 100MB")
        XCTAssertEqual(AudioCacheCapacity.maximumOptionBytes, 50_000_000_000, "用户最大档 50GB")
        XCTAssertEqual(AudioCacheCapacity.legacyMinimumBytes, 268_435_456, "遗留下界/低盘阈值 256MiB")
        XCTAssertEqual(AudioCacheCapacity.minBytes, AudioCacheCapacity.legacyMinimumBytes, "minBytes 兼容别名")
        XCTAssertEqual(AudioCacheCapacity.defaultBytes, 2_000_000_000, "默认 2000 MB")
        XCTAssertEqual(AudioCacheCapacity.legacyMaxBytes, 5_368_709_120, "遗留上界 5GiB")
        XCTAssertEqual(AudioCacheCapacity.legacyStepBytes, 268_435_456, "遗留步进 256MiB")
        XCTAssertEqual(AudioCacheCapacity.lowWatermarkRatio, 0.85, accuracy: 1e-9)
    }

    func testCapacityInitAcceptsAllOptions() {
        for option in AudioCacheCapacity.optionsBytes {
            XCTAssertNotNil(AudioCacheCapacity(bytes: option), "档位 \(option) 应有效")
        }
    }

    /// 遗留 256MiB 步进容量仍须可构造，保持旧缓存配置兼容。
    func testCapacityInitAcceptsLegacyForCompat() {
        XCTAssertNotNil(AudioCacheCapacity(bytes: 268_435_456), "256MiB 遗留值有效")
        XCTAssertNotNil(AudioCacheCapacity(bytes: 1_073_741_824), "1GiB 遗留值有效")
        XCTAssertNotNil(AudioCacheCapacity(bytes: 2_147_483_648), "2GiB 遗留值有效")
        XCTAssertNotNil(AudioCacheCapacity(bytes: 5_368_709_120), "5GiB 遗留上界有效")
    }

    func testCapacityInitRejectsNonOptionNonLegacy() {
        XCTAssertNil(AudioCacheCapacity(bytes: 0), "0 无效")
        XCTAssertNil(AudioCacheCapacity(bytes: 1), "1 无效")
        XCTAssertNil(AudioCacheCapacity(bytes: 100), "100 字节（非 100MB）无效")
        XCTAssertNil(AudioCacheCapacity(bytes: 100_000_001), "档位+1 字节无效")
        XCTAssertNil(AudioCacheCapacity(bytes: 250_000_000), "250MB 非档非遗留无效")
        XCTAssertNil(AudioCacheCapacity(bytes: 11_000_000_000), "11000MB 落在 10000/12000 档位间隙，非档位无效")
        XCTAssertNil(AudioCacheCapacity(bytes: 51_000_000_000), "超 50GB 无效")
        XCTAssertNil(AudioCacheCapacity(bytes: Int64.max), "Int64.max 无效")
    }

    func testCapacityDefaultIs2000MB() {
        XCTAssertEqual(AudioCacheCapacity.defaultCapacity.bytes, 2_000_000_000, "默认 2000 MB")
        XCTAssertEqual(AudioCacheCapacity.defaultCapacity.bytes, AudioCacheCapacity.defaultBytes)
    }

    func testCapacityLowWatermarkIsFloorOf85Percent() {
        XCTAssertEqual(AudioCacheCapacity.defaultCapacity.lowWatermarkBytes(),
                       1_700_000_000, "2000MB 低水位 = floor(2000MB×0.85)")
        let min = AudioCacheCapacity(bytes: 100_000_000)!
        XCTAssertEqual(min.lowWatermarkBytes(), 85_000_000, "100MB 低水位")
        let tenGB = AudioCacheCapacity(bytes: 10_000_000_000)!
        XCTAssertEqual(tenGB.lowWatermarkBytes(), 8_500_000_000, "10000MB 低水位")
        let top = AudioCacheCapacity(bytes: AudioCacheCapacity.maximumOptionBytes)!
        XCTAssertEqual(top.lowWatermarkBytes(), 42_500_000_000, "50GB 低水位")
    }

    func testCapacityOptionIndex() {
        XCTAssertEqual(AudioCacheCapacity.optionIndex(forBytes: 100_000_000), 0, "100MB → 0")
        XCTAssertEqual(AudioCacheCapacity.optionIndex(forBytes: 2_000_000_000), 13, "2000MB → 13")
        XCTAssertEqual(AudioCacheCapacity.optionIndex(forBytes: 10_000_000_000), 26, "10000MB → 26")
        XCTAssertNil(AudioCacheCapacity.optionIndex(forBytes: 250_000_000), "非档位 → nil")
        XCTAssertNil(AudioCacheCapacity.optionIndex(forBytes: 268_435_456), "遗留 256MiB 非档位 → nil")
    }

    /// Slider 索引双向映射往返：optionsBytes[i] ↔ optionIndex(forBytes:) 对全部 34 档一致。
    func testCapacityOptionIndexRoundTripAllOptions() {
        for (i, option) in AudioCacheCapacity.optionsBytes.enumerated() {
            XCTAssertEqual(AudioCacheCapacity.optionIndex(forBytes: option), i,
                           "档位 \(option) bytes→index 应为 \(i)")
            XCTAssertEqual(AudioCacheCapacity.optionsBytes[i], option, "index→bytes 往返")
        }
    }

    /// 档位首尾必须等于用户可选上下限（minimumOptionBytes / maximumOptionBytes）。
    func testCapacityOptionRangeBounds() {
        XCTAssertEqual(AudioCacheCapacity.optionsBytes.first, AudioCacheCapacity.minimumOptionBytes,
                       "首档 = 用户最小档 100MB")
        XCTAssertEqual(AudioCacheCapacity.optionsBytes.last, AudioCacheCapacity.maximumOptionBytes,
                       "末档 = 用户最大档 50GB")
    }

    /// legacyMinimumBytes 是低盘兼容阈值/遗留下界，非用户容量下限；两者独立。
    func testCapacityLegacyMinimumIsLowDiskThresholdNotUserMin() {
        XCTAssertNotEqual(AudioCacheCapacity.legacyMinimumBytes, AudioCacheCapacity.minimumOptionBytes,
                          "低盘阈值 256MiB ≠ 用户最小档 100MB")
        XCTAssertTrue(AudioCacheCapacity.isLegacyCapacityBytes(AudioCacheCapacity.legacyMinimumBytes),
                      "legacyMinimumBytes 自身是遗留值")
        XCTAssertFalse(AudioCacheCapacity.isLegacyCapacityBytes(AudioCacheCapacity.minimumOptionBytes),
                       "用户最小档 100MB 不是遗留值")
    }

    /// UI 防御性索引映射：档位→精确索引；遗留→最近档索引；脏值→最近再回退默认。
    func testCapacityOptionIndexOrDefault() {
        XCTAssertEqual(AudioCacheCapacity.optionIndexOrDefault(forBytes: 100_000_000), 0, "100MB → 0")
        XCTAssertEqual(AudioCacheCapacity.optionIndexOrDefault(forBytes: 2_000_000_000), 13, "2000MB → 13")
        XCTAssertEqual(AudioCacheCapacity.optionIndexOrDefault(forBytes: 10_000_000_000), 26, "10000MB → 26")
        // 遗留 256MiB → 最近档 300MB → 索引 2
        XCTAssertEqual(AudioCacheCapacity.optionIndexOrDefault(forBytes: 268_435_456), 2, "256MiB 防御映射 300MB")
        // 遗留 2GiB → 最近档 2250MB → 索引 14
        XCTAssertEqual(AudioCacheCapacity.optionIndexOrDefault(forBytes: 2_147_483_648), 14, "2GiB 防御映射 2250MB")
    }

    func testCapacityIsOptionBytes() {
        XCTAssertTrue(AudioCacheCapacity.isOptionBytes(100_000_000), "100MB 是档位")
        XCTAssertTrue(AudioCacheCapacity.isOptionBytes(2_000_000_000), "2000MB 是档位")
        XCTAssertFalse(AudioCacheCapacity.isOptionBytes(268_435_456), "256MiB 不是档位")
        XCTAssertFalse(AudioCacheCapacity.isOptionBytes(250_000_000), "250MB 不是档位")
    }

    func testCapacityIsLegacyCapacityBytes() {
        XCTAssertTrue(AudioCacheCapacity.isLegacyCapacityBytes(268_435_456), "256MiB 遗留")
        XCTAssertTrue(AudioCacheCapacity.isLegacyCapacityBytes(1_073_741_824), "1GiB 遗留")
        XCTAssertTrue(AudioCacheCapacity.isLegacyCapacityBytes(5_368_709_120), "5GiB 遗留上界")
        XCTAssertFalse(AudioCacheCapacity.isLegacyCapacityBytes(100_000_000), "100MB 非遗留（是档位）")
        XCTAssertFalse(AudioCacheCapacity.isLegacyCapacityBytes(250_000_000), "250MB 非遗留")
        XCTAssertFalse(AudioCacheCapacity.isLegacyCapacityBytes(0), "0 非遗留")
        XCTAssertFalse(AudioCacheCapacity.isLegacyCapacityBytes(5_368_709_121), "遗留上界+1 非遗留")
    }

    /// 旧 256MiB 步进值迁移到最近新档位（平局取低）。
    func testCapacityNearestOptionMigratesLegacy() {
        XCTAssertEqual(AudioCacheCapacity.nearestOption(to: 268_435_456).bytes, 300_000_000, "256MiB → 300MB")
        XCTAssertEqual(AudioCacheCapacity.nearestOption(to: 1_073_741_824).bytes, 1_000_000_000, "1GiB → 1000MB")
        XCTAssertEqual(AudioCacheCapacity.nearestOption(to: 2_147_483_648).bytes, 2_250_000_000, "2GiB → 2250MB")
        XCTAssertEqual(AudioCacheCapacity.nearestOption(to: 5_368_709_120).bytes, 5_000_000_000, "5GiB → 5000MB")
        XCTAssertEqual(AudioCacheCapacity.nearestOption(to: 536_870_912).bytes, 500_000_000, "512MiB → 500MB")
    }

    /// 平局取低：与相邻两档等距时选更低档位。
    func testCapacityNearestOptionTieChoosesLower() {
        XCTAssertEqual(AudioCacheCapacity.nearestOption(to: 150_000_000).bytes, 100_000_000,
                       "150MB 与 100/200MB 等距 → 取低 100MB")
        XCTAssertEqual(AudioCacheCapacity.nearestOption(to: 1_125_000_000).bytes, 1_000_000_000,
                       "1125MB 与 1000/1250MB 等距 → 取低 1000MB")
    }

    func testCapacityCodableRoundTrip() throws {
        let cap = AudioCacheCapacity(bytes: 1_500_000_000)!
        let data = try JSONEncoder().encode(cap)
        let decoded = try JSONDecoder().decode(AudioCacheCapacity.self, from: data)
        XCTAssertEqual(decoded, cap)
    }

    /// 遗留值可 Codable 往返（构造接受遗留；decode 走验证 init 接受遗留）。
    func testCapacityCodableRoundTripLegacy() throws {
        let cap = AudioCacheCapacity(bytes: 268_435_456)!  // 256MiB 遗留
        let data = try JSONEncoder().encode(cap)
        let decoded = try JSONDecoder().decode(AudioCacheCapacity.self, from: data)
        XCTAssertEqual(decoded, cap)
    }

    // 恶意 JSON decode 走验证 init，非档非遗留抛 dataCorrupted。
    func testCapacityDecodeRejectsNonOptionNonLegacy() {
        XCTAssertThrowsError(try decode("{\"bytes\":250000000}", AudioCacheCapacity.self),
                            "非档非遗留 decode 应抛错") { error in
            guard error is DecodingError else {
                return XCTFail("期望 DecodingError，实际：\(error)")
            }
        }
    }

    func testCapacityDecodeRejectsOutOfRange() {
        XCTAssertThrowsError(try decode("{\"bytes\":100}", AudioCacheCapacity.self),
                            "100 字节 decode 应抛错")
        XCTAssertThrowsError(try decode("{\"bytes\":11000000000}", AudioCacheCapacity.self),
                            "11000MB 落在档位间隙，decode 应抛错")
        XCTAssertThrowsError(try decode("{\"bytes\":51000000000}", AudioCacheCapacity.self),
                            "超 50GB decode 应抛错")
    }

    // MARK: - 保留期合同

    func testRetentionAllowedDaysMatchContract() {
        XCTAssertEqual(AudioCacheRetention.allowedDays, [1, 3, 7, 14, 30, 90])
    }

    func testRetentionDefaultIs3Days() {
        XCTAssertEqual(AudioCacheRetention.defaultOption, .days(3))
    }

    func testRetentionInitAcceptsWhitelist() {
        for d in [1, 3, 7, 14, 30, 90] {
            XCTAssertEqual(AudioCacheRetention(days: d), .days(d), "白名单 \(d) 天应有效")
        }
    }

    func testRetentionInitRejectsNonWhitelist() {
        for d in [0, 2, 4, 5, 6, 8, 10, 15, 60, 100, 365] {
            XCTAssertNil(AudioCacheRetention(days: d), "非白名单 \(d) 天应无效")
        }
    }

    func testRetentionDaysProperty() {
        XCTAssertNil(AudioCacheRetention.unlimited.days, "unlimited.days = nil")
        XCTAssertEqual(AudioCacheRetention.days(7).days, 7)
    }

    func testRetentionCodableRoundTrip() throws {
        for option in [AudioCacheRetention.unlimited,
                       AudioCacheRetention.days(1),
                       AudioCacheRetention.days(3),
                       AudioCacheRetention.days(90)] {
            let data = try JSONEncoder().encode(option)
            let decoded = try JSONDecoder().decode(AudioCacheRetention.self, from: data)
            XCTAssertEqual(decoded, option, "保留期 Codable 往返")
        }
    }

    // 恶意 JSON decode 验证白名单。
    func testRetentionDecodeRejectsNonWhitelistDays() {
        XCTAssertThrowsError(try decode("{\"type\":\"days\",\"days\":2}", AudioCacheRetention.self),
                            "非白名单 days decode 应抛错") { error in
            guard error is DecodingError else {
                return XCTFail("期望 DecodingError，实际：\(error)")
            }
        }
    }

    func testRetentionDecodeRejectsUnknownType() {
        XCTAssertThrowsError(try decode("{\"type\":\"weeks\",\"days\":1}", AudioCacheRetention.self),
                            "未知 type decode 应抛错")
    }

    // 稳定 schema 验证（type + days，unlimited 无 days 字段）。
    func testRetentionCodableSchemaStable() throws {
        let unlimited = try decode("{\"type\":\"unlimited\"}", AudioCacheRetention.self)
        XCTAssertEqual(unlimited, .unlimited, "unlimited schema：仅 type 字段")
        let three = try decode("{\"type\":\"days\",\"days\":3}", AudioCacheRetention.self)
        XCTAssertEqual(three, .days(3), "days schema：type + days")
    }

    // 直接构造的非法 .days(2) 绕过 init?(days:)，受控不可当作有效策略消费。
    func testRetentionInvalidDaysCaseIsValid() {
        XCTAssertFalse(AudioCacheRetention.days(2).isValid, ".days(2) 非白名单 → isValid false")
        XCTAssertFalse(AudioCacheRetention.days(100).isValid, ".days(100) 非白名单 → isValid false")
        XCTAssertTrue(AudioCacheRetention.days(3).isValid, "白名单 .days(3) → isValid true")
        XCTAssertTrue(AudioCacheRetention.days(90).isValid, "白名单 .days(90) → isValid true")
        XCTAssertTrue(AudioCacheRetention.unlimited.isValid, "unlimited → isValid true")
    }

    // 非法 .days(2).days 返回 nil，不被当作 2 天过期策略。
    func testRetentionInvalidDaysCaseReturnsNilDays() {
        XCTAssertNil(AudioCacheRetention.days(2).days, ".days(2).days → nil（不可当有效策略消费）")
        XCTAssertNil(AudioCacheRetention.days(100).days)
        XCTAssertEqual(AudioCacheRetention.days(3).days, 3, "白名单 .days(3).days → 3")
        XCTAssertNil(AudioCacheRetention.unlimited.days, "unlimited.days → nil")
    }

    // encode 遇非法 .days(2) 必须抛 EncodingError，禁止落盘。
    func testRetentionEncodeInvalidDaysThrows() {
        let invalid = AudioCacheRetention.days(2)
        XCTAssertThrowsError(try JSONEncoder().encode(invalid), "encode 非法 .days(2) 应抛错") { error in
            guard error is EncodingError else {
                return XCTFail("期望 EncodingError，实际：\(error)")
            }
        }
    }

    // 白名单与 unlimited 的 encode 行为不变（回归保证）。
    func testRetentionValidCasesEncodeDecodeUnchanged() throws {
        for valid in [AudioCacheRetention.unlimited,
                      AudioCacheRetention.days(1),
                      AudioCacheRetention.days(3),
                      AudioCacheRetention.days(90)] {
            XCTAssertTrue(valid.isValid, "白名单/unlimited isValid")
            let data = try JSONEncoder().encode(valid)
            let decoded = try JSONDecoder().decode(AudioCacheRetention.self, from: data)
            XCTAssertEqual(decoded, valid, "白名单往返不变")
        }
    }

    // MARK: - AudioCacheKey 跨镜像稳定

    func testCacheKeyInitRequiresWorkIdAndHash() {
        XCTAssertNil(AudioCacheKey(workId: 0, hash: "1614939/1895968"), "workId=0 无效")
        XCTAssertNil(AudioCacheKey(workId: -1, hash: "1614939/1895968"), "workId<0 无效")
        XCTAssertNil(AudioCacheKey(workId: 1, hash: ""), "hash 空无效")
        XCTAssertNotNil(AudioCacheKey(workId: 1, hash: "1614939/1895968"), "有效 key")
    }

    // 纯空白 hash 被拒绝（trim 后空）。
    func testCacheKeyRejectsWhitespaceOnlyHash() {
        XCTAssertNil(AudioCacheKey(workId: 1, hash: "   \n\t "), "纯空白 hash 无效")
        XCTAssertNil(AudioCacheKey(workId: 1, hash: "\n\r"), "换行空白 hash 无效")
    }

    // hash trim 首尾空白，内部 `/` 保留。
    func testCacheKeyTrimsHashWhitespace() {
        let key = AudioCacheKey(workId: 1, hash: "  1614939/1895968  \n")
        XCTAssertEqual(key?.hash, "1614939/1895968", "trim 首尾空白，内部 / 保留")
    }

    func testCacheKeyInitFromTrackRequiresWorkIdAndHash() {
        let withBoth = AudioTrack(id: "1-1614939/1895968", title: "t",
                                  streamUrl: "https://a/api/media/stream/1614939/1895968",
                                  workId: 1, hash: "1614939/1895968", mediaRoute: .asmrOne)
        let key = AudioCacheKey(track: withBoth)
        XCTAssertNotNil(key)
        XCTAssertEqual(key?.workId, 1)
        XCTAssertEqual(key?.hash, "1614939/1895968")

        let noWorkId = AudioTrack(id: "x", title: "t", streamUrl: "s", workId: nil, hash: "1614939/1895968", mediaRoute: .asmrOne)
        XCTAssertNil(AudioCacheKey(track: noWorkId), "缺 workId → nil")

        let noHash = AudioTrack(id: "x", title: "t", streamUrl: "s", workId: 1, hash: nil, mediaRoute: .asmrOne)
        XCTAssertNil(AudioCacheKey(track: noHash), "缺 hash → nil")

        let emptyHash = AudioTrack(id: "x", title: "t", streamUrl: "s", workId: 1, hash: "", mediaRoute: .asmrOne)
        XCTAssertNil(AudioCacheKey(track: emptyHash), "hash 空串 → nil")
    }

    func testCacheKeyIgnoresStreamUrlMirrorStability() {
        // 同一 workId+hash，不同镜像 streamUrl → key 相等（跨镜像稳定，不重复占用）
        let mirrorA = AudioTrack(id: "1-1614939/1895968", title: "t",
                                 streamUrl: "https://mirror100.asmr.one/api/media/stream/1614939/1895968",
                                 workId: 1, hash: "1614939/1895968", mediaRoute: .asmrOne)
        let mirrorB = AudioTrack(id: "1-1614939/1895968", title: "t",
                                 streamUrl: "https://mirror200.asmr.one/api/media/stream/1614939/1895968",
                                 workId: 1, hash: "1614939/1895968", mediaRoute: .asmrOne)
        let signedA = AudioTrack(id: "1-1614939/1895968", title: "t",
                                 streamUrl: "https://cdn.example.com/stream/1614939/1895968?sig=aaa&exp=100",
                                 workId: 1, hash: "1614939/1895968", mediaRoute: .asmrOne)
        let signedB = AudioTrack(id: "1-1614939/1895968", title: "t",
                                 streamUrl: "https://cdn.example.com/stream/1614939/1895968?sig=bbb&exp=200",
                                 workId: 1, hash: "1614939/1895968", mediaRoute: .asmrOne)

        let keyA = AudioCacheKey(track: mirrorA)
        let keyB = AudioCacheKey(track: mirrorB)
        let keySA = AudioCacheKey(track: signedA)
        let keySB = AudioCacheKey(track: signedB)

        XCTAssertEqual(keyA, keyB, "不同镜像同 workId+hash → key 相等")
        XCTAssertEqual(keySA, keySB, "签名 URL 变化同 workId+hash → key 相等")
        XCTAssertEqual(keyA, keySA, "镜像与 CDN 同 workId+hash → key 相等")

        let otherWork = AudioTrack(id: "2-1614939/1895968", title: "t", streamUrl: "s",
                                   workId: 2, hash: "1614939/1895968", mediaRoute: .asmrOne)
        XCTAssertNotEqual(keyA, AudioCacheKey(track: otherWork), "不同 workId → key 不等")

        let otherHash = AudioTrack(id: "1-1614939/9999999", title: "t", streamUrl: "s",
                                   workId: 1, hash: "1614939/9999999", mediaRoute: .asmrOne)
        XCTAssertNotEqual(keyA, AudioCacheKey(track: otherHash), "不同 hash → key 不等")
    }

    func testCacheKeyHashableStable() {
        let key = AudioCacheKey(workId: 1, hash: "1614939/1895968")!
        let key2 = AudioCacheKey(workId: 1, hash: "1614939/1895968")!
        XCTAssertEqual(key.hashValue, key2.hashValue, "相等 key hashValue 相等")
        let set: Set<AudioCacheKey> = [key, key2]
        XCTAssertEqual(set.count, 1, "Set 去重为 1")
    }

    // stableIdentifier 仅逻辑身份，含 `/` 不可直接作磁盘路径。
    func testCacheKeyStableIdentifierFormat() {
        let key = AudioCacheKey(workId: 123, hash: "1614939/1895968")!
        XCTAssertEqual(key.stableIdentifier, "123/1614939/1895968")
        XCTAssertTrue(key.stableIdentifier.contains("/"), "含 / → AC-1 须 SHA-256 后作目录名")
    }

    func testCacheKeyCodableRoundTrip() throws {
        let key = AudioCacheKey(workId: 1, hash: "1614939/1895968")!
        let data = try JSONEncoder().encode(key)
        let decoded = try JSONDecoder().decode(AudioCacheKey.self, from: data)
        XCTAssertEqual(decoded, key)
    }

    // 恶意 JSON decode 重新验证。
    func testCacheKeyDecodeRejectsZeroWorkId() {
        XCTAssertThrowsError(try decode("{\"workId\":0,\"hash\":\"abc\"}", AudioCacheKey.self),
                            "workId=0 decode 应抛错") { error in
            guard error is DecodingError else {
                return XCTFail("期望 DecodingError，实际：\(error)")
            }
        }
    }

    func testCacheKeyDecodeRejectsBlankHash() {
        XCTAssertThrowsError(try decode("{\"workId\":1,\"hash\":\"  \\n  \"}", AudioCacheKey.self),
                            "空白 hash decode 应抛错")
    }

    func testCacheKeyDecodeTrimsHash() throws {
        let key = try decode("{\"workId\":1,\"hash\":\"  abc/def  \"}", AudioCacheKey.self)
        XCTAssertEqual(key.hash, "abc/def", "decode 也 trim hash")
    }

    // MARK: - ByteRange

    func testByteRangeInitValidation() {
        XCTAssertNotNil(ByteRange(lower: 0, upper: 0), "单字节 [0,0] 有效")
        XCTAssertNotNil(ByteRange(lower: 0, upper: 1023), "bytes=0-1023 有效")
        XCTAssertNil(ByteRange(lower: -1, upper: 0), "lower<0 无效")
        XCTAssertNil(ByteRange(lower: 0, upper: -1), "upper<lower 无效")
        XCTAssertNil(ByteRange(lower: 100, upper: 50), "upper<lower 无效")
    }

    func testByteRangeLength() {
        XCTAssertEqual(ByteRange(lower: 0, upper: 0)!.length, 1, "[0,0] 长度 1")
        XCTAssertEqual(ByteRange(lower: 0, upper: 1023)!.length, 1024, "[0,1023] 长度 1024")
        XCTAssertEqual(ByteRange(lower: 100, upper: 200)!.length, 101)
    }

    // [0, Int64.max] length 饱和钳值，不溢出回绕。
    func testByteRangeLengthSaturatesAtInt64Max() {
        let r = ByteRange(lower: 0, upper: Int64.max)!
        XCTAssertEqual(r.length, Int64.max, "[0, Int64.max].length 饱和钳为 Int64.max")
    }

    func testByteRangeContains() {
        let r = ByteRange(lower: 100, upper: 200)!
        XCTAssertFalse(r.contains(99))
        XCTAssertTrue(r.contains(100))
        XCTAssertTrue(r.contains(150))
        XCTAssertTrue(r.contains(200))
        XCTAssertFalse(r.contains(201))
    }

    func testByteRangeOverlaps() {
        let a = ByteRange(lower: 0, upper: 100)!
        XCTAssertTrue(a.overlaps(ByteRange(lower: 50, upper: 150)!), "相交")
        XCTAssertTrue(a.overlaps(ByteRange(lower: 0, upper: 100)!), "相等")
        XCTAssertTrue(a.overlaps(ByteRange(lower: 100, upper: 200)!), "边界相邻重叠点")
        XCTAssertFalse(a.overlaps(ByteRange(lower: 101, upper: 200)!), "相离不重叠")
        XCTAssertFalse(a.overlaps(ByteRange(lower: 200, upper: 300)!), "完全在外不重叠")
    }

    func testByteRangeMergedOverlapping() {
        let a = ByteRange(lower: 0, upper: 100)!
        let b = ByteRange(lower: 50, upper: 150)!
        XCTAssertEqual(a.merged(b), ByteRange(lower: 0, upper: 150), "相交合并取最宽")
    }

    func testByteRangeMergedAdjacent() {
        let a = ByteRange(lower: 0, upper: 100)!
        let b = ByteRange(lower: 101, upper: 200)!
        XCTAssertEqual(a.merged(b), ByteRange(lower: 0, upper: 200), "相邻（无缺口）合并")
    }

    func testByteRangeMergedDisjointReturnsNil() {
        let a = ByteRange(lower: 0, upper: 100)!
        let b = ByteRange(lower: 200, upper: 300)!
        XCTAssertNil(a.merged(b), "相离返回 nil")
    }

    func testByteRangeMergedContained() {
        let a = ByteRange(lower: 0, upper: 300)!
        let b = ByteRange(lower: 100, upper: 200)!
        XCTAssertEqual(a.merged(b), ByteRange(lower: 0, upper: 300), "包含关系合并取外层")
    }

    // 相邻判定在 Int64.max 附近不溢出。
    func testByteRangeMergedNearInt64MaxNoOverflow() {
        let nearMax = ByteRange(lower: Int64.max - 100, upper: Int64.max - 1)!
        let atMax = ByteRange(lower: Int64.max, upper: Int64.max)!
        // 相邻（nearMax.upper+1 == atMax.lower），合并不溢出
        XCTAssertEqual(nearMax.merged(atMax),
                       ByteRange(lower: Int64.max - 100, upper: Int64.max),
                       "Int64.max 附近相邻合并不溢出")
    }

    func testByteRangeMergedFullRangeWithInnerNoOverflow() {
        let full = ByteRange(lower: 0, upper: Int64.max)!
        let inner = ByteRange(lower: 0, upper: 100)!
        XCTAssertEqual(full.merged(inner), full, "[0,Int64.max] 与内部区间合并返回自身，不溢出")
    }

    // 相离区间不能因反向比较被误并；相邻判定必须双向严格。
    func testByteRangeMergedReverseDisjointReturnsNil() {
        let a = ByteRange(lower: 100, upper: 200)!
        let b = ByteRange(lower: 0, upper: 50)!
        XCTAssertNil(a.merged(b), "[100,200]+[0,50] 反向相离 → nil")
        XCTAssertNil(b.merged(a), "[0,50]+[100,200] 反向相离 → nil")
    }

    // 中间有缺口（非恰好相邻）不合并，两个方向均 nil。
    func testByteRangeMergedGapBetweenReturnsNil() {
        let a = ByteRange(lower: 0, upper: 50)!
        let b = ByteRange(lower: 60, upper: 200)!     // [60,200]，缺口 [51,59]
        XCTAssertNil(a.merged(b), "[0,50]+[60,200] 有缺口 → nil")
        XCTAssertNil(b.merged(a), "反向有缺口 → nil")
    }

    // 恰好相邻双向合并一致。
    func testByteRangeMergedAdjacentBidirectional() {
        let a = ByteRange(lower: 0, upper: 99)!
        let b = ByteRange(lower: 100, upper: 200)!
        XCTAssertEqual(a.merged(b), ByteRange(lower: 0, upper: 200), "a 左 b 右相邻合并")
        XCTAssertEqual(b.merged(a), ByteRange(lower: 0, upper: 200), "b 右 a 左相邻合并（反向）")
    }

    // Int64.max 边界双向相邻合并不溢出。
    func testByteRangeMergedNearInt64MaxBidirectionalNoOverflow() {
        let nearMax = ByteRange(lower: Int64.max - 100, upper: Int64.max - 1)!
        let atMax = ByteRange(lower: Int64.max, upper: Int64.max)!
        XCTAssertEqual(nearMax.merged(atMax),
                       ByteRange(lower: Int64.max - 100, upper: Int64.max),
                       "nearMax 左 atMax 右相邻合并不溢出")
        XCTAssertEqual(atMax.merged(nearMax),
                       ByteRange(lower: Int64.max - 100, upper: Int64.max),
                       "反向相邻合并不溢出")
    }

    func testByteRangeComparable() {
        let r1 = ByteRange(lower: 0, upper: 100)!
        let r2 = ByteRange(lower: 50, upper: 150)!
        let r3 = ByteRange(lower: 0, upper: 200)!
        XCTAssertTrue(r1 < r2, "lower 小的排前")
        XCTAssertTrue(r1 < r3, "lower 相等 upper 小的排前")
        XCTAssertFalse(r2 < r1)
    }

    func testByteRangeCodableRoundTrip() throws {
        let r = ByteRange(lower: 100, upper: 999)!
        let data = try JSONEncoder().encode(r)
        let decoded = try JSONDecoder().decode(ByteRange.self, from: data)
        XCTAssertEqual(decoded, r)
    }

    // 恶意 JSON decode 走验证 init。
    func testByteRangeDecodeRejectsUpperLowerThanLower() {
        XCTAssertThrowsError(try decode("{\"lower\":100,\"upper\":50}", ByteRange.self),
                            "upper<lower decode 应抛错") { error in
            guard error is DecodingError else {
                return XCTFail("期望 DecodingError，实际：\(error)")
            }
        }
    }

    func testByteRangeDecodeRejectsNegativeLower() {
        XCTAssertThrowsError(try decode("{\"lower\":-1,\"upper\":0}", ByteRange.self),
                            "lower<0 decode 应抛错")
    }

    // MARK: - RangeSet

    func testRangeSetEmpty() {
        XCTAssertTrue(RangeSet.empty.isEmpty)
        XCTAssertEqual(RangeSet.empty.ranges, [])
        XCTAssertEqual(RangeSet.empty.totalLength, 0)
        XCTAssertTrue(RangeSet([]).isEmpty)
    }

    func testRangeSetNormalizesOverlappingAndAdjacent() {
        let rs = RangeSet([
            ByteRange(lower: 0, upper: 100)!,
            ByteRange(lower: 50, upper: 150)!,
            ByteRange(lower: 200, upper: 300)!,
            ByteRange(lower: 151, upper: 199)!
        ])
        XCTAssertEqual(rs.ranges, [ByteRange(lower: 0, upper: 300)!], "相交+相邻归一为单区间")
    }

    // 输入顺序反转后仍只合并真正相邻/重叠项，不误并相离区间（merged 严格 == 的下游验证）。
    func testRangeSetNormalizeDoesNotMergeDisjointReversed() {
        let a = ByteRange(lower: 0, upper: 50)!
        let b = ByteRange(lower: 60, upper: 200)!   // 与 a 有缺口 [51,59]
        let rs1 = RangeSet([a, b])
        let rs2 = RangeSet([b, a])
        XCTAssertEqual(rs1.ranges, [a, b], "顺序1：有缺口不合并")
        XCTAssertEqual(rs2.ranges, [a, b], "顺序2反转：仍有缺口不合并")
        XCTAssertEqual(rs1, rs2, "顺序无关，归一化结果一致")
    }

    func testRangeSetSortedAscendingDisjoint() {
        let rs = RangeSet([
            ByteRange(lower: 500, upper: 600)!,
            ByteRange(lower: 0, upper: 100)!,
            ByteRange(lower: 200, upper: 300)!
        ])
        XCTAssertEqual(rs.ranges, [
            ByteRange(lower: 0, upper: 100)!,
            ByteRange(lower: 200, upper: 300)!,
            ByteRange(lower: 500, upper: 600)!
        ], "升序互斥不相邻")
    }

    func testRangeSetDuplicatesDeduped() {
        let rs = RangeSet([
            ByteRange(lower: 0, upper: 100)!,
            ByteRange(lower: 0, upper: 100)!
        ])
        XCTAssertEqual(rs.ranges.count, 1, "重复区间归一为 1")
        XCTAssertEqual(rs.totalLength, 101)
    }

    func testRangeSetTotalLength() {
        let rs = RangeSet([
            ByteRange(lower: 0, upper: 99)!,
            ByteRange(lower: 200, upper: 299)!
        ])
        XCTAssertEqual(rs.totalLength, 200)
    }

    // 真正饱和输入。[0, Int64.max] 单区间 length 已饱和为 Int64.max，
    // 合法区间无法再放第二段（已占满整个 Int64 域），故 RangeSet totalLength 钳值由单区间 length 饱和体现。
    func testRangeSetTotalLengthSaturatesWithFullRange() {
        let rs = RangeSet([ByteRange(lower: 0, upper: Int64.max)!])
        XCTAssertEqual(rs.totalLength, Int64.max,
                       "单区间 [0,Int64.max] length 饱和 → totalLength 钳为 Int64.max")
    }

    func testRangeSetContains() {
        let rs = RangeSet([
            ByteRange(lower: 0, upper: 100)!,
            ByteRange(lower: 200, upper: 300)!
        ])
        XCTAssertTrue(rs.contains(0))
        XCTAssertTrue(rs.contains(100))
        XCTAssertFalse(rs.contains(101))
        XCTAssertFalse(rs.contains(199))
        XCTAssertTrue(rs.contains(200))
        XCTAssertTrue(rs.contains(300))
        XCTAssertFalse(rs.contains(301))
    }

    func testRangeSetInserting() {
        let rs = RangeSet([ByteRange(lower: 0, upper: 100)!])
        let inserted = rs.inserting(ByteRange(lower: 50, upper: 150)!)
        XCTAssertEqual(rs.ranges, [ByteRange(lower: 0, upper: 100)!], "原集不变（值类型）")
        XCTAssertEqual(inserted.ranges, [ByteRange(lower: 0, upper: 150)!], "插入后归一合并")
    }

    func testRangeSetUnion() {
        let a = RangeSet([ByteRange(lower: 0, upper: 100)!])
        let b = RangeSet([ByteRange(lower: 50, upper: 150)!,
                          ByteRange(lower: 300, upper: 400)!])
        let u = a.union(b)
        XCTAssertEqual(u.ranges, [ByteRange(lower: 0, upper: 150)!,
                                  ByteRange(lower: 300, upper: 400)!], "并集归一")
    }

    func testRangeSetCovers() {
        let rs = RangeSet([ByteRange(lower: 0, upper: 100)!,
                           ByteRange(lower: 101, upper: 200)!])  // 归一为 [0,200]
        XCTAssertTrue(rs.covers(ByteRange(lower: 0, upper: 200)!), "全覆盖")
        XCTAssertTrue(rs.covers(ByteRange(lower: 50, upper: 150)!), "子区间覆盖")
        XCTAssertFalse(rs.covers(ByteRange(lower: 0, upper: 201)!), "超出范围不覆盖")
    }

    // clamped 裁剪到 bounds 交集。
    func testRangeSetClampedToBounds() {
        let rs = RangeSet([ByteRange(lower: 0, upper: 200)!])
        let clamped = rs.clamped(to: ByteRange(lower: 50, upper: 100)!)
        XCTAssertEqual(clamped.ranges, [ByteRange(lower: 50, upper: 100)!], "裁剪到 bounds 交集")
    }

    func testRangeSetClampedDropsOutOfRange() {
        let rs = RangeSet([ByteRange(lower: 0, upper: 50)!, ByteRange(lower: 200, upper: 300)!])
        let clamped = rs.clamped(to: ByteRange(lower: 100, upper: 150)!)
        XCTAssertTrue(clamped.isEmpty, "完全越界区间被丢弃")
    }

    func testRangeSetClampedPartialOverlap() {
        let rs = RangeSet([ByteRange(lower: 0, upper: 200)!])
        let clamped = rs.clamped(to: ByteRange(lower: 150, upper: 300)!)
        XCTAssertEqual(clamped.ranges, [ByteRange(lower: 150, upper: 200)!], "部分重叠裁剪到交集")
    }

    func testRangeSetGapsFullCoverage() {
        let rs = RangeSet([ByteRange(lower: 0, upper: 999)!])
        XCTAssertEqual(rs.gaps(within: ByteRange(lower: 0, upper: 999)!), [],
                       "全覆盖无缺口")
    }

    func testRangeSetGapsEmptySet() {
        let rs = RangeSet.empty
        let gaps = rs.gaps(within: ByteRange(lower: 0, upper: 99)!)
        XCTAssertEqual(gaps, [ByteRange(lower: 0, upper: 99)!], "空集 → 整个 bounds 为缺口")
    }

    func testRangeSetGapsPartialCoverage() {
        let rs = RangeSet([
            ByteRange(lower: 0, upper: 99)!,
            ByteRange(lower: 200, upper: 299)!
        ])
        let gaps = rs.gaps(within: ByteRange(lower: 0, upper: 399)!)
        XCTAssertEqual(gaps, [ByteRange(lower: 100, upper: 199)!,
                              ByteRange(lower: 300, upper: 399)!], "部分覆盖缺口")
    }

    func testRangeSetGapsRangeStartingBeforeBounds() {
        let rs = RangeSet([ByteRange(lower: 0, upper: 150)!])
        let gaps = rs.gaps(within: ByteRange(lower: 100, upper: 300)!)
        XCTAssertEqual(gaps, [ByteRange(lower: 151, upper: 300)!],
                       "区间起始早于 bounds，缺口仅从 151 到 300")
    }

    func testRangeSetGapsRangeExtendingBeyondBounds() {
        let rs = RangeSet([ByteRange(lower: 0, upper: 500)!])
        let gaps = rs.gaps(within: ByteRange(lower: 0, upper: 300)!)
        XCTAssertEqual(gaps, [], "区间超出 bounds 上界 → 无缺口")
    }

    // gaps 在 bounds=[0, Int64.max] 时不溢出（不用越界哨兵）。
    func testRangeSetGapsFullRangeBoundsInt64Max() {
        let rs = RangeSet([ByteRange(lower: 0, upper: Int64.max)!])
        let gaps = rs.gaps(within: ByteRange(lower: 0, upper: Int64.max)!)
        XCTAssertEqual(gaps, [], "[0,Int64.max] 全覆盖无缺口，不溢出")
    }

    func testRangeSetGapsEmptySetBoundsInt64Max() {
        let rs = RangeSet.empty
        let gaps = rs.gaps(within: ByteRange(lower: 0, upper: Int64.max)!)
        XCTAssertEqual(gaps, [ByteRange(lower: 0, upper: Int64.max)!],
                       "空集 → 整个 [0,Int64.max] 缺口，不溢出")
    }

    func testRangeSetCodableRoundTrip() throws {
        let rs = RangeSet([
            ByteRange(lower: 0, upper: 100)!,
            ByteRange(lower: 200, upper: 300)!
        ])
        let data = try JSONEncoder().encode(rs)
        let decoded = try JSONDecoder().decode(RangeSet.self, from: data)
        XCTAssertEqual(decoded, rs)
    }

    // 恶意/未排序 JSON decode 后归一化。
    func testRangeSetDecodeNormalizesUnsortedOverlapping() throws {
        let json = "{\"ranges\":[{\"lower\":200,\"upper\":300},{\"lower\":0,\"upper\":100},{\"lower\":50,\"upper\":250}]}"
        let rs = try decode(json, RangeSet.self)
        XCTAssertEqual(rs.ranges, [ByteRange(lower: 0, upper: 300)!],
                       "decode 后归一化：未排序+重叠 → 单区间")
    }

    func testRangeSetDecodeRejectsInvalidInnerRange() {
        let json = "{\"ranges\":[{\"lower\":0,\"upper\":100},{\"lower\":200,\"upper\":50}]}"
        XCTAssertThrowsError(try decode(json, RangeSet.self),
                            "内部非法 ByteRange decode 应抛错") { error in
            guard error is DecodingError else {
                return XCTFail("期望 DecodingError，实际：\(error)")
            }
        }
    }

    // MARK: - Manifest

    private let refDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeKey() -> AudioCacheKey {
        AudioCacheKey(workId: 1, hash: "1614939/1895968")!
    }

    func testManifestCodableRoundTrip() throws {
        let manifest = AudioCacheManifest(
            key: makeKey(),
            contentLength: 1000,
            cachedRanges: RangeSet([ByteRange(lower: 0, upper: 499)!]),
            createdAt: refDate,
            lastAccessedAt: refDate,
            isUserRetained: false)
        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(AudioCacheManifest.self, from: data)
        XCTAssertEqual(decoded, manifest)
    }

    func testManifestStatusPartialWhenNotFullyCovered() {
        let manifest = AudioCacheManifest(
            key: makeKey(),
            contentLength: 1000,
            cachedRanges: RangeSet([ByteRange(lower: 0, upper: 499)!]),
            createdAt: refDate,
            lastAccessedAt: refDate,
            isUserRetained: false)
        XCTAssertEqual(manifest.status, .partial, "部分覆盖 → partial")
        XCTAssertFalse(manifest.isFullyCached)
        XCTAssertEqual(manifest.cachedBytes, 500, "cachedBytes = cachedRanges.totalLength")
    }

    func testManifestStatusCompleteWhenFullyCovered() {
        let manifest = AudioCacheManifest(
            key: makeKey(),
            contentLength: 1000,
            cachedRanges: RangeSet([
                ByteRange(lower: 0, upper: 499)!,
                ByteRange(lower: 500, upper: 999)!
            ]),
            createdAt: refDate,
            lastAccessedAt: refDate,
            isUserRetained: false)
        XCTAssertEqual(manifest.status, .complete, "全覆盖 → complete")
        XCTAssertTrue(manifest.isFullyCached)
        XCTAssertEqual(manifest.cachedBytes, 1000)
    }

    func testManifestStatusCompleteWithExactSingleRange() {
        let manifest = AudioCacheManifest(
            key: makeKey(),
            contentLength: 100,
            cachedRanges: RangeSet([ByteRange(lower: 0, upper: 99)!]),
            createdAt: refDate,
            lastAccessedAt: refDate,
            isUserRetained: false)
        XCTAssertEqual(manifest.status, .complete, "单区间精确覆盖 → complete")
    }

    func testManifestForbidsFakingCompleteWithPartialRanges() {
        let manifest = AudioCacheManifest(
            key: makeKey(),
            contentLength: 1000,
            cachedRanges: RangeSet([ByteRange(lower: 0, upper: 499)!]),
            createdAt: refDate,
            lastAccessedAt: refDate,
            isUserRetained: false)
        XCTAssertEqual(manifest.status, .partial, "init 派生纠正：无法伪造 complete")
    }

    func testManifestCachedBytesDerivedFromRanges() {
        let manifest = AudioCacheManifest(
            key: makeKey(),
            contentLength: 1000,
            cachedRanges: RangeSet([
                ByteRange(lower: 0, upper: 99)!,
                ByteRange(lower: 500, upper: 599)!
            ]),
            createdAt: refDate,
            lastAccessedAt: refDate,
            isUserRetained: false)
        XCTAssertEqual(manifest.cachedBytes, 200, "cachedBytes 由 ranges 派生")
        XCTAssertEqual(manifest.cachedBytes, manifest.cachedRanges.totalLength)
    }

    // isUserRetained 持久化往返。
    func testManifestIsUserRetainedRoundTrip() {
        let manifest = AudioCacheManifest(
            key: makeKey(),
            contentLength: 1000,
            cachedRanges: RangeSet.empty,
            createdAt: refDate,
            lastAccessedAt: refDate,
            isUserRetained: true)
        XCTAssertTrue(manifest.isUserRetained, "isUserRetained 存储往返")
    }

    func testManifestIsFullyCachedConsistentWithStatus() {
        let partial = AudioCacheManifest(
            key: makeKey(), contentLength: 1000,
            cachedRanges: RangeSet([ByteRange(lower: 0, upper: 99)!]),
            createdAt: refDate, lastAccessedAt: refDate, isUserRetained: false)
        XCTAssertEqual(partial.isFullyCached, partial.status == .complete, "一致性")

        let complete = AudioCacheManifest(
            key: makeKey(), contentLength: 1000,
            cachedRanges: RangeSet([ByteRange(lower: 0, upper: 999)!]),
            createdAt: refDate, lastAccessedAt: refDate, isUserRetained: false)
        XCTAssertEqual(complete.isFullyCached, complete.status == .complete, "一致性")
    }

    func testManifestStatusPartialWhenContentLengthZeroOrNegative() {
        let zero = AudioCacheManifest(
            key: makeKey(), contentLength: 0,
            cachedRanges: RangeSet.empty,
            createdAt: refDate, lastAccessedAt: refDate, isUserRetained: false)
        XCTAssertEqual(zero.status, .partial, "contentLength=0 → partial")
        XCTAssertEqual(zero.cachedBytes, 0, "contentLength=0 → 空 ranges")

        let negative = AudioCacheManifest(
            key: makeKey(), contentLength: -1,
            cachedRanges: RangeSet([ByteRange(lower: 0, upper: 99)!]),
            createdAt: refDate, lastAccessedAt: refDate, isUserRetained: false)
        XCTAssertEqual(negative.status, .partial, "contentLength<0 → partial")
        XCTAssertTrue(negative.cachedRanges.isEmpty, "contentLength<0 → ranges 裁剪为空")
    }

    // Manifest 裁剪越界 ranges 到资源边界，cachedBytes 不计越界区间。
    func testManifestClampsRangesToContentLength() {
        let manifest = AudioCacheManifest(
            key: makeKey(), contentLength: 100,
            cachedRanges: RangeSet([ByteRange(lower: 0, upper: 200)!]),  // 超出 contentLength
            createdAt: refDate, lastAccessedAt: refDate, isUserRetained: false)
        XCTAssertEqual(manifest.cachedRanges.ranges, [ByteRange(lower: 0, upper: 99)!],
                       "裁剪到 [0, contentLength-1]")
        XCTAssertEqual(manifest.cachedBytes, 100, "cachedBytes 不计越界部分")
        XCTAssertEqual(manifest.status, .complete, "裁剪后全覆盖 → complete")
    }

    func testManifestDropsRangesBeyondContentLength() {
        let manifest = AudioCacheManifest(
            key: makeKey(), contentLength: 100,
            cachedRanges: RangeSet([ByteRange(lower: 200, upper: 300)!]),  // 完全越界
            createdAt: refDate, lastAccessedAt: refDate, isUserRetained: false)
        XCTAssertTrue(manifest.cachedRanges.isEmpty, "完全越界区间被丢弃")
        XCTAssertEqual(manifest.cachedBytes, 0)
        XCTAssertEqual(manifest.status, .partial)
    }

    func testManifestClampsPartiallyOverlappingRange() {
        let manifest = AudioCacheManifest(
            key: makeKey(), contentLength: 100,
            cachedRanges: RangeSet([ByteRange(lower: 50, upper: 200)!]),  // 部分越界
            createdAt: refDate, lastAccessedAt: refDate, isUserRetained: false)
        XCTAssertEqual(manifest.cachedRanges.ranges, [ByteRange(lower: 50, upper: 99)!],
                       "部分越界裁剪到 [50, 99]")
        XCTAssertEqual(manifest.cachedBytes, 50)
        XCTAssertEqual(manifest.status, .partial, "未全覆盖 → partial")
    }

    // 恶意 JSON 带伪造 status/cachedBytes，decode 重派生忽略伪造字段。
    func testManifestDecodeIgnoresForgedStatusAndCachedBytes() throws {
        let json = """
        {"key":{"workId":1,"hash":"1614939/1895968"},"contentLength":1000,"cachedRanges":{"ranges":[{"lower":0,"upper":99}]},"createdAt":1700000000,"lastAccessedAt":1700000000,"isUserRetained":false,"status":"complete","cachedBytes":999}
        """
        let manifest = try decode(json, AudioCacheManifest.self)
        XCTAssertEqual(manifest.status, .partial, "重派生纠正伪造 complete")
        XCTAssertEqual(manifest.cachedBytes, 100, "重派生 cachedBytes，忽略伪造 999")
    }

    func testManifestDecodeReClampsRangesToContentLength() throws {
        // JSON 带越界 ranges（200-300），contentLength=100 → decode 后裁剪丢弃
        let json = """
        {"key":{"workId":1,"hash":"1614939/1895968"},"contentLength":100,"cachedRanges":{"ranges":[{"lower":200,"upper":300}]},"createdAt":1700000000,"lastAccessedAt":1700000000,"isUserRetained":false}
        """
        let manifest = try decode(json, AudioCacheManifest.self)
        XCTAssertTrue(manifest.cachedRanges.isEmpty, "decode 后裁剪越界 ranges")
        XCTAssertEqual(manifest.cachedBytes, 0)
    }

    // MARK: - 淘汰判定

    func testEvictionOnlyCapacityExceeded() {
        let d = AudioCacheEvictionDecision(capacityExceeded: true, retentionExpired: false, isProtected: false)
        XCTAssertTrue(d.shouldEvict, "仅容量超限 → 淘汰")
        XCTAssertEqual(d.reasons, [.capacityExceeded])
        XCTAssertFalse(d.isProtected)
    }

    func testEvictionOnlyRetentionExpired() {
        let d = AudioCacheEvictionDecision(capacityExceeded: false, retentionExpired: true, isProtected: false)
        XCTAssertTrue(d.shouldEvict, "仅保留过期 → 淘汰")
        XCTAssertEqual(d.reasons, [.retentionExpired])
    }

    func testEvictionBothReasons() {
        let d = AudioCacheEvictionDecision(capacityExceeded: true, retentionExpired: true, isProtected: false)
        XCTAssertTrue(d.shouldEvict, "两者均触发 → 淘汰")
        XCTAssertEqual(d.reasons, [.capacityExceeded, .retentionExpired], "reasons 记录两者")
    }

    func testEvictionNeitherReason() {
        let d = AudioCacheEvictionDecision(capacityExceeded: false, retentionExpired: false, isProtected: false)
        XCTAssertFalse(d.shouldEvict, "无触发 → 不淘汰")
        XCTAssertTrue(d.reasons.isEmpty)
    }

    // isProtected 阻止淘汰但保留 reasons（运行时合成保护）。
    func testEvictionProtectedBlocksEvictionButKeepsReasons() {
        let d = AudioCacheEvictionDecision(capacityExceeded: true, retentionExpired: true, isProtected: true)
        XCTAssertFalse(d.shouldEvict, "isProtected 阻止淘汰")
        XCTAssertEqual(d.reasons, [.capacityExceeded, .retentionExpired], "isProtected 仍记录触发原因")
        XCTAssertTrue(d.isProtected)
    }

    func testEvictionProtectedWithSingleReason() {
        let d = AudioCacheEvictionDecision(capacityExceeded: true, retentionExpired: false, isProtected: true)
        XCTAssertFalse(d.shouldEvict, "isProtected 阻止淘汰（单原因）")
        XCTAssertEqual(d.reasons, [.capacityExceeded], "仍记录单原因")
    }

    func testEvictionProtectedWithNoReasons() {
        let d = AudioCacheEvictionDecision(capacityExceeded: false, retentionExpired: false, isProtected: true)
        XCTAssertFalse(d.shouldEvict, "无触发 + isProtected → 不淘汰")
        XCTAssertTrue(d.reasons.isEmpty)
    }

    func testEvictionDecisionEquatable() {
        let a = AudioCacheEvictionDecision(capacityExceeded: true, retentionExpired: false, isProtected: false)
        let b = AudioCacheEvictionDecision(capacityExceeded: true, retentionExpired: false, isProtected: false)
        let c = AudioCacheEvictionDecision(capacityExceeded: true, retentionExpired: false, isProtected: true)
        XCTAssertEqual(a, b, "相同输入 → 相等")
        XCTAssertNotEqual(a, c, "isProtected 不同 → 不等")
    }
}
