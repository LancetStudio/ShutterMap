import OSLog
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private struct PurchaseOfferPresentationTargetKey: EnvironmentKey {
    static let defaultValue: PurchaseOfferPresentationTarget = .mainWindow
}

extension EnvironmentValues {
    var purchaseOfferPresentationTarget: PurchaseOfferPresentationTarget {
        get { self[PurchaseOfferPresentationTargetKey.self] }
        set { self[PurchaseOfferPresentationTargetKey.self] = newValue }
    }
}

enum AppSection: String, CaseIterable, Identifiable, Hashable {
    case today
    case tracks
    case photos
    case settings

    var id: Self { self }

    static let librarySections: [Self] = [.tracks, .photos, .settings]

    @MainActor static var availableSections: [Self] {
        #if os(iOS)
        if !LocalLocationCapture.isSupported { return librarySections }
        #endif
        return allCases
    }

    var title: String {
        switch self {
        case .today: L10n.text("定位")
        case .tracks: L10n.text("轨迹")
        case .photos: L10n.text("匹配")
        case .settings: L10n.text("设置")
        }
    }

    var systemImage: String {
        switch self {
        case .today: "location.fill"
        case .tracks: "map.fill"
        case .photos: "photo.on.rectangle.angled.fill"
        case .settings: "gearshape.fill"
        }
    }
}

private struct OpenedGPXResult: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

#if DEBUG
@MainActor
enum SettingsNavigationTestProbe {
    private static var selectionUptime: TimeInterval?

    static func beginIfEnabled(for section: AppSection) {
        guard section == .settings,
              ProcessInfo.processInfo.arguments.contains("-uiTestSettingsLatency") else { return }
        selectionUptime = ProcessInfo.processInfo.systemUptime
    }

    static func finishIfEnabled() -> Double? {
        guard ProcessInfo.processInfo.arguments.contains("-uiTestSettingsLatency"),
              let selectionUptime else { return nil }
        self.selectionUptime = nil
        return max(0, ProcessInfo.processInfo.systemUptime - selectionUptime) * 1_000
    }
}
#endif

#if os(macOS)
private struct PurchaseOfferWindowOwner: NSViewRepresentable {
    let owner: UUID
    let purchase: PurchaseManager

    func makeNSView(context: Context) -> OwnerView {
        OwnerView(owner: owner, purchase: purchase)
    }

    func updateNSView(_ nsView: OwnerView, context: Context) {}

    static func dismantleNSView(_ nsView: OwnerView, coordinator: ()) {
        nsView.stopTracking()
        nsView.purchase?.unregisterMainWindow(nsView.owner)
    }

    final class OwnerView: NSView {
        let owner: UUID
        weak var purchase: PurchaseManager?
        private var observers: [NSObjectProtocol] = []

        init(owner: UUID, purchase: PurchaseManager) {
            self.owner = owner
            self.purchase = purchase
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopTracking()
            guard let window else {
                purchase?.unregisterMainWindow(owner)
                return
            }
            purchase?.registerMainWindow(owner)
            if window.isKeyWindow { purchase?.activateMainWindow(owner) }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification,
                object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.purchase?.activateMainWindow(self.owner)
                }
            })
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification,
                object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.stopTracking()
                    self.purchase?.unregisterMainWindow(self.owner)
                }
            })
        }

        func stopTracking() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
        }
    }
}
#endif

#if os(iOS)
#if compiler(>=6.4)
/// Observe iPhone Duo hinge state without blocking initial presentation on
/// ordinary iPhones. Publishes only real hinge presence and display-mode changes.
@available(iOS 27.1, *)
private struct DeviceWorkspaceProbe: UIViewRepresentable {
    let resolve: (Bool, Bool) -> Void

    func makeUIView(context: Context) -> ProbeView {
        ProbeView(resolve: resolve)
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.updateResolver(resolve)
    }

    final class ProbeView: UIView {
        private var resolve: (Bool, Bool) -> Void
        private var interaction: UIHingeInteraction?
        private var resolvedHasHinge = false
        private var lastIsClosed = true

        init(resolve: @escaping (Bool, Bool) -> Void) {
            self.resolve = resolve
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func updateResolver(_ resolve: @escaping (Bool, Bool) -> Void) {
            self.resolve = resolve
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, interaction == nil else { return }
            let interaction = UIHingeInteraction { [weak self] interaction, update in
                guard let self, self.window != nil else { return }
                // A real initial hinge can arrive before addInteraction assigns
                // the view. A nil update still requires an attached interaction.
                guard update.hinge != nil || interaction.view?.window != nil else { return }
                // Losing a hierarchy briefly during a display move does not
                // mean the device stopped having a hinge.
                guard !self.resolvedHasHinge || update.hinge != nil else { return }
                let hasHinge = update.hinge != nil
                let isClosed: Bool
                if let hinge = update.hinge {
                    switch hinge.status {
                    case .closed: isClosed = true
                    case .partiallyOpen, .fullyOpen: isClosed = false
                    case .unknown:
                        isClosed = self.resolvedHasHinge ? self.lastIsClosed : true
                    @unknown default:
                        isClosed = self.resolvedHasHinge ? self.lastIsClosed : true
                    }
                } else {
                    isClosed = false
                }
                self.publishResolution(hasHinge: hasHinge, isClosed: isClosed)
            }
            self.interaction = interaction
            addInteraction(interaction)
        }

        private func publishResolution(hasHinge: Bool, isClosed: Bool) {
            guard resolvedHasHinge != hasHinge || lastIsClosed != isClosed else { return }
            resolvedHasHinge = hasHinge
            lastIsClosed = isClosed
            DispatchQueue.main.async { [weak self] in
                guard let self, self.resolvedHasHinge == hasHinge,
                      self.lastIsClosed == isClosed else { return }
                self.resolve(hasHinge, isClosed)
            }
        }
    }
}
#endif

private struct PurchaseOfferSceneOwner: UIViewRepresentable {
    let owner: UUID
    let purchase: PurchaseManager

    func makeUIView(context: Context) -> OwnerView {
        OwnerView(owner: owner, purchase: purchase)
    }

    func updateUIView(_ uiView: OwnerView, context: Context) {}

    static func dismantleUIView(_ uiView: OwnerView, coordinator: ()) {
        uiView.stopTracking()
        uiView.purchase?.unregisterMainWindow(uiView.owner)
    }

    final class OwnerView: UIView {
        let owner: UUID
        weak var purchase: PurchaseManager?
        private var observers: [NSObjectProtocol] = []

        init(owner: UUID, purchase: PurchaseManager) {
            self.owner = owner
            self.purchase = purchase
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // A covered or background scene still owns its purchase presenter.
            // Release the owner only when its native scene disconnects or the
            // representable is dismantled, not during temporary detachment.
            guard let window, let scene = window.windowScene else { return }
            stopTracking()
            purchase?.registerMainWindow(owner)
            if window.isKeyWindow { purchase?.activateMainWindow(owner) }
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: UIWindow.didBecomeKeyNotification,
                object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.purchase?.activateMainWindow(self.owner)
                }
            })
            observers.append(center.addObserver(forName: UIScene.didDisconnectNotification,
                object: scene, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.stopTracking()
                    self.purchase?.unregisterMainWindow(self.owner)
                }
            })
        }

        func stopTracking() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
        }
    }
}
#endif

struct RootView: View {
    #if os(iOS)
    @State private var selectedGPXExportTrackID: DayTrack.ID?
    @State private var deviceHasHinge = false
    @State private var duoUsesSingleScreen = true
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    @State private var adaptivePhoneFixtureIsCompact = false
    private var usesAdaptivePhoneFixture: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-uiTestCalendarGesture")
            && arguments.contains("-uiTestAdaptivePhone")
    }
    #endif
    private var usesIPadWorkspace: Bool {
        #if DEBUG
        if usesAdaptivePhoneFixture { return false }
        #endif
        return !LocalLocationCapture.isSupported
    }

    private var shouldObserveHinge: Bool {
        #if DEBUG
        if usesAdaptivePhoneFixture { return false }
        #endif
        return LocalLocationCapture.isSupported
    }
    #endif
    @SceneStorage("selectedAppSection") private var selectedSectionRawValue = AppSection.today.rawValue
    @AppStorage("hasPresentedInitialPurchaseOffer") private var hasPresentedInitialPurchaseOffer = false
    @AppStorage("hasAcknowledgedTrialExpirationNoticeV1")
    private var hasAcknowledgedTrialExpirationNotice = false
    @AppStorage(ProductIntroductionState.completedDefaultsKey) private var hasCompletedProductIntroduction = false
    @EnvironmentObject private var purchase: PurchaseManager
    @EnvironmentObject private var store: TrackStore
    @EnvironmentObject private var cloud: CloudSyncService
    @EnvironmentObject private var dailyGPX: DailyGPXExportService
    @State private var openedGPXResult: OpenedGPXResult?
    @StateObject private var openedGPXCoordinateImport = GPXCoordinateImportPresentation()
    @State private var queuedOpenedGPXRequests: [GPXCoordinateImportRequest] = []
    @State private var openedGPXImportURL: URL?
    @State private var isImportingOpenedGPX = false
    @State private var isShowingProductIntroduction = false
    @State private var isShowingTrialExpirationNotice = false
    @State private var isOpeningPurchaseOffer = false
    @State private var purchaseOfferOwner = UUID()
    @State private var didLogInitialAppear = false

    private static let startupLogger = Logger(
        subsystem: AppIdentity.namespace,
        category: "Startup"
    )

    private var mainWindowOffer: Binding<Bool> {
        Binding(
            get: { purchase.isShowingMainWindowOffer(for: purchaseOfferOwner) },
            set: { purchase.setMainWindowOffer($0, for: purchaseOfferOwner) }
        )
    }

    private func presentMainWindowOffer() {
        purchase.presentOffer(in: .mainWindowOwner(purchaseOfferOwner))
    }

    private var isPurchaseOfferPresenterAvailable: Bool {
        purchase.isMainWindowRegistered(purchaseOfferOwner)
    }

    private var selectedSection: Binding<AppSection> {
        Binding(
            get: {
                let sections = AppSection.availableSections
                guard let saved = AppSection(rawValue: selectedSectionRawValue),
                      sections.contains(saved) else { return sections.first ?? .tracks }
                return saved
            },
            set: {
                #if DEBUG
                SettingsNavigationTestProbe.beginIfEnabled(for: $0)
                #endif
                selectedSectionRawValue = $0.rawValue
            }
        )
    }

    var body: some View {
        Group {
            #if os(macOS)
            MacWorkspaceView()
            #else
            if usesIPadWorkspace {
                IPadWorkspaceView(selectedSection: selectedSection)
            } else {
                phoneTabs
                    #if DEBUG
                    .frame(width: usesAdaptivePhoneFixture && adaptivePhoneFixtureIsCompact ? 390 : nil)
                    .environment(\.horizontalSizeClass, usesAdaptivePhoneFixture
                        ? (adaptivePhoneFixtureIsCompact ? .compact : .regular)
                        : horizontalSizeClass)
                    .overlay(alignment: .bottomLeading) {
                        if usesAdaptivePhoneFixture {
                            Button("Test size") {
                                adaptivePhoneFixtureIsCompact.toggle()
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("adaptive-phone.toggle-size")
                        }
                    }
                    #endif
            }
            #endif
        }
        .environment(\.purchaseOfferPresentationTarget, .mainWindowOwner(purchaseOfferOwner))
        .environment(\.isImportingExternalGPX, isImportingOpenedGPX || openedGPXCoordinateImport.isChoosing)
        .overlay(alignment: .top) {
            if isImportingOpenedGPX {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在导入…")
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                .padding(.top, 12)
                .accessibilityIdentifier("root.importing-opened-gpx")
            }
        }
        .sheet(isPresented: mainWindowOffer) {
            PurchaseOfferView()
                .environmentObject(purchase)
        }
        #if os(macOS)
        .background {
            PurchaseOfferWindowOwner(owner: purchaseOfferOwner, purchase: purchase)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        #else
        .background {
            #if compiler(>=6.4)
            if #available(iOS 27.1, *), shouldObserveHinge {
                DeviceWorkspaceProbe { hasHinge, isClosed in
                    let animation: Animation? = !deviceHasHinge || reduceMotion
                        ? nil : .smooth(duration: 0.3)
                    withAnimation(animation) {
                        deviceHasHinge = hasHinge
                        duoUsesSingleScreen = isClosed
                    }
                }
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            #endif
            PurchaseOfferSceneOwner(owner: purchaseOfferOwner, purchase: purchase)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        #endif
        .onAppear {
            if !didLogInitialAppear {
                didLogInitialAppear = true
                Self.startupLogger.info("RootView initial onAppear")
            }
            purchase.registerMainWindow(purchaseOfferOwner)
            presentAccessPromptIfNeeded(ready: purchase.isReady)
        }
        #if os(macOS)
        .onDisappear {
            purchase.unregisterMainWindow(purchaseOfferOwner)
        }
        #endif
        .alert("试用已结束", isPresented: $isShowingTrialExpirationNotice) {
            Button("购买完整功能") {
                hasAcknowledgedTrialExpirationNotice = true
                isOpeningPurchaseOffer = true
                Task { @MainActor in
                    await Task.yield()
                    presentMainWindowOffer()
                    isOpeningPurchaseOffer = false
                }
            }
            Button("稍后", role: .cancel) {
                hasAcknowledgedTrialExpirationNotice = true
            }
        } message: {
            if LocalLocationCapture.isSupported {
                Text("试用已结束。全天候低功耗、定时定位、连续记录、GPX 自动更新以及照片与视频位置写入已暂停。已保存的地点和轨迹不会删除，仍可查看。")
            } else {
                Text("试用已结束。照片与视频位置写入已暂停，仍可查看已保存的地点和轨迹。")
            }
        }
        .onChange(of: purchase.isReady) { _, ready in
            presentAccessPromptIfNeeded(ready: ready)
        }
        .onChange(of: purchase.isAccessResolved) { _, _ in
            presentAccessPromptIfNeeded(ready: purchase.isReady)
        }
        .onChange(of: purchase.accessState) { _, _ in
            presentAccessPromptIfNeeded(ready: purchase.isReady)
        }
        .onChange(of: isShowingProductIntroduction) { _, isShowing in
            if !isShowing, hasCompletedProductIntroduction {
                presentAccessPromptIfNeeded(ready: purchase.isReady)
                presentNextOpenedGPXImportIfPossible()
            }
        }
        .onChange(of: purchase.isShowingOffer) { _, isShowing in
            if !isShowing { presentNextOpenedGPXImportIfPossible() }
        }
        .onChange(of: isShowingTrialExpirationNotice) { _, isShowing in
            if !isShowing { presentNextOpenedGPXImportIfPossible() }
        }
        .onChange(of: store.isLoadingHistory) { _, isLoading in
            if !isLoading { presentNextOpenedGPXImportIfPossible() }
        }
        .onChange(of: openedGPXResult?.id) { _, resultID in
            if resultID == nil {
                presentAccessPromptIfNeeded(ready: purchase.isReady)
                presentNextOpenedGPXImportIfPossible()
            }
        }
        .task {
            #if DEBUG
            applyUITestSectionOverrideIfPresent()
            #endif
            presentProductIntroductionIfNeeded()
            presentAccessPromptIfNeeded(ready: purchase.isReady)
        }
        .onOpenURL(perform: openGPX)
        .gpxCoordinateImportSheet(presentation: openedGPXCoordinateImport) { selection in
            if let selection {
                importOpenedGPX(selection.request, coordinateSystem: selection.coordinateSystem)
            } else {
                openedGPXImportURL = nil
                presentAccessPromptIfNeeded(ready: purchase.isReady)
                presentNextOpenedGPXImportIfPossible()
            }
        }
        .alert(item: $openedGPXResult) { result in
            Alert(
                title: Text(result.title),
                message: Text(result.message),
                dismissButton: .default(Text("好"))
            )
        }
        .productIntroduction(isPresented: $isShowingProductIntroduction) {
            hasCompletedProductIntroduction = true
        }
    }

    #if DEBUG
    private func applyUITestSectionOverrideIfPresent() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flagIndex = arguments.firstIndex(
            of: "-ShutterMapUITestSection"
        ),
        arguments.indices.contains(flagIndex + 1),
        let section = AppSection(rawValue: arguments[flagIndex + 1]) else {
            return
        }
        selectedSectionRawValue = section.rawValue
    }
    #endif

    private func presentAccessPromptIfNeeded(ready: Bool) {
        guard isPurchaseOfferPresenterAvailable else { return }
        if isShowingTrialExpirationNotice || openedGPXCoordinateImport.isChoosing
            || isImportingOpenedGPX || openedGPXResult != nil {
            return
        }

        if TrialExpirationNoticePolicy.shouldPresent(
            accessState: purchase.accessState,
            isAccessResolved: purchase.isAccessResolved,
            hasCompletedIntroduction: hasCompletedProductIntroduction,
            hasAcknowledged: hasAcknowledgedTrialExpirationNotice,
            isIntroductionPresented: isShowingProductIntroduction,
            isPurchaseOfferPresented: purchase.isShowingOffer
        ) {
            isShowingTrialExpirationNotice = true
            return
        }

        presentInitialOfferIfNeeded(ready: ready)
    }

    private func presentInitialOfferIfNeeded(ready: Bool) {
        guard InitialPurchaseOfferPolicy.shouldPresent(
            accessState: purchase.accessState,
            isReady: ready,
            isAccessResolved: purchase.isAccessResolved,
            hasCompletedIntroduction: hasCompletedProductIntroduction,
            hasPresentedOffer: hasPresentedInitialPurchaseOffer,
            isAnotherPromptPresented: isShowingTrialExpirationNotice || purchase.isShowingOffer
        ) else { return }
        hasPresentedInitialPurchaseOffer = true
        presentMainWindowOffer()
    }

    private var productIntroductionProcessArguments: [String] {
        #if DEBUG
        ProcessInfo.processInfo.arguments
        #else
        []
        #endif
    }

    private func presentProductIntroductionIfNeeded() {
        guard ProductIntroductionPolicy.shouldPresentAutomatically(
            hasCompleted: hasCompletedProductIntroduction,
            processArguments: productIntroductionProcessArguments
        ) else { return }
        isShowingProductIntroduction = true
    }

    private func openGPX(_ url: URL) {
        guard url.pathExtension.lowercased() == "gpx" else {
            openedGPXResult = OpenedGPXResult(
                title: L10n.text("无法打开文件"),
                message: L10n.text("ShutterMap 只能从这里打开 GPX 文件。")
            )
            return
        }

        // Retain each document's access immediately. Repeated delivery of the
        // same URL while it is pending must not replace its source selection.
        let identity = url.standardizedFileURL
        guard openedGPXImportURL?.standardizedFileURL != identity,
              !queuedOpenedGPXRequests.contains(where: {
                  $0.url.standardizedFileURL == identity
              }) else { return }
        queuedOpenedGPXRequests.append(GPXCoordinateImportRequest(url: url))
        presentNextOpenedGPXImportIfPossible()
    }

    private func presentNextOpenedGPXImportIfPossible() {
        guard !queuedOpenedGPXRequests.isEmpty,
              !openedGPXCoordinateImport.isChoosing,
              !isImportingOpenedGPX,
              openedGPXResult == nil,
              !store.isLoadingHistory,
              !purchase.isShowingOffer,
              !isOpeningPurchaseOffer,
              !isShowingProductIntroduction,
              !isShowingTrialExpirationNotice,
              !ProductIntroductionPolicy.shouldPresentAutomatically(
                  hasCompleted: hasCompletedProductIntroduction,
                  processArguments: productIntroductionProcessArguments
              ) else { return }
        let request = queuedOpenedGPXRequests.removeFirst()
        openedGPXImportURL = request.url
        selectedSectionRawValue = AppSection.tracks.rawValue
        openedGPXCoordinateImport.present(request)
    }

    private func importOpenedGPX(
        _ request: GPXCoordinateImportRequest,
        coordinateSystem: CoordinateReferenceSystem
    ) {
        isImportingOpenedGPX = true
        let url = request.url
        let importContext = store.pointImportContext
        Task {
            defer {
                withExtendedLifetime(request) {}
                isImportingOpenedGPX = false
                openedGPXImportURL = nil
            }
            do {
                let points = try await Task.detached(priority: .userInitiated) {
                    try GPXImporter.points(from: url, coordinateSystem: coordinateSystem)
                }.value
                let importedPoints = try store.importNewPoints(points, context: importContext)
                let importedCount = importedPoints.count
                if !importedPoints.isEmpty {
                    cloud.noteLocalMutation(importedPoints)
                    _ = dailyGPX.noteLocationMutations(
                        importedPoints,
                        exportImmediately: true
                    )
                }
                openedGPXResult = OpenedGPXResult(
                    title: importedCount > 0
                        ? L10n.text("GPX 已导入")
                        : L10n.text("没有新的地点"),
                    message: importedCount > 0
                        ? L10n.format(
                            "已导入 %lld 个地点。现在可以在轨迹中查看，也可以在设置中按日、周、月或单个文件重新整理 GPX。",
                            Int64(importedCount)
                        )
                        : L10n.text("这个文件中的地点已经存在，或没有可导入的新地点。")
                )
            } catch {
                openedGPXResult = OpenedGPXResult(
                    title: L10n.text("无法打开 GPX"),
                    message: error.localizedDescription
                )
            }
        }
    }

    #if os(iOS)
    // Keep a single native phone tab container across standard iPhone and both
    // iPhone Duo displays without blocking initial launch or overriding system
    // vertical bar placement.
    private var phoneTabs: some View {
        TabView(selection: selectedSection) {
            ForEach(AppSection.availableSections) { section in
                Tab(section.title, systemImage: section.systemImage, value: section) {
                    phoneDestination(for: section)
                        .environment(\.workspaceReservesSyncButton, deviceHasHinge && section == .tracks)
                        .environment(\.workspaceSyncButtonIsActive,
                                     deviceHasHinge && selectedSection.wrappedValue == .tracks && section == .tracks)
                }
            }
        }
        .tabViewStyle(.tabBarOnly)
        .environment(\.selectedGPXExportTrack, $selectedGPXExportTrackID)
        .environment(\.isDuoWorkspace, deviceHasHinge)
        .environment(\.duoUsesSingleScreen, duoUsesSingleScreen)
    }

    @ViewBuilder
    private func phoneDestination(for section: AppSection) -> some View {
        switch section {
        case .today:
            DashboardView(
                presentation: deviceHasHinge ? .workspace : .standalone,
                showsWorkspaceTrack: deviceHasHinge
            )
        case .tracks:
            TracksView()
        case .photos:
            PhotoTaggerView(
                presentation: deviceHasHinge ? .workspace : .standalone,
                isSectionActive: selectedSection.wrappedValue == .photos
            )
        case .settings:
            SettingsView(presentation: deviceHasHinge ? .workspace : .standalone)
        }
    }
    #endif
}

enum IPadWorkspaceLayout {
    static let pageHorizontalInset: CGFloat = 16
    static let pageTopInset: CGFloat = 0
    static let pageBottomInset: CGFloat = 16
    static let columnSpacing: CGFloat = 16
    static let minimumSideBySideContentWidth: CGFloat = 700
    static let navigationHorizontalInset: CGFloat = 16
    static let maximumNavigationWidth: CGFloat = 420

    static func navigationWidth(for availableWidth: CGFloat) -> CGFloat {
        min(maximumNavigationWidth, max(0, availableWidth - navigationHorizontalInset * 2))
    }

    static func usesStackedContent(
        for width: CGFloat,
        usesAccessibilityLayout: Bool = false
    ) -> Bool {
        usesAccessibilityLayout || width < minimumSideBySideContentWidth
    }
}

enum IPadWorkspaceVisibilityPolicy {
    static func isActive(
        _ section: AppSection,
        selectedSection: AppSection
    ) -> Bool {
        section == selectedSection
    }
}

#if os(iOS)
struct DuoWorkspaceBottomAlignment: ViewModifier {
    var isEnabled = true

    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            content.modifier(DuoWorkspaceRailBottomAlignment(isEnabled: isEnabled))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if compiler(>=6.4)
@available(iOS 27.1, *)
private struct DuoWorkspaceRailBottomAlignment: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    @Environment(\.duoUsesSingleScreen) private var duoUsesSingleScreen
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let usesNavigationRail = isEnabled && !duoUsesSingleScreen && toolbarVerticalEdge != nil
        // Pages already keep a 16-point bottom gutter. With a vertical rail,
        // extend through the home-indicator container inset and add 8 points
        // so the cards share the system rail's 24-point bottom margin.
        content
            .padding(.bottom, usesNavigationRail ? 8 : 0)
            .ignoresSafeArea(.container, edges: usesNavigationRail ? .bottom : [])
    }
}
#endif

private struct SelectedGPXExportTrackKey: EnvironmentKey {
    static let defaultValue: Binding<DayTrack.ID?>? = nil
}

extension EnvironmentValues {
    var selectedGPXExportTrack: Binding<DayTrack.ID?>? {
        get { self[SelectedGPXExportTrackKey.self] }
        set { self[SelectedGPXExportTrackKey.self] = newValue }
    }
}

struct IPadWorkspaceView: View {
    @Binding var selectedSection: AppSection
    @State private var selectedGPXExportTrackID: DayTrack.ID?

    init(selectedSection source: Binding<AppSection>) {
        let selection = Binding<AppSection>(
            get: { source.wrappedValue == .today ? .tracks : source.wrappedValue },
            set: { source.wrappedValue = $0 }
        )
        _selectedSection = selection
    }

    var body: some View {
        TabView(selection: $selectedSection) {
            ForEach(AppSection.librarySections) { section in
                Tab(section.title, systemImage: section.systemImage, value: section) {
                    workspaceDestination(for: section)
                        .environment(\.workspaceReservesSyncButton, section == .tracks)
                        .environment(
                            \.workspaceSyncButtonIsActive,
                            IPadWorkspaceVisibilityPolicy.isActive(
                                section,
                                selectedSection: selectedSection
                            ) && section == .tracks
                        )
                }
            }
        }
        .tabViewStyle(.tabBarOnly)
        .environment(\.selectedGPXExportTrack, $selectedGPXExportTrackID)
        .background(ShutterMapDesign.workspaceCanvasBackground)
        .onChange(of: selectedSection) { _, _ in
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil,
                from: nil,
                for: nil
            )
        }
    }

    @ViewBuilder
    private func workspaceDestination(for section: AppSection) -> some View {
        switch section {
        case .today, .tracks:
            TracksView(presentation: .workspace)
        case .photos:
            PhotoTaggerView(presentation: .workspace, isSectionActive: selectedSection == .photos)
        case .settings:
            SettingsView(presentation: .workspace)
        }
    }
}

#endif

#if os(macOS)
enum MacWorkspaceLayout {
    // Match the unified native toolbar so pane headings and window controls
    // share a center line, with room above and below the 36-point actions.
    static let headerHeight: CGFloat = 52
    static let contentInset: CGFloat = 12
    static let headerHorizontalInset = contentInset
    static let contentInsets = EdgeInsets(
        top: 0, leading: contentInset, bottom: contentInset, trailing: contentInset
    )
    static let minimumSidebarWidth: CGFloat = 280
    static let idealSidebarWidth: CGFloat = 320
    static let maximumSidebarWidth: CGFloat = 380
    static let sidebarResizeHitWidth: CGFloat = 24
    static let minimumMapWidth: CGFloat = 400
    static let photoPaneWidth: CGFloat = 440
    static let minimumDetailWidth = minimumMapWidth + photoPaneWidth
    static let idealDetailWidth: CGFloat = 1_260
    static let minimumWindowWidth = minimumSidebarWidth + minimumDetailWidth

    static func sidebarWidth(preferred: Double, available: CGFloat) -> CGFloat {
        let preferred = preferred.isFinite ? CGFloat(preferred) : idealSidebarWidth
        let upper = min(maximumSidebarWidth, max(minimumSidebarWidth,
            available - minimumDetailWidth))
        return min(max(preferred, minimumSidebarWidth), upper)
    }
}

private struct MacWorkspacePaneBoundsKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }

    static func reduce(
        value: inout [String: Anchor<CGRect>],
        nextValue: () -> [String: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

struct MacWorkspaceActionMetrics: Equatable {
    let diameter: CGFloat = 36
    let spacing: CGFloat = 0
}

/// Track the pointer in window coordinates, independent of the moving divider.
struct MacSidebarResizeHandle: NSViewRepresentable {
    let width: CGFloat
    let available: CGFloat
    let isEnabled: Bool
    let onResize: (CGFloat, Bool) -> Void

    func makeNSView(context: Context) -> ResizeView { ResizeView() }

    func updateNSView(_ view: ResizeView, context: Context) {
        view.sidebarWidth = width
        view.availableWidth = available
        view.isEnabled = isEnabled
        view.onResize = onResize
        view.setAccessibilityValue(NSNumber(value: Double(width)))
    }

    static func dismantleNSView(_ view: ResizeView, coordinator: ()) {
        view.onResize = nil
        view.cancelDrag()
    }

    final class ResizeView: NSView {
        var sidebarWidth: CGFloat = MacWorkspaceLayout.idealSidebarWidth
        var availableWidth: CGFloat = MacWorkspaceLayout.minimumWindowWidth
        var onResize: ((CGFloat, Bool) -> Void)?
        var isEnabled = true {
            didSet {
                guard isEnabled != oldValue else { return }
                if !isEnabled { cancelDrag() }
                setAccessibilityElement(isEnabled)
                window?.invalidateCursorRects(for: self)
            }
        }
        private var dragStart: (x: CGFloat, width: CGFloat)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setAccessibilityElement(true)
            setAccessibilityRole(.splitter)
            setAccessibilityLabel(L10n.text("调整边栏宽度"))
            setAccessibilityIdentifier("workspace.resize-sidebar")
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            super.resetCursorRects()
            if isEnabled { addCursorRect(bounds, cursor: .resizeLeftRight) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            isEnabled ? super.hitTest(point) : nil
        }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            dragStart = (event.locationInWindow.x, sidebarWidth)
            onResize?(sidebarWidth, false)
        }

        override func mouseDragged(with event: NSEvent) {
            guard isEnabled, let dragStart else { return }
            updateWidth(dragStart.width + event.locationInWindow.x - dragStart.x, committed: false)
        }

        override func mouseUp(with event: NSEvent) {
            guard isEnabled, let dragStart else { return }
            self.dragStart = nil
            updateWidth(dragStart.width + event.locationInWindow.x - dragStart.x, committed: true)
        }

        func cancelDrag() { dragStart = nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { cancelDrag() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func accessibilityPerformIncrement() -> Bool {
            guard isEnabled else { return false }
            updateWidth(sidebarWidth + 20, committed: true)
            return true
        }

        override func accessibilityPerformDecrement() -> Bool {
            guard isEnabled else { return false }
            updateWidth(sidebarWidth - 20, committed: true)
            return true
        }

        private func updateWidth(_ proposed: CGFloat, committed: Bool) {
            let width = MacWorkspaceLayout.sidebarWidth(
                preferred: Double(proposed), available: availableWidth
            )
            guard committed || width != sidebarWidth else { return }
            sidebarWidth = width
            setAccessibilityValue(NSNumber(value: Double(width)))
            onResize?(width, committed)
        }
    }
}

/// Match the native toolbar's outer margin to the pane headings.
private struct MacWorkspaceToolbarInsetReader: NSViewRepresentable {
    let onMeasure: (CGFloat) -> Void

    func makeNSView(context: Context) -> InsetView {
        InsetView()
    }

    func updateNSView(_ view: InsetView, context: Context) {
        view.onMeasure = onMeasure
        view.scheduleMeasurement()
    }

    final class InsetView: NSView {
        var onMeasure: ((CGFloat) -> Void)?
        private var measurementScheduled = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleMeasurement()
        }

        override func layout() {
            super.layout()
            scheduleMeasurement()
        }

        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            scheduleMeasurement()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleMeasurement()
        }

        func scheduleMeasurement() {
            guard !measurementScheduled else { return }
            measurementScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.measurementScheduled = false
                guard let window = self.window, self.bounds.width > 0,
                      let contentView = window.contentView else { return }
                let actionFrame = self.convert(self.bounds, to: nil)
                let contentFrame = contentView.convert(contentView.bounds, to: nil)
                let inset = contentFrame.maxX - actionFrame.maxX
                guard inset.isFinite, inset >= 0 else { return }
                self.onMeasure?(inset)
            }
        }
    }
}

@MainActor
final class MacWorkspaceSyncCommandBridge: ObservableObject {
    @Published private(set) var isRefreshing = false
    @Published private(set) var hasAction = false
    private(set) var performAction: (() -> Void)?

    func update(isRefreshing: Bool, performAction: @escaping () -> Void) {
        self.performAction = performAction
        if self.isRefreshing != isRefreshing {
            self.isRefreshing = isRefreshing
        }
        if !self.hasAction {
            self.hasAction = true
        }
    }

    func clear() {
        performAction = nil
        if isRefreshing { isRefreshing = false }
        if hasAction { hasAction = false }
    }
}

struct MacWorkspaceView: View {
    @EnvironmentObject private var store: TrackStore
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var cloud: CloudSyncService
    @EnvironmentObject private var metadataCloud: MetadataCloudSyncService

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SceneStorage("macTrackSidebarVisible") private var isTrackSidebarVisible = true
    @SceneStorage("macTrackSidebarWidth") private var preferredSidebarWidth = 320.0
    @State private var liveSidebarWidth: CGFloat?
    @StateObject private var syncCommandBridge = MacWorkspaceSyncCommandBridge()
    private let workspaceActionMetrics = MacWorkspaceActionMetrics()
    @State private var workspaceActionsTrailingPadding: CGFloat = 0
    @State private var selectedTrackID: DayTrack.ID?
    @State private var document = GPXDocument(points: [], name: L10n.text("轨迹"))
    @State private var defaultFilename = L10n.text("轨迹")
    @State private var exporting = false
    @State private var exportMessage: String?
    @State private var visibleCalendarMonth = TrackCalendarData.startOfMonth(containing: Date())
    @State private var monthContext: TrackMonthContext = .empty
    @State private var handledTrackTimeZoneChangeGeneration: UInt64 = 0
    @State private var skipsNextSelectedMonthUpdate = false
    private let calendar = Calendar.autoupdatingCurrent

    private var selectedTrack: DayTrack? {
        guard let selectedTrackID else { return nil }
        return monthContext.tracksByID[selectedTrackID]
    }

    private var visibleMonthTracks: [DayTrack] {
        monthContext.visibleMonthTracks
    }

    private var tracksByID: [DayTrack.ID: DayTrack] {
        monthContext.tracksByID
    }

    private var availableMonths: [Date] {
        monthContext.availableMonths
    }

    var body: some View {
        GeometryReader { geometry in
            let width = MacWorkspaceLayout.sidebarWidth(
                preferred: liveSidebarWidth.map(Double.init) ?? preferredSidebarWidth,
                available: geometry.size.width
            )
            HStack(spacing: 0) {
                // Keep the calendar/list alive and at their expanded width.
                // Animate only the clipping viewport, avoiding text reflow and
                // list recreation on every expand/collapse.
                trackSidebar
                    .frame(width: width)
                    .frame(width: isTrackSidebarVisible ? width : 0, alignment: .leading)
                    .clipped()
                    .allowsHitTesting(isTrackSidebarVisible)
                    .accessibilityHidden(!isTrackSidebarVisible)
                    .zIndex(1)
                    .ignoresSafeArea(.container, edges: .top)

                HStack(spacing: 0) {
                    mapPane
                        .frame(
                            minWidth: MacWorkspaceLayout.minimumMapWidth,
                            maxWidth: .infinity,
                            maxHeight: .infinity
                        )
                        .ignoresSafeArea(.container, edges: .top)

                    PhotoTaggerView(
                        presentation: .workspace,
                        workspaceTrackExportButton: AnyView(workspaceExportButton)
                    )
                        .frame(width: MacWorkspaceLayout.photoPaneWidth)
                        .frame(maxHeight: .infinity)
                        .ignoresSafeArea(.container, edges: .top)
                }
                .frame(
                    minWidth: MacWorkspaceLayout.minimumDetailWidth,
                    idealWidth: MacWorkspaceLayout.idealDetailWidth,
                    maxWidth: .infinity
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlayPreferenceValue(MacWorkspacePaneBoundsKey.self) { bounds in
            GeometryReader { geometry in
                if let sidebar = bounds["sidebar"], let map = bounds["map"] {
                    // Match any measured pane gap to the canvas. The resize
                    // handle remains interactive beneath this non-hit-testing paint.
                    let leftEdge = geometry[sidebar].maxX
                    let rightEdge = geometry[map].minX
                    // The panes extend into the title bar; cover that part of
                    // the divider too, using the same measured bounds.
                    let topEdge = min(geometry[sidebar].minY, geometry[map].minY)
                    let bottomEdge = max(geometry[sidebar].maxY, geometry[map].maxY)
                    ShutterMapDesign.workspaceBackground
                        .frame(
                            width: max(0, rightEdge - leftEdge),
                            height: max(0, bottomEdge - topEdge)
                        )
                        .offset(x: leftEdge, y: topEdge)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)

                    // Keep the whole hit area inside the workspace rather than
                    // clipping half of it at the sidebar's trailing edge.
                    let resizeTop = max(0, geometry[sidebar].minY + MacWorkspaceLayout.headerHeight)
                    let resizeHeight = max(0, geometry[sidebar].maxY - resizeTop)
                    let width = MacWorkspaceLayout.sidebarWidth(
                        preferred: liveSidebarWidth.map(Double.init) ?? preferredSidebarWidth,
                        available: geometry.size.width
                    )
                    sidebarResizeHandle(width: width, available: geometry.size.width)
                        .frame(width: MacWorkspaceLayout.sidebarResizeHitWidth, height: resizeHeight)
                        .position(x: leftEdge, y: resizeTop + resizeHeight / 2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // All three panes share the same top edge; their headers stay fixed.
        .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea())
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            if #available(macOS 26.0, *) {
                nativeWindowToolbar.sharedBackgroundVisibility(.hidden)
                workspaceActionsToolbar.sharedBackgroundVisibility(.hidden)
            } else {
                nativeWindowToolbar
                workspaceActionsToolbar
            }
        }
        .frame(
            minWidth: MacWorkspaceLayout.minimumWindowWidth,
            minHeight: 680
        )
        .fileExporter(
            isPresented: $exporting,
            document: document,
            contentType: .gpx,
            defaultFilename: defaultFilename
        ) { result in
            exportMessage = GPXExportFeedback.failureMessage(for: result)
        }
        .alert("GPX 导出失败", isPresented: Binding(
            get: { exportMessage != nil },
            set: { if !$0 { exportMessage = nil } }
        )) {
            Button("好") { exportMessage = nil }
        } message: {
            Text(exportMessage ?? "")
        }
        .onAppear {
            store.refreshTrackIndexForCurrentTimeZone()
            applyTrackTimeZoneChangeIfNeeded(store.trackTimeZoneChange)
            rebuildMonthContext(revision: store.changeRevision)
            reconcileSelection()
        }
        .onChange(of: store.trackTimeZoneChange) { _, change in
            applyTrackTimeZoneChangeIfNeeded(change)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSLocale.currentLocaleDidChangeNotification
            )
        ) { _ in
            rebuildMonthContext(revision: store.changeRevision)
        }
        .onChange(of: store.changeRevision) { _, revision in
            rebuildMonthContext(revision: revision)
            reconcileSelection()
        }
        .onChange(of: selectedTrackID) { _, day in
            if skipsNextSelectedMonthUpdate {
                skipsNextSelectedMonthUpdate = false
                return
            }
            if let day {
                visibleCalendarMonth = TrackCalendarData.startOfMonth(containing: day)
            }
        }
        .onChange(of: visibleCalendarMonth) { _, _ in
            rebuildMonthContext(revision: store.changeRevision)
        }
        .focusedSceneValue(\.macWorkspaceCommands, macWorkspaceCommandActions)
    }

    private var macWorkspaceCommandActions: MacWorkspaceCommandActions {
        let syncState = WorkspaceSyncToolbarState.resolve(
            usesICloud: settings.locationStorageMode.usesICloud,
            isRefreshing: syncCommandBridge.isRefreshing,
            locationStatus: cloud.status,
            metadataStatus: metadataCloud.status,
            locationHasActiveSync: cloud.hasActiveSync,
            metadataHasActiveSync: metadataCloud.hasActiveSync,
            locationRetryWaitMessage: cloud.userInitiatedRetryWaitMessage,
            metadataRetryWaitMessage: metadataCloud.userInitiatedRetryWaitMessage
        )
        let syncTitle = WorkspaceSyncToolbarState.buttonTitle(
            for: syncState,
            idleTitle: L10n.text("同步 iCloud")
        )
        return MacWorkspaceCommandActions(
            isTrackSidebarVisible: isTrackSidebarVisible,
            toggleSidebar: toggleTrackSidebar,
            canExportTrack: selectedTrack != nil && !store.isLoadingHistory,
            exportTrack: exportSelectedTrack,
            canSyncICloud: syncState.isEnabled && syncCommandBridge.hasAction,
            syncButtonTitle: syncTitle,
            triggerSync: { syncCommandBridge.performAction?() }
        )
    }

    private func toggleTrackSidebar() {
        liveSidebarWidth = nil
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25, extraBounce: 0)) {
            isTrackSidebarVisible.toggle()
        }
    }

    private var nativeWindowToolbar: some ToolbarContent {
        // Reserve the center so primary actions stay on the trailing edge.
        // A nonzero size avoids AppKit's ambiguous-size layout warning.
        ToolbarItem(placement: .principal) {
            Color.clear
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ToolbarContentBuilder
    private var workspaceActionsToolbar: some ToolbarContent {
        // Keep interactive controls in AppKit's toolbar rather than underneath
        // its title-bar region in the full-size content view. Settings remains
        // in the App menu (Command-Comma) per macOS HIG.
        ToolbarItem(placement: .primaryAction) {
            WorkspaceSyncButton(
                hitAreaSize: workspaceActionMetrics.diameter,
                syncBridge: syncCommandBridge
            )
            .buttonStyle(.borderless)
            .padding(.trailing, workspaceActionsTrailingPadding)
            .background(MacWorkspaceToolbarInsetReader { inset in
                let padding = max(0, MacWorkspaceLayout.headerHorizontalInset - inset)
                guard abs(padding - workspaceActionsTrailingPadding) > 0.5 else { return }
                workspaceActionsTrailingPadding = padding
            })
        }
    }

    private var trackSidebar: some View {
        VStack(spacing: 0) {
            ShutterMapWorkspacePaneHeader(
                "轨迹", systemImage: "map", leadingInset: 80,
                accessory: AnyView(sidebarToggle)
            )
            VStack(spacing: ShutterMapDesign.trackSectionSpacing) {
                if !store.isLoadingHistory, !store.dayTracks.isEmpty {
                    trackCalendar
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(TrackSectionCardStyle())
                        .accessibilityIdentifier("tracks.calendar-card")
                }

                ShutterMapWorkspaceCard(
                    contentHorizontalPadding: 0
                ) {
                    trackHistoryPanel
                }
                .containerShape(RoundedRectangle(
                    cornerRadius: ShutterMapDesign.workspaceCardCornerRadius,
                    style: .continuous
                ))
                .accessibilityIdentifier("tracks.history-card")
                .frame(minHeight: 160)
            }
            .padding(MacWorkspaceLayout.contentInsets)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ShutterMapDesign.workspaceBackground)
        .frame(
            minWidth: MacWorkspaceLayout.minimumSidebarWidth,
            idealWidth: MacWorkspaceLayout.idealSidebarWidth,
            maxWidth: MacWorkspaceLayout.maximumSidebarWidth
        )
        .anchorPreference(key: MacWorkspacePaneBoundsKey.self, value: .bounds) {
            ["sidebar": $0]
        }
    }

    private func sidebarResizeHandle(width: CGFloat, available: CGFloat) -> some View {
        MacSidebarResizeHandle(width: width, available: available, isEnabled: isTrackSidebarVisible) {
            newWidth, committed in
            // Resize immediately; persisting every pointer movement and running
            // layout animations makes the divider lag behind the pointer.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if committed {
                    preferredSidebarWidth = Double(newWidth)
                    liveSidebarWidth = nil
                } else if liveSidebarWidth != newWidth {
                    liveSidebarWidth = newWidth
                }
            }
        }
            .allowsHitTesting(isTrackSidebarVisible)
            .accessibilityHidden(!isTrackSidebarVisible)
    }

    private var sidebarToggle: some View {
        Button {
            toggleTrackSidebar()
        } label: {
            Label {
                Text(isTrackSidebarVisible
                    ? L10n.text("隐藏边栏") : L10n.text("显示边栏"))
            } icon: {
                Image(systemName: "sidebar.left")
                    // The closed rectangular outline needs less optical area
                    // than the open sync arrows at the shared 18-point size.
                    .font(.system(size: 17, weight: .regular))
                    .frame(width: ShutterMapDesign.actionIconCanvasSize,
                           height: ShutterMapDesign.actionIconCanvasSize)
            }
            .frame(width: workspaceActionMetrics.diameter,
                   height: workspaceActionMetrics.diameter)
            .modifier(ShutterMapWorkspaceActionGlass(isEnabled: true))
        }
        .font(.system(size: ShutterMapDesign.actionIconSize, weight: .regular))
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .accessibilityIdentifier("workspace.toggle-sidebar")
        .help(isTrackSidebarVisible ? L10n.text("隐藏边栏") : L10n.text("显示边栏"))
    }

    private var workspaceExportButton: some View {
        Button {
            exportSelectedTrack()
        } label: {
            Label("导出 GPX", systemImage: "square.and.arrow.up")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(ShutterMapActionControlStyle(tint: .gray))
        .disabled(selectedTrack == nil || store.isLoadingHistory)
        .help("导出所选日期的 GPX")
        .accessibilityLabel(Text("导出 GPX"))
        .accessibilityIdentifier("workspace.export-track")
    }

    private var trackHistoryPanel: some View {
        VStack(spacing: 0) {
            if store.isLoadingHistory {
                sidebarHistoryLoadingState
            } else if store.dayTracks.isEmpty {
                sidebarEmptyState
            } else {
                List(selection: $selectedTrackID) {
                    if visibleMonthTracks.isEmpty {
                        Text("本月没有轨迹")
                            .foregroundStyle(.secondary)
                            .listRowSeparator(.hidden)
                    } else {
                        ForEach(visibleMonthTracks) { track in
                            TrackDayRowContent(track: track)
                            .foregroundStyle(selectedTrackID == track.id
                                ? Color.accentColor : Color.primary)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(
                                top: 4, leading: ShutterMapDesign.formContentInset,
                                bottom: 4, trailing: ShutterMapDesign.formContentInset
                            ))
                            .listRowBackground(
                                TrackDayRowHighlight(isHighlighted: selectedTrackID == track.id)
                            )
                            .tag(track.id)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier(
                                "tracks.workspace-day-row-\(Int(track.day.timeIntervalSince1970))"
                            )
                        }
                    }
                }
                .id(visibleCalendarMonth)
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .contentMargins(.vertical, 8, for: .scrollContent)
                .background(MacTrackHistorySelectionStyle())
                .background(.clear)
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var trackCalendar: some View {
        TrackCalendarView(
            tracksByDay: tracksByID,
            availableMonths: availableMonths,
            weekdaySymbols: monthContext.weekdaySymbols,
            monthGridDates: monthContext.monthGridDates,
            selectedDay: $selectedTrackID,
            visibleMonth: $visibleCalendarMonth,
            stabilizesGridHeight: false,
            usesInteractiveMonthTransition: true,
            usesWorkspaceAppearance: true,
            contentInsets: EdgeInsets(
                top: 0,
                leading: 20,
                bottom: 12,
                trailing: 20
            )
        ) { day in
            selectedTrackID = day
        }
    }

    private var mapPane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if !isTrackSidebarVisible { sidebarToggle }
                    Text(selectedTrack?.day.formatted(date: .complete, time: .omitted)
                         ?? L10n.text("轨迹地图"))
                        .font(.headline)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(WindowDragGesture())
                }
                .padding(.horizontal, MacWorkspaceLayout.headerHorizontalInset)
                .padding(.leading, isTrackSidebarVisible ? 0 : 80)
                .frame(height: MacWorkspaceLayout.headerHeight)
            }
            .background(ShutterMapDesign.workspaceBackground)
            .accessibilityIdentifier("workspace.map-header")
            // Keep one flexible canvas below the fixed header. Empty and
            // loading views can have an intrinsic height; without this wrapper
            // the whole column (including its header) can float mid-window.
            ZStack {
                mapContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(TrackSectionCardStyle())
            .padding(MacWorkspaceLayout.contentInsets)
            .accessibilityIdentifier("workspace.map-canvas")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ShutterMapDesign.workspaceBackground)
        .anchorPreference(key: MacWorkspacePaneBoundsKey.self, value: .bounds) {
            ["map": $0]
        }
    }

    @ViewBuilder
    private var mapContent: some View {
        if store.isLoadingHistory {
            historyLoadingState
        } else if let selectedTrack {
            DayTrackMapView(track: selectedTrack)
            .id(selectedTrack.id)
        } else {
            mapEmptyState
        }
    }

    @ViewBuilder
    private var sidebarEmptyState: some View {
        Spacer()
        if let error = store.persistenceError {
            TrackHistoryStorageErrorView(message: error)
        } else {
            VStack(spacing: 10) {
                Image(systemName: cloud.status == .syncing ? "icloud.and.arrow.down" : "calendar")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text(
                    cloud.status == .syncing
                        ? L10n.text("正在读取 iCloud")
                        : L10n.text("暂无轨迹")
                )
                    .font(.headline)
                Text("iPhone 记录的地点同步后会自动显示")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(20)
        }
        Spacer()
    }

    private var sidebarHistoryLoadingState: some View {
        VStack(spacing: 10) {
            Spacer()
            ProgressView()
            Text("正在载入地点…")
                .font(.headline)
            Text("载入完成后会显示轨迹和可用地点。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(20)
        .accessibilityElement(children: .combine)
    }

    private var historyLoadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在载入地点…")
                .font(.headline)
            Text("载入完成后会显示轨迹和可用地点。")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var mapEmptyState: some View {
        if let error = store.persistenceError {
            TrackHistoryStorageErrorView(message: error)
        } else {
            switch cloud.status {
            case .syncing:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在读取 iCloud 轨迹")
                        .font(.headline)
                    Text("同步完成后会自动显示最新日期。")
                        .foregroundStyle(.secondary)
                }
            case .idle, .success:
                ContentUnavailableView(
                    "还没有轨迹",
                    systemImage: "map",
                    description: Text("iPhone 记录的地点会通过 iCloud 显示在这里。")
                )
            case .unavailable(let message):
                ContentUnavailableView(
                    "无法读取 iCloud",
                    systemImage: "icloud.slash",
                    description: Text(message)
                )
            case .disabled:
                ContentUnavailableView(
                    "还没有本机轨迹",
                    systemImage: "externaldrive",
                    description: Text("导入 GPX 后会显示在这里。")
                )
            }
        }
    }

    private func rebuildMonthContext(revision: UInt64) {
        let currentCalendarSignature = TrackCalendarSignature(
            calendar: calendar
        )
        let normalizedMonth = TrackCalendarData.startOfMonth(
            containing: visibleCalendarMonth,
            calendar: calendar
        )
        guard
            normalizedMonth != monthContext.visibleMonth
            || revision != monthContext.revision
            || currentCalendarSignature != monthContext.calendarSignature
        else { return }

        monthContext = TrackMonthContext.build(
            from: store.dayTracks,
            visibleMonth: normalizedMonth,
            revision: revision,
            calendar: calendar
        )
    }

    private func reconcileSelection() {
        let reconciled = TrackSelectionPolicy.reconciledSelection(
            current: selectedTrackID,
            trackIDs: monthContext.trackIDs
        )
        let selectionChanged = reconciled != selectedTrackID
        selectedTrackID = reconciled
        if selectionChanged, let reconciled {
            visibleCalendarMonth = TrackCalendarData.startOfMonth(containing: reconciled)
        }
    }

    private func applyTrackTimeZoneChangeIfNeeded(
        _ change: TrackStore.TrackTimeZoneChange?
    ) {
        guard let change,
              change.generation > handledTrackTimeZoneChangeGeneration else {
            return
        }
        handledTrackTimeZoneChangeGeneration = change.generation
        guard let previousTimeZone = TimeZone(
            identifier: change.previousIdentifier
        ), let currentTimeZone = TimeZone(
            identifier: change.currentIdentifier
        ) else {
            rebuildMonthContext(revision: store.changeRevision)
            reconcileSelection()
            return
        }

        let previousContext = monthContext
        guard previousContext.revision != UInt64.max else {
            rebuildMonthContext(revision: store.changeRevision)
            reconcileSelection()
            return
        }
        let previousSelection = selectedTrackID
        let previousSelectedTrack = previousSelection.flatMap {
            previousContext.tracksByID[$0]
        }
        var currentCalendar = calendar
        currentCalendar.timeZone = currentTimeZone
        let rebasedVisibleDay = TrackSelectionPolicy.rebasedCalendarDay(
            visibleCalendarMonth,
            from: previousTimeZone,
            to: currentTimeZone,
            calendar: calendar
        ) ?? visibleCalendarMonth
        let rebasedVisibleMonth = TrackCalendarData.startOfMonth(
            containing: rebasedVisibleDay,
            calendar: currentCalendar
        )
        let rebuiltContext = TrackMonthContext.build(
            from: store.dayTracks,
            visibleMonth: rebasedVisibleMonth,
            revision: store.changeRevision,
            calendar: currentCalendar
        )
        let reconciledSelection = TrackSelectionPolicy
            .reconciledSelectionAfterTimeZoneChange(
                current: previousSelection,
                previousTrack: previousSelectedTrack,
                trackIDs: rebuiltContext.trackIDs,
                previousTimeZone: previousTimeZone,
                currentTimeZone: currentTimeZone,
                calendar: calendar
            )

        monthContext = rebuiltContext
        if reconciledSelection != previousSelection {
            skipsNextSelectedMonthUpdate = true
        }
        selectedTrackID = reconciledSelection
        visibleCalendarMonth = rebasedVisibleMonth
    }

    private func exportSelectedTrack() {
        guard let selectedTrack else { return }
        let name = "ShutterMap-" + selectedTrack.day.formatted(.dateTime.year().month().day())
        defaultFilename = name
        document = GPXDocument(
            points: selectedTrack.chronologicalPoints,
            name: name
        )
        exporting = true
    }

}
#endif

@MainActor
struct WorkspaceSyncToolbarState: Equatable {
    let isEnabled: Bool
    let showsProgress: Bool
    let canStop: Bool
    let failureMessage: String?
    let retryWaitMessage: String?
    let accessibilityValue: String

    static func resolve(
        usesICloud: Bool,
        isRefreshing: Bool,
        locationStatus: CloudSyncService.Status,
        metadataStatus: MetadataCloudSyncService.Status,
        locationHasActiveSync: Bool,
        metadataHasActiveSync: Bool,
        locationRetryWaitMessage: String?,
        metadataRetryWaitMessage: String?
    ) -> Self {
        guard usesICloud else {
            return Self(
                isEnabled: false, showsProgress: false, canStop: false,
                failureMessage: nil, retryWaitMessage: nil,
                accessibilityValue: L10n.text("仅本机时不同步")
            )
        }
        let showsProgress = isRefreshing || locationStatus == .syncing
            || metadataStatus == .syncing
        var failures: [String] = []
        if case .unavailable(let message) = metadataStatus {
            failures.append(message)
        }
        if case .unavailable(let message) = locationStatus,
           !failures.contains(message) {
            failures.append(message)
        }
        let failureMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
        let retryWaitMessage = locationRetryWaitMessage ?? metadataRetryWaitMessage
        var statusDetails = failures
        if let retryWaitMessage, !statusDetails.contains(retryWaitMessage) {
            statusDetails.append(retryWaitMessage)
        }
        let detailMessage = statusDetails.isEmpty ? nil : statusDetails.joined(separator: "\n")
        let accessibilityValue: String
        if showsProgress {
            accessibilityValue = L10n.text("正在同步…")
                + (detailMessage.map { "\n" + $0 } ?? "")
        } else if let detailMessage {
            accessibilityValue = detailMessage
        } else if case .success = locationStatus, case .success = metadataStatus {
            accessibilityValue = L10n.text("已同步")
        } else {
            accessibilityValue = L10n.text("立即同步")
        }
        return Self(
            isEnabled: true, showsProgress: showsProgress,
            canStop: isRefreshing || locationHasActiveSync || metadataHasActiveSync,
            failureMessage: failureMessage,
            retryWaitMessage: retryWaitMessage,
            accessibilityValue: accessibilityValue
        )
    }

    static func buttonTitle(
        for state: WorkspaceSyncToolbarState,
        idleTitle: String = L10n.text("立即同步")
    ) -> String {
        guard state.isEnabled else {
            return L10n.text("同步 iCloud")
        }
        if state.canStop {
            return L10n.text("暂停本次同步")
        }
        if state.retryWaitMessage != nil {
            return L10n.text("查看重试时间")
        }
        if state.showsProgress {
            return L10n.text("正在同步…")
        }
        if state.failureMessage != nil {
            return L10n.text("重试同步")
        }
        return idleTitle
    }
}

struct WorkspaceSyncButton: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var cloud: CloudSyncService
    @EnvironmentObject private var metadataCloud: MetadataCloudSyncService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG
    @Environment(\.workspaceSyncReducedMotionOverride) private var reducedMotionOverride
    @Environment(\.workspaceSyncScenePhaseOverride) private var scenePhaseOverride
    #endif
    @State private var cloudActionMessage: String?
    @State private var cloudRefreshSession = SettingsCloudRefreshSessionState()
    @State private var cloudRefreshTask: Task<Void, Never>?
    @State private var cloudRefreshMetadataLease:
        MetadataCloudSyncService.AutomaticRefreshDeferralLease?
    let hitAreaSize: CGFloat
    let usesNavigationBarStyle: Bool
    let usesWorkspaceGlassStyle: Bool
    #if os(macOS)
    let syncBridge: MacWorkspaceSyncCommandBridge?
    #endif

    #if os(macOS)
    init(
        hitAreaSize: CGFloat = 32,
        usesNavigationBarStyle: Bool = false,
        usesWorkspaceGlassStyle: Bool = false,
        syncBridge: MacWorkspaceSyncCommandBridge? = nil
    ) {
        self.hitAreaSize = hitAreaSize
        self.usesNavigationBarStyle = usesNavigationBarStyle
        self.usesWorkspaceGlassStyle = usesWorkspaceGlassStyle
        self.syncBridge = syncBridge
    }
    #else
    init(
        hitAreaSize: CGFloat = 32,
        usesNavigationBarStyle: Bool = false,
        usesWorkspaceGlassStyle: Bool = false
    ) {
        self.hitAreaSize = hitAreaSize
        self.usesNavigationBarStyle = usesNavigationBarStyle
        self.usesWorkspaceGlassStyle = usesWorkspaceGlassStyle
    }
    #endif

    var body: some View {
        Group {
            #if os(macOS)
            Button {
                performCloudToolbarAction()
            } label: {
                Label {
                    Text(cloudToolbarButtonTitle)
                } icon: {
                    WorkspaceSyncMacIcon(
                        symbol: cloudToolbarState.showsProgress || cloudToolbarState.failureMessage == nil
                            ? "arrow.triangle.2.circlepath" : "exclamationmark.circle",
                        isSpinning: cloudToolbarState.showsProgress,
                        reduceMotion: syncAnimationEnvironment.reduceMotion,
                        scenePhase: syncAnimationEnvironment.scenePhase
                    )
                    .accessibilityHidden(true)
                }
                .frame(width: hitAreaSize, height: hitAreaSize)
                .contentShape(Rectangle())
                .modifier(ShutterMapWorkspaceActionGlass(
                    isEnabled: cloudToolbarState.isEnabled,
                    dimsWhenDisabled: false
                ))
            }
            .font(.system(size: ShutterMapDesign.actionIconSize, weight: .regular))
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(!cloudToolbarState.isEnabled)
            .help(cloudToolbarHelp)
            .accessibilityLabel(cloudToolbarButtonTitle)
            .accessibilityValue(cloudToolbarState.accessibilityValue)
            .accessibilityIdentifier("workspace.sync")
            .onAppear {
                syncBridge?.update(
                    isRefreshing: cloudRefreshSession.isRefreshing,
                    performAction: { performCloudToolbarAction() }
                )
            }
            .onChange(of: cloudRefreshSession.isRefreshing) { _, refreshing in
                syncBridge?.update(
                    isRefreshing: refreshing,
                    performAction: { performCloudToolbarAction() }
                )
            }
            .onDisappear {
                syncBridge?.clear()
            }
            #else
            iOSSyncControl
            #endif
        }
        .alert("iCloud 同步", isPresented: Binding(
            get: { cloudActionMessage != nil },
            set: { if !$0 { cloudActionMessage = nil } }
        )) {
            Button("好") { cloudActionMessage = nil }
        } message: {
            Text(cloudActionMessage ?? "")
        }
    }

    #if os(iOS)
    @ViewBuilder
    private var iOSSyncControl: some View {
        let control = WorkspaceSyncTouchButton(
            state: cloudToolbarState,
            title: cloudToolbarButtonTitle,
            help: cloudToolbarHelp,
            reduceMotion: syncAnimationEnvironment.reduceMotion,
            scenePhase: syncAnimationEnvironment.scenePhase,
            usesNavigationBarStyle: usesNavigationBarStyle || usesWorkspaceGlassStyle,
            action: performCloudToolbarAction
        )
        .frame(width: hitAreaSize, height: hitAreaSize)

        if usesWorkspaceGlassStyle {
            control.modifier(ShutterMapWorkspaceActionGlass(isEnabled: cloudToolbarState.isEnabled))
        } else {
            control.contentShape(.interaction, Rectangle())
        }
    }
    #endif

    private var syncAnimationEnvironment: (reduceMotion: Bool, scenePhase: ScenePhase) {
        #if DEBUG
        (reducedMotionOverride ?? reduceMotion, scenePhaseOverride ?? scenePhase)
        #else
        (reduceMotion, scenePhase)
        #endif
    }

    private var cloudToolbarButtonTitle: String {
        WorkspaceSyncToolbarState.buttonTitle(
            for: cloudToolbarState,
            idleTitle: L10n.text("立即同步")
        )
    }

    private var cloudToolbarState: WorkspaceSyncToolbarState {
        WorkspaceSyncToolbarState.resolve(
            usesICloud: settings.locationStorageMode.usesICloud,
            isRefreshing: cloudRefreshSession.isRefreshing,
            locationStatus: cloud.status,
            metadataStatus: metadataCloud.status,
            locationHasActiveSync: cloud.hasActiveSync,
            metadataHasActiveSync: metadataCloud.hasActiveSync,
            locationRetryWaitMessage: cloud.userInitiatedRetryWaitMessage,
            metadataRetryWaitMessage: metadataCloud.userInitiatedRetryWaitMessage
        )
    }

    private var cloudToolbarHelp: String {
        guard cloudToolbarState.isEnabled else {
            return cloudToolbarState.accessibilityValue
        }
        if cloudToolbarState.failureMessage != nil || cloudToolbarState.retryWaitMessage != nil {
            return cloudToolbarState.accessibilityValue + "\n" + cloudToolbarButtonTitle
        }
        return cloudToolbarButtonTitle
    }

    private func performCloudToolbarAction() {
        guard cloudToolbarState.isEnabled else { return }
        if cloudToolbarState.canStop {
            stopCloudToolbarRefresh()
            return
        }
        if let waitMessage = cloudToolbarState.retryWaitMessage {
            cloudActionMessage = waitMessage
            return
        }

        let locationStopGeneration = cloud.userRequestStopGeneration
        let metadataStopGeneration = metadataCloud.userRequestStopGeneration
        let sessionID = cloudRefreshSession.begin()
        let metadataLease = metadataCloud.beginAutomaticRefreshDeferral()
        cloudRefreshMetadataLease = metadataLease
        cloudRefreshTask = Task {
            defer {
                metadataCloud.endAutomaticRefreshDeferral(metadataLease)
                if cloudRefreshSession.finish(sessionID) {
                    cloudRefreshTask = nil
                    cloudRefreshMetadataLease = nil
                }
            }
            guard !Task.isCancelled,
                  cloudRefreshSession.isCurrent(sessionID) else { return }
            settings.refreshICloudSettingsIfNeeded()
            let outcome = await SettingsCloudRefreshSequence.run(
                usesLocationCloud: settings.locationStorageMode.usesICloud,
                canContinue: {
                    cloud.userRequestStopGeneration == locationStopGeneration
                        && metadataCloud.userRequestStopGeneration == metadataStopGeneration
                },
                refreshLocation: { await cloud.refreshNowForUserInteraction() },
                refreshMetadata: {
                    await metadataCloud.refreshResultForUserInteraction(
                        automaticRefreshDeferralLease: metadataLease
                    )
                }
            )
            guard !Task.isCancelled,
                  cloudRefreshSession.isCurrent(sessionID),
                  cloud.userRequestStopGeneration == locationStopGeneration,
                  metadataCloud.userRequestStopGeneration == metadataStopGeneration else { return }
            if let failureMessage = cloudToolbarState.failureMessage {
                cloudActionMessage = failureMessage
                return
            }
            switch outcome.metadataResult {
            case .failed(let message), .timedOut(let message):
                cloudActionMessage = message
            case .succeeded:
                guard outcome.locationSucceeded == false,
                      !cloud.hasActiveSync else { return }
                cloudActionMessage = L10n.text(
                    "未能完成 iCloud 同步，请检查 iCloud 登录与网络后重试。"
                )
            case .continuing:
                break
            }
        }
    }

    private func stopCloudToolbarRefresh() {
        let stoppedTask = cloudRefreshTask
        let stoppedLease = cloudRefreshMetadataLease
        cloudRefreshTask = nil
        cloudRefreshMetadataLease = nil
        cloudRefreshSession.stop()
        stoppedTask?.cancel()
        metadataCloud.stopActiveSyncForUserRequest()
        if cloud.hasActiveSync {
            cloud.stopActiveSyncForUserRequest()
        }
        if let stoppedLease {
            metadataCloud.endAutomaticRefreshDeferral(stoppedLease)
        }
        cloudActionMessage = L10n.text("同步已暂停，将稍后重试")
    }
}

#if DEBUG
// Tests vary these policies without changing the device's accessibility
// settings or app lifecycle; production always uses the system environment.
private struct WorkspaceSyncReducedMotionOverrideKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private struct WorkspaceSyncScenePhaseOverrideKey: EnvironmentKey {
    static let defaultValue: ScenePhase? = nil
}

extension EnvironmentValues {
    var workspaceSyncReducedMotionOverride: Bool? {
        get { self[WorkspaceSyncReducedMotionOverrideKey.self] }
        set { self[WorkspaceSyncReducedMotionOverrideKey.self] = newValue }
    }

    var workspaceSyncScenePhaseOverride: ScenePhase? {
        get { self[WorkspaceSyncScenePhaseOverrideKey.self] }
        set { self[WorkspaceSyncScenePhaseOverrideKey.self] = newValue }
    }
}
#endif

#if os(macOS)
/// Keep the original sync symbol inside the existing SwiftUI button; only its
/// image layer rotates, so the full click target and accessibility stay fixed.
private struct WorkspaceSyncMacIcon: NSViewRepresentable {
    let symbol: String
    let isSpinning: Bool
    let reduceMotion: Bool
    let scenePhase: ScenePhase

    func makeNSView(context: Context) -> IconView { IconView() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IconView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    func updateNSView(_ imageView: IconView, context: Context) {
        imageView.contentTintColor = !context.environment.isEnabled
            ? .disabledControlTextColor
            : context.environment.controlActiveState == .inactive ? .gray : .secondaryLabelColor
        imageView.update(symbol: symbol,
                         rotates: isSpinning && !reduceMotion && scenePhase == .active)
    }

    static func dismantleNSView(_ imageView: IconView, coordinator: ()) {
        imageView.stopRotation()
    }

    final class IconView: NSView {
        private static let rotationKey = "workspace.sync.rotation"
        private static let rotationDuration: CFTimeInterval = 1
        private let imageLayer = CALayer()
        private let imageMask = CALayer()
        private var image: NSImage?
        private var displayedSymbol: String?
        private var rotates = false
        private var renderedScale: CGFloat = 0
        var contentTintColor: NSColor = .secondaryLabelColor {
            didSet { updateTint() }
        }

        init() {
            super.init(frame: .zero)
            identifier = NSUserInterfaceItemIdentifier("workspace.sync.icon")
            wantsLayer = true
            imageLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            imageLayer.mask = imageMask
            imageMask.contentsGravity = .resizeAspect
            layer?.addSublayer(imageLayer)
        }

        required init?(coder: NSCoder) { return nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
        override var intrinsicContentSize: NSSize {
            NSSize(width: ShutterMapDesign.actionIconCanvasSize,
                   height: ShutterMapDesign.actionIconCanvasSize)
        }

        func update(symbol: String, rotates: Bool) {
            if displayedSymbol != symbol {
                imageLayer.removeAnimation(forKey: Self.rotationKey)
                image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(
                        pointSize: ShutterMapDesign.actionIconSize,
                        // Open arrows need more stroke weight to balance the
                        // sidebar and gear without enlarging the click target.
                        weight: symbol == "arrow.triangle.2.circlepath" ? .medium : .regular
                    ))
                displayedSymbol = symbol
                imageLayer.name = "workspace.sync.image.\(symbol)"
                renderedScale = 0
                invalidateIntrinsicContentSize()
            }
            self.rotates = rotates
            updateImageLayer()
            updateRotation()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateImageLayer()
            updateRotation()
        }

        override func layout() {
            super.layout()
            updateImageLayer()
            updateRotation()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateImageLayer()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateTint()
        }

        func stopRotation() {
            rotates = false
            imageLayer.removeAnimation(forKey: Self.rotationKey)
        }

        private func updateTint() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                imageLayer.backgroundColor = contentTintColor.cgColor
                CATransaction.commit()
            }
        }

        private func updateImageLayer() {
            guard let image, image.size.width > 0, image.size.height > 0 else { return }
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.bounds = NSRect(origin: .zero, size: image.size)
            imageLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            imageLayer.contentsScale = scale
            imageMask.frame = imageLayer.bounds
            imageMask.contentsScale = scale
            if renderedScale != scale,
               let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(ceil(image.size.width * scale)),
                    pixelsHigh: Int(ceil(image.size.height * scale)),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0
               ), let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                context.cgContext.scaleBy(x: scale, y: scale)
                image.draw(in: NSRect(origin: .zero, size: image.size),
                           from: .zero, operation: .copy, fraction: 1)
                NSGraphicsContext.restoreGraphicsState()
                imageMask.contents = bitmap.cgImage
                renderedScale = scale
            }
            CATransaction.commit()
            updateTint()
        }

        private func updateRotation() {
            guard rotates, window != nil else {
                imageLayer.removeAnimation(forKey: Self.rotationKey)
                return
            }
            guard imageLayer.animation(forKey: Self.rotationKey) == nil else { return }
            let now = CACurrentMediaTime()
            let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
            rotation.fromValue = 0
            rotation.toValue = Double.pi * 2
            rotation.duration = Self.rotationDuration
            rotation.repeatCount = .infinity
            rotation.timingFunction = CAMediaTimingFunction(name: .linear)
            // Recreating a window or resuming it continues the monotonic cycle.
            rotation.beginTime = imageLayer.convertTime(now, from: nil)
            rotation.timeOffset = now.truncatingRemainder(dividingBy: Self.rotationDuration)
            imageLayer.add(rotation, forKey: Self.rotationKey)
        }
    }
}
#endif

#if os(iOS)
/// A native control keeps all of the reserved header space tappable, including
/// while the icon rotates next to the GPX export action.
private struct WorkspaceSyncTouchButton: UIViewRepresentable {
    let state: WorkspaceSyncToolbarState
    let title: String
    let help: String
    let reduceMotion: Bool
    let scenePhase: ScenePhase
    let usesNavigationBarStyle: Bool
    let action: () -> Void

    private static let rotationKey = "workspace.sync.rotation"
    private static let rotationDuration: CFTimeInterval = 1

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeUIView(context: Context) -> UIButton {
        let button = TouchButton(type: .custom)
        button.contentHorizontalAlignment = .center
        button.contentVerticalAlignment = .center
        button.addTarget(context.coordinator, action: #selector(Coordinator.tap), for: .touchUpInside)
        button.accessibilityIdentifier = "workspace.sync"
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 44, height: proposal.height ?? 44)
    }

    func updateUIView(_ button: UIButton, context: Context) {
        guard let button = button as? TouchButton else { return }
        context.coordinator.action = action
        button.isEnabled = state.isEnabled
        button.tintColor = usesNavigationBarStyle ? .label : UIColor(Color.accentColor)
        button.backgroundColor = usesNavigationBarStyle ? .clear : .systemGroupedBackground
        button.accessibilityLabel = title
        button.accessibilityValue = state.accessibilityValue
        button.accessibilityHint = help
        let symbol: String
        if state.showsProgress && reduceMotion {
            symbol = "hourglass"
        } else {
            symbol = state.showsProgress || state.failureMessage == nil
                ? "arrow.triangle.2.circlepath" : "exclamationmark.circle"
        }
        if button.displayedSymbol != symbol {
            button.imageView?.layer.removeAnimation(forKey: Self.rotationKey)
            button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(
                pointSize: ShutterMapDesign.actionIconSize, weight: .regular
            )), for: .normal)
            button.displayedSymbol = symbol
        }
        button.imageView?.contentMode = .center
        guard let imageLayer = button.imageView?.layer else { return }
        if state.showsProgress && !reduceMotion && scenePhase == .active {
            if imageLayer.animation(forKey: Self.rotationKey) == nil {
                let now = CACurrentMediaTime()
                let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
                rotation.fromValue = 0
                rotation.toValue = Double.pi * 2
                rotation.duration = Self.rotationDuration
                rotation.repeatCount = .infinity
                rotation.timingFunction = CAMediaTimingFunction(name: .linear)
                // All page headers share the same monotonic cycle, so a newly
                // mounted button continues the current angle instead of resetting.
                rotation.beginTime = imageLayer.convertTime(now, from: nil)
                rotation.timeOffset = now.truncatingRemainder(dividingBy: Self.rotationDuration)
                imageLayer.add(rotation, forKey: Self.rotationKey)
            }
        } else {
            imageLayer.removeAnimation(forKey: Self.rotationKey)
        }
    }

    static func dismantleUIView(_ button: UIButton, coordinator: Coordinator) {
        button.imageView?.layer.removeAnimation(forKey: rotationKey)
        button.removeTarget(coordinator, action: #selector(Coordinator.tap), for: .touchUpInside)
        coordinator.action = {}
    }

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func tap() { action() }
    }

    private final class TouchButton: UIButton {
        var displayedSymbol: String?

        override func imageRect(forContentRect contentRect: CGRect) -> CGRect {
            let size = ShutterMapDesign.actionIconCanvasSize
            return CGRect(x: contentRect.midX - size / 2,
                          y: contentRect.midY - size / 2,
                          width: size, height: size)
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
                  bounds.contains(point) else { return nil }
            return self
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            return bounds.contains(point)
        }
    }
}
#endif

#if os(macOS)
/// Apply only as the background of the history List. Native selection, keyboard
/// handling, data source and delegate remain owned by SwiftUI/AppKit.
private struct MacTrackHistorySelectionStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> Marker { Marker() }

    func updateNSView(_ marker: Marker, context: Context) {
        marker.scheduleRefresh()
    }

    static func dismantleNSView(_ marker: Marker, coordinator: ()) {
        marker.detach()
    }

    @MainActor final class Marker: NSView {
        private weak var table: NSTableView?
        private var originalStyle: NSTableView.SelectionHighlightStyle?
        private var refreshScheduled = false
        private var active = true

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            scheduleRefresh()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { restore() }
            scheduleRefresh()
        }

        override func layout() {
            super.layout()
            scheduleRefresh()
        }

        func scheduleRefresh() {
            guard active, !refreshScheduled else { return }
            refreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshScheduled = false
                guard self.active else { return }
                self.refresh()
            }
        }

        func detach() {
            active = false
            restore()
        }

        private func restore() {
            if let table, let originalStyle, table.selectionHighlightStyle == .none {
                table.selectionHighlightStyle = originalStyle
            }
            table = nil
            originalStyle = nil
        }

        private func refresh() {
            guard window != nil, var branch = superview,
                  bounds.width > 0, bounds.height > 0 else {
                restore()
                return
            }
            var resolved: NSTableView?
            // Clipped SwiftUI cards may split background and List into sibling
            // rendering wrappers. Cross only wrappers confined to this column.
            for _ in 0..<4 {
                guard let localParent = branch.superview else { break }
                let region = convert(bounds, to: localParent)
                func sameColumnContainingRegion(_ rect: NSRect) -> Bool {
                    abs(rect.minX - region.minX) < 0.5 &&
                    abs(rect.width - region.width) < 0.5 &&
                    rect.minY <= region.minY + 0.5 &&
                    rect.maxY >= region.maxY - 0.5
                }
                func matchesRegion(_ rect: NSRect) -> Bool {
                    sameColumnContainingRegion(rect) &&
                    abs(rect.minY - region.minY) < 0.5 &&
                    abs(rect.height - region.height) < 0.5
                }
                var candidates: [NSTableView] = []
                var incompleteSearch = false
                for sibling in localParent.subviews where sibling !== branch {
                    guard sameColumnContainingRegion(
                        sibling.convert(sibling.bounds, to: localParent)
                    ) else { continue }
                    var pending: [(NSView, Int)] = [(sibling, 0)]
                    var visited = 0
                    while let (view, depth) = pending.popLast() {
                        guard visited < 64 else { incompleteSearch = true; break }
                        visited += 1
                        if let candidate = view as? NSTableView {
                            if let scrollView = candidate.enclosingScrollView,
                               matchesRegion(scrollView.convert(scrollView.bounds, to: localParent)) {
                                candidates.append(candidate)
                            }
                        } else if depth < 6 {
                            pending.append(contentsOf: view.subviews.map { ($0, depth + 1) })
                        } else if !view.subviews.isEmpty {
                            incompleteSearch = true
                        }
                    }
                }
                guard !incompleteSearch, candidates.count <= 1 else {
                    restore()
                    return
                }
                if let candidate = candidates.first {
                    resolved = candidate
                    break
                }
                // Do not ascend from the column into a wider workspace/window.
                guard sameColumnContainingRegion(localParent.bounds) else { break }
                branch = localParent
            }
            guard let target = resolved else {
                restore()
                return
            }
            if table !== target {
                restore()
                table = target
                originalStyle = target.selectionHighlightStyle
            }
            if target.selectionHighlightStyle != .none {
                target.selectionHighlightStyle = .none
            }
        }
    }
}
#endif

enum ShutterMapDesign {
    // Page titles use the navigation font; card headings, rows, and details
    // share these roles rather than assigning a weight in each screen.
    static let sectionTitleFont: Font = .headline
    static let rowTitleFont: Font = .body
    static let rowDetailFont: Font = .footnote
    static let formContentInset: CGFloat = 20
    static let formSectionHeaderHeight: CGFloat = 44
    static let actionIconSize: CGFloat = 18
    // A stable square symbol canvas keeps different SF Symbols and the
    // rotating native sync image centered within the same action geometry.
    static let actionIconCanvasSize: CGFloat = 24
    static let workspaceActionSpacing: CGFloat = 12
    static let workspaceToolbarButtonSize: CGFloat = 44
    static let infoIconSize: CGFloat = 14
    static let actionIconColumnWidth: CGFloat = 24
    static let actionLabelSpacing: CGFloat = 8
    static let formMaxWidth: CGFloat = 680
    // Match the 44-point toolbar actions plus the same 6-point inset on each
    // side. Longer accessibility titles can still grow beyond this minimum.
    static let workspaceHeaderHeight: CGFloat = 56
    static let workspaceTitleFont: Font = .title2.weight(.bold)
    #if os(macOS)
    static let workspaceCardCornerRadius: CGFloat = 20
    #else
    static let workspaceCardCornerRadius: CGFloat = 32
    #endif
    // Center a 44-point circular action on the card's corner curve.
    static let trackCardActionInset: CGFloat = max(0, workspaceCardCornerRadius - 22)
    // Match the grouped form's native outer inset on iPhone.
    static let pageContentInset: CGFloat = 16
    static let sheetContentInset: CGFloat = 24
    static let trackRowHighlightHorizontalInset: CGFloat = 8
    static let trackRowHighlightVerticalInset: CGFloat = 2
    static let trackRowHighlightCornerRadius = workspaceCardCornerRadius - trackRowHighlightHorizontalInset
    static let floatingPanelCornerRadius: CGFloat = 28
    static let trackSectionSpacing: CGFloat = 16
    static let enabledSwitchTint: Color = .green
    // Keep platform roles distinct: UIKit grouped pages and macOS content
    // surfaces have different background hierarchies. Resolve at render time
    // so light/dark appearance and system contrast settings stay native.
    static var workspaceBackgroundStyle: AnyShapeStyle {
        #if os(iOS)
        AnyShapeStyle(Color(uiColor: .systemGroupedBackground))
        #else
        AnyShapeStyle(.background)
        #endif
    }

    static var workspaceCardBackground: AnyShapeStyle {
        #if os(iOS)
        AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground))
        #else
        AnyShapeStyle(.background.secondary)
        #endif
    }

    static var workspaceBackground: some View {
        Rectangle().fill(workspaceBackgroundStyle)
    }

    /// Extend only the canvas color through iPad's status and home-indicator
    /// areas; content and keyboard avoidance keep their existing safe areas.
    static var workspaceCanvasBackground: some View {
        #if os(iOS)
        workspaceBackground
            .ignoresSafeArea(.container)
        #else
        workspaceBackground
        #endif
    }

    static var navigationRailBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
    /// Output settings are slightly taller than compact actions on each platform.
    #if os(macOS)
    static let actionControlSize: ControlSize = .large
    static let outputControlVerticalPadding: CGFloat = 0
    static let outputControlSize: ControlSize = .large
    #else
    static let actionControlSize: ControlSize = .regular
    static let outputControlVerticalPadding: CGFloat = 2
    static let outputControlSize: ControlSize = .regular
    #endif

    #if os(iOS)
    static let formRowHeight: CGFloat = 56
    static let infoButtonHitSize: CGFloat = 44
    static let compactControlHeight: CGFloat = 44
    #else
    static let formRowHeight: CGFloat = 44
    static let infoButtonHitSize: CGFloat = 28
    static let compactControlHeight: CGFloat = 32
    #endif
}

/// Content cards stay distinct from the system's glass navigation layer.
/// Shared by calendars, history, and workspace forms on both desktop platforms.
struct TrackSectionCardStyle: ViewModifier {
    private var shape: RoundedRectangle {
        RoundedRectangle(
            cornerRadius: ShutterMapDesign.workspaceCardCornerRadius,
            style: .continuous
        )
    }

    private var background: AnyShapeStyle {
        ShutterMapDesign.workspaceCardBackground
    }

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            content
        }
            .frame(maxWidth: .infinity)
            .background(background, in: shape)
            .clipShape(shape)
            .accessibilityElement(children: .contain)
    }
}

private struct WorkspaceReservesSyncButtonKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DuoWorkspaceKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DuoUsesSingleScreenKey: EnvironmentKey {
    static let defaultValue = false
}

private struct WorkspaceViewportSizeKey: EnvironmentKey {
    static let defaultValue = CGSize.zero
}

extension EnvironmentValues {
    @Entry var isImportingExternalGPX = false
}

private struct WorkspaceFillsCardsKey: EnvironmentKey {
    static let defaultValue = false
}

private struct WorkspaceSyncButtonIsActiveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isDuoWorkspace: Bool {
        get { self[DuoWorkspaceKey.self] }
        set { self[DuoWorkspaceKey.self] = newValue }
    }

    var duoUsesSingleScreen: Bool {
        get { self[DuoUsesSingleScreenKey.self] }
        set { self[DuoUsesSingleScreenKey.self] = newValue }
    }

    var workspaceViewportSize: CGSize {
        get { self[WorkspaceViewportSizeKey.self] }
        set { self[WorkspaceViewportSizeKey.self] = newValue }
    }

    var workspaceFillsCards: Bool {
        get { self[WorkspaceFillsCardsKey.self] }
        set { self[WorkspaceFillsCardsKey.self] = newValue }
    }

    var workspaceReservesSyncButton: Bool {
        get { self[WorkspaceReservesSyncButtonKey.self] }
        set { self[WorkspaceReservesSyncButtonKey.self] = newValue }
    }

    var workspaceSyncButtonIsActive: Bool {
        get { self[WorkspaceSyncButtonIsActiveKey.self] }
        set { self[WorkspaceSyncButtonIsActiveKey.self] = newValue }
    }
}

/// Only the visible iPad Tracks page owns a control; retained Tracks keep its space.
struct WorkspaceSyncButtonSpace: View {
    @Environment(\.workspaceReservesSyncButton) private var reservesSyncButton
    @Environment(\.workspaceSyncButtonIsActive) private var isActive

    var body: some View {
        if reservesSyncButton && isActive {
            WorkspaceSyncButton(hitAreaSize: ShutterMapDesign.workspaceToolbarButtonSize,
                                usesWorkspaceGlassStyle: true)
        } else {
            Color.clear
                .frame(width: ShutterMapDesign.workspaceToolbarButtonSize,
                       height: ShutterMapDesign.workspaceToolbarButtonSize)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Workspace action buttons retain their circular glass surface and fall back
/// to a solid semantic fill when Reduce Transparency is enabled.
struct ShutterMapWorkspaceActionGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let isEnabled: Bool
    var dimsWhenDisabled: Bool = true

    @ViewBuilder
    func body(content: Content) -> some View {
        Group {
            if reduceTransparency {
                content.background {
                    Circle()
                        .fill(ShutterMapDesign.workspaceCardBackground)
                        .overlay {
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            } else if #available(iOS 26.0, macOS 26.0, *) {
                #if os(macOS)
                // Keep AppKit's active-window tint outside the glass subtree.
                content.background {
                    Color.clear
                        .glassEffect(.regular.interactive(isEnabled), in: Circle())
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #else
                content.glassEffect(.regular.interactive(isEnabled), in: Circle())
                #endif
            } else {
                #if os(iOS)
                content.background(.regularMaterial, in: Circle())
                #else
                content
                #endif
            }
        }
        .opacity(isEnabled || !dimsWhenDisabled ? 1 : 0.35)
        .contentShape(.interaction, Rectangle())
    }
}

#if os(iOS)
struct ShutterMapWorkspaceActionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: ShutterMapDesign.actionIconSize, weight: .regular))
            .foregroundStyle(.primary)
            .frame(width: ShutterMapDesign.actionIconCanvasSize,
                   height: ShutterMapDesign.actionIconCanvasSize)
            .frame(width: 44, height: 44)
            .modifier(ShutterMapWorkspaceActionGlass(isEnabled: isEnabled))
    }
}
#endif

/// Two content groups keep their identities while the available width changes.
/// Duo opts in automatically; other workspaces can opt in explicitly.
/// Accessibility text always uses one column.
struct ShutterMapWorkspaceColumns<Primary: View, Secondary: View>: View {
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.workspaceViewportSize) private var viewportSize
    private let primary: Primary
    private let secondary: Secondary
    private let fillsColumns: Bool
    private let matchesColumnHeights: Bool
    private let primaryColumnFraction: CGFloat
    private let allowsColumns: Bool

    init(
        allowsColumns: Bool = false,
        fillsColumns: Bool = false,
        matchesColumnHeights: Bool = false,
        primaryColumnFraction: CGFloat = 0.5,
        @ViewBuilder primary: () -> Primary,
        @ViewBuilder secondary: () -> Secondary
    ) {
        self.primary = primary()
        self.secondary = secondary()
        self.fillsColumns = fillsColumns
        self.matchesColumnHeights = matchesColumnHeights
        self.primaryColumnFraction = primaryColumnFraction
        self.allowsColumns = allowsColumns
    }

    var body: some View {
        WorkspaceColumnsLayout(
            allowsColumns: (allowsColumns || isDuoWorkspace) && !dynamicTypeSize.isAccessibilitySize,
            fillsColumns: fillsColumns,
            matchesColumnHeights: matchesColumnHeights,
            minimumHeight: viewportSize.height,
            primaryColumnFraction: primaryColumnFraction
        ) {
            primary
            secondary
        }
    }
}

private struct WorkspaceColumnsLayout: Layout {
    let allowsColumns: Bool
    let fillsColumns: Bool
    let matchesColumnHeights: Bool
    let minimumHeight: CGFloat
    let primaryColumnFraction: CGFloat
    private var spacing: CGFloat { ShutterMapDesign.trackSectionSpacing }

    private func usesColumns(for width: CGFloat) -> Bool {
        allowsColumns && !IPadWorkspaceLayout.usesStackedContent(for: width)
    }

    private func columnWidths(for width: CGFloat) -> [CGFloat] {
        let availableWidth = max(0, width - spacing)
        let primaryWidth = min(max(availableWidth * primaryColumnFraction, 320),
                               max(320, availableWidth - 320))
        return [primaryWidth, max(0, availableWidth - primaryWidth)]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let columns = usesColumns(for: width)
        let widths = columns ? columnWidths(for: width) : []
        let heights = subviews.enumerated().map { index, subview in
            subview.sizeThatFits(ProposedViewSize(
                width: columns ? widths[min(index, widths.count - 1)] : width,
                height: nil
            )).height
        }
        return CGSize(
            width: width,
            height: columns ? max(heights.max() ?? 0, fillsColumns ? minimumHeight : 0)
                : heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1))
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                       cache: inout ()) {
        let columns = usesColumns(for: bounds.width)
        let widths = columns ? columnWidths(for: bounds.width) : []
        let pairedHeight = columns && matchesColumnHeights
            ? subviews.enumerated().map { index, subview in
                subview.sizeThatFits(ProposedViewSize(
                    width: widths[min(index, widths.count - 1)], height: nil
                )).height
            }.max() ?? 0 : 0
        var x = bounds.minX
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let width = columns ? widths[min(index, widths.count - 1)] : bounds.width
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            subview.place(
                at: CGPoint(x: columns ? x : bounds.minX,
                            y: columns ? bounds.minY : y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width,
                    height: columns && fillsColumns
                        ? max(size.height, min(bounds.height, minimumHeight))
                        : columns && matchesColumnHeights ? pairedHeight : size.height)
            )
            if columns { x += width + spacing }
            else { y += size.height + spacing }
        }
    }
}

/// Extra height belongs to card content, while short screens keep natural sizing.
struct ShutterMapWorkspaceColumn<Content: View>: View {
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.workspaceViewportSize) private var viewportSize
    private let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    private var fillsHeight: Bool {
        isDuoWorkspace && !dynamicTypeSize.isAccessibilitySize
            && !IPadWorkspaceLayout.usesStackedContent(for: viewportSize.width)
    }

    var body: some View {
        WorkspaceCardColumnLayout(fillsHeight: fillsHeight) { content }
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil)
            .environment(\.workspaceFillsCards, fillsHeight)
    }
}

private struct WorkspaceCardColumnLayout: Layout {
    let fillsHeight: Bool
    private var spacing: CGFloat { ShutterMapDesign.trackSectionSpacing }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let heights = subviews.map {
            $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        let naturalHeight = heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1))
        let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? naturalHeight
        return CGSize(width: width, height: fillsHeight ? max(naturalHeight, height) : naturalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                       cache: inout ()) {
        let heights = subviews.map {
            $0.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        }
        let totalHeight = heights.reduce(0, +)
        let extra = fillsHeight ? max(0, bounds.height - totalHeight
            - spacing * CGFloat(max(0, heights.count - 1))) : 0
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let height = heights[index] + extra * (totalHeight > 0
                ? heights[index] / totalHeight : 1 / CGFloat(max(1, heights.count)))
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height + spacing
        }
    }
}

struct ShutterMapWorkspaceCardRows<Content: View>: View {
    @Environment(\.workspaceFillsCards) private var fillsHeight
    private let spacing: CGFloat
    private let content: Content

    init(spacing: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        let layout = fillsHeight
            ? AnyLayout(WorkspaceCardRowsLayout(spacing: spacing))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
        layout { content }
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil,
                   alignment: .topLeading)
    }
}

private struct WorkspaceCardRowsLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let heights = subviews.map {
            $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        let naturalHeight = heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1))
        let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? naturalHeight
        return CGSize(width: width, height: max(naturalHeight, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                       cache: inout ()) {
        let heights = subviews.map {
            $0.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        }
        let naturalHeight = heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1))
        let extra = max(0, bounds.height - naturalHeight)
        // Sparse groups should keep the same reading rhythm as denser cards.
        // Any remaining height stays below the rows rather than stretching
        // a two- or three-row form across the entire viewport.
        let addedGap = heights.count > 1
            ? min(extra / CGFloat(heights.count - 1), ShutterMapDesign.trackSectionSpacing)
            : 0
        let gap = spacing + addedGap
        if let subview = subviews.first, subviews.count == 1 {
            let childProposal = ProposedViewSize(width: bounds.width, height: bounds.height)
            let childHeight = subview.sizeThatFits(childProposal).height
            subview.place(at: CGPoint(x: bounds.minX,
                                     y: bounds.minY + max(0, (bounds.height - childHeight) / 2)),
                          anchor: .topLeading, proposal: childProposal)
            return
        }
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: heights[index]))
            y += heights[index] + gap
        }
    }
}

struct ShutterMapWorkspacePage<Content: View>: View {
    @Environment(\.workspaceReservesSyncButton) private var reservesSyncButton
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    let title: LocalizedStringKey
    let horizontalInset: CGFloat
    let scrollsTitle: Bool
    let wrapsNavigationStack: Bool
    let maximumContentWidth: CGFloat?
    let content: Content
    let bottomAccessory: AnyView?

    init(
        title: LocalizedStringKey,
        horizontalInset: CGFloat = IPadWorkspaceLayout.pageHorizontalInset,
        scrollsTitle: Bool = false,
        wrapsNavigationStack: Bool = true,
        maximumContentWidth: CGFloat? = nil,
        bottomAccessory: AnyView? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.horizontalInset = horizontalInset
        self.scrollsTitle = scrollsTitle
        self.wrapsNavigationStack = wrapsNavigationStack
        self.maximumContentWidth = maximumContentWidth
        self.content = content()
        self.bottomAccessory = bottomAccessory
    }

    private var effectiveMaximumContentWidth: CGFloat? {
        #if os(iOS)
        maximumContentWidth
        #else
        maximumContentWidth ?? ShutterMapDesign.formMaxWidth
        #endif
    }

    var body: some View {
        Group {
            if wrapsNavigationStack {
                NavigationStack { pageContent }
            } else {
                pageContent
            }
        }
    }

    private var pageContent: some View {
        VStack(spacing: 0) {
            if !scrollsTitle {
                pageHeader
            }

            GeometryReader { viewport in
                ScrollView {
                    VStack(spacing: 0) {
                        if scrollsTitle {
                            pageHeader
                        }
                        content
                        #if os(iOS)
                        .environment(\.workspaceViewportSize, isDuoWorkspace
                            ? CGSize(width: max(0, viewport.size.width - 2 * horizontalInset),
                                     height: max(0, viewport.size.height
                                        - IPadWorkspaceLayout.pageTopInset
                                        - IPadWorkspaceLayout.pageBottomInset))
                            : .zero)
                        .frame(maxWidth: effectiveMaximumContentWidth ?? .infinity, alignment: .leading)
                        .accessibilityIdentifier("workspace.page-content")
                        .padding(.horizontal, horizontalInset)
                        .padding(.top, IPadWorkspaceLayout.pageTopInset)
                        .padding(.bottom, IPadWorkspaceLayout.pageBottomInset)
                        .frame(maxWidth: .infinity,
                               alignment: effectiveMaximumContentWidth == nil ? .topLeading : .top)
                        #else
                        .frame(maxWidth: effectiveMaximumContentWidth ?? ShutterMapDesign.formMaxWidth,
                               alignment: .leading)
                        .padding(.horizontal, horizontalInset)
                        .padding(.top, 0)
                        .padding(.bottom, ShutterMapDesign.pageContentInset)
                        .frame(maxWidth: .infinity, alignment: .top)
                        #endif
                    }
                }
                .scrollIndicators(.hidden)
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                #endif
            }
            #if os(iOS)
            .safeAreaInset(edge: .bottom, spacing: bottomAccessory == nil ? 0 : 8) {
                bottomAccessory
            }
            #endif
        }
        .background(ShutterMapDesign.workspaceCanvasBackground)
        #if os(iOS)
        .modifier(DuoWorkspaceBottomAlignment(isEnabled: isDuoWorkspace))
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    private var pageHeader: some View {
        Group {
            if effectiveMaximumContentWidth != nil {
                ZStack {
                    Text(title)
                        .font(ShutterMapDesign.workspaceTitleFont)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("workspace.page-header")
                    if reservesSyncButton {
                        HStack {
                            Spacer(minLength: 0)
                            WorkspaceSyncButtonSpace()
                        }
                    }
                }
            } else {
                HStack {
                    Text(title)
                        .font(ShutterMapDesign.workspaceTitleFont)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("workspace.page-header")
                    Spacer(minLength: 0)
                    if reservesSyncButton {
                        WorkspaceSyncButtonSpace()
                    }
                }
            }
        }
        .frame(maxWidth: effectiveMaximumContentWidth ?? .infinity,
               alignment: effectiveMaximumContentWidth == nil ? .leading : .center)
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 6)
        .frame(minHeight: ShutterMapDesign.workspaceHeaderHeight)
        .frame(maxWidth: .infinity,
               alignment: effectiveMaximumContentWidth == nil ? .leading : .center)
    }
}

/// Pane headings align above the card canvas on both sides of the Mac map.
struct ShutterMapWorkspacePaneHeader: View {
    let title: LocalizedStringKey
    let systemImage: String
    let leadingInset: CGFloat
    let accessory: AnyView?

    init(
        _ title: LocalizedStringKey, systemImage: String,
        leadingInset: CGFloat = 0, accessory: AnyView? = nil
    ) {
        self.title = title
        self.systemImage = systemImage
        self.leadingInset = leadingInset
        self.accessory = accessory
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(title, systemImage: systemImage)
                    .font(.headline)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                    #if os(macOS)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    #endif
                if let accessory { accessory }
            }
            #if os(macOS)
            .padding(.horizontal, MacWorkspaceLayout.headerHorizontalInset)
            .padding(.leading, leadingInset)
            .frame(height: MacWorkspaceLayout.headerHeight)
            #else
            .padding(.horizontal, 14)
            .padding(.leading, leadingInset)
            .frame(minHeight: 44)
            #endif
        }
    }
}

/// One header treatment for calendar, history, and matching cards. Controls
/// move below the title when needed instead of shrinking their hit targets.
struct ShutterMapWorkspaceCardHeader<Title: View>: View {
    @ScaledMetric(relativeTo: .body) private var symbolSize: CGFloat = 16
    let systemImage: String?
    let accessory: AnyView?
    var accessoryIsStacked = false
    var titleFont: Font = ShutterMapDesign.sectionTitleFont
    @ViewBuilder let title: Title

    private var titleLabel: some View {
        HStack(spacing: 12) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: min(symbolSize, 24), weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(Color.secondary)
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
            }
            title
                .font(titleFont)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var stackedHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            titleLabel
                .fixedSize(horizontal: false, vertical: true)
            if let accessory {
                HStack {
                    Spacer(minLength: 0)
                    accessory.fixedSize()
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if accessoryIsStacked {
                    stackedHeader
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            titleLabel.fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 0)
                            if let accessory { accessory.fixedSize() }
                        }
                        stackedHeader
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(minHeight: 60)
        }
    }
}

struct ShutterMapWorkspaceCard<Content: View>: View {
    private let title: LocalizedStringKey?
    private let systemImage: String?
    private let headerAccessory: AnyView?
    private let headerFont: Font
    private let contentHorizontalPadding: CGFloat
    private let fillsProposedHeight: Bool
    private let headerHeightDidChange: ((CGFloat) -> Void)?
    private let content: Content

    init(
        _ title: LocalizedStringKey? = nil,
        systemImage: String? = nil,
        headerAccessory: AnyView? = nil,
        headerFont: Font = ShutterMapDesign.sectionTitleFont,
        contentHorizontalPadding: CGFloat = ShutterMapDesign.formContentInset,
        fillsProposedHeight: Bool = false,
        headerHeightDidChange: ((CGFloat) -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.headerAccessory = headerAccessory
        self.headerFont = headerFont
        self.contentHorizontalPadding = contentHorizontalPadding
        self.fillsProposedHeight = fillsProposedHeight
        self.headerHeightDidChange = headerHeightDidChange
        self.content = content()
    }

    private var cardContent: some View {
        ShutterMapWorkspaceCardRows {
            if title != nil || systemImage != nil || headerAccessory != nil {
                ShutterMapWorkspaceCardHeader(
                    systemImage: systemImage, accessory: headerAccessory,
                    titleFont: headerFont
                ) {
                    if let title { Text(title) }
                }
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.size.height
                } action: { height in
                    headerHeightDidChange?(height)
                }
            }

            content
                .padding(.horizontal, contentHorizontalPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: fillsProposedHeight ? .infinity : nil,
               alignment: .topLeading)
    }

    var body: some View {
        // Liquid Glass belongs to navigation and controls, not stacked forms.
        cardContent.modifier(TrackSectionCardStyle())
    }
}

struct ShutterMapFloatingPanel<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private let cornerRadius: CGFloat
    private let content: Content

    init(
        cornerRadius: CGFloat = ShutterMapDesign.floatingPanelCornerRadius,
        @ViewBuilder content: () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    @ViewBuilder
    private var materialContent: some View {
        if reduceTransparency {
            content.background(ShutterMapDesign.workspaceCardBackground, in: shape)
        } else if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }

    var body: some View {
        materialContent
            .overlay {
                shape
                    .stroke(
                        reduceTransparency ? Color.primary.opacity(0.18) : .white.opacity(0.28),
                        lineWidth: 0.75
                    )
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.12), radius: 18, x: 0, y: 8)
    }
}

/// Shared native sizing for form actions and help dismissal.
struct ShutterMapActionControlStyle: ViewModifier {
    #if os(macOS)
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var controlActiveState
    #endif
    var tint: Color = .accentColor
    var isProminent = false
    var expandsTouchTarget = true
    var controlSize: ControlSize = ShutterMapDesign.actionControlSize

    func body(content: Content) -> some View {
        Group {
            if isProminent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
                    #if os(macOS)
                    .foregroundStyle(isEnabled ? tint : .secondary)
                    #endif
            }
        }
        .controlSize(controlSize)
        .buttonBorderShape(.capsule)
        // Let each platform's native control choose its own label metrics.
        .font(nil)
        .tint(tint)
        #if os(macOS)
        // AppKit's bordered fill is much lighter than UIKit's. Keep its native
        // hover/press treatment while giving secondary actions the same tint hierarchy.
        .background {
            if !isProminent {
                Capsule()
                    .fill(
                        (isEnabled && controlActiveState != .inactive ? tint : .gray)
                            .opacity(isEnabled ? 0.12 : 0.05)
                    )
                    .allowsHitTesting(false)
            }
        }
        #endif
        #if os(iOS)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: expandsTouchTarget ? ShutterMapDesign.compactControlHeight : nil)
        .contentShape(.interaction, Rectangle())
        #endif
    }
}

struct ShutterMapInfoButton: View {
    let accessibilityLabel: String
    let title: String
    let message: String
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: ShutterMapDesign.infoIconSize, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(
                    width: ShutterMapDesign.infoButtonHitSize,
                    height: ShutterMapDesign.infoButtonHitSize
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text(accessibilityLabel))
        // Let the system choose an edge so help near the bottom stays on screen.
        .popover(
            isPresented: $isPresented,
            attachmentAnchor: .rect(.bounds)
        ) {
            ShutterMapHelpPopover(title: title, message: message) {
                isPresented = false
            }
            #if os(iOS)
            .presentationCompactAdaptation(.popover)
            #endif
        }
    }
}

/// Explicit type roles keep help text independent of the heading or badge
/// containing its button. Long descriptions remain readable at large text sizes.
private struct ShutterMapHelpPopover: View {
    let title: String
    let message: String
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text(title))
                    .font(.headline)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("help.title")

                ViewThatFits(in: .vertical) {
                    messageText
                    ScrollView {
                        messageText
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .accessibilityIdentifier("help.scroll")
                }
                .frame(maxHeight: 360)
            }

            HStack {
                Spacer(minLength: 0)
                Button(action: dismiss) {
                    Text("好")
                        .frame(minWidth: 64)
                }
                .modifier(ShutterMapActionControlStyle(isProminent: true))
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("help.dismiss")
            }
        }
        .font(.body)
        .fontWeight(.regular)
        .multilineTextAlignment(.leading)
        .padding(20)
        .frame(minWidth: 240, idealWidth: 320, maxWidth: 380)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("help.popover")
    }

    private var messageText: some View {
        Text(L10n.text(message))
            .font(.body)
            .fontWeight(.regular)
            .foregroundStyle(.primary)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("help.message")
    }
}

struct ShutterMapInfoLabel: View {
    let title: LocalizedStringKey
    let accessibilityLabel: String
    let helpTitle: String
    let message: String

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            Text(title)
                .font(ShutterMapDesign.rowTitleFont)
                .fixedSize(horizontal: false, vertical: true)
            ShutterMapInfoButton(
                accessibilityLabel: accessibilityLabel,
                title: helpTitle,
                message: message
            )
            .fixedSize()
        }
    }
}

/// Action symbols keep the same column whether they show an image or progress.
struct ShutterMapActionLabelStyle: LabelStyle {
    @ScaledMetric(relativeTo: .body) private var iconSize = ShutterMapDesign.actionIconSize
    @ScaledMetric(relativeTo: .body) private var iconWidth = ShutterMapDesign.actionIconColumnWidth

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ShutterMapDesign.actionLabelSpacing) {
            configuration.icon
                .font(.system(size: min(iconSize, 32), weight: .regular))
                .symbolRenderingMode(.monochrome)
                .frame(width: min(iconWidth, 40), height: min(iconWidth, 40))
                .accessibilityHidden(true)
            configuration.title
        }
        .font(ShutterMapDesign.rowTitleFont)
    }
}

/// Keeps compact form rows horizontal at ordinary text sizes and gives both
/// sides their own line when Accessibility Dynamic Type needs more room.
/// This preserves the native control instead of shrinking or clipping it.
struct ShutterMapAdaptiveRow<Leading: View, Trailing: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let leading: Leading
    private let trailing: Trailing

    init(
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.leading = leading()
        self.trailing = trailing()
    }

    private var stackedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            leading
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            stackedRow
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    leading.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    trailing.fixedSize(horizontal: true, vertical: false)
                }
                stackedRow
            }
        }
    }
}

struct ShutterMapHero: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text(title))
                .font(.headline)
            Text(L10n.text(subtitle))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

struct ShutterMapStatusLabel: View {
    let title: String
    let systemImage: String
    let color: Color
    var verbatimTitle: Bool = false

    var body: some View {
        Label {
            Text(verbatim: verbatimTitle ? title : L10n.text(title))
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: systemImage)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(color)
        }
    }
}

private struct ShutterMapFormLayout: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .formStyle(.grouped)
            .listSectionSpacing(ShutterMapDesign.trackSectionSpacing)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: ShutterMapDesign.formMaxWidth)
            .frame(maxWidth: .infinity)
            .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea(.container))
        #else
        content
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: ShutterMapDesign.formMaxWidth)
            .frame(maxWidth: .infinity)
            .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea(.container))
        #endif
    }
}

private struct ShutterMapFormRowLayout: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .font(ShutterMapDesign.rowTitleFont)
            .frame(minHeight: ShutterMapDesign.formRowHeight)
            .listRowSeparator(.hidden)
            .listRowInsets(
                EdgeInsets(
                    top: 0, leading: ShutterMapDesign.formContentInset,
                    bottom: 0, trailing: ShutterMapDesign.formContentInset
                )
            )
        #else
        content
            .font(ShutterMapDesign.rowTitleFont)
            .frame(minHeight: ShutterMapDesign.formRowHeight)
            .listRowSeparator(.hidden)
            .listRowInsets(
                EdgeInsets(
                    top: 0, leading: ShutterMapDesign.formContentInset,
                    bottom: 0, trailing: ShutterMapDesign.formContentInset
                )
            )
        #endif
    }
}

/// Compact titles distinguish a form section from its editable rows without
/// inheriting the native Form's extra vertical row padding.
struct ShutterMapFormSectionHeaderLayout: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(ShutterMapDesign.sectionTitleFont)
            .frame(
                maxWidth: .infinity,
                minHeight: ShutterMapDesign.formSectionHeaderHeight,
                alignment: .leading
            )
            .listRowSeparator(.hidden)
            .listRowInsets(
                EdgeInsets(
                    top: 0, leading: ShutterMapDesign.formContentInset,
                    bottom: 0, trailing: ShutterMapDesign.formContentInset
                )
            )
    }
}

struct ShutterMapPrimaryActionButtonStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            content
                .controlSize(.large)
                .buttonStyle(.glassProminent)
        } else {
            content
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
        }
        #else
        if #available(macOS 26.0, *) {
            content
                .controlSize(.regular)
                .buttonStyle(.glassProminent)
        } else {
            content
                .controlSize(.regular)
                .buttonStyle(.borderedProminent)
        }
        #endif
    }
}

extension View {
    func shutterMapFormLayout() -> some View {
        modifier(ShutterMapFormLayout())
    }

    func shutterMapFormRow() -> some View {
        modifier(ShutterMapFormRowLayout())
    }

    func shutterMapFormSectionHeader() -> some View {
        modifier(ShutterMapFormSectionHeaderLayout())
    }
}
