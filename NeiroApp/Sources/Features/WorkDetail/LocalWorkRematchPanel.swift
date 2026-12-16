import SwiftUI

/// 本地导入作品「重新匹配」悬浮输入弹窗：无右上关闭按钮，点击遮罩关闭。
struct LocalWorkRematchPanel: View {
    let record: LocalWorkRecord
    let onApply: (LocalDLsiteMetadata?) async -> Void
    let onDismiss: () -> Void

    @State private var rjInput: String
    @State private var previewMeta: LocalDLsiteMetadata?
    @State private var isQuerying = false
    @State private var notFoundError = false
    @State private var isApplying = false

    init(record: LocalWorkRecord,
         onApply: @escaping (LocalDLsiteMetadata?) async -> Void,
         onDismiss: @escaping () -> Void) {
        self.record = record
        self.onApply = onApply
        self.onDismiss = onDismiss
        _rjInput = State(initialValue: record.rjCode ?? "")
    }

    private var extractedRJ: String? {
        LocalWorkMetadataResolver.extractRJCode(from: rjInput)
    }

    var body: some View {
        CompactFormPanel(title: NeiroLocalization.string("重新匹配"), onClose: onDismiss, footer: AnyView(footerView)) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    TextField("输入 RJ / VJ / BJ 编号", text: $rjInput)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(FloatingPanelTheme.fieldFill,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(FloatingPanelTheme.separator, lineWidth: 0.6)
                        }

                    Button {
                        Task { await queryRJ() }
                    } label: {
                        HStack(spacing: 4) {
                            if isQuerying {
                                ProgressView()
                                    .tint(.white)
                                    .controlSize(.small)
                            } else {
                                Text("查询")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(
                            NeiroTheme.accentCrimson,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity((isQuerying || isApplying || extractedRJ == nil || APIClient.isPureOfflineMode) ? 0.45 : 1)
                    .disabled(isQuerying || isApplying || extractedRJ == nil || APIClient.isPureOfflineMode)
                }

                if notFoundError {
                    Text("未找到对应 DLsite 作品信息")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                } else if APIClient.isPureOfflineMode {
                    Text("纯离线模式下无法联网查询")
                        .font(.caption)
                        .foregroundStyle(FloatingPanelTheme.tertiaryText)
                }

                previewCard
            }
            .onChange(of: rjInput) { _, _ in
                notFoundError = false
                if let cached = previewMeta,
                   cached.rjCode.uppercased() != extractedRJ?.uppercased() {
                    previewMeta = nil
                }
            }
        }
    }

    @ViewBuilder
    private var previewCard: some View {
        let sameAsRecord = extractedRJ?.uppercased() == record.rjCode?.uppercased() && extractedRJ != nil
        let previewTitle = previewMeta?.title?.nonEmptyOrNil
            ?? (previewMeta != nil || !sameAsRecord ? record.localFallbackTitle : record.title)
        let previewCircle = previewMeta != nil
            ? previewMeta?.circleName?.nonEmptyOrNil
            : (sameAsRecord ? record.circleName : nil)
        let previewVA = previewMeta != nil
            ? previewMeta?.voiceActors.first
            : (sameAsRecord ? record.voiceActors.first : nil)
        let previewRJ = previewMeta?.rjCode ?? extractedRJ ?? record.rjCode

        HStack(spacing: 10) {
            previewArtwork()
                .frame(width: 64, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(previewTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.primaryText)
                    .lineLimit(2)

                if let previewCircle {
                    HStack(spacing: 0) {
                        Text(previewCircle)
                            .foregroundStyle(NeiroTheme.infoText)
                        if let previewVA {
                            Text(" ｜ ")
                                .foregroundStyle(FloatingPanelTheme.tertiaryText)
                            Text(previewVA)
                                .foregroundStyle(NeiroTheme.accentText)
                        }
                    }
                    .font(.caption2)
                    .lineLimit(1)
                } else {
                    Text(previewRJ ?? NeiroLocalization.string("本地作品"))
                        .font(.caption2)
                        .foregroundStyle(FloatingPanelTheme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(FloatingPanelTheme.fieldFill,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func previewArtwork() -> some View {
        if let data = previewMeta?.downloadedCoverData, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else if let worksDir = LocalAudioLibraryStore.shared.worksDirectoryURL,
                  let existingURL = record.coverURL(worksRootURL: worksDir) {
            RemoteImage(
                url: existingURL,
                contentMode: .fill,
                fallbackImage: ExternalFallbackArtwork.image(for: nil)
            )
        } else if let logo = ExternalFallbackArtwork.image(for: nil) {
            Image(uiImage: logo)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else {
            ZStack {
                NeiroTheme.controlFill
                Image(systemName: "music.note.house")
                    .font(.subheadline)
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
            }
        }
    }

    private var footerView: some View {
        HStack(spacing: 10) {
            if record.hasRJ {
                Button {
                    Task {
                        isApplying = true
                        await onApply(nil)
                        isApplying = false
                        onDismiss()
                    }
                } label: {
                    Text("解除关联")
                        .foregroundStyle(NeiroTheme.dangerText)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(CompactSecondaryActionStyle())
                .disabled(isApplying)
            }

            Button {
                Task {
                    isApplying = true
                    if let previewMeta {
                        await onApply(previewMeta)
                    } else if let rj = extractedRJ {
                        let queried = try? await LocalWorkMetadataResolver.fetchDLsiteMetadata(for: rj, forceRefresh: true)
                        let fallbackMeta = queried ?? LocalDLsiteMetadata(
                            rjCode: rj,
                            title: nil,
                            circleName: nil,
                            voiceActors: [],
                            tagNames: [],
                            ageRating: nil,
                            releaseDate: nil,
                            price: nil,
                            officialPrice: nil,
                            isOnSale: nil,
                            discountRate: nil,
                            rating: nil,
                            rateCount: nil,
                            dlCount: nil,
                            remoteCoverURLString: nil,
                            downloadedCoverData: nil
                        )
                        await onApply(fallbackMeta)
                    }
                    isApplying = false
                    onDismiss()
                }
            } label: {
                Group {
                    if isApplying {
                        ProgressView()
                            .tint(.white)
                            .controlSize(.small)
                    } else {
                        Text("应用信息")
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactPrimaryActionStyle())
            .disabled(isApplying || (previewMeta == nil && extractedRJ == nil))
        }
    }

    private func queryRJ() async {
        guard let rj = extractedRJ else { return }
        isQuerying = true
        notFoundError = false
        defer { isQuerying = false }
        let fetched = try? await LocalWorkMetadataResolver.fetchDLsiteMetadata(for: rj, forceRefresh: true)
        if let fetched {
            previewMeta = fetched
            rjInput = fetched.rjCode
        } else {
            notFoundError = true
        }
    }
}

/// 移除单部或清空全部本地作品的二次确认弹窗；确认后同步清理对应续播快照。
struct LocalWorkDeleteConfirmPanel: View {
    let title: String
    let message: String
    let confirmLabel: String
    let onConfirm: () async -> Void
    let onCancel: () -> Void

    @State private var isDeleting = false

    var body: some View {
        CompactFormPanel(title: title, onClose: onCancel, footer: AnyView(footerButtons)) {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 2)
        }
    }

    private var footerButtons: some View {
        HStack(spacing: 10) {
            Button(action: onCancel) {
                Text("取消")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactSecondaryActionStyle())
            .disabled(isDeleting)

            Button {
                Task {
                    isDeleting = true
                    await onConfirm()
                    isDeleting = false
                    onCancel()
                }
            } label: {
                Group {
                    if isDeleting {
                        ProgressView().tint(.white).controlSize(.small)
                    } else {
                        Text(confirmLabel)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactPrimaryActionStyle())
            .disabled(isDeleting)
        }
    }
}

private extension String {
    var nonEmptyOrNil: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
