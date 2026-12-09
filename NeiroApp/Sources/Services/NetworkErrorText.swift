import AVFoundation
import Foundation
import WebKit

/// 将系统错误与应用自有领域错误映射为当前应用内语言文案，防止系统语言描述泄漏。
enum NetworkErrorText {
    private static let defaultFallbackKey = "数据解析失败，请稍后重试"
    private static let maxUnderlyingDepth = 8

    /// 按应用当前语言返回面向用户的错误文案；未识别错误回落到默认提示。
    static func message(for error: Error) -> String {
        message(for: error, fallback: defaultFallbackKey)
    }

    /// 面向用户的错误文案：仅允许应用自有领域错误与受控系统错误映射，未识别错误回落到指定本地化键。
    static func message(for error: Error, fallback: String) -> String {
        NeiroLocalization.string(key(for: error, fallback: fallback))
    }

    /// 解析错误对应的本地化键（保留默认兜底，兼容既有调用方）。
    static func key(for error: Error) -> String {
        key(for: error, fallback: defaultFallbackKey)
    }

    /// 按底层原因链解析本地化键：优先高特异性错误（取消、自有领域错误、网络、文件系统、编解码），
    /// 再匹配宽泛框架域（AVFoundation、WebKit、OSStatus），最后回落到调用方兜底键。
    static func key(for error: Error, fallback: String) -> String {
        let chain = errorChain(from: error)

        for item in chain {
            if let specific = specificKey(for: item) {
                return specific
            }
        }

        for item in chain {
            if let domain = broadFrameworkKey(for: item) {
                return domain
            }
        }

        return fallback
    }

    private static func errorChain(from root: Error) -> [Error] {
        var chain: [Error] = []
        var visited = Set<ObjectIdentifier>()
        var current: Error? = root

        while let item = current, chain.count < maxUnderlyingDepth {
            let bridged = item as NSError
            let identifier = ObjectIdentifier(bridged)
            if !visited.insert(identifier).inserted {
                break
            }
            chain.append(item)
            current = bridged.userInfo[NSUnderlyingErrorKey] as? Error
        }
        return chain
    }

    private static func specificKey(for error: Error) -> String? {
        if isCancellation(error) {
            return "请求已取消"
        }

        if let description = appOwnedErrorDescription(for: error) {
            return description
        }

        if let urlKey = mappedURLErrorKey(for: error) {
            return urlKey
        }

        if let fileKey = mappedFileErrorKey(for: error) {
            return fileKey
        }

        if error is DecodingError || error is EncodingError {
            return defaultFallbackKey
        }

        return nil
    }

    private static func broadFrameworkKey(for error: Error) -> String? {
        if error is AVError {
            return "音频或视频播放失败，请重试"
        }
        if error is WKError {
            return "网页加载失败，请重试"
        }

        let nsError = error as NSError
        switch nsError.domain {
        case AVFoundationErrorDomain:
            return "音频或视频播放失败，请重试"
        case WKErrorDomain:
            return "网页加载失败，请重试"
        case NSOSStatusErrorDomain:
            return "音频会话配置失败，请重试"
        default:
            return nil
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return true }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError { return true }
        return false
    }

    /// 仅放行应用自有领域错误，避免透传未知或系统类型的 `LocalizedError.errorDescription`。
    private static func appOwnedErrorDescription(for error: Error) -> String? {
        let localized: LocalizedError?
        switch error {
        case let value as AsmrAPIError: localized = value
        case let value as ExternalSourceError: localized = value
        case let value as AudioCacheResourceLoaderError: localized = value
        case let value as AudioEffectGraphError: localized = value
        case let value as AudioEffectsSettingsError: localized = value
        case let value as HLSAudioPreparation.Failure: localized = value
        case let value as MPEGTransportAudioExtractor.Failure: localized = value
        case let value as SubtitleLoadingError: localized = value
        case let value as SubtitleLibraryError: localized = value
        case let value as SubtitleTextDecodingError: localized = value
        case let value as SubtitleArchiveError: localized = value
        case let value as BlocklistError: localized = value
        case let value as KeychainError: localized = value
        case let value as ProgressSelectionError: localized = value
        case let value as NeiroBackupError: localized = value
        case let value as AppProxySettings.ConfigurationError: localized = value
        case let value as WorkMenuPageBackdrop.CaptureError: localized = value
        default: localized = nil
        }
        guard let description = localized?.errorDescription, !description.isEmpty else {
            return nil
        }
        return description
    }

    private static func mappedURLErrorKey(for error: Error) -> String? {
        let code: URLError.Code
        if let urlError = error as? URLError {
            code = urlError.code
        } else {
            let nsError = error as NSError
            guard nsError.domain == NSURLErrorDomain else { return nil }
            code = URLError.Code(rawValue: nsError.code)
        }

        switch code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            return "当前无网络连接，请检查网络后重试"
        case .networkConnectionLost:
            return "网络连接中断，请重试"
        case .timedOut:
            return "连接超时，请重试"
        case .cannotFindHost, .dnsLookupFailed:
            return "无法解析服务器地址，请检查网络或镜像设置"
        case .cannotConnectToHost:
            return "无法连接服务器，请检查网络或镜像设置"
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection:
            return "安全连接失败（TLS），请检查网络环境或切换镜像"
        case .cancelled:
            return "请求已取消"
        case .userAuthenticationRequired, .userCancelledAuthentication:
            return "身份验证失败，请重新登录"
        default:
            return "网络请求失败，请重试"
        }
    }

    private static func mappedFileErrorKey(for error: Error) -> String? {
        let nsError = error as NSError
        switch nsError.domain {
        case NSCocoaErrorDomain:
            switch nsError.code {
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                return "本地文件不存在"
            case NSFileWriteOutOfSpaceError:
                return "存储空间不足，无法写入"
            default:
                return nil
            }
        case NSPOSIXErrorDomain:
            switch nsError.code {
            case Int(ENOENT):
                return "本地文件不存在"
            case Int(ENOSPC):
                return "存储空间不足，无法写入"
            default:
                return nil
            }
        default:
            return nil
        }
    }
}
