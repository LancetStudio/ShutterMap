import SwiftUI

enum ProductIntroductionState {
    static let completedDefaultsKey = "hasCompletedProductIntroductionV1"
}

enum ProductIntroductionPolicy {
    static func shouldPresentAutomatically(
        hasCompleted: Bool,
        processArguments: [String]
    ) -> Bool {
        !hasCompleted && !processArguments.contains("-skipProductIntroduction")
    }
}

enum ProductIntroductionLayout {
    enum FeatureArrangement: Equatable {
        case compactRows
        case twoColumns
        case fourColumns

        var columnCount: Int {
            switch self {
            case .compactRows: 1
            case .twoColumns: 2
            case .fourColumns: 4
            }
        }
    }

    static func featureArrangement(
        for width: CGFloat,
        usesAccessibilityLayout: Bool = false
    ) -> FeatureArrangement {
        guard !usesAccessibilityLayout else { return .compactRows }
        if width >= 900 { return .fourColumns }
        if width >= 600 { return .twoColumns }
        return .compactRows
    }

    static func usesCondensedWideLayout(
        for width: CGFloat,
        height: CGFloat,
        usesAccessibilityLayout: Bool = false
    ) -> Bool {
        !usesAccessibilityLayout && width >= 600 && height < 600
    }

    static func artworkHeight(
        for width: CGFloat,
        availableHeight: CGFloat = .greatestFiniteMagnitude
    ) -> CGFloat {
        if width >= 600, availableHeight < 600 { return 168 }
        if width < 600 { return 188 }
        if width < 900 { return 232 }
        return 258
    }

    static func horizontalPadding(for width: CGFloat) -> CGFloat {
        width < 600 ? 16 : 24
    }
}

struct ProductIntroductionFeature: Identifiable, Equatable {
    let title: String
    let detail: String
    let systemImage: String

    var id: String { "\(title)|\(systemImage)" }
}

struct ProductIntroductionPage: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let systemImage: String
    let supportingSymbols: [String]
    let theme: ProductIntroductionTheme
    let features: [ProductIntroductionFeature]
}

enum ProductIntroductionTheme: Equatable {
    case blue
    case indigo
    case amber
    case green

    var primary: Color {
        switch self {
        case .blue: .blue
        case .indigo: .indigo
        case .amber: .orange
        case .green: .green
        }
    }

    var secondary: Color {
        switch self {
        case .blue: .cyan
        case .indigo: .purple
        case .amber: .yellow
        case .green: .teal
        }
    }
}

enum ProductIntroductionContent {
    static let mobilePages: [ProductIntroductionPage] = [
        ProductIntroductionPage(
            id: "mobile-location",
            title: "按你的方式记录地点",
            subtitle: "在 iPhone 上，根据行程与耗电需求选择合适的记录方式。",
            systemImage: "location.fill",
            supportingSymbols: ["leaf.fill", "clock", "scope", "arrow.clockwise"],
            theme: .blue,
            features: [
                .init(title: "全天候低功耗", detail: "移动时低功耗记录，并在系统唤醒时补记静止时段。", systemImage: "leaf.fill"),
                .init(title: "定时定位", detail: "按所选间隔尝试定位；实际时间由 iOS 后台调度决定。", systemImage: "clock"),
                .init(title: "连续记录", detail: "在选定时长内使用高精度定位，适合完整记录一段行程。", systemImage: "scope"),
                .init(title: "手动更新", detail: "需要时立即获取当前位置，并更新对应的 GPX 文件。", systemImage: "arrow.clockwise")
            ]
        ),
        tracksPage,
        mediaPage,
        privacyPage
    ]

    static let macPages = [importPage(id: "mac-import", title: "在 Mac 上查看与整理 GPX"), tracksPage, mediaPage, privacyPage]
    static let iPadPages = [importPage(id: "ipad-import", title: "在 iPad 上查看与整理 GPX"), tracksPage, mediaPage, privacyPage]

    @MainActor static var pages: [ProductIntroductionPage] {
        #if os(iOS)
        LocalLocationCapture.isSupported ? mobilePages : iPadPages
        #else
        macPages
        #endif
    }

    private static func importPage(id: String, title: String) -> ProductIntroductionPage {
        ProductIntroductionPage(
            id: id,
            title: title,
            subtitle: "导入标准 GPX，或查看从 iPhone 同步的地点。",
            systemImage: "doc.badge.arrow.up",
            supportingSymbols: ["doc.text", "icloud", "calendar", "square.and.arrow.up"],
            theme: .blue,
            features: [
                .init(title: "导入 GPX", detail: "打开标准 GPX 文件，立即查看其中的日期与地点。", systemImage: "doc.badge.arrow.up"),
                .init(title: "私人 iCloud", detail: "查看同一 Apple 账户下已同步的地点。", systemImage: "icloud"),
                .init(title: "按日期整理", detail: "按月浏览每日轨迹，并直接选择具体记录点。", systemImage: "calendar"),
                .init(title: "灵活导出", detail: "将轨迹整理为单个、每日、每周或每月 GPX。", systemImage: "square.and.arrow.up")
            ]
        )
    }

    private static let tracksPage = ProductIntroductionPage(
        id: "tracks",
        title: "让每段轨迹清晰可见",
        subtitle: "按日期浏览 Apple 地图轨迹，并逐一查看有效 GPX 记录点。",
        systemImage: "map.fill",
        supportingSymbols: ["calendar", "point.topleft.down.to.point.bottomright.curvepath", "list.number", "square.and.arrow.up"],
        theme: .indigo,
        features: [
            .init(title: "按月浏览", detail: "轨迹列表只显示当前月份，长期使用也保持清晰。", systemImage: "calendar"),
            .init(title: "地图轨迹", detail: "路线与有效记录点在 Apple 地图上直观呈现。", systemImage: "point.topleft.down.to.point.bottomright.curvepath"),
            .init(title: "逐点查看", detail: "按记录时间和序号快速选择上一个或下一个地点。", systemImage: "list.number"),
            .init(title: "多种分组", detail: "GPX 可保存为单个文件，或按日、周、月整理。", systemImage: "square.and.arrow.up")
        ]
    )

    private static let mediaPage = ProductIntroductionPage(
        id: "media",
        title: "为照片、视频与 RAW 匹配地点",
        subtitle: "依据拍摄时间匹配最近记录点；RAW 只读匹配，原文件始终不改写。",
        systemImage: "photo.on.rectangle.angled",
        supportingSymbols: ["clock.arrow.circlepath", "location", "person.text.rectangle", "camera.aperture"],
        theme: .amber,
        features: [
            .init(title: "时间匹配", detail: "使用拍摄时间、时区与时钟偏差寻找最近地点。", systemImage: "clock.arrow.circlepath"),
            .init(title: "位置写入", detail: "为支持的照片与视频写入准确的拍摄地点。", systemImage: "location"),
            .init(title: "创作者信息", detail: "可选写入作者、邮箱、网站与版权信息。", systemImage: "person.text.rectangle"),
            .init(title: "RAW 原件不改写", detail: "RAW 可导出同名 XMP；Apple 照片中的 RAW 也可仅更新图库位置。", systemImage: "camera.aperture")
        ]
    )

    private static let privacyPage = ProductIntroductionPage(
        id: "privacy",
        title: "隐私与同步，由你掌控",
        subtitle: "地点、照片、视频与写入信息仅在你的设备和私人 iCloud 中处理，开发者无法访问。",
        systemImage: "lock.shield.fill",
        supportingSymbols: ["iphone", "icloud", "eye.slash", "slider.horizontal.3"],
        theme: .green,
        features: [
            .init(title: "私人 iCloud", detail: "通过你的 Apple 账户在设备间同步，开发者无法查看。", systemImage: "icloud"),
            .init(title: "本地可用", detail: "多数查看、导入和导出功能无需联网，可以直接在设备上使用。", systemImage: "iphone"),
            .init(title: "不跟踪", detail: "没有广告、跟踪或第三方分析服务。", systemImage: "eye.slash"),
            .init(title: "随时管理", detail: "你可以选择保存位置、导出文件或删除自己的数据。", systemImage: "slider.horizontal.3")
        ]
    )
}

struct ProductIntroductionView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @State private var selectedPage = 0

    let onFinish: () -> Void

    private let pages = ProductIntroductionContent.pages

    private var usesShortAccessibilityLayout: Bool {
        #if os(iOS)
        dynamicTypeSize.isAccessibilitySize && verticalSizeClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        ZStack {
            introductionBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                header
                pageContent
                footer
            }
        }
        #if os(macOS)
        .frame(minWidth: 700, idealWidth: 840, minHeight: 640, idealHeight: 760)
        #endif
    }

    private var header: some View {
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                Image("BrandMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("ShutterMap")
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                if !dynamicTypeSize.isAccessibilitySize {
                    Text("记录、整理与写入拍摄地点")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .allowsTightening(true)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 12)

            Button {
                onFinish()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .fixedSize()
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, ShutterMapDesign.sheetContentInset)
        .padding(.top, usesShortAccessibilityLayout ? 4 : 18)
        .padding(.bottom, usesShortAccessibilityLayout ? 4 : 12)
    }

    @ViewBuilder
    private var pageContent: some View {
        #if os(iOS)
        TabView(selection: $selectedPage) {
            ForEach(Array(pages.enumerated()), id: \.element.id) { index, page in
                ProductIntroductionPageView(page: page, showsArtwork: !usesShortAccessibilityLayout)
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        #else
        ProductIntroductionPageView(page: pages[selectedPage])
            .id(pages[selectedPage].id)
            .transition(.opacity.combined(with: .scale(scale: 0.985)))
        #endif
    }

    private var footer: some View {
        VStack(spacing: usesShortAccessibilityLayout ? 6 : 14) {
            HStack(spacing: 7) {
                ForEach(Array(pages.enumerated()), id: \.element.id) { index, _ in
                    Capsule()
                        .fill(index == selectedPage ? Color.accentColor : Color.secondary.opacity(0.25))
                        .frame(width: index == selectedPage ? 24 : 7, height: 7)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: selectedPage)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                L10n.format(
                    "第 %lld 页，共 %lld 页",
                    Int64(selectedPage + 1),
                    Int64(pages.count)
                )
            )

            ProductIntroductionActionsLayout(
                // A short window needs the reading area more than a second
                // button row. The layout still stacks labels that cannot fit.
                usesAccessibilityLayout: dynamicTypeSize.isAccessibilitySize && !usesShortAccessibilityLayout
            ) {
                Button("返回", systemImage: "chevron.left") {
                    move(to: selectedPage - 1)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(selectedPage == 0)
                .frame(maxWidth: .infinity)

                Button {
                    if selectedPage == pages.count - 1 {
                        onFinish()
                    } else {
                        move(to: selectedPage + 1)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(selectedPage == pages.count - 1 ? "开始使用" : "继续")
                            .fixedSize(horizontal: false, vertical: true)
                        Image(systemName: selectedPage == pages.count - 1 ? "checkmark" : "chevron.right")
                    }
                    .frame(minWidth: 112)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: 760)
        }
        .padding(.horizontal, ShutterMapDesign.sheetContentInset)
        .padding(.top, usesShortAccessibilityLayout ? 4 : 12)
        .padding(.bottom, usesShortAccessibilityLayout ? 4 : 22)
    }

    private var introductionBackground: some View {
        ShutterMapDesign.workspaceBackground
    }

    private func move(to index: Int) {
        guard pages.indices.contains(index) else { return }
        if reduceMotion {
            selectedPage = index
        } else {
            withAnimation(.snappy(duration: 0.28)) {
                selectedPage = index
            }
        }
    }
}

/// Keep the same buttons alive when their localized labels need a second row.
private struct ProductIntroductionActionsLayout: Layout {
    var usesAccessibilityLayout: Bool
    private let spacing: CGFloat = 12

    private func arrangement(
        proposal: ProposedViewSize,
        subviews: Subviews
    ) -> (width: CGFloat, sizes: [CGSize], isVertical: Bool) {
        let idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let idealWidth = idealSizes.reduce(0) { $0 + $1.width }
            + spacing * CGFloat(max(subviews.count - 1, 0))
        let width = max(0, proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? idealWidth)
        let isVertical = usesAccessibilityLayout || idealWidth > width
        let sizes = isVertical
            ? subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            : idealSizes
        return (width, sizes, isVertical)
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let layout = arrangement(proposal: proposal, subviews: subviews)
        let height = layout.isVertical
            ? layout.sizes.reduce(0) { $0 + $1.height }
                + spacing * CGFloat(max(subviews.count - 1, 0))
            : layout.sizes.map(\.height).max() ?? 0
        return CGSize(width: layout.width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let layout = arrangement(
            proposal: ProposedViewSize(width: bounds.width, height: nil),
            subviews: subviews
        )
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let size = layout.sizes[index]
            let width = layout.isVertical ? bounds.width : size.width
            let x = layout.isVertical || index == 0 ? bounds.minX : bounds.maxX - width
            subview.place(
                at: CGPoint(x: x, y: layout.isVertical ? y : bounds.midY - size.height / 2),
                proposal: ProposedViewSize(width: width, height: size.height)
            )
            y += size.height + spacing
        }
    }
}

private struct ProductIntroductionPageView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let page: ProductIntroductionPage
    var showsArtwork = true

    var body: some View {
        GeometryReader { proxy in
            let horizontalPadding = ProductIntroductionLayout.horizontalPadding(
                for: proxy.size.width
            )
            let availableWidth = min(
                max(proxy.size.width - (horizontalPadding * 2), 0),
                960
            )
            let arrangement = ProductIntroductionLayout.featureArrangement(
                for: availableWidth,
                usesAccessibilityLayout: dynamicTypeSize.isAccessibilitySize
            )
            let usesCondensedWideLayout = ProductIntroductionLayout.usesCondensedWideLayout(
                for: availableWidth,
                height: proxy.size.height,
                usesAccessibilityLayout: dynamicTypeSize.isAccessibilitySize
            )

            ScrollView {
                VStack(
                    spacing: usesCondensedWideLayout ? 14 : (arrangement == .compactRows ? 16 : 20)
                ) {
                    if showsArtwork {
                        artwork(
                            height: ProductIntroductionLayout.artworkHeight(
                                for: availableWidth,
                                availableHeight: proxy.size.height
                            )
                        )
                    }

                    VStack(spacing: 8) {
                        Text(L10n.text(page.title))
                            .font(.largeTitle.bold())
                            .multilineTextAlignment(.center)
                            .allowsTightening(true)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)

                        Text(L10n.text(page.subtitle))
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: arrangement == .fourColumns ? 820 : 620)
                    }

                    LazyVGrid(
                        columns: featureColumns(for: arrangement),
                        spacing: usesCondensedWideLayout ? 10 : 12
                    ) {
                        ForEach(page.features) { feature in
                            featureCard(
                                feature,
                                arrangement: arrangement,
                                usesCondensedWideLayout: usesCondensedWideLayout
                            )
                        }
                    }
                }
                .frame(maxWidth: 960)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func featureColumns(
        for arrangement: ProductIntroductionLayout.FeatureArrangement
    ) -> [GridItem] {
        Array(
            repeating: GridItem(.flexible(minimum: 0), spacing: 12),
            count: arrangement.columnCount
        )
    }

    private func artwork(height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: ShutterMapDesign.workspaceCardCornerRadius, style: .continuous)
        let scale = min(1, height / 258)
        return ZStack {
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            page.theme.primary.opacity(0.18),
                            page.theme.secondary.opacity(0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            Circle()
                .fill(page.theme.primary.opacity(0.13))
                .frame(width: 188 * scale, height: 188 * scale)

            Circle()
                .stroke(page.theme.primary.opacity(0.2), style: StrokeStyle(lineWidth: 2, dash: [7, 9]))
                .frame(width: 236 * scale, height: 236 * scale)

            Image(systemName: page.systemImage)
                .font(.system(size: 68 * scale, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(page.theme.primary)
                .accessibilityHidden(true)

            supportingSymbol(page.supportingSymbols[safe: 0], alignment: .topLeading, scale: scale)
            supportingSymbol(page.supportingSymbols[safe: 1], alignment: .topTrailing, scale: scale)
            supportingSymbol(page.supportingSymbols[safe: 2], alignment: .bottomLeading, scale: scale)
            supportingSymbol(page.supportingSymbols[safe: 3], alignment: .bottomTrailing, scale: scale)
        }
        .frame(height: height)
        .clipShape(shape)
        .overlay {
            shape.stroke(page.theme.primary.opacity(0.14), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func supportingSymbol(
        _ symbol: String?,
        alignment: Alignment,
        scale: CGFloat
    ) -> some View {
        if let symbol {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(page.theme.primary)
                .frame(width: 54 * scale, height: 54 * scale)
                .background(.background.opacity(0.82), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: page.theme.primary.opacity(0.12), radius: 12, y: 5)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                .padding(28 * scale)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func featureCard(
        _ feature: ProductIntroductionFeature,
        arrangement: ProductIntroductionLayout.FeatureArrangement,
        usesCondensedWideLayout: Bool
    ) -> some View {
        if arrangement == .compactRows {
            HStack(alignment: .top, spacing: 14) {
                featureIcon(feature)

                VStack(alignment: .leading, spacing: 5) {
                    featureTitle(feature, reservesTwoLines: false)
                    featureDetail(feature, font: .subheadline)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
            .padding(14)
            .background(ShutterMapDesign.workspaceCardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                featureIcon(feature)
                featureTitle(feature, reservesTwoLines: true)
                featureDetail(feature, font: .caption)
            }
            .frame(
                maxWidth: .infinity,
                minHeight: usesCondensedWideLayout
                    ? 82
                    : (arrangement == .fourColumns ? 132 : 112),
                alignment: .topLeading
            )
            .padding(usesCondensedWideLayout ? 12 : 14)
            .background(ShutterMapDesign.workspaceCardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .accessibilityElement(children: .combine)
        }
    }

    private func featureIcon(_ feature: ProductIntroductionFeature) -> some View {
        Image(systemName: feature.systemImage)
            .font(.title3.weight(.semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(page.theme.primary)
            .frame(width: 36, height: 36)
            .background(page.theme.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func featureTitle(
        _ feature: ProductIntroductionFeature,
        reservesTwoLines: Bool
    ) -> some View {
        if dynamicTypeSize.isAccessibilitySize || !reservesTwoLines {
            styledFeatureTitle(feature)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            styledFeatureTitle(feature)
                .lineLimit(2...)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func styledFeatureTitle(
        _ feature: ProductIntroductionFeature
    ) -> some View {
        Text(L10n.text(feature.title))
            .font(.headline)
            .allowsTightening(true)
    }

    private func featureDetail(
        _ feature: ProductIntroductionFeature,
        font: Font
    ) -> some View {
        Text(L10n.text(feature.detail))
            .font(font)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(1)
    }

}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private struct ProductIntroductionPresentationModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onFinish: () -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(isPresented: $isPresented) {
            introduction
        }
        #else
        content.sheet(isPresented: $isPresented) {
            introduction
        }
        #endif
    }

    private var introduction: some View {
        ProductIntroductionView {
            onFinish()
            isPresented = false
        }
        .interactiveDismissDisabled()
    }
}

extension View {
    func productIntroduction(
        isPresented: Binding<Bool>,
        onFinish: @escaping () -> Void
    ) -> some View {
        modifier(
            ProductIntroductionPresentationModifier(
                isPresented: isPresented,
                onFinish: onFinish
            )
        )
    }
}
