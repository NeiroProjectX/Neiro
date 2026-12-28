import SwiftUI

/// 将作品加入当前账户可管理的播放列表，支持批量加入及创建。
/// 成员关系由共享服务管理；新建后单独加入作品，权威回查确认后才通知调用方。
struct AddToPlaylistSheet: View {
    let workIDs: [Int]
    private let isBatch: Bool
    var originRoute: APIOriginRoute? = nil
    var onCompleted: (([Int]) -> Void)? = nil
    var onDetachedMembershipChanged: ((Int) -> Void)? = nil

    init(workID: Int, originRoute: APIOriginRoute? = nil, onDetachedMembershipChanged: ((Int) -> Void)? = nil) {
        self.workIDs = [workID]
        self.isBatch = false
        self.originRoute = originRoute
        self.onDetachedMembershipChanged = onDetachedMembershipChanged
    }

    init(works: [Work], onCompleted: (([Int]) -> Void)? = nil) {
        self.init(workIDs: works.map(\.id), onCompleted: onCompleted)
    }

    init(workIDs: [Int], onCompleted: (([Int]) -> Void)? = nil) {
        self.workIDs = Array(Set(workIDs)).sorted()
        self.isBatch = true
        self.onCompleted = onCompleted
    }

    private var workID: Int { workIDs.first ?? 0 }
    private var isDetachedMode: Bool { originRoute != nil }
    private var liveOriginRoute: APIOriginRoute? {
        guard let originRoute else { return nil }
        if case .selfHosted(let override) = originRoute {
            return .selfHosted(SelfHostedServerStore.shared.routeOverride(forServerID: override.serverID) ?? override)
        }
        return .official
    }
    private var isEffectiveAuthenticated: Bool {
        switch originRoute {
        case .official: return auth.state == .authenticated
        case .selfHosted(let o): return SelfHostedServerStore.shared.isAuthenticated(forServerID: o.serverID)
        case nil: return auth.isCloudAuthenticated
        }
    }
    private var effectiveOwnerName: String {
        switch originRoute {
        case .official:
            return auth.user?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        case .selfHosted(let o):
            let raw = (SelfHostedServerStore.shared.server(forID: o.serverID)?.username ?? o.username ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? "admin" : raw
        case nil:
            return auth.effectiveCloudUserName
        }
    }
    private var effectivePartition: PlaylistService.ListPartition {
        if isDetachedMode {
            return PlaylistService.ListPartition(
                state: detachedState,
                playlists: detachedPlaylists,
                page: detachedPage,
                pageSize: 100,
                totalCount: detachedPlaylists.count,
                totalPages: detachedTotalPages
            )
        }
        return playlists.partition(for: .owned)
    }
    private func isWorkMembershipLoaded(_ id: Int) -> Bool {
        isDetachedMode ? detachedMembership[id] != nil : membership.isLoaded(id)
    }
    private func workMembershipError(_ id: Int) -> String? {
        isDetachedMode ? detachedMembershipErrors[id] : membership.errors[id]
    }
    private func isWorkMember(_ id: Int, in playlistID: String) -> Bool {
        if isDetachedMode { return detachedMembership[id]?.contains(playlistID) == true }
        return membership.isInPlaylist(workID: id, playlistID: playlistID) == true
    }
    private var membershipReady: Bool {
        !workIDs.isEmpty && workIDs.allSatisfy { isWorkMembershipLoaded($0) && workMembershipError($0) == nil }
    }
    private var membershipError: String? { workIDs.compactMap { workMembershipError($0) }.first }
    @Environment(PlaylistService.self) private var playlists
    @Environment(AuthSession.self) private var auth
    @Environment(WorkPlaylistMembershipService.self) private var membership
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.asmrAPI) private var api

    /// 同一列表的加入和移除互斥，不同列表可并发。
    @State private var addingPlaylists: Set<String> = []
    @State private var removingPlaylists: Set<String> = []
    @State private var addErrors: [String: String] = [:]
    @State private var removeErrors: [String: String] = [:]
    @State private var operationGeneration: Int = 0
    @State private var presentationAccountKey: String?
    @State private var detachedPlaylists: [PlaylistSummary] = []
    @State private var detachedState: PlaylistService.ListPartition.State = .idle
    @State private var detachedPage: Int = 1
    @State private var detachedTotalPages: Int = 1
    @State private var detachedMembership: [Int: Set<String>] = [:]
    @State private var detachedNonSystem: [Int: Set<String>] = [:]
    @State private var detachedMembershipErrors: [Int: String] = [:]
    private enum Mode { case list, create }
    @State private var mode: Mode = .list

    var body: some View {
        let presentationID = floatingPanel.currentPresentationID
        Group {
        if mode == .create {
            CreatePlaylistView(
                autoAddWorkIDs: workIDs,
                originRoute: originRoute,
                onCreateSuccess: {
                    guard let presentationID,
                          floatingPanel.currentPresentationID == presentationID else { return }
                    mode = .list
                    onCompleted?(workIDs)
                    Task {
                        await loadOwnedPlaylists(page: 1)
                        await loadMemberships(force: true)
                    }
                },
                leadingAccessory: AnyView(
                    Button {
                        mode = .list
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(FloatingPanelTheme.secondaryText)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回列表")
                )
            )
        } else {
            ScrollView {
                Group {
                    if !isEffectiveAuthenticated {
                        notAuthenticatedView
                    } else if let presentationAccountKey, presentationAccountKey != accountKey {
                        Text("账户已变化，请重新打开播放列表选择器")
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding()
                    } else {
                        listContent
                    }
                }
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .background(NeiroTheme.background)
            .neiroSheetHeader(
                title: isBatch
                    ? String(format: NeiroLocalization.string("加入播放列表（%lld 个作品）"), workIDs.count)
                    : NeiroLocalization.string("加入播放列表")
            )
        }
        }
        .task(id: taskKey) {
            // 账户或作品变化时使旧请求失效，避免迟到响应污染新面板。
            operationGeneration += 1
            addingPlaylists.removeAll()
            removingPlaylists.removeAll()
            addErrors.removeAll()
            removeErrors.removeAll()
            if presentationAccountKey == nil { presentationAccountKey = accountKey }
            guard presentationAccountKey == accountKey else { return }
            if !isDetachedMode {
                await playlists.ensureSynced()
                await membership.ensureSynced()
            }
            if effectivePartition.state == .idle {
                await loadOwnedPlaylists(page: 1)
            }
            await loadMemberships()
        }
    }

    /// 账户变化时重载列表并使在途操作失效，避免结果写入新账户。
    private var accountKey: String {
        switch originRoute {
        case .official:
            return "official|\(auth.state)|\(auth.sessionRevision)"
        case .selfHosted(let o):
            return "selfhosted|\(o.serverID.uuidString)|\(SelfHostedServerStore.shared.tokenRevision)"
        case nil:
            return "\(auth.isCloudAuthenticated)|\(auth.effectiveCloudSessionRevision)"
        }
    }

    private var taskKey: String {
        "\(workIDs)|\(accountKey)"
    }

    // MARK: - 列表

    private var listContent: some View {
        let partition = effectivePartition
        let manageablePlaylists = partition.playlists.filter { $0.canManageWorks(by: effectiveOwnerName) }
        return VStack(spacing: 12) {
            createRow

            let isPickerLoading: Bool = {
                if case .loading = partition.state, partition.playlists.isEmpty { return true }
                return false
            }()
            NeiroSkeletonCrossfade(isLoading: isPickerLoading) {
                PlaylistListSkeleton(count: 3, horizontalPadding: 0)
                    .frame(minHeight: 140, alignment: .top)
            } content: {
                if case .error(let msg) = partition.state, manageablePlaylists.isEmpty {
                    listErrorEmptyView(msg)
                } else if manageablePlaylists.isEmpty {
                    emptyView
                } else {
                    VStack(spacing: 0) {
                        if case .error(let msg) = partition.state {
                            listErrorBanner(msg)
                        }
                        if let mErr = membershipError {
                            membershipErrorBanner(mErr)
                        }
                        VStack(spacing: 0) {
                            ForEach(Array(manageablePlaylists.enumerated()), id: \.element.id) { index, playlist in
                                row(playlist)
                                if index < manageablePlaylists.count - 1 {
                                    Divider().padding(.leading, 64)
                                }
                            }
                        }
                        .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                        }
                    }
                }
            }
            if partition.totalPages > 1 {
                HStack {
                    Button("上一页") { loadPickerPage(partition.page - 1) }
                        .disabled(partition.page <= 1 || partition.state == .loading)
                    Spacer()
                    Text("\(partition.page) / \(partition.totalPages)").font(.caption)
                    Spacer()
                    Button("下一页") { loadPickerPage(partition.page + 1) }
                        .disabled(partition.page >= partition.totalPages || partition.state == .loading)
                }
                .buttonStyle(NeiroTextActionStyle())
                .padding(.vertical, 6)
            }
        }
        .padding(.horizontal, 16)
    }

    private func listErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 13))
                .foregroundStyle(FloatingPanelTheme.accent)
            Text(message)
                .font(.caption)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("重试") {
                Task { await loadOwnedPlaylists(page: 1) }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.bottom, 8)
    }

    private func listErrorEmptyView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 36))
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
                .multilineTextAlignment(.center)
            Button("重试") {
                Task { await loadOwnedPlaylists(page: 1) }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .frame(maxWidth: .infinity, minHeight: 160)
        .padding(.top, 20)
    }

    // MARK: - 新建列表入口

    @ViewBuilder
    private var createRow: some View {
        Button {
            mode = .create
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(NeiroTheme.accentCrimson)
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 38, height: 38)
                Text("新建播放列表")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 56)
            .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("新建播放列表")
    }

    /// 同一列表的加入与移除操作互斥，成员关系未加载时禁止添加以防重复。
    private func row(_ playlist: PlaylistSummary) -> some View {
        let isMember = !workIDs.isEmpty && workIDs.allSatisfy { isWorkMember($0, in: playlist.id) }
        let isAdding = addingPlaylists.contains(playlist.id)
        let isRemoving = removingPlaylists.contains(playlist.id)
        let addError = addErrors[playlist.id]
        let removeError = removeErrors[playlist.id]
        let canAdd = membershipReady && !isMember && !isAdding
        let canRemove = !isBatch && isMember && !isRemoving && !isAdding
        return Button {
            if isMember {
                if isBatch { onCompleted?(workIDs); return }
                guard canRemove else { return }
                remove(from: playlist.id)
            } else {
                // 重试也必须等待成员关系加载完成。
                guard canAdd else { return }
                add(to: playlist.id)
            }
        } label: {
            HStack(spacing: 12) {
                PlaylistCover(playlist: playlist, cornerRadius: 8, originRoute: liveOriginRoute)
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(playlist.displayName.neiroLocalized)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                    if isMember, let err = removeError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.dangerText)
                            .lineLimit(1)
                    } else if !isMember, let err = addError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.dangerText)
                            .lineLimit(1)
                    } else if let warning = playlists.errors["\(playlist.id)|metadata"] {
                        Text(warning).font(.caption).foregroundStyle(NeiroTheme.dangerText)
                    } else if let count = playlist.worksCount {
                        Text("\(count) 个作品")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 8)
                Group {
                    if isMember {
                        if isRemoving {
                            Text("已加入")
                                .modifier(PlaylistMembershipChipModifier(isActive: true, isBusy: true))
                        } else if removeError != nil {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(NeiroTheme.accentText)
                        } else {
                            Text("已加入")
                                .modifier(PlaylistMembershipChipModifier(isActive: true))
                        }
                    } else if isAdding {
                        Text("加入")
                            .modifier(PlaylistMembershipChipModifier(isActive: false, isBusy: true))
                    } else if addError != nil {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(NeiroTheme.accentText)
                    } else if !membershipReady {
                        if membershipError != nil {
                            Image(systemName: "exclamationmark.circle")
                                .font(.system(size: 18))
                                .foregroundStyle(NeiroTheme.textTertiary)
                        } else {
                            NeiroSkeletonBlock(cornerRadius: NeiroLayout.controlCornerRadius)
                                .frame(width: 52, height: 28)
                        }
                    } else {
                        Text("加入")
                            .modifier(PlaylistMembershipChipModifier(isActive: false))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .frame(minHeight: 58)
        }
        .buttonStyle(.plain)
        .disabled(workIDs.isEmpty)
        .allowsHitTesting(!(isAdding || isRemoving || workIDs.isEmpty))
        .accessibilityLabel(String(format: NeiroLocalization.string(isMember
            ? (isBatch ? "已全部加入%@" : "从%@移除")
            : "加入%@"),
            playlist.displayName.neiroLocalized))
        .accessibilityValue(isMember
            ? NeiroLocalization.string(isBatch ? "已全部加入" : "已加入，点击移除")
            : (addError ?? NeiroLocalization.string(membershipReady ? "可添加" : "状态未知")))
    }


    // MARK: - 添加

    private func add(to playlistID: String) {
        guard let presentationID = floatingPanel.currentPresentationID else { return }
        addingPlaylists.insert(playlistID)
        addErrors.removeValue(forKey: playlistID)
        // 仅原账户、操作代次与列表锁仍有效时接收异步结果。
        let gen = operationGeneration
        let identity = accountKey
        Task {
            guard floatingPanel.currentPresentationID == presentationID,
                  gen == operationGeneration, identity == accountKey else { return }
            // 以服务返回结果判断成功；成员关系由服务统一更新，不能以“没有错误”推断写入成功。
            let missing = workIDs.filter { !isWorkMember($0, in: playlistID) }
            if let liveRoute = liveOriginRoute {
                guard let api, !missing.isEmpty else {
                    if let presID = floatingPanel.currentPresentationID, presID == presentationID {
                        addingPlaylists.remove(playlistID)
                    }
                    return
                }
                do {
                    try await api.addWorksToPlaylist(playlistID: playlistID, works: missing, originRoute: liveRoute)
                    guard floatingPanel.currentPresentationID == presentationID,
                          gen == operationGeneration, identity == accountKey else { return }
                    for id in missing {
                        detachedMembership[id, default: []].insert(playlistID)
                        let isSys = detachedPlaylists.first(where: { $0.id == playlistID })?.name.hasPrefix("__SYS_PLAYLIST_") == true
                        if !isSys { detachedNonSystem[id, default: []].insert(playlistID) }
                    }
                    if !isBatch { onDetachedMembershipChanged?(detachedNonSystem[workID]?.count ?? 0) }
                    addingPlaylists.remove(playlistID)
                    addErrors.removeValue(forKey: playlistID)
                    onCompleted?(workIDs)
                } catch {
                    guard floatingPanel.currentPresentationID == presentationID,
                          gen == operationGeneration, identity == accountKey else { return }
                    addingPlaylists.remove(playlistID)
                    addErrors[playlistID] = error.localizedDescription
                }
                return
            }
            let success = await playlists.addWorks(playlistID: playlistID, workIDs: missing)
            guard floatingPanel.currentPresentationID == presentationID,
                  gen == operationGeneration, identity == accountKey,
                  addingPlaylists.contains(playlistID) else { return }
            addingPlaylists.remove(playlistID)
            if success {
                addErrors.removeValue(forKey: playlistID)
                onCompleted?(workIDs)
            } else {
                let errKey = "\(playlistID)|\(missing.first ?? workID)|add"
                addErrors[playlistID] = playlists.errors[errKey] ?? "添加失败，请稍后重试"
                let confirmed = workIDs.filter { membership.isInPlaylist(workID: $0, playlistID: playlistID) == true }
                if !confirmed.isEmpty { onCompleted?(confirmed) }
            }
        }
    }

    // MARK: - 移除

    private func remove(from playlistID: String) {
        guard let presentationID = floatingPanel.currentPresentationID else { return }
        removingPlaylists.insert(playlistID)
        removeErrors.removeValue(forKey: playlistID)
        let gen = operationGeneration
        let identity = accountKey
        Task {
            guard floatingPanel.currentPresentationID == presentationID,
                  gen == operationGeneration, identity == accountKey else { return }
            if let liveRoute = liveOriginRoute {
                guard let api else {
                    if let presID = floatingPanel.currentPresentationID, presID == presentationID {
                        removingPlaylists.remove(playlistID)
                    }
                    return
                }
                do {
                    try await api.removeWorksFromPlaylist(playlistID: playlistID, works: [workID], originRoute: liveRoute)
                    guard floatingPanel.currentPresentationID == presentationID,
                          gen == operationGeneration, identity == accountKey else { return }
                    detachedMembership[workID, default: []].remove(playlistID)
                    detachedNonSystem[workID, default: []].remove(playlistID)
                    onDetachedMembershipChanged?(detachedNonSystem[workID]?.count ?? 0)
                    removingPlaylists.remove(playlistID)
                    removeErrors.removeValue(forKey: playlistID)
                } catch {
                    guard floatingPanel.currentPresentationID == presentationID,
                          gen == operationGeneration, identity == accountKey else { return }
                    removingPlaylists.remove(playlistID)
                    removeErrors[playlistID] = error.localizedDescription
                }
                return
            }
            let success = await playlists.removeWork(playlistID: playlistID, workID: workID)
            guard floatingPanel.currentPresentationID == presentationID,
                  gen == operationGeneration, identity == accountKey,
                  removingPlaylists.contains(playlistID) else { return }
            removingPlaylists.remove(playlistID)
            if success {
                removeErrors.removeValue(forKey: playlistID)
            } else {
                let errKey = "\(playlistID)|\(workID)|remove"
                removeErrors[playlistID] = playlists.errors[errKey] ?? "移除失败，请稍后重试"
            }
        }
    }

    // MARK: - 成员关系状态

    private func membershipErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(FloatingPanelTheme.accent)
            Text(message)
                .font(.caption)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            Spacer()
            Button("重试") {
                Task { await loadMemberships(force: true) }
            }
            .buttonStyle(NeiroTextActionStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.bottom, 8)
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.system(size: 44))
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            Text("没有可添加的列表")
                .font(.headline)
                .foregroundStyle(FloatingPanelTheme.primaryText)
            Text("点击上方「新建播放列表」创建一个")
                .font(.subheadline)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 180)
        .padding(.top, 24)
    }

    private var notAuthenticatedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 48))
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            Text("请先登录")
                .font(.headline)
                .foregroundStyle(FloatingPanelTheme.primaryText)
        }
        .frame(maxWidth: .infinity, minHeight: 180)
    }

    private func loadOwnedPlaylists(page: Int) async {
        guard let liveRoute = liveOriginRoute else {
            await playlists.loadList(filter: .owned, page: page, pageSize: 100)
            return
        }
        guard let api, isEffectiveAuthenticated else { return }
        let identity = accountKey
        detachedPage = page
        detachedState = .loading
        do {
            let resp = try await api.getUserPlaylists(page: page, pageSize: 100, filterBy: "owned", originRoute: liveRoute)
            guard identity == accountKey else { return }
            detachedPlaylists = resp.playlists
            detachedTotalPages = max(1, resp.pagination.totalPages)
            detachedState = .loaded
        } catch {
            guard identity == accountKey else { return }
            detachedState = .error(error.localizedDescription)
        }
    }

    private func loadMemberships(force: Bool = false) async {
        let identity = accountKey
        if let liveRoute = liveOriginRoute {
            guard let api, isEffectiveAuthenticated else { return }
            for id in workIDs {
                guard !Task.isCancelled, identity == accountKey else { return }
                guard force || detachedMembership[id] == nil else { continue }
                detachedMembershipErrors.removeValue(forKey: id)
                do {
                    var set = Set<String>()
                    var nonSys = Set<String>()
                    var page = 1
                    var complete = false
                    while page <= 10 {
                        let resp = try await api.getWorkPlaylistMembership(workID: id, page: page, pageSize: 100, originRoute: liveRoute)
                        guard !Task.isCancelled, identity == accountKey else { return }
                        for entry in resp.playlists where entry.exist {
                            set.insert(entry.id)
                            if !entry.name.hasPrefix("__SYS_PLAYLIST_") { nonSys.insert(entry.id) }
                        }
                        if !resp.pagination.hasNextPage { complete = true; break }
                        page += 1
                    }
                    if complete {
                        detachedMembership[id] = set
                        detachedNonSystem[id] = nonSys
                        if !isBatch, id == workID { onDetachedMembershipChanged?(nonSys.count) }
                    } else {
                        detachedMembershipErrors[id] = "列表过多，无法完整加载状态"
                    }
                } catch {
                    guard identity == accountKey else { return }
                    detachedMembershipErrors[id] = error.localizedDescription
                }
            }
            return
        }
        for id in workIDs {
            guard !Task.isCancelled, identity == accountKey else { return }
            if force || !membership.isLoaded(id) { await membership.loadMembership(workID: id) }
        }
    }

    private func loadPickerPage(_ page: Int) {
        let size = effectivePartition.pageSize
        if isDetachedMode {
            Task { await loadOwnedPlaylists(page: page) }
        } else {
            Task { await playlists.loadList(filter: .owned, page: page, pageSize: size) }
        }
    }
}

/// 播放列表行尾“加入 / 已加入”紧凑操作标签样式，与声海拾遗等次要/激活态按钮保持同构。
private struct PlaylistMembershipChipModifier: ViewModifier {
    let isActive: Bool
    var isBusy: Bool = false

    func body(content: Content) -> some View {
        content
            .font(.system(size: 12, weight: isActive ? .bold : .semibold))
            .foregroundStyle(isActive ? Color.white : FloatingPanelTheme.primaryText)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .fill(isActive ? NeiroTheme.accentCrimson : FloatingPanelTheme.secondaryActionFill)
            )
            .overlay {
                if isBusy {
                    NeiroSkeletonBlock(cornerRadius: NeiroLayout.controlCornerRadius, opacity: 0.35)
                } else if !isActive {
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(FloatingPanelTheme.separator, lineWidth: 0.6)
                }
            }
    }
}
