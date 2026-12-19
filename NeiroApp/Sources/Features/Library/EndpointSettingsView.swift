import SwiftUI


/// 纯离线模式、网络代理、主站镜像与外部音源连通性设置页。
struct EndpointSettingsView: View {
    @Environment(EndpointSettingsStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(APIClient.pureOfflineModeKey) private var isPureOfflineMode = false
    @State private var networkRoute = NetworkRouteManager.shared
    @State private var selfHostedStore = SelfHostedServerStore.shared
    @State private var editorTarget: SelfHostedEditorTarget?

    private enum SelfHostedEditorTarget: Identifiable {
        case add
        case edit(SelfHostedServerProfile)

        var id: String {
            switch self {
            case .add: return "add"
            case .edit(let server): return server.id.uuidString
            }
        }
    }

    var body: some View {
        @Bindable var route = networkRoute
        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                Color.clear.frame(height: 16)
                offlineModeSection
                Color.clear.frame(height: 16)
                proxyModeSection
                Color.clear.frame(height: 16)
                selfHostedPanel
                    .opacity(isPureOfflineMode ? 0.45 : 1.0)
                    .disabled(isPureOfflineMode)
                Color.clear.frame(height: 16)
                endpointPanel
                    .opacity(isPureOfflineMode ? 0.45 : 1.0)
                    .disabled(isPureOfflineMode)
                Color.clear.frame(height: 16)
                externalSourcesPanel
                    .opacity(isPureOfflineMode ? 0.45 : 1.0)
                    .disabled(isPureOfflineMode)
                Color.clear.frame(height: 16)
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .neiroSoftTopOverscroll()
        .transparentHeader(.secondary, NeiroLocalization.string("网络代理")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .sheet(item: $editorTarget) { target in
            switch target {
            case .add:
                SelfHostedServerEditorSheet()
            case .edit(let server):
                SelfHostedServerEditorSheet(existingServer: server)
            }
        }
        .onAppear {
            triggerActiveRouteMeasurementIfNeeded()
        }
        .onDisappear {
            store.cancelMeasurement()
            networkRoute.cancelExternalMeasurement()
            selfHostedStore.cancelMeasurement()
        }
        .onChange(of: networkRoute.proxyMode) { _, _ in
            networkRoute.clearExternalLatencies()
        }
        .onChange(of: networkRoute.proxyHost) { _, _ in
            guard networkRoute.proxyMode != .direct, !networkRoute.externalLatencies.isEmpty else { return }
            networkRoute.clearExternalLatencies()
        }
        .onChange(of: networkRoute.proxyPort) { _, _ in
            guard networkRoute.proxyMode != .direct, !networkRoute.externalLatencies.isEmpty else { return }
            networkRoute.clearExternalLatencies()
        }
        .onChange(of: networkRoute.isProxyAuthEnabled) { _, _ in
            guard networkRoute.proxyMode != .direct, !networkRoute.externalLatencies.isEmpty else { return }
            networkRoute.clearExternalLatencies()
        }
    }

    /// 仅按需探测当前激活数据源，避免打开代理页时向全部外部站点盲目并发请求。
    private func triggerActiveRouteMeasurementIfNeeded() {
        guard !isPureOfflineMode else { return }
        if selfHostedStore.isEnabled && selfHostedStore.isSelfHostedActive {
            if selfHostedStore.snapshots.isEmpty {
                selfHostedStore.startMeasurement()
            }
        } else if store.snapshots.isEmpty {
            store.startMeasurement()
        } else {
            store.startRoutingMeasurementIfNeeded()
        }
    }

    // MARK: - 完全断网模式

    private var offlineModeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            NeiroSectionHeader(verbatim: NeiroLocalization.string("离线模式"))

            HStack(spacing: 12) {
                Image(systemName: "airplane")
                    .font(.system(size: 20))
                    .foregroundStyle(isPureOfflineMode ? NeiroTheme.accentCrimson : NeiroTheme.textSecondary)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(NeiroLocalization.string("纯离线模式"))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)

                        if isPureOfflineMode {
                            Text(NeiroLocalization.string("已断网"))
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(NeiroTheme.accentCrimson)
                                )
                        }
                    }

                    Text(isPureOfflineMode
                         ? NeiroLocalization.string("已阻断网络连接")
                         : NeiroLocalization.string("仅使用已离线内容"))
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }

                Spacer()

                Toggle("", isOn: $isPureOfflineMode)
                    .labelsHidden()
                    .tint(NeiroTheme.accentCrimson)
                    .onChange(of: isPureOfflineMode) { _, newValue in
                        if newValue {
                            store.cancelMeasurement()
                            networkRoute.cancelExternalMeasurement()
                            selfHostedStore.cancelMeasurement()
                        } else {
                            triggerActiveRouteMeasurementIfNeeded()
                        }
                    }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    // MARK: - 网络代理

    private var proxyModeSection: some View {
        @Bindable var route = networkRoute
        return VStack(alignment: .leading, spacing: 10) {
            NeiroSectionHeader(verbatim: NeiroLocalization.string("网络代理"))

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.triangle.swap")
                        .font(.system(size: 18))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(width: 24)

                    Text(NeiroLocalization.string("代理模式"))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)

                    Spacer()

                    HStack(spacing: 3) {
                        ForEach(AppProxyMode.allCases, id: \.self) { mode in
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    networkRoute.proxyMode = mode
                                }
                            } label: {
                                Text(mode.displayName)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .minimumScaleFactor(0.85)
                                    .foregroundStyle(networkRoute.proxyMode == mode ? Color.white : NeiroTheme.textSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(networkRoute.proxyMode == mode ? NeiroTheme.accentCrimson : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(NeiroTheme.hairline, lineWidth: 0.5)
                    )
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if networkRoute.proxyMode != .direct {
                    Divider().padding(.leading, 52)

                    HStack {
                        Text(NeiroLocalization.string("服务器"))
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textPrimary)
                        Spacer()
                        TextField("127.0.0.1", text: $route.proxyHost)
                            .font(.system(size: 13, design: .monospaced))
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(NeiroTheme.textPrimary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    Divider().padding(.leading, 52)

                    HStack {
                        Text(NeiroLocalization.string("端口"))
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textPrimary)
                        Spacer()
                        TextField("7890", value: $route.proxyPort, format: .number)
                            .font(.system(size: 13, design: .monospaced))
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(NeiroTheme.textPrimary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    Divider().padding(.leading, 52)

                    HStack {
                        Text(NeiroLocalization.string("身份验证"))
                            .font(.subheadline)
                            .foregroundStyle(NeiroTheme.textPrimary)
                        Spacer()
                        Toggle("", isOn: $route.isProxyAuthEnabled)
                            .labelsHidden()
                            .tint(NeiroTheme.accentCrimson)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                    if networkRoute.isProxyAuthEnabled {
                        Divider().padding(.leading, 52)

                        HStack {
                            Text(NeiroLocalization.string("用户名"))
                                .font(.subheadline)
                                .foregroundStyle(NeiroTheme.textPrimary)
                            Spacer()
                            TextField(NeiroLocalization.string("用户名"), text: $route.proxyUsername)
                                .font(.system(size: 13))
                                .multilineTextAlignment(.trailing)
                                .foregroundStyle(NeiroTheme.textPrimary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)

                        Divider().padding(.leading, 52)

                        HStack {
                            Text(NeiroLocalization.string("密码"))
                                .font(.subheadline)
                                .foregroundStyle(NeiroTheme.textPrimary)
                            Spacer()
                            SecureField(NeiroLocalization.string("密码"), text: $route.proxyPassword)
                                .font(.system(size: 13))
                                .multilineTextAlignment(.trailing)
                                .foregroundStyle(NeiroTheme.textPrimary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                }

                if let issue = networkRoute.configurationIssue {
                    Divider().padding(.leading, 52)

                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.dangerText)
                        Text(issue)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.dangerText)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    private var endpointPanel: some View {
        let isMeasuring = store.state == .measuring
        return VStack(alignment: .leading, spacing: 10) {
            NeiroSectionHeader(verbatim: NeiroLocalization.string("主站镜像")) {
                Button {
                    store.startMeasurement()
                } label: {
                    Text(NeiroLocalization.string(isMeasuring ? "测速中…" : "测速"))
                }
                .buttonStyle(NeiroCompactTextActionStyle(
                    tint: isMeasuring ? NeiroTheme.textTertiary : NeiroTheme.accentText
                ))
                .disabled(isMeasuring || isPureOfflineMode)
                .accessibilityLabel(NeiroLocalization.string("测速"))
            }
            VStack(spacing: 0) {
                autoRow
                Divider().padding(.leading, 44)
                ForEach(Array(endpointRowsData.enumerated()), id: \.element) { idx, data in
                    manualRow(data)
                    if idx < endpointRowsData.count - 1 {
                        Divider().padding(.leading, 44)
                    }
                }
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    // MARK: - 外部音源

    private var externalSourcesPanel: some View {
        let isMeasuringAll = networkRoute.isMeasuringExternal
        return VStack(alignment: .leading, spacing: 10) {
            NeiroSectionHeader(verbatim: NeiroLocalization.string("外部音源")) {
                Button {
                    networkRoute.startExternalMeasurement()
                } label: {
                    Text(NeiroLocalization.string(isMeasuringAll ? "测速中…" : "测速"))
                }
                .buttonStyle(NeiroCompactTextActionStyle(
                    tint: isMeasuringAll ? NeiroTheme.textTertiary : NeiroTheme.accentText
                ))
                .disabled(isMeasuringAll || isPureOfflineMode)
                .accessibilityLabel(NeiroLocalization.string("测速"))
            }

            VStack(spacing: 0) {
                ForEach(Array(ExternalSourcePingItem.allSites.enumerated()), id: \.element.id) { idx, site in
                    let isSiteMeasuring = networkRoute.isMeasuringExternalSite(site.id)
                    Button {
                        networkRoute.measureExternalSite(site)
                    } label: {
                        HStack(alignment: .center, spacing: 12) {
                            Text(site.badgeText)
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .tracking(0.3)
                                .foregroundStyle(NeiroTheme.textSecondary)
                                .frame(width: 26, height: 26)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(site.name)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)

                                HStack(spacing: 4) {
                                    if let ping = networkRoute.externalLatencies[site.id] {
                                        Circle()
                                            .fill(ping.isOK ? NeiroTheme.successText : NeiroTheme.dangerText)
                                            .frame(width: 6, height: 6)
                                        Text(NeiroLocalization.string(ping.isOK ? "连通" : "连通失败"))
                                            .font(.caption2)
                                            .foregroundStyle(ping.isOK ? NeiroTheme.successText : NeiroTheme.dangerText)
                                        if ping.isOK {
                                            Text("·")
                                                .font(.caption2)
                                                .foregroundStyle(NeiroTheme.textTertiary)
                                            Text(NeiroLocalization.string("业务正常"))
                                                .font(.caption2)
                                                .foregroundStyle(NeiroTheme.textSecondary)
                                        }
                                    } else {
                                        Circle()
                                            .fill(NeiroTheme.textTertiary)
                                            .frame(width: 6, height: 6)
                                        Text(NeiroLocalization.string("未测速"))
                                            .font(.caption2)
                                            .foregroundStyle(NeiroTheme.textTertiary)
                                    }
                                }
                            }

                            Spacer(minLength: 8)

                            if isSiteMeasuring {
                                Text(NeiroLocalization.string("测速中…"))
                                    .font(.caption)
                                    .foregroundStyle(NeiroTheme.textTertiary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            } else if let ping = networkRoute.externalLatencies[site.id], ping.isOK {
                                Text(EndpointSettingsPresentation.latencyText(ping.latency))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(EndpointColors.bandColor(
                                        EndpointSettingsPresentation.latencyBand(latency: ping.latency)
                                    ))
                            } else {
                                Text("—")
                                    .font(.caption)
                                    .foregroundStyle(NeiroTheme.textTertiary)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isPureOfflineMode || isMeasuringAll || isSiteMeasuring)

                    if idx < ExternalSourcePingItem.allSites.count - 1 {
                        Divider().padding(.leading, 52)
                    }
                }
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    // MARK: - 自建服务器

    private var selfHostedPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            NeiroSectionHeader(verbatim: NeiroLocalization.string("自建服务器")) {
                if selfHostedStore.isEnabled {
                    HStack(spacing: 14) {
                        if !selfHostedStore.servers.isEmpty {
                            Button {
                                selfHostedStore.startMeasurement()
                            } label: {
                                Text(NeiroLocalization.string(selfHostedStore.isMeasuring ? "测速中…" : "测速"))
                            }
                            .buttonStyle(NeiroCompactTextActionStyle(
                                tint: selfHostedStore.isMeasuring ? NeiroTheme.textTertiary : NeiroTheme.textSecondary
                            ))
                            .disabled(selfHostedStore.isMeasuring || isPureOfflineMode)
                            .accessibilityLabel(NeiroLocalization.string("测速"))
                        }

                        Button(NeiroLocalization.string("添加")) {
                            editorTarget = .add
                        }
                        .buttonStyle(NeiroCompactTextActionStyle())
                    }
                }
            }

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "rectangle.connected.to.line.below")
                        .font(.system(size: 18))
                        .foregroundStyle(selfHostedStore.isEnabled ? NeiroTheme.accentCrimson : NeiroTheme.textSecondary)
                        .frame(width: 26, height: 26)

                    Text(NeiroLocalization.string("自建 Kikoeru"))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)

                    Spacer()

                    Toggle("", isOn: Binding(
                        get: { selfHostedStore.isEnabled },
                        set: { enabled in
                            withAnimation(.easeInOut(duration: 0.2)) {
                                selfHostedStore.setEnabled(enabled)
                            }
                            if enabled && !isPureOfflineMode {
                                selfHostedStore.startMeasurement()
                            }
                        }
                    ))
                    .labelsHidden()
                    .tint(NeiroTheme.accentCrimson)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(minHeight: 44)

                if selfHostedStore.isEnabled {
                    if selfHostedStore.servers.isEmpty {
                        Divider().padding(.leading, 52)
                        Button {
                            editorTarget = .add
                        } label: {
                            Text(NeiroLocalization.string("暂未添加服务器"))
                                .font(.subheadline)
                                .foregroundStyle(NeiroTheme.textTertiary)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        ForEach(selfHostedStore.servers) { server in
                            Divider().padding(.leading, 52)
                            selfHostedServerRow(server)
                        }
                    }
                }
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    private func selfHostedServerRow(_ server: SelfHostedServerProfile) -> some View {
        let snapshot = selfHostedStore.snapshots[server.id]
        let trimmedUser = server.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Button {
            editorTarget = .edit(server)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.system(size: 18))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 3) {
                    Text(server.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        if let snapshot {
                            Circle()
                                .fill(snapshot.isReachable ? NeiroTheme.successText : NeiroTheme.dangerText)
                                .frame(width: 6, height: 6)
                            Text(NeiroLocalization.string(snapshot.isReachable ? "连通" : "连通失败"))
                                .font(.caption2)
                                .foregroundStyle(snapshot.isReachable ? NeiroTheme.successText : NeiroTheme.dangerText)
                            Text("·")
                                .font(.caption2)
                                .foregroundStyle(NeiroTheme.textTertiary)
                            if snapshot.isReachable {
                                let requiresAuth = snapshot.requiresAuth ?? server.requiresAuth
                                let authStateKey = requiresAuth
                                    ? (selfHostedStore.hasSavedToken(forServerID: server.id) ? "已登录" : "需登录")
                                    : "免密"
                                Text(NeiroLocalization.string(authStateKey))
                                    .font(.caption2)
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                if requiresAuth, !trimmedUser.isEmpty {
                                    Text("·")
                                        .font(.caption2)
                                        .foregroundStyle(NeiroTheme.textTertiary)
                                    Text(trimmedUser)
                                        .font(.caption2)
                                        .foregroundStyle(NeiroTheme.textSecondary)
                                        .lineLimit(1)
                                }
                            } else {
                                Text(NeiroLocalization.string(snapshot.errorKey ?? "不可达"))
                                    .font(.caption2)
                                    .foregroundStyle(NeiroTheme.textSecondary)
                            }
                        } else {
                            Circle()
                                .fill(NeiroTheme.textTertiary)
                                .frame(width: 6, height: 6)
                            Text(NeiroLocalization.string("未测速"))
                                .font(.caption2)
                                .foregroundStyle(NeiroTheme.textTertiary)
                        }
                    }
                }

                Spacer(minLength: 8)

                if selfHostedStore.isMeasuring {
                    Text(NeiroLocalization.string("测速中…"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else if let snapshot, snapshot.isReachable {
                    Text(EndpointSettingsPresentation.latencyText(snapshot.latency))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(EndpointColors.bandColor(
                            EndpointSettingsPresentation.latencyBand(latency: snapshot.latency)
                        ))
                } else {
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(server.displayName)
        .accessibilityHint(NeiroLocalization.string("编辑服务器"))
    }

    private var endpointRowsData: [EndpointID] { EndpointID.allCases }

    private var autoRow: some View {
        let isAuto = !selfHostedStore.isSelfHostedActive && store.selectionMode.allowsAutomaticSwitch
        let effectiveID = selfHostedStore.isSelfHostedActive ? nil : store.effectiveEndpointID
        let effectiveName = effectiveID.map { EndpointSettingsPresentation.displayName(for: $0) }
        return Button {
            selfHostedStore.selectOfficialCluster()
            store.setAuto()
        } label: {
            endpointRowLabel(
                icon: "gauge.with.needle",
                title: "AUTO SELECT",
                titleAccent: isAuto,
                subtitle: effectiveName.map {
                    String(format: NeiroLocalization.string("当前 %@"), $0)
                },
                isSelected: isAuto,
                latency: nil,
                isMeasuring: false,
                snapshot: nil,
                lastSuccess: nil,
                showsStatus: false
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            EndpointSettingsPresentation.endpointAccessibilityLabel(
                name: "AUTO SELECT",
                selectionMode: store.selectionMode,
                effectiveName: effectiveName,
                snapshot: nil,
                lastSuccess: nil
            )
        )
    }

    /// 手动选择固定端点，不随自动测速结果切换。
    private func manualRow(_ id: EndpointID) -> some View {
        let isManual = !selfHostedStore.isSelfHostedActive && store.selectionMode.pinnedEndpointID == id
        let isEffective = !selfHostedStore.isSelfHostedActive && store.effectiveEndpointID == id
        let snapshot = store.snapshot(for: id)
        let lastSuccess = store.lastSuccessAt(for: id)
        let latency = snapshot.flatMap { $0.failure == .none ? $0.latency : nil }
        return Button {
            selfHostedStore.selectOfficialCluster()
            store.setManual(id)
        } label: {
            endpointRowLabel(
                icon: EndpointSettingsPresentation.iconName(for: id),
                title: EndpointSettingsPresentation.displayName(for: id),
                titleAccent: isEffective,
                subtitle: nil,
                isSelected: isManual,
                latency: latency,
                isMeasuring: store.state == .measuring,
                snapshot: snapshot,
                lastSuccess: lastSuccess,
                showsStatus: true
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            EndpointSettingsPresentation.endpointAccessibilityLabel(
                name: EndpointSettingsPresentation.displayName(for: id),
                selectionMode: store.selectionMode,
                effectiveName: isEffective ? EndpointSettingsPresentation.displayName(for: id) : nil,
                snapshot: snapshot,
                lastSuccess: lastSuccess
            )
        )
    }


    /// 显示端点状态；自动选择摘要隐藏延迟与重复状态，避免将自动模式误读为独立端点。
    @ViewBuilder
    private func endpointRowLabel(
        icon: String,
        title: String,
        titleAccent: Bool,
        subtitle: String?,
        isSelected: Bool,
        latency: TimeInterval?,
        isMeasuring: Bool,
        snapshot: EndpointHealthSnapshot?,
        lastSuccess: Date?,
        showsStatus: Bool
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(title.neiroLocalized)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(titleAccent ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                    if let subtitle {
                        Text(subtitle.neiroLocalized)
                            .font(.caption)
                            .foregroundStyle(EndpointColors.effectiveAccent)
                    }
                }
                if showsStatus {
                    statusLine(snapshot: snapshot, lastSuccess: lastSuccess)
                }
            }
            Spacer(minLength: 8)
            HStack(alignment: .center, spacing: 8) {
                if showsStatus {
                    latencyView(latency: latency, isMeasuring: isMeasuring)
                }
                Image(systemName: isSelected ? "checkmark" : "circle")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(isSelected ? .white : NeiroTheme.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }


    /// 状态片段由展示策略派生；窄屏纵向排列时省去分隔点，避免孤立标点。
    @ViewBuilder
    private func statusLine(snapshot: EndpointHealthSnapshot?, lastSuccess: Date?) -> some View {
        let segments = EndpointSettingsPresentation.statusSegments(
            for: snapshot,
            hasLastSuccess: lastSuccess != nil
        )
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                segmentsViewHorizontal(segments, lastSuccess: lastSuccess)
            }
            VStack(alignment: .leading, spacing: 2) {
                segmentsViewVertical(segments, lastSuccess: lastSuccess)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func segmentsViewHorizontal(_ segments: [EndpointStatusSegment], lastSuccess: Date?) -> some View {
        ForEach(Array(segments.enumerated()), id: \.offset) { idx, segment in
            if idx > 0 {
                Text("·")
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            segmentView(segment, lastSuccess: lastSuccess)
        }
    }

    @ViewBuilder
    private func segmentsViewVertical(_ segments: [EndpointStatusSegment], lastSuccess: Date?) -> some View {
        ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
            segmentView(segment, lastSuccess: lastSuccess)
        }
    }

    @ViewBuilder
    private func segmentView(_ segment: EndpointStatusSegment, lastSuccess: Date?) -> some View {
        switch segment {
        case .connectivityOK:
            HStack(spacing: 3) {
                Circle().fill(EndpointColors.segmentColor(.connectivityOK)).frame(width: 6, height: 6)
                Text("连通").foregroundStyle(EndpointColors.segmentColor(.connectivityOK))
            }
        case .connectivityFail:
            HStack(spacing: 3) {
                Circle().fill(EndpointColors.segmentColor(.connectivityFail)).frame(width: 6, height: 6)
                Text("连通失败").foregroundStyle(EndpointColors.segmentColor(.connectivityFail))
            }
        case .businessOK:
            Text("业务正常").foregroundStyle(EndpointColors.segmentColor(.businessOK))
        case .businessFail:
            Text("业务不可用").foregroundStyle(EndpointColors.segmentColor(.businessFail))
        case .failure(let category):
            Text(EndpointSettingsPresentation.failureText(category))
                .foregroundStyle(EndpointColors.segmentColor(.failure(category)))
        case .lastSuccess:
            if let lastSuccess {
                Text(EndpointSettingsPresentation.relativeTime(lastSuccess))
                    .foregroundStyle(EndpointColors.segmentColor(.lastSuccess))
            }
        }
    }

    /// 健康时显示延迟；测速阶段以紧凑文字展示“测速中…”，不用菊花转圈。
    @ViewBuilder
    private func latencyView(latency: TimeInterval?, isMeasuring: Bool) -> some View {
        if isMeasuring {
            Text(NeiroLocalization.string("测速中…"))
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        } else if let latency {
            Text(EndpointSettingsPresentation.latencyText(latency))
                .font(.caption.monospacedDigit())
                .foregroundStyle(EndpointColors.bandColor(
                    EndpointSettingsPresentation.latencyBand(latency: latency)
                ))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            Text("—")
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
        }
    }
}


/// 提供适应深浅背景的端点语义色，与健康状态分类独立。
enum EndpointColors {
    static let connectivityOKColor = NeiroTheme.successText
    static let connectivityFailColor = NeiroTheme.dangerText
    static let businessOKColor = NeiroTheme.successText
    static let businessFailColor = NeiroTheme.warningText
    static let lastSuccessColor = NeiroTheme.textSecondary
    static let networkUnreachableColor = NeiroTheme.infoText
    static let timeoutColor = NeiroTheme.warningText
    static let serverErrorColor = NeiroTheme.dangerText
    static let decodeColor = NeiroTheme.infoText
    static let effectiveAccent = businessOKColor

    static func bandColor(_ band: LatencyBand) -> Color {
        switch band {
        case .under100, .under300: return NeiroTheme.successText
        case .upTo800, .over800: return NeiroTheme.warningText
        case .unavailable: return NeiroTheme.textTertiary
        }
    }

    static func segmentColor(_ segment: EndpointStatusSegment) -> Color {
        switch segment {
        case .connectivityOK: return connectivityOKColor
        case .connectivityFail: return connectivityFailColor
        case .businessOK: return businessOKColor
        case .businessFail: return businessFailColor
        case .lastSuccess: return lastSuccessColor
        case .failure(let category): return failureColor(category)
        }
    }

    /// 按错误语义选择提示色，具体失败类别由状态文字说明。
    static func failureColor(_ category: EndpointFailureCategory) -> Color {
        switch category {
        case .none: return connectivityOKColor
        case .connectivity: return networkUnreachableColor
        case .timeout: return timeoutColor
        case .business: return businessFailColor
        case .cancelled: return NeiroTheme.textTertiary
        case .unauthorized: return NeiroTheme.textSecondary
        case .serverError, .unexpectedHTTP: return serverErrorColor
        case .clientError, .decode: return decodeColor
        }
    }
}


/// 延迟阈值分段，与展示颜色独立。
enum LatencyBand: Sendable, Equatable {
    case under100
    case under300
    case upTo800
    case over800
    case unavailable
}

/// 根据连通与业务探测阶段生成的状态片段，与展示颜色独立。
enum EndpointStatusSegment: Sendable, Equatable {
    case connectivityOK
    case connectivityFail
    case businessOK
    case businessFail
    case failure(EndpointFailureCategory)
    case lastSuccess
}


/// 统一端点状态的可视文案与无障碍描述，避免两者语义不一致。
enum EndpointSettingsPresentation {
    enum StatusLayoutStrategy: Sendable, Equatable {
        case horizontal
        case vertical
        var rendersSeparator: Bool { self == .horizontal }
    }

    /// 延迟按毫秒分段；非正数或非有限值视为不可用。
    static func latencyBand(latency: TimeInterval) -> LatencyBand {
        guard latency.isFinite, latency > 0 else { return .unavailable }
        let ms = latency * 1000
        if ms < 100 { return .under100 }
        if ms < 300 { return .under300 }
        if ms <= 800 { return .upTo800 }
        return .over800
    }

    /// 延迟文案：毫秒。latency<=0 或非有限显示“—”。
    static func latencyText(_ latency: TimeInterval) -> String {
        guard latency.isFinite, latency > 0 else { return "—" }
        return String(format: NeiroLocalization.string("%lld ms"), Int((latency * 1000).rounded()))
    }

    static func failureText(_ category: EndpointFailureCategory) -> String {
        switch category {
        case .none: return NeiroLocalization.string("可用")
        case .connectivity: return NeiroLocalization.string("网络不可达")
        case .timeout: return NeiroLocalization.string("超时")
        case .cancelled: return NeiroLocalization.string("已取消")
        case .unauthorized: return NeiroLocalization.string("鉴权失败")
        case .clientError: return NeiroLocalization.string("客户端错误")
        case .serverError: return NeiroLocalization.string("服务端错误")
        case .decode: return NeiroLocalization.string("解析失败")
        case .business: return NeiroLocalization.string("业务不可用")
        case .unexpectedHTTP: return NeiroLocalization.string("异常响应")
        }
    }

    static func connectivityText(_ ok: Bool) -> String {
        NeiroLocalization.string(ok ? "连通" : "连通失败")
    }

    static func businessText(_ ok: Bool) -> String {
        NeiroLocalization.string(ok ? "业务正常" : "业务不可用")
    }

    /// 显示最近成功的本地时刻，不包含日期。
    static func relativeTime(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// 根据探测进度生成状态片段：连通失败时不能推断业务状态，业务探测失败时保留具体原因。
    static func statusSegments(
        for snapshot: EndpointHealthSnapshot?,
        hasLastSuccess: Bool
    ) -> [EndpointStatusSegment] {
        guard let snapshot else {
            return hasLastSuccess ? [.lastSuccess] : []
        }
        var segments: [EndpointStatusSegment] = []
        if snapshot.connectivityOK {
            segments.append(.connectivityOK)
            if snapshot.businessOK {
                segments.append(.businessOK)
            } else {
                // 保留具体失败原因，避免统一显示为业务不可用。
                switch snapshot.failure {
                case .none, .business:
                    segments.append(.businessFail)
                default:
                    segments.append(.failure(snapshot.failure))
                }
            }
        } else {
            segments.append(.failure(snapshot.failure))
        }
        if hasLastSuccess {
            segments.append(.lastSuccess)
        }
        return segments
    }

    static func segmentText(_ segment: EndpointStatusSegment) -> String {
        switch segment {
        case .connectivityOK: return "连通"
        case .connectivityFail: return "连通失败"
        case .businessOK: return "业务正常"
        case .businessFail: return "业务不可用"
        case .failure(let f): return failureText(f)
        case .lastSuccess: return "最近成功"
        }
    }

    /// 生成单端点无障碍状态描述，保留连通失败与业务探测失败的区别。
    static func statusSubtext(for snapshot: EndpointHealthSnapshot?) -> String {
        guard let snapshot else { return "未测速" }
        var parts: [String] = []
        if snapshot.connectivityOK {
            parts.append("连通")
            if snapshot.businessOK {
                parts.append("业务正常")
                parts.append(latencyText(snapshot.latency))
            } else {
                switch snapshot.failure {
                case .none, .business:
                    parts.append("业务不可用")
                default:
                    parts.append(failureText(snapshot.failure))
                }
            }
        } else {
            parts.append(failureText(snapshot.failure))
        }
        return parts.joined(separator: "，")
    }

    /// 端点无障碍说明包含选择方式、可用状态、延迟和最近成功时间。
    /// 自动选择摘要不读取单个端点状态。
    static func endpointAccessibilityLabel(
        name: String,
        selectionMode: EndpointSelectionMode,
        effectiveName: String?,
        snapshot: EndpointHealthSnapshot?,
        lastSuccess: Date?
    ) -> String {
        var parts: [String] = []
        parts.append(name)
        if selectionMode.allowsAutomaticSwitch {
            parts.append("自动选择模式")
        } else {
            parts.append("手动固定模式")
        }
        if let effectiveName {
            parts.append("当前节点 \(effectiveName)")
        }
        if let snapshot {
            parts.append(statusSubtext(for: snapshot))
        }
        if let lastSuccess {
            parts.append("最近成功 \(relativeTime(lastSuccess))")
        }
        return parts.joined(separator: "，")
    }

    static func endpointAccessibilityLabel(
        name: String,
        isEffective: Bool,
        snapshot: EndpointHealthSnapshot?,
        lastSuccess: Date?
    ) -> String {
        endpointAccessibilityLabel(
            name: name,
            selectionMode: .auto,
            effectiveName: isEffective ? name : nil,
            snapshot: snapshot,
            lastSuccess: lastSuccess
        )
    }

    static func modeSubtitle(_ mode: EndpointSelectionMode) -> String {
        mode.allowsAutomaticSwitch ? "自动选择" : "手动固定"
    }

    static func iconName(for id: EndpointID) -> String {
        switch id {
        case .official: return "network"
        case .mirror100, .mirror200, .mirror300: return "server.rack"
        }
    }

    static func displayName(for id: EndpointID) -> String {
        switch id {
        case .official: return "ASMR.ONE"
        case .mirror100: return "ASMR-100"
        case .mirror200: return "ASMR-200"
        case .mirror300: return "ASMR-300"
        }
    }
}
