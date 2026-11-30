import SwiftUI

/// 将作品加入当前账户可管理的播放列表，支持批量加入及创建。
/// 成员关系由共享服务管理；新建后单独加入作品，权威回查确认后才通知调用方。
struct AddToPlaylistSheet: View {
    let workIDs: [Int]
    private let isBatch: Bool
    var onCompleted: (([Int]) -> Void)? = nil

    init(workID: Int) {
        self.workIDs = [workID]
        self.isBatch = false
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
    private var membershipReady: Bool { !workIDs.isEmpty && workIDs.allSatisfy { membership.isLoaded($0) && membership.errors[$0] == nil } }
    private var membershipError: String? { workIDs.compactMap { membership.errors[$0] }.first }
    @Environment(PlaylistService.self) private var playlists
    @Environment(AuthSession.self) private var auth
    @Environment(WorkPlaylistMembershipService.self) private var membership
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel

    /// 同一列表的加入和移除互斥，不同列表可并发。
    @State private var addingPlaylists: Set<String> = []
    @State private var removingPlaylists: Set<String> = []
    @State private var addErrors: [String: String] = [:]
    @State private var removeErrors: [String: String] = [:]
    @State private var operationGeneration: Int = 0
    @State private var presentationAccountKey: String?
    private enum Mode { case list, create }
    @State private var mode: Mode = .list

    var body: some View {
        let presentationID = floatingPanel.currentPresentationID
        Group {
        if mode == .create {
            CreatePlaylistView(
                autoAddWorkIDs: workIDs,
                onCreateSuccess: {
                    guard let presentationID,
                          floatingPanel.currentPresentationID == presentationID else { return }
                    mode = .list
                    onCompleted?(workIDs)
                    Task {
                        await playlists.loadList(filter: .owned, page: 1, pageSize: 100)
                        await loadMemberships()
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
                ),
                onClose: { floatingPanel.dismiss() }
            )
        } else {
            ScrollablePickerPanel(
                title: isBatch ? "加入播放列表（\(workIDs.count) 个作品）" : "加入播放列表",
                onClose: { floatingPanel.dismiss() }
            ) {
                EmptyView()
            } content: {
                if auth.state != .authenticated {
                    notAuthenticatedView
                } else if let presentationAccountKey, presentationAccountKey != accountKey {
                    Text("账户已变化，请重新打开播放列表选择器")
                        .foregroundStyle(FloatingPanelTheme.secondaryText).padding()
                } else {
                    listContent
                }
            }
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
            await playlists.ensureSynced()
            await membership.ensureSynced()
            // 已有列表即时展示；错误保留数据并等待显式重试，避免失败后自动请求循环。
            let partition = playlists.partition(for: .owned)
            if partition.state == .idle {
                await playlists.loadList(filter: .owned, page: 1, pageSize: 100)
            }
            // 成员关系未知时仅禁用相关操作，不阻塞已有列表展示。
            await loadMemberships()
        }
    }

    /// 账户变化时重载列表并使在途操作失效，避免结果写入新账户。
    private var accountKey: String {
        "\(auth.state)|\(auth.sessionRevision)"
    }

    private var taskKey: String {
        "\(workIDs)|\(accountKey)"
    }

    // MARK: - 列表

    private var listContent: some View {
        let partition = playlists.partition(for: .owned)
        let manageablePlaylists = partition.playlists.filter { $0.canManageWorks(by: auth.user?.name ?? "") }
        return VStack(spacing: 0) {
            createRow

            if case .loading = partition.state, partition.playlists.isEmpty {
                LoadingView(text: "加载播放列表…", fillsSpace: false)
                    .frame(minHeight: 140)
            } else if case .error(let msg) = partition.state, manageablePlaylists.isEmpty {
                listErrorEmptyView(msg)
            } else if manageablePlaylists.isEmpty {
                emptyView
            } else {
                if case .loading = partition.state {
                    refreshBanner
                }
                if case .error(let msg) = partition.state {
                    listErrorBanner(msg)
                }
                if !membershipReady && membershipError == nil {
                    membershipLoadingBanner
                } else if let mErr = membershipError {
                    membershipErrorBanner(mErr)
                }
                ForEach(manageablePlaylists) { playlist in
                    row(playlist)
                    Divider().padding(.leading, 56)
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
                .padding(.vertical, 12)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    private var refreshBanner: some View {
        HStack(spacing: 8) {
            ProgressView().scaleEffect(0.8)
            Text("刷新播放列表…")
                .font(.caption)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.bottom, 8)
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
                Task { await playlists.loadList(filter: .owned, page: 1, pageSize: 100) }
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
                Task { await playlists.loadList(filter: .owned, page: 1, pageSize: 100) }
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
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 40, height: 40)
                Text("新建播放列表")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.accent)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
            .frame(minHeight: 66)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("新建播放列表")
        Divider().padding(.leading, 56)
    }

    /// 同一列表的加入与移除操作互斥，成员关系未加载时禁止添加以防重复。
    private func row(_ playlist: PlaylistSummary) -> some View {
        let isMember = !workIDs.isEmpty && workIDs.allSatisfy { membership.isInPlaylist(workID: $0, playlistID: playlist.id) == true }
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
                PlaylistCover(playlist: playlist, cornerRadius: 8)
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 8) {
                    Text(playlist.displayName.neiroLocalized)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(FloatingPanelTheme.primaryText)
                        .lineLimit(1)
                    if isMember, let err = removeError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(FloatingPanelTheme.accent)
                            .lineLimit(1)
                    } else if !isMember, let err = addError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(FloatingPanelTheme.accent)
                            .lineLimit(1)
                    } else if let warning = playlists.errors["\(playlist.id)|metadata"] {
                        Text(warning).font(.caption).foregroundStyle(FloatingPanelTheme.accent)
                    } else if let count = playlist.worksCount {
                        Text("\(count) 个作品")
                            .font(.caption)
                            .foregroundStyle(FloatingPanelTheme.secondaryText)
                    }
                }
                Spacer()
                if isMember {
                    if isRemoving {
                        ProgressView()
                    } else if removeError != nil {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(FloatingPanelTheme.accent)
                    } else {
                        Label("已加入", systemImage: "checkmark")
                            .neiroSelection(isSelected: true, compact: true)
                    }
                } else if isAdding {
                    ProgressView()
                } else if addError != nil {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(FloatingPanelTheme.accent)
                } else if !membershipReady {
                    Image(systemName: membershipError != nil ? "exclamationmark.circle" : "hourglass")
                        .font(.system(size: 20))
                        .foregroundStyle(FloatingPanelTheme.tertiaryText)
                } else {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 20))
                        .foregroundStyle(FloatingPanelTheme.accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
            .frame(minHeight: 66)
        }
        .buttonStyle(.plain)
        .disabled(isAdding || isRemoving || workIDs.isEmpty)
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
            let missing = workIDs.filter { membership.isInPlaylist(workID: $0, playlistID: playlistID) != true }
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

    private var membershipLoadingBanner: some View {
        HStack(spacing: 8) {
            ProgressView().scaleEffect(0.8)
            Text("正在查询列表状态…")
                .font(.caption)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.bottom, 8)
    }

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

    private func loadMemberships(force: Bool = false) async {
        let identity = accountKey
        for id in workIDs {
            guard !Task.isCancelled, identity == accountKey else { return }
            if force || !membership.isLoaded(id) { await membership.loadMembership(workID: id) }
        }
    }

    private func loadPickerPage(_ page: Int) {
        let size = playlists.partition(for: .owned).pageSize
        Task { await playlists.loadList(filter: .owned, page: page, pageSize: size) }
    }
}
