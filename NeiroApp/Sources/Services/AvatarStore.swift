import Foundation
import UIKit
import CryptoKit
import Observation

/// 按账户隔离本地头像，使用账户摘要命名文件，不上传服务器。
/// 退出仅清空内存；磁盘保存成功后才更新显示，圆形蒙版由视图负责。
@MainActor
@Observable
final class AvatarStore {
    /// 头像保存结果，区分账户失效与处理或存储失败。
    enum SaveResult: Equatable {
        case success
        /// 账户校验失效；已完成的磁盘写入仍属于选图时的账户。
        case staleAccount
        case failure
    }

    /// 删除失败时保留内存头像，避免显示状态与磁盘残留不一致。
    enum RemoveResult: Equatable {
        case success
        case noAccount
        case failure
    }

    private(set) var currentAvatar: UIImage?
    private(set) var avatarRevision: UInt64 = 0

    @ObservationIgnored private var cachedAvatarsByKey: [String: UIImage] = [:]
    private var currentAccountKey: String?

    private let auth: AuthSession

    private let maxEdge: CGFloat = 512
    private let compressionQuality: CGFloat = 0.85

    init(auth: AuthSession) {
        self.auth = auth
    }

    // MARK: - 账户同步

    /// 由账户生命周期驱动重载；退出保留磁盘头像，供同一账户再次登录恢复。
    func syncWithCurrentAccount() {
        let key = auth.user.flatMap { accountKey(for: $0) }
        if key == currentAccountKey { return }
        currentAccountKey = key
        currentAvatar = key.flatMap { loadAvatar(forKey: $0) }
    }

    /// 为自建服务器生成独立本地头像键（仅保存本机，不上传服务端）。
    nonisolated static func selfHostedAccountKey(serverID: UUID) -> String {
        "selfhosted-\(serverID.uuidString)"
    }

    /// 统一外源入口 `Exosite` 使用的单账号本地头像键（仅保存本机）。
    nonisolated static let exositeAccountKey = "external-exosite"

    /// 为单个外源网站生成的旧版独立本地头像键（用于无损兼容回退与清理）。
    nonisolated static func externalAccountKey(providerID: String) -> String {
        "external-\(providerID)"
    }

    /// 读取或缓存指定账号键对应的自定义头像（供多账号管理列表展示与单独配置）。
    func avatar(forAccountKey key: String) -> UIImage? {
        if key == currentAccountKey, let currentAvatar {
            return currentAvatar
        }
        if let cached = cachedAvatarsByKey[key] {
            return cached
        }
        guard let loaded = loadAvatar(forKey: key) else { return nil }
        cachedAvatarsByKey[key] = loaded
        return loaded
    }

    /// 为多账号列表中的任意指定账号保存裁剪后的头像。
    @discardableResult
    func saveAvatar(_ image: UIImage, forAccountKey key: String) -> SaveResult {
        guard !key.isEmpty else { return .staleAccount }
        guard let processed = processImage(image) else { return .failure }
        guard let data = processed.jpegData(compressionQuality: compressionQuality) else {
            return .failure
        }
        do {
            try writeAtomically(data, forKey: key)
            cachedAvatarsByKey[key] = processed
            Self.staticAvatarCache[key] = processed
            if key == currentAccountKey {
                currentAvatar = processed
            }
            avatarRevision &+= 1
            return .success
        } catch {
            return .failure
        }
    }

    /// 读取指定自建服务器的自定义本地头像。
    func avatar(forSelfHostedServerID id: UUID) -> UIImage? {
        avatar(forAccountKey: Self.selfHostedAccountKey(serverID: id))
    }

    @discardableResult
    func saveAvatar(_ image: UIImage, forSelfHostedServerID id: UUID) -> SaveResult {
        saveAvatar(image, forAccountKey: Self.selfHostedAccountKey(serverID: id))
    }

    @discardableResult
    func removeAvatar(forSelfHostedServerID id: UUID) -> RemoveResult {
        removeAvatar(forAccountKey: Self.selfHostedAccountKey(serverID: id))
    }

    /// 读取统一外源入口 `Exosite` 头像；若尚未设置则按需无损回退至旧版单站头像。
    func exositeAvatar(preferredLegacyProviderID: String? = nil) -> UIImage? {
        if let direct = avatar(forAccountKey: Self.exositeAccountKey) {
            return direct
        }
        var candidates: [String] = []
        if let preferredLegacyProviderID {
            candidates.append(preferredLegacyProviderID)
        }
        candidates.append(contentsOf: ExternalSourceID.allProviderIDs)
        for id in candidates {
            if let legacy = avatar(forAccountKey: Self.externalAccountKey(providerID: id)) {
                return legacy
            }
        }
        return nil
    }

    @discardableResult
    func saveExositeAvatar(_ image: UIImage) -> SaveResult {
        saveAvatar(image, forAccountKey: Self.exositeAccountKey)
    }

    @discardableResult
    func removeExositeAvatar() -> RemoveResult {
        let primary = removeAvatar(forAccountKey: Self.exositeAccountKey)
        for id in ExternalSourceID.allProviderIDs {
            _ = removeAvatar(forAccountKey: Self.externalAccountKey(providerID: id))
        }
        return primary
    }

    /// 读取指定外源网站的自定义本地头像。
    func avatar(forExternalProviderID providerID: String) -> UIImage? {
        avatar(forAccountKey: Self.externalAccountKey(providerID: providerID))
    }

    @discardableResult
    func saveAvatar(_ image: UIImage, forExternalProviderID providerID: String) -> SaveResult {
        saveAvatar(image, forAccountKey: Self.externalAccountKey(providerID: providerID))
    }

    @discardableResult
    func removeAvatar(forExternalProviderID providerID: String) -> RemoveResult {
        removeAvatar(forAccountKey: Self.externalAccountKey(providerID: providerID))
    }

    /// 移除多账号列表中指定账号的自定义头像，恢复默认图标。
    @discardableResult
    func removeAvatar(forAccountKey key: String) -> RemoveResult {
        guard !key.isEmpty else { return .noAccount }
        let result = deleteFile(forKey: key)
        switch result {
        case .success, .notFound:
            cachedAvatarsByKey.removeValue(forKey: key)
            if key == currentAccountKey {
                currentAvatar = nil
            }
            avatarRevision &+= 1
            return .success
        case .failure:
            return .failure
        }
    }

    // MARK: - 账户 token（摘要，供 View 在选图开始时捕获）

    /// 选图开始时捕获并在保存时回传；账户摘要用于匹配，不是认证凭证。
    var accountToken: String? { currentAccountKey }

    // MARK: - 受控写入

    /// 仅当选图时的 token 与缓存账户键、实时账户键一致时保存。
    /// 处理或写入失败保留当前头像；保存后再次校验账户再更新显示。
    func saveAvatar(_ image: UIImage, expectedToken: String?) -> SaveResult {
        guard let expected = expectedToken, !expected.isEmpty else { return .staleAccount }
        guard expected == currentAccountKey else { return .staleAccount }
        guard let liveKey = auth.user.flatMap({ accountKey(for: $0) }),
              expected == liveKey else { return .staleAccount }

        guard let processed = processImage(image) else { return .failure }
        guard let data = processed.jpegData(compressionQuality: compressionQuality) else {
            return .failure
        }
        do {
            try writeAtomically(data, forKey: expected)
            guard expected == currentAccountKey,
                  let postKey = auth.user.flatMap({ accountKey(for: $0) }),
                  expected == postKey else {
                return .staleAccount
            }
            cachedAvatarsByKey[expected] = processed
            currentAvatar = processed
            avatarRevision &+= 1
            return .success
        } catch {
            return .failure
        }
    }

    /// 删除当前缓存账户的头像；文件不存在或删除成功才清空内存显示。
    func removeAvatar() -> RemoveResult {
        guard let key = currentAccountKey else { return .noAccount }
        let result = deleteFile(forKey: key)
        switch result {
        case .success, .notFound:
            cachedAvatarsByKey.removeValue(forKey: key)
            currentAvatar = nil
            avatarRevision &+= 1
            return .success
        case .failure:
            return .failure
        }
    }

    // MARK: - 账户键

    private func accountKey(for user: AccountUser) -> String? {
        AccountStorageScope.accountKey(for: user)
    }

    // MARK: - 图片处理（避免完整原图位图中间副本）

    // 直接在目标尺寸画布裁剪，避免创建原图尺寸的中间位图；UIImage.draw 负责图像方向。
    private func processImage(_ image: UIImage) -> UIImage? {
        let imgSize = image.size
        guard imgSize.width > 0, imgSize.height > 0 else { return nil }

        let shortSide = min(imgSize.width, imgSize.height)
        let targetEdge = min(shortSide, maxEdge)
        guard targetEdge > 0 else { return nil }

        let format = UIGraphicsImageRendererFormat()
        // 固定输出像素比例，避免屏幕 scale 放大存储尺寸。
        format.scale = 1

        let scaleX = targetEdge / imgSize.width
        let scaleY = targetEdge / imgSize.height
        let scale = max(scaleX, scaleY)
        let drawWidth = imgSize.width * scale
        let drawHeight = imgSize.height * scale
        let drawOriginX = (targetEdge - drawWidth) / 2
        let drawOriginY = (targetEdge - drawHeight) / 2
        let drawRect = CGRect(x: drawOriginX, y: drawOriginY, width: drawWidth, height: drawHeight)

        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: targetEdge, height: targetEdge), format: format
        )
        return renderer.image { _ in
            image.draw(in: drawRect)
        }
    }

    // MARK: - 磁盘存储

    private static var staticAvatarCache: [String: UIImage] = [:]

    /// 供封面兜底逻辑按账户键静态读取本机自定义头像，避免未接入环境对象的播放器层丢失服务器图标。
    static func savedAvatarImage(forAccountKey key: String) -> UIImage? {
        guard !key.isEmpty else { return nil }
        if let cached = staticAvatarCache[key] {
            return cached
        }
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Avatars", isDirectory: true) else { return nil }
        let url = dir.appendingPathComponent("\(key).jpg")
        guard let data = try? Data(contentsOf: url),
              let image = UIImage(data: data) else { return nil }
        staticAvatarCache[key] = image
        return image
    }

    static func savedAvatarImage(forSelfHostedServerID id: UUID) -> UIImage? {
        savedAvatarImage(forAccountKey: selfHostedAccountKey(serverID: id))
    }

    /// 按存储键直接清理本地持久化头像文件及静态缓存，供移除自建服务器时同步清理孤立资源。
    static func deleteSavedAvatar(forAccountKey key: String) {
        staticAvatarCache.removeValue(forKey: key)
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return }
        let url = appSupport
            .appendingPathComponent("Avatars", isDirectory: true)
            .appendingPathComponent("\(key).jpg")
        try? FileManager.default.removeItem(at: url)
    }

    private func avatarsDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        let dir = appSupport.appendingPathComponent("Avatars", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return dir
    }

    private func avatarURL(forKey key: String) -> URL? {
        avatarsDirectory()?.appendingPathComponent("\(key).jpg")
    }

    private func writeAtomically(_ data: Data, forKey key: String) throws {
        guard let url = avatarURL(forKey: key) else {
            throw AvatarStoreError.noStorageURL
        }
        try data.write(to: url, options: .atomic)
    }

    private func loadAvatar(forKey key: String) -> UIImage? {
        guard let url = avatarURL(forKey: key),
              let data = try? Data(contentsOf: url),
              let image = UIImage(data: data) else { return nil }
        return image
    }

    private func deleteFile(forKey key: String) -> DeleteResult {
        Self.staticAvatarCache.removeValue(forKey: key)
        guard let url = avatarURL(forKey: key) else { return .failure }
        if !FileManager.default.fileExists(atPath: url.path) {
            return .notFound
        }
        do {
            try FileManager.default.removeItem(at: url)
            return .success
        } catch {
            return .failure
        }
    }

    private enum DeleteResult {
        case success
        case notFound
        case failure
    }

    private enum AvatarStoreError: Error {
        case noStorageURL
    }
}
