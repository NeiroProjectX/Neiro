import SwiftUI

/// 提供格线、光谱、滑杆与底部收藏色板的通用取色弹窗。
@MainActor
struct NeiroColorPickerSheet: View {
    enum PickerTab: String, CaseIterable, Identifiable {
        case grid
        case spectrum
        case sliders

        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .grid: "格线"
            case .spectrum: "光谱"
            case .sliders: "滑杆"
            }
        }
    }

    let title: LocalizedStringKey
    @Binding var colorRGB: UInt32
    @Environment(AppearanceSettings.self) private var appearance

    @State private var selectedTab: PickerTab = .grid
    @State private var hue: Double = 0
    @State private var saturation: Double = 0
    @State private var brightness: Double = 0
    @State private var hexInput: String = ""
    @State private var selectedSavedSwatch: UInt32?
    /// 记录最近一次由弹窗写回的 RGB 值，防止外部 `@Binding` 回流触发冗余同步。
    @State private var lastEmittedRGB: UInt32?

    nonisolated private static let gridColumns = 12
    nonisolated private static let gridRows = 10
    nonisolated private static let gridColors: [UInt32] = buildGridColors()
    nonisolated private static let spectrumHueColors: [Color] = (0...6).map {
        Color(hue: Double($0) / 6.0, saturation: 1.0, brightness: 1.0)
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.top, 18)
                .padding(.bottom, 6)

            tabBar
            stageCard
            swatchShelfCard
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .neiroSheetSurface()
        .onAppear {
            syncFromExternalRGB(colorRGB)
        }
        .onChange(of: colorRGB) { _, newValue in
            guard newValue != lastEmittedRGB else { return }
            syncFromExternalRGB(newValue)
        }
    }

    // MARK: - 分段切换栏

    private var tabBar: some View {
        HStack(spacing: 2) {
            ForEach(PickerTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    Text(tab.title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(NeiroTheme.selectionFill(true))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(height: 30)
        .background(NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
        }
    }

    // MARK: - 主取色区

    private var stageCard: some View {
        Group {
            switch selectedTab {
            case .grid:
                gridPane
            case .spectrum:
                spectrumPane
            case .sliders:
                slidersPane
            }
        }
        .padding(10)
        .frame(height: 224)
        .neiroCardSurface(cornerRadius: 12)
    }

    // MARK: - 1. 格线

    private var gridPane: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let cols = Self.gridColumns
            let rows = Self.gridRows
            let cellWidth = size.width / CGFloat(cols)
            let cellHeight = size.height / CGFloat(rows)

            ZStack(alignment: .topLeading) {
                Canvas { context, canvasSize in
                    let w = canvasSize.width / CGFloat(cols)
                    let h = canvasSize.height / CGFloat(rows)
                    for row in 0..<rows {
                        for col in 0..<cols {
                            let rgb = Self.gridColors[row * cols + col]
                            let rect = CGRect(x: CGFloat(col) * w, y: CGFloat(row) * h,
                                              width: w + 0.5, height: h + 0.5)
                            context.fill(Path(rect), with: .color(AppearanceSettings.swiftUIColor(from: rgb)))
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                }

                // 选中框置于矩阵裁切外层，四角单元沿用外侧 8pt 圆角以避免白边被削角。
                if let index = Self.gridColors.firstIndex(of: colorRGB) {
                    let row = index / cols
                    let col = index % cols
                    let selectionShape = UnevenRoundedRectangle(
                        topLeadingRadius: (row == 0 && col == 0) ? 8 : 2,
                        bottomLeadingRadius: (row == rows - 1 && col == 0) ? 8 : 2,
                        bottomTrailingRadius: (row == rows - 1 && col == cols - 1) ? 8 : 2,
                        topTrailingRadius: (row == 0 && col == cols - 1) ? 8 : 2,
                        style: .continuous
                    )
                    selectionShape
                        .strokeBorder(.white, lineWidth: 2)
                        .overlay {
                            selectionShape
                                .inset(by: 1.5)
                                .strokeBorder(.black.opacity(0.55), lineWidth: 1)
                        }
                        .frame(width: cellWidth, height: cellHeight)
                        .offset(x: CGFloat(col) * cellWidth, y: CGFloat(row) * cellHeight)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard size.width > 0, size.height > 0 else { return }
                        let col = min(cols - 1, max(0, Int((value.location.x / size.width) * CGFloat(cols))))
                        let row = min(rows - 1, max(0, Int((value.location.y / size.height) * CGFloat(rows))))
                        let rgb = Self.gridColors[row * cols + col]
                        selectedSavedSwatch = nil
                        syncAndCommitExternalChoice(rgb)
                    }
            )
        }
    }

    // MARK: - 2. 光谱

    private var spectrumPane: some View {
        VStack(spacing: 8) {
            GeometryReader { proxy in
                let size = proxy.size
                let pureHue = Color(hue: hue, saturation: 1, brightness: 1)
                ZStack(alignment: .topLeading) {
                    LinearGradient(colors: [.white, pureHue], startPoint: .leading, endPoint: .trailing)
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)

                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(AppearanceSettings.swiftUIColor(from: colorRGB))
                        .frame(width: 15, height: 15)
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(.white, lineWidth: 2)
                        }
                        .shadow(color: .black.opacity(0.6), radius: 1.5)
                        .position(
                            x: min(max(0, saturation), 1) * size.width,
                            y: min(max(0, 1 - brightness), 1) * size.height
                        )
                        .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard size.width > 0, size.height > 0 else { return }
                            saturation = min(1, max(0, value.location.x / size.width))
                            brightness = 1 - min(1, max(0, value.location.y / size.height))
                            selectedSavedSwatch = nil
                            commitHSV()
                        }
                )
            }

            GeometryReader { proxy in
                let size = proxy.size
                ZStack(alignment: .leading) {
                    LinearGradient(colors: Self.spectrumHueColors, startPoint: .leading, endPoint: .trailing)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                        }

                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(.white)
                        .frame(width: 9, height: 24)
                        .overlay {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(.black.opacity(0.45), lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .position(x: min(max(0, hue), 1) * size.width, y: size.height / 2)
                        .allowsHitTesting(false)
                }
                .frame(height: 20)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard size.width > 0 else { return }
                            hue = min(0.9999, max(0, value.location.x / size.width))
                            selectedSavedSwatch = nil
                            commitHSV()
                        }
                )
            }
            .frame(height: 20)

            let hDeg = Int((hue * 360.0).rounded())
            let sPct = Int((saturation * 100.0).rounded())
            let bPct = Int((brightness * 100.0).rounded())
            HStack {
                Text(verbatim: "H \(hDeg)°  ·  S \(sPct)%  ·  B \(bPct)%")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(NeiroTheme.textTertiary)
                Spacer()
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - 3. 滑杆

    private var slidersPane: some View {
        let r = Int((colorRGB >> 16) & 0xFF)
        let g = Int((colorRGB >> 8) & 0xFF)
        let b = Int(colorRGB & 0xFF)

        return VStack(spacing: 8) {
            channelSliderRow(
                label: "红色 (R)",
                value: r,
                startColor: AppearanceSettings.swiftUIColor(from: Self.packRGB(0, g, b)),
                endColor: AppearanceSettings.swiftUIColor(from: Self.packRGB(255, g, b))
            ) { newVal in
                selectedSavedSwatch = nil
                commitRGB(Self.packRGB(newVal, g, b))
            }

            channelSliderRow(
                label: "绿色 (G)",
                value: g,
                startColor: AppearanceSettings.swiftUIColor(from: Self.packRGB(r, 0, b)),
                endColor: AppearanceSettings.swiftUIColor(from: Self.packRGB(r, 255, b))
            ) { newVal in
                selectedSavedSwatch = nil
                commitRGB(Self.packRGB(r, newVal, b))
            }

            channelSliderRow(
                label: "蓝色 (B)",
                value: b,
                startColor: AppearanceSettings.swiftUIColor(from: Self.packRGB(r, g, 0)),
                endColor: AppearanceSettings.swiftUIColor(from: Self.packRGB(r, g, 255))
            ) { newVal in
                selectedSavedSwatch = nil
                commitRGB(Self.packRGB(r, g, newVal))
            }

            Divider()
                .padding(.top, 2)

            HStack {
                Text("十六进制")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer()
                HStack(spacing: 4) {
                    Text(verbatim: "#")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(NeiroTheme.textTertiary)
                    TextField("", text: $hexInput)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onChange(of: hexInput) { _, newValue in
                            let filtered = String(newValue.uppercased().filter(\.isHexDigit).prefix(6))
                            if filtered != newValue {
                                hexInput = filtered
                                return
                            }
                            guard filtered.count == 6, let parsed = UInt32(filtered, radix: 16) else { return }
                            selectedSavedSwatch = nil
                            syncAndCommitExternalChoice(parsed)
                        }
                }
                .padding(.horizontal, 8)
                .frame(width: 104, height: 28)
                .background(NeiroTheme.controlFill,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                }
            }
        }
    }

    private func channelSliderRow(
        label: LocalizedStringKey,
        value: Int,
        startColor: Color,
        endColor: Color,
        onChange: @escaping (Int) -> Void
    ) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer()
                Text(verbatim: "\(value)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(width: 44, height: 20)
                    .background(NeiroTheme.controlFill,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                    }
            }

            GeometryReader { proxy in
                let width = proxy.size.width
                let ratio = CGFloat(value) / 255.0
                ZStack(alignment: .leading) {
                    LinearGradient(colors: [startColor, endColor], startPoint: .leading, endPoint: .trailing)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                        }

                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .fill(.white)
                        .frame(width: 11, height: 22)
                        .overlay {
                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                .strokeBorder(.black.opacity(0.45), lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                        .position(x: ratio * width, y: proxy.size.height / 2)
                        .allowsHitTesting(false)
                }
                .frame(height: 18)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            guard width > 0 else { return }
                            let clamped = min(1, max(0, drag.location.x / width))
                            onChange(Int((clamped * 255).rounded()))
                        }
                )
            }
            .frame(height: 18)
        }
    }

    // MARK: - 底部预览与收藏色板

    private var swatchShelfCard: some View {
        let swatches = appearance.savedColorSwatches
        let columns = Array(repeating: GridItem(.flexible(), spacing: 7), count: 6)

        return HStack(spacing: 12) {
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .fill(AppearanceSettings.swiftUIColor(from: colorRGB))
                    .frame(width: 52, height: 52)
                    .overlay {
                        RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                    }
                    .accessibilityHidden(true)

                Text(verbatim: AppearanceSettings.hexString(from: colorRGB))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(NeiroTheme.textSecondary)
            }

            LazyVGrid(columns: columns, spacing: 7) {
                ForEach(swatches, id: \.self) { swatchRGB in
                    let isSelected = selectedSavedSwatch == swatchRGB
                    ZStack(alignment: .topTrailing) {
                        Button {
                            selectedSavedSwatch = swatchRGB
                            syncAndCommitExternalChoice(swatchRGB)
                        } label: {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(AppearanceSettings.swiftUIColor(from: swatchRGB))
                                .aspectRatio(1, contentMode: .fit)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? NeiroTheme.accentText : NeiroTheme.hairline,
                                            lineWidth: isSelected ? 2 : 0.5
                                        )
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: AppearanceSettings.hexString(from: swatchRGB)))
                        .accessibilityAddTraits(isSelected ? .isSelected : [])

                        if isSelected {
                            Button {
                                appearance.removeSavedColorSwatch(swatchRGB)
                                selectedSavedSwatch = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                    .frame(width: 15, height: 15)
                                    .background(NeiroTheme.background,
                                                in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                                    }
                            }
                            .buttonStyle(.plain)
                            .offset(x: 4, y: -4)
                            .accessibilityLabel(NeiroLocalization.string("移除已保存颜色"))
                        }
                    }
                }

                if swatches.count < AppearanceSettings.maxSavedColorSwatches {
                    Button {
                        appearance.addSavedColorSwatch(colorRGB)
                        selectedSavedSwatch = colorRGB
                    } label: {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(NeiroTheme.controlFill)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                            }
                            .overlay {
                                Image(systemName: "plus")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NeiroLocalization.string("保存当前颜色"))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .neiroCardSurface(cornerRadius: 12)
    }

    // MARK: - 色彩空间转换

    private func syncFromExternalRGB(_ rgb: UInt32) {
        let hsv = Self.rgbToHSV(rgb)
        hue = hsv.h
        saturation = hsv.s
        brightness = hsv.v
        hexInput = String(format: "%06X", rgb & 0xFFFFFF)
        lastEmittedRGB = rgb
    }

    private func syncAndCommitExternalChoice(_ rgb: UInt32) {
        syncFromExternalRGB(rgb)
        colorRGB = rgb
    }

    private func commitHSV() {
        let rgb = Self.hsvToRGB(h: hue, s: saturation, v: brightness)
        lastEmittedRGB = rgb
        hexInput = String(format: "%06X", rgb & 0xFFFFFF)
        colorRGB = rgb
    }

    private func commitRGB(_ rgb: UInt32) {
        let hsv = Self.rgbToHSV(rgb)
        // 纯灰、纯黑或纯白时保留当前色相，避免拖动滑杆途中光谱游标跳回 0°。
        if hsv.s > 0.001 && hsv.v > 0.001 {
            hue = hsv.h
        }
        saturation = hsv.s
        brightness = hsv.v
        lastEmittedRGB = rgb
        hexInput = String(format: "%06X", rgb & 0xFFFFFF)
        colorRGB = rgb
    }

    nonisolated private static func packRGB(_ r: Int, _ g: Int, _ b: Int) -> UInt32 {
        let rr = UInt32(min(255, max(0, r)))
        let gg = UInt32(min(255, max(0, g)))
        let bb = UInt32(min(255, max(0, b)))
        return (rr << 16) | (gg << 8) | bb
    }

    private static func rgbToHSV(_ rgb: UInt32) -> (h: Double, s: Double, v: Double) {
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let delta = maxC - minC
        var h: Double = 0
        if delta > 0 {
            if maxC == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                h = (b - r) / delta + 2
            } else {
                h = (r - g) / delta + 4
            }
            h /= 6.0
            if h < 0 { h += 1 }
        }
        let s = maxC == 0 ? 0 : delta / maxC
        return (h, s, maxC)
    }

    private static func hsvToRGB(h: Double, s: Double, v: Double) -> UInt32 {
        let hh = min(0.99999, max(0, h)) * 6.0
        let ss = min(1, max(0, s))
        let vv = min(1, max(0, v))
        let c = vv * ss
        let x = c * (1 - abs(hh.truncatingRemainder(dividingBy: 2) - 1))
        let m = vv - c
        let (r1, g1, b1): (Double, Double, Double) = switch Int(hh) {
        case 0: (c, x, 0.0)
        case 1: (x, c, 0.0)
        case 2: (0.0, c, x)
        case 3: (0.0, x, c)
        case 4: (x, 0.0, c)
        default: (c, 0.0, x)
        }
        return packRGB(
            Int(((r1 + m) * 255).rounded()),
            Int(((g1 + m) * 255).rounded()),
            Int(((b1 + m) * 255).rounded())
        )
    }

    nonisolated private static func buildGridColors() -> [UInt32] {
        var list: [UInt32] = []
        list.reserveCapacity(gridColumns * gridRows)
        for col in 0..<gridColumns {
            let v = Int((255.0 * (1.0 - Double(col) / Double(gridColumns - 1))).rounded())
            list.append(packRGB(v, v, v))
        }
        let hues: [Double] = [195, 215, 240, 275, 315, 355, 18, 36, 52, 74, 108, 152]
        let lightnessLevels: [Double] = [22, 30, 38, 46, 53, 62, 71, 80, 89]
        for row in 0..<(gridRows - 1) {
            let sat: Double = row < 2 ? 78 : (row > 6 ? 88 : 85)
            let light = lightnessLevels[row]
            for col in 0..<gridColumns {
                list.append(hslToRGB(h: hues[col], s: sat, l: light))
            }
        }
        return list
    }

    nonisolated private static func hslToRGB(h: Double, s: Double, l: Double) -> UInt32 {
        let ss = s / 100.0
        let ll = l / 100.0
        let c = (1.0 - abs(2.0 * ll - 1.0)) * ss
        let hh = h / 60.0
        let x = c * (1.0 - abs(hh.truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = ll - c / 2.0
        let (r1, g1, b1): (Double, Double, Double) = switch Int(hh) {
        case 0: (c, x, 0.0)
        case 1: (x, c, 0.0)
        case 2: (0.0, c, x)
        case 3: (0.0, x, c)
        case 4: (x, 0.0, c)
        default: (c, 0.0, x)
        }
        return packRGB(
            Int(((r1 + m) * 255).rounded()),
            Int(((g1 + m) * 255).rounded()),
            Int(((b1 + m) * 255).rounded())
        )
    }
}
