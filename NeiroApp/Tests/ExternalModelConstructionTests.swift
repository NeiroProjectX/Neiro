import Foundation
import XCTest
@testable import Neiro

/// 外源模型的显式构造入口契约：不做 JSON 解码时仍保持与解码一致的字段校验与回归兼容。
/// 显式入口只覆盖外站实际可得的字段，缺失字段不得被猜造，非法数值必须抛错。
final class ExternalModelConstructionTests: XCTestCase {

    private let workTitle = "晚晚 老婆系列"

    private func decode<T: Decodable>(_ json: String, _ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func makeMount(catalogRJ: String? = "RJ01728828",
                           displayTitle: String? = nil,
                           sourceBadge: String? = nil) -> SourceMountIdentity {
        SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistMoonInstance,
            rawWorkKey: "asmr1/RJ01728828",
            catalogRJ: catalogRJ,
            sourcePageURL: URL(string: "https://asmrmoon.com/work")!,
            coverURL: URL(string: "https://cover.invalid/RJ01728828.jpg")!,
            displayTitle: displayTitle ?? workTitle,
            sourceBadge: sourceBadge)
    }

    // MARK: - Work 显式构造

    func testWorkExplicitInitRejectsNegativeDuration() {
        for value in [-1.0, -0.5, -Double.leastNonzeroMagnitude] {
            XCTAssertThrowsError(try Work(id: 1, title: workTitle, duration: value),
                                 "负时长 \(value) 应抛错") { error in
                XCTAssertTrue(error is DecodingError, "与解码一致抛 DecodingError，实际：\(error)")
            }
        }
    }

    func testWorkExplicitInitRejectsNonFiniteAndOutOfRangeDuration() {
        for value in [Double.nan, .infinity, -.infinity, Double(Int.max)] {
            XCTAssertThrowsError(try Work(id: 1, title: workTitle, duration: value),
                                 "非有限或越界时长 \(value) 应抛错") { error in
                XCTAssertTrue(error is DecodingError, "与解码一致抛 DecodingError，实际：\(error)")
            }
        }
    }

    func testWorkExplicitInitAcceptsMissingAndValidDuration() throws {
        let noDuration = try Work(id: 1, title: workTitle)
        XCTAssertNil(noDuration.duration, "缺省时长保持 nil")
        let timed = try Work(id: 1, title: workTitle, duration: 120)
        XCTAssertEqual(timed.duration, 120, "有效时长按原值存储")
        let zero = try Work(id: 1, title: workTitle, duration: 0)
        XCTAssertEqual(zero.duration, 0, "0 秒是合法时长")
    }

    func testWorkExplicitInitRoundTripsMountAndSourceFields() throws {
        let mount = makeMount()
        let work = try Work(id: 1_000_000_002,
                            title: workTitle,
                            sourceId: "RJ01728828",
                            sourceType: "dlsite",
                            sourceUrl: "https://asmrmoon.com/work",
                            duration: 300,
                            otherLanguageEditions: nil,
                            sourceMount: mount)
        XCTAssertEqual(work.id, 1_000_000_002, "会话内 ID 存储")
        XCTAssertEqual(work.title, workTitle, "标题存储")
        XCTAssertEqual(work.sourceMount, mount, "挂载身份往返")
        XCTAssertEqual(work.sourceId, "RJ01728828", "真实番号往返")
        XCTAssertEqual(work.sourceType, "dlsite", "来源类型往返")
        XCTAssertEqual(work.sourceUrl, "https://asmrmoon.com/work", "来源页面往返")
        XCTAssertEqual(work.duration, 300, "时长存储")
        XCTAssertNil(work.otherLanguageEditions, "译本缺省为空")
        XCTAssertNil(work.progress, "外源作品没有线上进度")
        XCTAssertNil(work.tags, "外源作品不伪造标签")
        XCTAssertNil(work.images, "外源作品不伪造图片列表")
    }

    func testWorkWithLocalIDReplacesIDAndKeepsOtherFields() throws {
        let mount = makeMount()
        let original = try Work(id: 0, title: workTitle, sourceId: "RJ01728828", duration: 300, sourceMount: mount)
        let stamped = original.withLocalID(1_000_000_003)
        XCTAssertEqual(stamped.id, 1_000_000_003, "本地 ID 被替换")
        XCTAssertNotEqual(stamped, original, "本地 ID 不同 → 作品不相等")
        XCTAssertEqual(stamped.title, original.title, "标题不变")
        XCTAssertEqual(stamped.sourceMount, original.sourceMount, "挂载身份不变")
        XCTAssertEqual(stamped.sourceId, original.sourceId, "真实番号不变")
        XCTAssertEqual(stamped.duration, original.duration, "时长不变")
        XCTAssertEqual(stamped.sourceType, original.sourceType, "来源类型不变")
        XCTAssertEqual(stamped.sourceUrl, original.sourceUrl, "来源页面不变")
    }

    // MARK: - displayId

    func testWorkDisplayIdShowsBadgeAndCleanedTitleWithoutSourceId() throws {
        // 角标随挂载身份一并传递，展示层直接读取而不按 provider 组合键回查。
        let badge = ExternalSourceID.badgeName(for: ExternalSourceID.alistMoon)
        let mount = makeMount(displayTitle: workTitle, sourceBadge: badge)
        let work = try Work(id: 1_000_000_004, title: "asmr1", sourceId: nil, sourceMount: mount)
        let displayId = work.displayId
        XCTAssertNil(displayId.range(of: #"^RJ\d+$"#, options: .regularExpression),
                     "外源作品不得伪造 RJ 番号")
        XCTAssertTrue(displayId.contains(workTitle), "展示清洗后的作品名")
        XCTAssertFalse(displayId.contains("asmr1"), "不展示站点目录名")
        XCTAssertTrue(displayId.contains(badge), "带来源角标")
        XCTAssertFalse(displayId.contains(mount.providerID), "不展示内部来源标识")
    }

    func testWorkDisplayIdReturnsRealSourceIdUnchanged() throws {
        let catalogued = try Work(id: 1_000_000_005, title: workTitle,
                                  sourceId: "RJ01728828", sourceMount: makeMount())
        XCTAssertEqual(catalogued.displayId, "RJ01728828", "有真实番号时原样展示")

        let plain = try decode(#"{"id":16000000,"title":"t"}"#, Work.self)
        XCTAssertEqual(plain.displayId, "RJ16000000", "asmr.one 作品仍按 ID 格式化番号（回归）")
    }

    // MARK: - TrackNode 显式构造

    func testTrackNodeExplicitInitRejectsInvalidDuration() {
        for value in [-1.0, -0.5, Double.nan, .infinity, -.infinity, Double(Int.max)] {
            XCTAssertThrowsError(try TrackNode(type: .audio, title: "a.mp3", hash: "k", duration: value),
                                 "非法时长 \(value) 应抛错") { error in
                XCTAssertTrue(error is DecodingError, "与解码一致抛 DecodingError，实际：\(error)")
            }
        }
    }

    func testTrackNodeExplicitInitPreservesHashAndTrackMount() throws {
        let trackKey = "asmr1/RJ01728828/track:3"
        let trackMount = SourceTrackMount(rawTrackKey: trackKey)
        let node = try TrackNode(type: .audio,
                                 title: "03.mp3",
                                 hash: trackKey,
                                 mediaStreamUrl: "https://media.invalid/03.mp3",
                                 duration: 90,
                                 sourceTrackMount: trackMount)
        XCTAssertEqual(node.hash, trackKey, "hash 原样保留")
        XCTAssertEqual(node.id, trackKey, "id 取 hash")
        XCTAssertEqual(node.sourceTrackMount, trackMount, "轨道身份往返")
        XCTAssertEqual(node.mediaStreamUrl, "https://media.invalid/03.mp3", "站点媒体地址存储")
        XCTAssertEqual(node.duration, 90, "时长存储")
        XCTAssertNil(node.mediaDownloadUrl, "未提供下载地址")

        let cjkKey = "asmr1/中文 音声/track:0"
        let cjkNode = try TrackNode(type: .audio,
                                    title: "01.mp3",
                                    hash: cjkKey,
                                    sourceTrackMount: SourceTrackMount(rawTrackKey: cjkKey))
        XCTAssertEqual(cjkNode.hash, cjkKey, "含空格与中文的轨道键不被改写")
        XCTAssertEqual(cjkNode.id, ExternalSourceIdentity.keyComponent(cjkKey), "外源展示身份编码与原始请求键分开")

        let untitled = try TrackNode(type: .audio, title: "a.mp3", hash: nil)
        XCTAssertNil(untitled.hash, "无 hash 保持 nil")
        XCTAssertEqual(untitled.id, "a.mp3", "无 hash 时 id 退化为标题")
    }

    func testSourceModificationDateRoundTripsWithoutChangingNodeIdentity() throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let node = try TrackNode(type: .folder, title: "目录", hash: "dir:目录", children: [],
                                 sourceTrackMount: SourceTrackMount(rawTrackKey: "目录"), sourceModifiedAt: date)
        let restored = try JSONDecoder().decode(TrackNode.self, from: JSONEncoder().encode(node))
        XCTAssertEqual(restored.sourceModifiedAt, date)
        XCTAssertEqual(restored.id, node.id)
        XCTAssertEqual(restored.sourceTrackMount, node.sourceTrackMount)
    }

    // MARK: - 解码回归（旧响应不含新字段）

    func testWorkAndTrackNodeDecodeWithoutExternalFields() throws {
        let work = try decode(#"{"id":1,"title":"t"}"#, Work.self)
        XCTAssertNil(work.sourceMount, "旧响应没有挂载身份")
        XCTAssertNil(work.duration, "旧响应没有时长")
        XCTAssertEqual(work.id, 1, "id 仍必填")
        XCTAssertEqual(work.title, "t", "title 仍必填")

        let node = try decode(#"{"type":"audio","title":"a.mp3"}"#, TrackNode.self)
        XCTAssertNil(node.sourceTrackMount, "旧文件树没有轨道身份")
        XCTAssertNil(node.hash, "旧文件树没有 hash")
        XCTAssertTrue(node.isAudio, "音频类型仍可解码")
        XCTAssertEqual(node.title, "a.mp3", "标题仍可解码")
    }
}
