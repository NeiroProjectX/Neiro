import SwiftUI

/// 作品契合度速查仪分解面板，展示声优、标签及社团综合匹配详情。
struct TasteMatchBreakdownSheet: View {
    let work: Work
    let match: TasteMatchScore
    @Environment(\.dismiss) private var dismiss

    private var matchedVas: [Va] {
        let set = Set(match.matchedVaIDs)
        return (work.vas ?? []).filter { set.contains($0.id.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private var matchedTags: [Tag] {
        let set = Set(match.matchedTagIDs)
        return work.visibleTags.filter { set.contains($0.id) }
    }

    /// 作品所属社团显示名：优先嵌套 `Circle` 的标题，回退扁平字段。
    /// 与 `TasteProfileScore.circleIdentity` 的取值口径一致（那里同样取 `work.circleTitle`）。
    private var circleDisplayName: String {
        let title = work.circle?.title ?? work.circleName ?? ""
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 1. 契合度与置信度大卡片
                    summaryCard

                    // 2. 命中声优分解 (35% 权重)
                    vaBreakdownSection

                    // 3. 命中标签与性癖偏好分解 (65% 权重，社团为加成乘子)
                    tagBreakdownSection

                    // 4. 社团加成
                    circleBonusSection

                    // 5. 契合性癖维度归属
                    dimensionsSection

                    // 6. 计分口径说明（居中简要，不带标点）
                    scoringNote
                }
                .padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(NeiroTheme.background)
            .navigationTitle(NeiroLocalization.string("契合度速查仪"))
            .navigationBarTitleDisplayMode(.inline)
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
        .neiroSheetSurface()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var scoreColor: Color {
        TasteMatchTierColor.color(for: match.percent)
    }

    private var summaryCard: some View {
        // 综合得分与置信度摘要卡片。
        HStack(alignment: .center, spacing: 18) {
            ZStack {
                Circle()
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 5)
                    .frame(width: 84, height: 84)
                Circle()
                    .strokeBorder(scoreColor, lineWidth: 5)
                    .frame(width: 84, height: 84)
                Text("\(match.percent)%")
                    .font(.system(size: 26, weight: .black, design: .monospaced))
                    .foregroundStyle(scoreColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            VStack(alignment: .leading, spacing: 7) {
                Text(NeiroLocalization.string("综合契合度得分"))
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Text(match.isConfident ? NeiroLocalization.string("高置信度") : NeiroLocalization.string("探索推荐"))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(scoreColor)
                    )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 24)
        .padding(.trailing, 16)
        .padding(.vertical, 16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private var vaBreakdownSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                // 声优分项标题。
                Text(NeiroLocalization.string("常听声优 (35%)"))
                    .font(.headline.weight(.bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Text(String(format: NeiroLocalization.string("命中 %d 位"), matchedVas.count))
                    .font(.caption.weight(.bold).monospaced())
                    .foregroundStyle(NeiroTheme.accentCrimson)
            }

            if matchedVas.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(NeiroLocalization.string("当前声优未在您的常听榜前列，主要由题材标签推荐。"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .padding(.vertical, 4)
            } else {
                // 命中声优列表。
                VStack(spacing: 6) {
                    ForEach(matchedVas) { va in
                        HStack(spacing: 8) {
                            Text(va.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(NeiroTheme.textPrimary)

                            Spacer()

                            Text(NeiroLocalization.string("常听"))
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(NeiroTheme.accentCrimson)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(NeiroTheme.accentCrimson.opacity(0.6), lineWidth: 0.8)
                                )
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    private var tagBreakdownSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(NeiroLocalization.string("偏好标签 (65%)"))
                    .font(.headline.weight(.bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Text(String(format: NeiroLocalization.string("命中 %d 个"), matchedTags.count))
                    .font(.caption.weight(.bold).monospaced())
                    .foregroundStyle(NeiroTheme.accentCrimson)
            }

            if matchedTags.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(NeiroLocalization.string("暂无重合的高频性癖标签。"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
                .padding(.vertical, 4)
            } else {
                FlowLayout(spacing: 8) {
                    ForEach(matchedTags) { tag in
                        let matchedDims = TasteDimension.allCases.filter { TasteProfileScore.matches($0, tagName: tag.name) }
                        HStack(spacing: 5) {
                            Text(tag.name)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(NeiroTheme.textPrimary)

                            if let firstDim = matchedDims.first {
                                Text(firstDim.axisTitle)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(NeiroTheme.accentCrimson.opacity(0.35), lineWidth: 0.8)
                        )
                    }
                }
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    /// 展示所属社团在用户画像中的加成倍数。
    private var circleBonusSection: some View {
        let multiplier = 1 - TasteProfileWeights.matchCircleBonusCoefficient
            + TasteProfileWeights.matchCircleBonusCoefficient * match.circleStrength
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(NeiroLocalization.string("社团加成"))
                    .font(.headline.weight(.bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                Text(String(format: NeiroLocalization.string("×%.2f"), multiplier))
                    .font(.caption.weight(.bold).monospaced())
                    .foregroundStyle(NeiroTheme.accentCrimson)
            }

            // 社团名称与常听标记。
            HStack(spacing: 8) {
                Text(circleDisplayName.isEmpty
                     ? NeiroLocalization.string("未知社团")
                     : circleDisplayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)

                Spacer()

                if match.circleStrength > 0 {
                    Text(NeiroLocalization.string("常听"))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(NeiroTheme.accentCrimson)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(NeiroTheme.accentCrimson.opacity(0.6), lineWidth: 0.8)
                        )
                }
            }
            .padding(.vertical, 4)
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }

    /// 计分口径说明：居中、简要、不带标点。
    private var scoringNote: some View {
        VStack(spacing: 3) {
            Text(NeiroLocalization.string("标签 65% • 声优 35% • 社团加成 • 时长 0.4 次幂 • 历史 120 天"))
                .font(.system(size: 11))
                .foregroundStyle(NeiroTheme.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 2)
    }

    private var dimensionsSection: some View {
        let workDims = TasteDimension.allCases.filter { dim in
            work.visibleTags.contains { TasteProfileScore.matches(dim, tagName: $0.name) }
        }

        return VStack(alignment: .leading, spacing: 10) {
            Text(NeiroLocalization.string("维度归属"))
                .font(.headline.weight(.bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            if workDims.isEmpty {
                Text(NeiroLocalization.string("本作品标签未归入标准性癖维度范畴。"))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
            } else {
                // 4 列等宽维度网格。
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4),
                          spacing: 6) {
                    ForEach(workDims) { dim in
                        HStack(spacing: 3) {
                            Image(systemName: dim.axisIcon)
                                .font(.system(size: 10, weight: .bold))
                            Text(dim.axisTitle)
                                .font(.system(size: 11, weight: .bold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(.white)
                        .padding(.vertical, 5)
                        .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5)
                        )
                    }
                }
            }
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 16)
    }
}
