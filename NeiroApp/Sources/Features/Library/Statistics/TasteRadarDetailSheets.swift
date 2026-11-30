import SwiftUI

// MARK: - 标签作品列表弹窗

struct TagWorksSheet: View {
    let tag: TasteTagScore
    let metadata: [WorkTasteMetadata]
    let weightedSeconds: [Int: Double]
    let api: AsmrAPI?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedWorkID: Int? = nil

    private var matchedWorks: [WorkTasteMetadata] {
        metadata.filter { record in
            record.tags.contains { $0.id == tag.id || $0.name == tag.name }
        }
        .sorted { lhs, rhs in
            (weightedSeconds[lhs.workID] ?? 0) > (weightedSeconds[rhs.workID] ?? 0)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("# \(tag.name)")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                        Text(String(format: NeiroLocalization.string("累计收听 %@ · 共 %d 部作品"),
                                    formatDuration(tag.totalSeconds),
                                    matchedWorks.count))
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                if matchedWorks.isEmpty {
                    Text(NeiroLocalization.string("暂无相关作品缓存"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 32)
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(matchedWorks, id: \.workID) { work in
                            Button {
                                selectedWorkID = work.workID
                            } label: {
                                sheetWorkRow(work: work)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .padding(.bottom, 24)
        }
        .background(NeiroTheme.background)
        .navigationTitle(tag.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedWorkID) { workID in
            PlaybackHistoryWorkDestination(workID: workID)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(NeiroLocalization.string("完成")) {
                    dismiss()
                }
                .buttonStyle(NeiroTextActionStyle())
            }
            .neiroToolbarActionBackground()
        }
    }

    private func sheetWorkRow(work: WorkTasteMetadata) -> some View {
        let sec = weightedSeconds[work.workID] ?? 0
        let coverURL = api?.coverURL(workId: work.workID, type: "240x240")
        return HStack(alignment: .center, spacing: 12) {
            RemoteImage(
                url: coverURL,
                contentMode: .fill,
                targetPointSize: CGSize(width: 88, height: 88)
            )
            .frame(width: 44, height: 44)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(NeiroTheme.hairline, lineWidth: 0.5)
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(work.displayId)
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(NeiroTheme.accentText)
                    if !work.circleName.isEmpty {
                        Text(work.circleName)
                            .font(.caption2)
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if sec > 0 {
                        Text(formatDuration(sec))
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                }

                Text(work.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(12)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let s = seconds.isFinite ? seconds : 0
        let m = Int(s / 60)
        if m < 60 {
            return String(format: NeiroLocalization.string("%d分钟"), max(1, m))
        }
        let h = m / 60
        let rem = m % 60
        if rem == 0 {
            return String(format: NeiroLocalization.string("%d小时"), h)
        }
        return String(format: NeiroLocalization.string("%d时%d分"), h, rem)
    }
}

// MARK: - 声优作品列表与深度洞察弹窗 (Top VA Insights Sheet)

struct VaWorksSheet: View {
    let va: TasteEntityScore
    let metadata: [WorkTasteMetadata]
    let sessions: [ListeningSessionRecord]
    let weightedSeconds: [Int: Double]
    let api: AsmrAPI?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedWorkID: Int? = nil

    private var matchedWorks: [WorkTasteMetadata] {
        metadata.filter { record in
            record.vas.contains { $0.id == va.id || $0.name == va.name }
        }
        .sorted { lhs, rhs in
            (weightedSeconds[lhs.workID] ?? 0) > (weightedSeconds[rhs.workID] ?? 0)
        }
    }

    private var firstListenDateText: String {
        let matchedWorkIDs = Set(matchedWorks.map(\.workID))
        let vaSessions = sessions.filter { matchedWorkIDs.contains($0.workID) }
        guard let earliest = vaSessions.map(\.startedAt).min() else {
            return NeiroLocalization.string("初遇")
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy.MM.dd"
        return String(format: NeiroLocalization.string("初遇 %@"), formatter.string(from: earliest))
    }

    private var topCircles: [String] {
        var counts: [String: Int] = [:]
        for w in matchedWorks where !w.circleName.isEmpty {
            counts[w.circleName, default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }.prefix(4).map(\.key)
    }

    private var topGenres: [String] {
        var counts: [String: Int] = [:]
        for w in matchedWorks {
            for tag in w.tags {
                counts[tag.name, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.prefix(6).map(\.key)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 声优标题与数据指标头
                vaHeaderSection

                // 合作社团与题材类型矩阵（单行防折行）
                if !topCircles.isEmpty || !topGenres.isEmpty {
                    circleAndGenreMatrix
                }

                // 收听作品列表（无封面、无播放按钮、高信息密度排版）
                worksListSection
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 24)
        }
        .background(NeiroTheme.background)
        .navigationTitle(va.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedWorkID) { workID in
            PlaybackHistoryWorkDestination(workID: workID)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(NeiroLocalization.string("完成")) {
                    dismiss()
                }
                .buttonStyle(NeiroTextActionStyle())
            }
            .neiroToolbarActionBackground()
        }
    }

    private var vaHeaderSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("# \(va.name)")
                .font(.title3.weight(.bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            HStack(spacing: 6) {
                Text(String(format: NeiroLocalization.string("累计收听 %@"), formatDuration(va.totalSeconds)))
                Text("·")
                Text(firstListenDateText)
                Text("·")
                Text(String(format: NeiroLocalization.string("共 %d 部作品"), matchedWorks.count))
            }
            .font(.caption)
            .foregroundStyle(NeiroTheme.textSecondary)
        }
    }

    private var circleAndGenreMatrix: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !topCircles.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text(NeiroLocalization.string("合作社团"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(minWidth: 48, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(topCircles, id: \.self) { circle in
                                Text(circle)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(
                                        NeiroTheme.controlFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                        }
                    }
                }
            }

            if !topGenres.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text(NeiroLocalization.string("高频题材"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(minWidth: 48, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(topGenres, id: \.self) { genre in
                                Text(genre)
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(
                                        NeiroTheme.controlFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .neiroCardSurface(cornerRadius: 12)
    }

    private var worksListSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(NeiroLocalization.string("收听作品"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(NeiroTheme.textPrimary)

                Text("\(matchedWorks.count)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )

                Spacer()
            }
            .padding(.top, 4)

            if matchedWorks.isEmpty {
                Text(NeiroLocalization.string("暂无相关作品缓存"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(matchedWorks, id: \.workID) { work in
                        Button {
                            selectedWorkID = work.workID
                        } label: {
                            sheetWorkRow(work: work)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func sheetWorkRow(work: WorkTasteMetadata) -> some View {
        let sec = weightedSeconds[work.workID] ?? 0
        let coverURL = api?.coverURL(workId: work.workID, type: "240x240")
        return HStack(alignment: .center, spacing: 12) {
            RemoteImage(
                url: coverURL,
                contentMode: .fill,
                targetPointSize: CGSize(width: 88, height: 88)
            )
            .frame(width: 44, height: 44)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(NeiroTheme.hairline, lineWidth: 0.5)
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(work.displayId)
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(NeiroTheme.accentText)
                    if !work.circleName.isEmpty {
                        Text(work.circleName)
                            .font(.caption2)
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if sec > 0 {
                        Text(formatDuration(sec))
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                }

                Text(work.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(12)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let s = seconds.isFinite ? seconds : 0
        let m = Int(s / 60)
        if m < 60 {
            return String(format: NeiroLocalization.string("%d分钟"), max(1, m))
        }
        let h = m / 60
        let rem = m % 60
        if rem == 0 {
            return String(format: NeiroLocalization.string("%d小时"), h)
        }
        return String(format: NeiroLocalization.string("%d时%d分"), h, rem)
    }
}

// MARK: - 社团作品列表与深度洞察弹窗 (Top Circle Insights Sheet)

struct CircleWorksSheet: View {
    let circle: TasteEntityScore
    let metadata: [WorkTasteMetadata]
    let sessions: [ListeningSessionRecord]
    let weightedSeconds: [Int: Double]
    let api: AsmrAPI?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedWorkID: Int? = nil

    private var matchedWorks: [WorkTasteMetadata] {
        metadata.filter { record in
            let idString = record.circleID.map(String.init) ?? record.circleName
            return idString == circle.id || (!record.circleName.isEmpty && record.circleName == circle.name)
        }
        .sorted { lhs, rhs in
            (weightedSeconds[lhs.workID] ?? 0) > (weightedSeconds[rhs.workID] ?? 0)
        }
    }

    private var firstListenDateText: String {
        let matchedWorkIDs = Set(matchedWorks.map(\.workID))
        let circleSessions = sessions.filter { matchedWorkIDs.contains($0.workID) }
        guard let earliest = circleSessions.map(\.startedAt).min() else {
            return NeiroLocalization.string("初遇")
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy.MM.dd"
        return String(format: NeiroLocalization.string("初遇 %@"), formatter.string(from: earliest))
    }

    private var topVas: [String] {
        var counts: [String: Int] = [:]
        for w in matchedWorks {
            for va in w.vas where !va.name.isEmpty {
                counts[va.name, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.prefix(4).map(\.key)
    }

    private var topGenres: [String] {
        var counts: [String: Int] = [:]
        for w in matchedWorks {
            for tag in w.tags {
                counts[tag.name, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.prefix(6).map(\.key)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 社团标题与数据指标头
                circleHeaderSection

                // 合作声优与题材类型矩阵（单行防折行）
                if !topVas.isEmpty || !topGenres.isEmpty {
                    vaAndGenreMatrix
                }

                // 收听作品列表（无封面、无播放按钮、高信息密度排版）
                worksListSection
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 24)
        }
        .background(NeiroTheme.background)
        .navigationTitle(circle.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedWorkID) { workID in
            PlaybackHistoryWorkDestination(workID: workID)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(NeiroLocalization.string("完成")) {
                    dismiss()
                }
                .buttonStyle(NeiroTextActionStyle())
            }
            .neiroToolbarActionBackground()
        }
    }

    private var circleHeaderSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("# \(circle.name)")
                .font(.title3.weight(.bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            HStack(spacing: 6) {
                Text(String(format: NeiroLocalization.string("累计收听 %@"), formatDuration(circle.totalSeconds)))
                Text("·")
                Text(firstListenDateText)
                Text("·")
                Text(String(format: NeiroLocalization.string("共 %d 部作品"), matchedWorks.count))
            }
            .font(.caption)
            .foregroundStyle(NeiroTheme.textSecondary)
        }
    }

    private var vaAndGenreMatrix: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !topVas.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text(NeiroLocalization.string("合作声优"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(minWidth: 48, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(topVas, id: \.self) { va in
                                Text(va)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(
                                        NeiroTheme.controlFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                        }
                    }
                }
            }

            if !topGenres.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    Text(NeiroLocalization.string("高频题材"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(minWidth: 48, alignment: .leading)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(topGenres, id: \.self) { genre in
                                Text(genre)
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(
                                        NeiroTheme.controlFill,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .neiroCardSurface(cornerRadius: 12)
    }

    private var worksListSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(NeiroLocalization.string("收听作品"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(NeiroTheme.textPrimary)

                Text("\(matchedWorks.count)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )

                Spacer()
            }
            .padding(.top, 4)

            if matchedWorks.isEmpty {
                Text(NeiroLocalization.string("暂无相关作品缓存"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(matchedWorks, id: \.workID) { work in
                        Button {
                            selectedWorkID = work.workID
                        } label: {
                            sheetWorkRow(work: work)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func sheetWorkRow(work: WorkTasteMetadata) -> some View {
        let sec = weightedSeconds[work.workID] ?? 0
        let vas = work.vas.map(\.name).filter { !$0.isEmpty }
        let vaText = vas.isEmpty ? "" : vas.joined(separator: " / ")
        let coverURL = api?.coverURL(workId: work.workID, type: "240x240")

        return HStack(alignment: .center, spacing: 12) {
            RemoteImage(
                url: coverURL,
                contentMode: .fill,
                targetPointSize: CGSize(width: 88, height: 88)
            )
            .frame(width: 44, height: 44)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(NeiroTheme.hairline, lineWidth: 0.5)
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(work.displayId)
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(NeiroTheme.accentText)
                    if !vaText.isEmpty {
                        Text(vaText)
                            .font(.caption2)
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if sec > 0 {
                        Text(formatDuration(sec))
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(NeiroTheme.accentText)
                    }
                }

                Text(work.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(12)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let s = seconds.isFinite ? seconds : 0
        let m = Int(s / 60)
        if m < 60 {
            return String(format: NeiroLocalization.string("%d分钟"), max(1, m))
        }
        let h = m / 60
        let rem = m % 60
        if rem == 0 {
            return String(format: NeiroLocalization.string("%d小时"), h)
        }
        return String(format: NeiroLocalization.string("%d时%d分"), h, rem)
    }
}
