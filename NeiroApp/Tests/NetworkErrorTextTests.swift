import AVFoundation
import Foundation
import WebKit
import XCTest
@testable import Neiro

final class NetworkErrorTextTests: XCTestCase {
    private var previousLanguageValue: Any?

    override func setUp() {
        super.setUp()
        previousLanguageValue = UserDefaults.standard.object(forKey: LanguagePreference.storageKey)
        UserDefaults.standard.set("zh-Hans", forKey: LanguagePreference.storageKey)
    }

    override func tearDown() {
        if let previousLanguageValue {
            UserDefaults.standard.set(previousLanguageValue, forKey: LanguagePreference.storageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LanguagePreference.storageKey)
        }
        super.tearDown()
    }

    func testNSURLErrorWithJapaneseDescriptionMapsToChineseWithoutKanaLeak() {
        let timedOut = NSError(
            domain: NSURLErrorDomain,
            code: URLError.timedOut.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "要求がタイムアウトしました。"]
        )
        let message = NetworkErrorText.message(for: timedOut, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(message, "连接超时，请重试")
        assertContainsNoJapaneseKana(message)

        let offline = NSError(
            domain: NSURLErrorDomain,
            code: URLError.notConnectedToInternet.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "インターネット接続がオフラインのようです。"]
        )
        let offlineMessage = NetworkErrorText.message(for: offline, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(offlineMessage, "当前无网络连接，请检查网络后重试")
        assertContainsNoJapaneseKana(offlineMessage)

        let tls = NSError(
            domain: NSURLErrorDomain,
            code: URLError.secureConnectionFailed.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "SSLエラーが起きました。"]
        )
        let tlsMessage = NetworkErrorText.message(for: tls, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(tlsMessage, "安全连接失败（TLS），请检查网络环境或切换镜像")
        assertContainsNoJapaneseKana(tlsMessage)
    }

    func testCancellationErrorsMapToChineseCancelledMessage() {
        XCTAssertEqual(NetworkErrorText.message(for: CancellationError(), fallback: "操作失败，请稍后重试"), "请求已取消")
        XCTAssertEqual(NetworkErrorText.message(for: URLError(.cancelled), fallback: "操作失败，请稍后重试"), "请求已取消")
        let cocoaCancelled = NSError(
            domain: NSCocoaErrorDomain,
            code: NSUserCancelledError,
            userInfo: [NSLocalizedDescriptionKey: "操作はキャンセルされました。"]
        )
        let message = NetworkErrorText.message(for: cocoaCancelled, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(message, "请求已取消")
        assertContainsNoJapaneseKana(message)
    }

    func testAVErrorAndUnderlyingErrorChainMapping() {
        let plainAV = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.unknown.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "操作を完了できませんでした。"]
        )
        let plainMessage = NetworkErrorText.message(for: plainAV, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(plainMessage, "音频或视频播放失败，请重试")
        assertContainsNoJapaneseKana(plainMessage)

        let underlyingURL = NSError(
            domain: NSURLErrorDomain,
            code: URLError.timedOut.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "要求がタイムアウトしました。"]
        )
        let avWrappingURL = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.unknown.rawValue,
            userInfo: [
                NSLocalizedDescriptionKey: "再生できませんでした。",
                NSUnderlyingErrorKey: underlyingURL
            ]
        )
        let wrappedURLMessage = NetworkErrorText.message(for: avWrappingURL, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(wrappedURLMessage, "连接超时，请重试")
        assertContainsNoJapaneseKana(wrappedURLMessage)

        let avWrappingLoader = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.unknown.rawValue,
            userInfo: [
                NSLocalizedDescriptionKey: "操作を完了できませんでした。",
                NSUnderlyingErrorKey: AudioCacheResourceLoaderError.unauthorized(403)
            ]
        )
        let wrappedLoaderMessage = NetworkErrorText.message(for: avWrappingLoader, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(wrappedLoaderMessage, "媒体访问被拒绝（HTTP 403）")
        assertContainsNoJapaneseKana(wrappedLoaderMessage)

        let avWrappingOSStatus = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.unknown.rawValue,
            userInfo: [
                NSLocalizedDescriptionKey: "再生できませんでした。",
                NSUnderlyingErrorKey: NSError(
                    domain: NSOSStatusErrorDomain,
                    code: -12847,
                    userInfo: [NSLocalizedDescriptionKey: "オーディオエラー"]
                )
            ]
        )
        XCTAssertEqual(
            NetworkErrorText.message(for: avWrappingOSStatus, fallback: "操作失败，请稍后重试"),
            "音频或视频播放失败，请重试"
        )
    }

    func testOSStatusAndWKErrorMapWithoutJapaneseLeak() {
        let osStatus = NSError(
            domain: NSOSStatusErrorDomain,
            code: 561015905,
            userInfo: [NSLocalizedDescriptionKey: "オーディオセッションを構成できませんでした。"]
        )
        let osStatusMessage = NetworkErrorText.message(for: osStatus, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(osStatusMessage, "音频会话配置失败，请重试")
        assertContainsNoJapaneseKana(osStatusMessage)

        let wkError = NSError(
            domain: WKErrorDomain,
            code: WKError.webContentProcessTerminated.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "Webコンテンツプロセスが終了しました。"]
        )
        let wkMessage = NetworkErrorText.message(for: wkError, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(wkMessage, "网页加载失败，请重试")
        assertContainsNoJapaneseKana(wkMessage)

        let wkWrappingNetwork = NSError(
            domain: WKErrorDomain,
            code: WKError.unknown.rawValue,
            userInfo: [
                NSLocalizedDescriptionKey: "ページを読み込めませんでした。",
                NSUnderlyingErrorKey: NSError(
                    domain: NSURLErrorDomain,
                    code: URLError.cannotFindHost.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: "ホスト名のサーバが見つかりませんでした。"]
                )
            ]
        )
        let wkNetworkMessage = NetworkErrorText.message(for: wkWrappingNetwork, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(wkNetworkMessage, "无法解析服务器地址，请检查网络或镜像设置")
        assertContainsNoJapaneseKana(wkNetworkMessage)
    }

    func testCocoaAndPOSIXFileErrorsMapAndFallBackSafely() {
        let notFoundCocoa = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoSuchFileError,
            userInfo: [NSLocalizedDescriptionKey: "ファイルが存在しないため開けませんでした。"]
        )
        let notFoundMessage = NetworkErrorText.message(for: notFoundCocoa, fallback: "本地文件操作失败，请重试")
        XCTAssertEqual(notFoundMessage, "本地文件不存在")
        assertContainsNoJapaneseKana(notFoundMessage)

        let outOfSpaceCocoa = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileWriteOutOfSpaceError,
            userInfo: [NSLocalizedDescriptionKey: "空き領域が不足しています。"]
        )
        let outOfSpaceMessage = NetworkErrorText.message(for: outOfSpaceCocoa, fallback: "本地文件操作失败，请重试")
        XCTAssertEqual(outOfSpaceMessage, "存储空间不足，无法写入")
        assertContainsNoJapaneseKana(outOfSpaceMessage)

        let cocoaWrappingPOSIX = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileWriteUnknownError,
            userInfo: [
                NSLocalizedDescriptionKey: "ファイルを保存できませんでした。",
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
            ]
        )
        XCTAssertEqual(
            NetworkErrorText.message(for: cocoaWrappingPOSIX, fallback: "本地文件操作失败，请重试"),
            "存储空间不足，无法写入"
        )

        let posixNotFound = NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(ENOENT),
            userInfo: [NSLocalizedDescriptionKey: "ファイルまたはディレクトリがありません"]
        )
        XCTAssertEqual(
            NetworkErrorText.message(for: posixNotFound, fallback: "本地文件操作失败，请重试"),
            "本地文件不存在"
        )

        let unmappedCocoa = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoPermissionError,
            userInfo: [NSLocalizedDescriptionKey: "アクセス権がないため開けませんでした。"]
        )
        let fallbackMessage = NetworkErrorText.message(for: unmappedCocoa, fallback: "本地文件操作失败，请重试")
        XCTAssertEqual(fallbackMessage, "本地文件操作失败，请重试")
        assertContainsNoJapaneseKana(fallbackMessage)
    }

    func testUnknownLocalizedErrorAndSanitizedDomainErrorsDoNotLeak() {
        let unknown = UnknownJapaneseLocalizedError()
        let fallbackMessage = NetworkErrorText.message(for: unknown, fallback: "操作失败，请稍后重试")
        XCTAssertEqual(fallbackMessage, "操作失败，请稍后重试")
        assertContainsNoJapaneseKana(fallbackMessage)

        let decodingContext = DecodingError.Context(codingPath: [], debugDescription: "Japanese debug テスト")
        let apiDecoding = AsmrAPIError.decoding(DecodingError.dataCorrupted(decodingContext))
        let decodingMessage = NetworkErrorText.message(for: apiDecoding)
        XCTAssertEqual(decodingMessage, "数据解析失败，请稍后重试")
        assertContainsNoJapaneseKana(decodingMessage)

        let remoteJapanese = ExternalSourceError.remoteApplicationError(code: 502, message: "サーバーエラーが発生しました")
        let remoteJapaneseMessage = NetworkErrorText.message(for: remoteJapanese)
        XCTAssertEqual(remoteJapaneseMessage, "外部音源返回错误（502）")
        assertContainsNoJapaneseKana(remoteJapaneseMessage)

        let remoteChinese = ExternalSourceError.remoteApplicationError(code: 500, message: "会员权限字段格式错误")
        XCTAssertEqual(NetworkErrorText.message(for: remoteChinese), "会员权限字段格式错误")

        let regionBlocked = ExternalSourceError.remoteApplicationError(code: 451, message: "")
        XCTAssertEqual(NetworkErrorText.message(for: regionBlocked), "当前地区受限（451）")
    }

    func testUnderlyingErrorTraversalGuardsCyclesAndMaxDepth() {
        let cyclic = CyclicTestError(domain: "CycleDomain", code: 1, userInfo: nil)
        XCTAssertEqual(
            NetworkErrorText.message(for: cyclic, fallback: "操作失败，请稍后重试"),
            "操作失败，请稍后重试"
        )

        var current: NSError = NSError(domain: NSURLErrorDomain, code: URLError.timedOut.rawValue)
        for index in 0..<10 {
            current = NSError(
                domain: "DeepDomain",
                code: index,
                userInfo: [NSUnderlyingErrorKey: current]
            )
        }
        // Depth > 8 stops before reaching the 11th element and safely returns fallback.
        XCTAssertEqual(
            NetworkErrorText.message(for: current, fallback: "操作失败，请稍后重试"),
            "操作失败，请稍后重试"
        )
    }

    private func assertContainsNoJapaneseKana(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let hasKana = text.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value)
                || (0x31F0...0x31FF).contains(scalar.value)
                || (0xFF65...0xFF9F).contains(scalar.value)
        }
        XCTAssertFalse(hasKana, "Unexpected Japanese kana leaked into Chinese UI message: \(text)", file: file, line: line)
    }
}

private struct UnknownJapaneseLocalizedError: LocalizedError {
    var errorDescription: String? { "予期しないエラーが発生しました。" }
}

private final class CyclicTestError: NSError, @unchecked Sendable {
    override var userInfo: [String: Any] {
        [
            NSLocalizedDescriptionKey: "循環エラーが発生しました。",
            NSUnderlyingErrorKey: self
        ]
    }
}
