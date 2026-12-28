import Foundation
import CryptoKit
#if canImport(SQLite3)
import SQLite3
#endif

/// 统一计算账户隔离键、每账户独立存储路径与单账户旧数据的单次迁移。
/// 所有登录账户使用 `<Application Support>/NeiroAccounts/<accountKey>/`，
/// 未登录访客固定使用 `<Application Support>/NeiroAccounts/guest/`，互不污染。
enum AccountStorageScope {
    nonisolated static let didSwitchNotification = Notification.Name("neiro.accountStorageDidSwitch")
    nonisolated static let accountsRootFolderName = "NeiroAccounts"
    nonisolated static let guestFolderName = "guest"
    nonisolated static let registryFileName = "registry_v1.json"
    nonisolated static let playbackDatabaseFileName = "playback.sqlite"
    nonisolated static let bookmarksFileName = "sound_bookmarks_v1.json"
    nonisolated static let workMetadataFileName = "work_metadata_v1.jsonl"
    nonisolated static let footprintsFileName = "discovery_footprints.json"
    nonisolated static let standbyQueueFileName = "neiro_standby_queue_v3.json"

    private nonisolated static let legacyMigratedKey = "neiro.multiAccount.legacyMigrated.v1"
    private nonisolated static let firstAccountClaimedLegacyKey = "neiro.multiAccount.firstAccountClaimedLegacy.v1"

    /// 计算与 AvatarStore 完全一致的规范化账户摘要键。
    nonisolated static func accountKey(for user: AccountUser) -> String? {
        accountKey(forUserName: user.name)
    }

    nonisolated static func accountKey(forUserName rawName: String) -> String? {
        let name = rawName
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let serverKind = ServerKind.officialAsmrOne.rawValue
        let raw = "\(serverKind)|\(name)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func defaultApplicationSupportDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    nonisolated static func selfHostedAccountKey(serverID: UUID) -> String {
        "selfhosted_\(serverID.uuidString)"
    }

    nonisolated static func accountsRootDirectory(base: URL? = defaultApplicationSupportDirectory()) -> URL? {
        base?.appendingPathComponent(accountsRootFolderName, isDirectory: true)
    }

    nonisolated static func registryURL(base: URL? = defaultApplicationSupportDirectory()) -> URL? {
        accountsRootDirectory(base: base)?.appendingPathComponent(registryFileName, isDirectory: false)
    }

    nonisolated static func scopeDirectory(
        forAccountKey accountKey: String?,
        base: URL? = defaultApplicationSupportDirectory()
    ) -> URL? {
        guard let root = accountsRootDirectory(base: base) else { return nil }
        let folderName: String
        if let accountKey, !accountKey.isEmpty {
            folderName = accountKey
        } else {
            folderName = guestFolderName
        }
        return root.appendingPathComponent(folderName, isDirectory: true)
    }

    nonisolated static func playbackStoreURL(
        forAccountKey accountKey: String?,
        base: URL? = defaultApplicationSupportDirectory()
    ) -> URL? {
        guard let scopeDir = scopeDirectory(forAccountKey: accountKey, base: base) else { return nil }
        try? FileManager.default.createDirectory(at: scopeDir, withIntermediateDirectories: true)
        return scopeDir.appendingPathComponent(playbackDatabaseFileName, isDirectory: false)
    }

    nonisolated static func bookmarksDirectory(
        forAccountKey accountKey: String?,
        base: URL? = defaultApplicationSupportDirectory()
    ) -> URL? {
        scopeDirectory(forAccountKey: accountKey, base: base)
    }

    nonisolated static func workMetadataDirectory(
        forAccountKey accountKey: String?,
        base: URL? = defaultApplicationSupportDirectory()
    ) -> URL? {
        scopeDirectory(forAccountKey: accountKey, base: base)
    }

    nonisolated static func footprintsDirectory(
        forAccountKey accountKey: String?,
        base: URL? = defaultApplicationSupportDirectory()
    ) -> URL? {
        scopeDirectory(forAccountKey: accountKey, base: base)
    }

    nonisolated static func standbyDirectory(
        forAccountKey accountKey: String?,
        base: URL? = defaultApplicationSupportDirectory()
    ) -> URL? {
        scopeDirectory(forAccountKey: accountKey, base: base)
    }

    /// 枚举当前设备上全部已建立存储目录的隔离作用域键（访客、官方账号与各台自建服务器）。
    nonisolated static func allExistingScopeKeys(
        base: URL? = defaultApplicationSupportDirectory()
    ) -> [String] {
        guard let root = accountsRootDirectory(base: base),
              let children = try? FileManager.default.contentsOfDirectory(
                  at: root,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        return children
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .map(\.lastPathComponent)
            .sorted()
    }

    nonisolated static func isLegacyStorageMigrated(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: legacyMigratedKey)
    }

    nonisolated static func hasFirstAccountClaimedLegacyStorage(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: firstAccountClaimedLegacyKey)
    }

    nonisolated static func markFirstAccountClaimedLegacyStorage(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: firstAccountClaimedLegacyKey)
    }

    /// 检查给定路径的 SwiftData SQLite 数据库中是否包含任意播放历史、收听会话或断点记录。
    nonisolated static func sqliteStoreHasAnyRecords(at url: URL) -> Bool {
        #if canImport(SQLite3)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil)
        let actualRC: Int32
        if openRC != SQLITE_OK {
            if let db { sqlite3_close(db) }
            db = nil
            actualRC = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        } else {
            actualRC = openRC
        }
        defer {
            if let db { sqlite3_close(db) }
        }
        guard actualRC == SQLITE_OK, let db else { return false }
        sqlite3_busy_timeout(db, 1000)

        let query = """
        SELECT name FROM sqlite_master
        WHERE type = 'table'
          AND UPPER(name) IN ('ZWORKPLAYBACKHISTORY', 'ZLISTENINGSESSION', 'ZPLAYBACKCHECKPOINT')
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return false }
        var tableNames: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cString = sqlite3_column_text(stmt, 0) {
                tableNames.append(String(cString: cString))
            }
        }
        sqlite3_finalize(stmt)

        for tableName in tableNames {
            let escaped = tableName.replacingOccurrences(of: "\"", with: "\"\"")
            var countStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT EXISTS(SELECT 1 FROM \"\(escaped)\" LIMIT 1)", -1, &countStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(countStmt) }
                if sqlite3_step(countStmt) == SQLITE_ROW, sqlite3_column_int(countStmt, 0) != 0 {
                    return true
                }
            } else if let countStmt {
                sqlite3_finalize(countStmt)
            }
        }
        return false
        #else
        return FileManager.default.fileExists(atPath: url.path)
        #endif
    }

    /// 一次性将单账户时代的默认本地数据（SQLite、声音打点、癖好画像、足迹、待命队列）迁移至对应命名空间。
    /// 已存在目标文件时不覆盖，幂等且可重入。
    nonisolated static func migrateLegacyStorageIfNeeded(
        toAccountKey targetKey: String?,
        base: URL? = defaultApplicationSupportDirectory(),
        defaults: UserDefaults = .standard
    ) {
        guard !isLegacyStorageMigrated(defaults: defaults) else { return }
        guard let base, let targetDir = scopeDirectory(forAccountKey: targetKey, base: base) else {
            defaults.set(true, forKey: legacyMigratedKey)
            return
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        // 连同 WAL/SHM 一起迁移，避免丢失未合并事务。
        let targetDB = targetDir.appendingPathComponent(playbackDatabaseFileName, isDirectory: false)
        if !fm.fileExists(atPath: targetDB.path), let sourceDB = findLegacyRootDatabaseURL(in: base) {
            moveSQLiteDatabase(from: sourceDB, to: targetDB)
        }

        for (source, destination) in legacySidecarFilePairs(base: base, targetDir: targetDir) {
            if fm.fileExists(atPath: source.path), !fm.fileExists(atPath: destination.path) {
                try? fm.moveItem(at: source, to: destination)
            }
        }

        defaults.set(true, forKey: legacyMigratedKey)
    }

    /// 当首个已认证账户上线且目标库尚无记录时，
    /// 安全认领根目录遗留或 `guest/` 中的既有历史数据；若当前账户本身已有有效数据则不覆盖并立即锁定标记。
    /// 调用方须先关闭 `targetKey` 对应已打开的 SQLite 容器。
    @discardableResult
    nonisolated static func claimLegacyOrGuestStorageForFirstAccountIfNeeded(
        toAccountKey targetKey: String?,
        base: URL? = defaultApplicationSupportDirectory(),
        defaults: UserDefaults = .standard,
        existingTargetHasRecords: Bool = false
    ) -> Bool {
        guard let targetKey, !targetKey.isEmpty else { return false }
        guard !hasFirstAccountClaimedLegacyStorage(defaults: defaults) else { return false }
        guard let base,
              let targetDir = scopeDirectory(forAccountKey: targetKey, base: base),
              let guestDir = scopeDirectory(forAccountKey: nil, base: base) else {
            markFirstAccountClaimedLegacyStorage(defaults: defaults)
            return false
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let targetDB = targetDir.appendingPathComponent(playbackDatabaseFileName, isDirectory: false)
        if existingTargetHasRecords || sqliteStoreHasAnyRecords(at: targetDB) {
            defaults.set(true, forKey: legacyMigratedKey)
            markFirstAccountClaimedLegacyStorage(defaults: defaults)
            return false
        }

        var didClaimAny = false

        // 根目录优先于 guest 目录认领 SQLite，避免空 guest 库覆盖遗留数据。
        let guestDB = guestDir.appendingPathComponent(playbackDatabaseFileName, isDirectory: false)
        let candidateSourceDB: URL?
        if let rootDB = findLegacyRootDatabaseURL(in: base) {
            candidateSourceDB = rootDB
        } else if sqliteStoreHasAnyRecords(at: guestDB) {
            candidateSourceDB = guestDB
        } else {
            candidateSourceDB = nil
        }

        if let sourceDB = candidateSourceDB {
            removeSQLiteDatabaseIfExists(at: targetDB)
            if moveSQLiteDatabase(from: sourceDB, to: targetDB) {
                didClaimAny = true
            }
        }

        // 侧车文件同样优先根目录再回退 guest 目录，防止新空文件遮蔽旧记录。
        let sidecarNames = [bookmarksFileName, workMetadataFileName, footprintsFileName, standbyQueueFileName]
        let rootSourcesByName: [String: URL] = [
            bookmarksFileName: base.appendingPathComponent("NeiroBookmarks/\(bookmarksFileName)", isDirectory: false),
            workMetadataFileName: base.appendingPathComponent("NeiroWorkMetadata/\(workMetadataFileName)", isDirectory: false),
            footprintsFileName: base.appendingPathComponent("NeiroDiscovery/\(footprintsFileName)", isDirectory: false),
            standbyQueueFileName: base.appendingPathComponent(standbyQueueFileName, isDirectory: false)
        ]

        for name in sidecarNames {
            let destination = targetDir.appendingPathComponent(name, isDirectory: false)
            let rootSource = rootSourcesByName[name]
            let guestSource = guestDir.appendingPathComponent(name, isDirectory: false)
            let chosenSource: URL?
            if let rootSource, isMeaningfulSidecarFile(at: rootSource) {
                chosenSource = rootSource
            } else if isMeaningfulSidecarFile(at: guestSource) {
                chosenSource = guestSource
            } else {
                chosenSource = nil
            }
            guard let source = chosenSource else { continue }
            if !fm.fileExists(atPath: destination.path) || !isMeaningfulSidecarFile(at: destination) {
                try? fm.removeItem(at: destination)
                if (try? fm.moveItem(at: source, to: destination)) != nil {
                    didClaimAny = true
                }
            }
        }

        defaults.set(true, forKey: legacyMigratedKey)
        markFirstAccountClaimedLegacyStorage(defaults: defaults)
        return didClaimAny
    }

    private nonisolated static func findLegacyRootDatabaseURL(in base: URL) -> URL? {
        let fm = FileManager.default
        let legacyDBNames = ["default.store", "default.sqlite", "Neiro.store", "Neiro.sqlite", "Model.sqlite"]
        if let knownName = legacyDBNames.first(where: {
            fm.fileExists(atPath: base.appendingPathComponent($0, isDirectory: false).path)
        }) {
            return base.appendingPathComponent(knownName, isDirectory: false)
        }
        guard let children = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return children
            .filter { url in
                let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                let ext = url.pathExtension.lowercased()
                return isRegular && (ext == "store" || ext == "sqlite")
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first
    }

    private nonisolated static func legacySidecarFilePairs(base: URL, targetDir: URL) -> [(URL, URL)] {
        [
            (
                base.appendingPathComponent("NeiroBookmarks/\(bookmarksFileName)", isDirectory: false),
                targetDir.appendingPathComponent(bookmarksFileName, isDirectory: false)
            ),
            (
                base.appendingPathComponent("NeiroWorkMetadata/\(workMetadataFileName)", isDirectory: false),
                targetDir.appendingPathComponent(workMetadataFileName, isDirectory: false)
            ),
            (
                base.appendingPathComponent("NeiroDiscovery/\(footprintsFileName)", isDirectory: false),
                targetDir.appendingPathComponent(footprintsFileName, isDirectory: false)
            ),
            (
                base.appendingPathComponent(standbyQueueFileName, isDirectory: false),
                targetDir.appendingPathComponent(standbyQueueFileName, isDirectory: false)
            )
        ]
    }

    @discardableResult
    private nonisolated static func moveSQLiteDatabase(from sourceDB: URL, to targetDB: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceDB.path) else { return false }
        guard (try? fm.moveItem(at: sourceDB, to: targetDB)) != nil else { return false }
        for suffix in ["-shm", "-wal"] {
            let auxSource = URL(fileURLWithPath: sourceDB.path + suffix)
            let auxTarget = URL(fileURLWithPath: targetDB.path + suffix)
            if fm.fileExists(atPath: auxSource.path), !fm.fileExists(atPath: auxTarget.path) {
                try? fm.moveItem(at: auxSource, to: auxTarget)
            }
        }
        return true
    }

    private nonisolated static func removeSQLiteDatabaseIfExists(at dbURL: URL) {
        let fm = FileManager.default
        for suffix in ["", "-shm", "-wal"] {
            let candidate = URL(fileURLWithPath: dbURL.path + suffix)
            if fm.fileExists(atPath: candidate.path) {
                try? fm.removeItem(at: candidate)
            }
        }
    }

    private nonisolated static func isMeaningfulSidecarFile(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return false
        }
        return (values.fileSize ?? 0) > 2
    }
}
