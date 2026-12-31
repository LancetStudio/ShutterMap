import Combine
import MapKit
import SwiftUI
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import ObjectiveC
import UIKit
#endif

enum TracksPresentation {
    case standalone
    case workspace
}

struct TrackHistoryStorageErrorView: View {
    let message: String

    var body: some View {
        ContentUnavailableView(
            "地点存储已暂停",
            systemImage: "externaldrive.badge.exclamationmark",
            description: Text(message)
        )
        .accessibilityIdentifier("tracks.storage-error")
    }
}

struct TrackDayRowContent: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    @Environment(\.duoUsesSingleScreen) private var duoUsesSingleScreen
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    let track: DayTrack

    var body: some View {
        VStack(alignment: .leading, spacing: usesCompactDuoHistoryRows ? 4 : 6) {
            Text(track.day.formatted(date: .complete, time: .omitted))
                .font(ShutterMapDesign.rowTitleFont.weight(.medium))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(track.points.count) 个地点 · \(track.shortTimeRangeText)")
                .font(ShutterMapDesign.rowDetailFont)
                .foregroundStyle(Color.secondary)
                .monospacedDigit()
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, usesCompactDuoHistoryRows ? 6 : 12)
        .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .leading)
    }

    private var usesCompactDuoHistoryRows: Bool {
        #if os(iOS)
        isDuoWorkspace && horizontalSizeClass == .compact && !dynamicTypeSize.isAccessibilitySize
            && !duoUsesSingleScreen
        #else
        false
        #endif
    }

    private var minimumHeight: CGFloat {
        #if os(iOS)
        usesCompactDuoHistoryRows ? 56 : 72
        #else
        64
        #endif
    }
}

private struct TrackDayNavigationButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, ShutterMapDesign.formContentInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background {
                // The native row adds another 4 points above and below this
                // button: 4 + 4 matches the highlight's 8-point side inset.
                TrackDayRowHighlight(
                    isHighlighted: configuration.isPressed,
                    verticalInset: 4
                )
            }
            .animation(
                reduceMotion ? nil : .easeOut(duration: 0.12),
                value: configuration.isPressed
            )
    }
}

/// The same inset surface is used for touch feedback and persistent selection.
struct TrackDayRowHighlight: View {
    var isHighlighted: Bool
    var verticalInset: CGFloat = ShutterMapDesign.trackRowHighlightVerticalInset

    var body: some View {
        Group {
            if #available(iOS 26.0, macOS 26.0, *) {
                let shape = ConcentricRectangle(corners: .concentric(minimum: .fixed(
                    ShutterMapDesign.trackRowHighlightCornerRadius
                )))
                shape.fill(highlightColor)
            } else {
                RoundedRectangle(
                    cornerRadius: ShutterMapDesign.trackRowHighlightCornerRadius,
                    style: .continuous
                )
                .fill(highlightColor)
            }
        }
        .padding(.horizontal, ShutterMapDesign.trackRowHighlightHorizontalInset)
        .padding(.vertical, verticalInset)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var highlightColor: Color {
        Color.accentColor.opacity(isHighlighted ? 0.09 : 0)
    }
}

private struct TrackListSectionBackground: View {
    var roundsTop = true
    var roundsBottom = true

    var body: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: roundsTop ? ShutterMapDesign.workspaceCardCornerRadius : 0,
            bottomLeadingRadius: roundsBottom ? ShutterMapDesign.workspaceCardCornerRadius : 0,
            bottomTrailingRadius: roundsBottom ? ShutterMapDesign.workspaceCardCornerRadius : 0,
            topTrailingRadius: roundsTop ? ShutterMapDesign.workspaceCardCornerRadius : 0,
            style: .continuous
        )
        .fill(background)
    }

    private var background: AnyShapeStyle {
        ShutterMapDesign.workspaceCardBackground
    }
}

enum TracksGPXImportInteractionPolicy {
    static func allowsPresentingImporter(isImportingGPX: Bool) -> Bool {
        !isImportingGPX
    }
}

enum GPXExportFeedback {
    static func failureMessage(for result: Result<URL, Error>) -> String? {
        guard case .failure(let error) = result else { return nil }
        return failureMessage(for: error)
    }

    static func failureMessage(for error: Error) -> String? {
        let cocoaError = error as NSError
        guard !(error is CancellationError),
              !(cocoaError.domain == NSCocoaErrorDomain
                && cocoaError.code == NSUserCancelledError) else {
            return nil
        }
        return L10n.text(
            "无法导出 GPX。请确认所选文件夹可写，并检查文件是否正在被其他应用使用，然后重试。"
        )
    }
}

private struct StandaloneTracksListStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .scrollIndicators(.hidden)
            .contentMargins(.top, 8, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea(.container))
        #else
        content
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(ShutterMapDesign.workspaceBackground)
        #endif
    }
}

private struct CalendarNestedScrollPriorityModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        content.background(CalendarNestedScrollPriorityBridge())
        #else
        content
        #endif
    }
}

#if os(iOS)
private enum CalendarScrollGestureAssociation {
    static var key: UInt8 = 0
}

private final class CalendarScrollGestureArbitrator:
    NSObject,
    UIGestureRecognizerDelegate
{
    private weak var outerScrollView: UIScrollView?
    private weak var innerScrollView: UIScrollView?
    private weak var headerView: UIView?
    private weak var activeOwner: AnyObject?
    private weak var headerOwner: AnyObject?
    private var isHeaderTouch = false
    private lazy var calendarPanRecognizer: UIPanGestureRecognizer = {
        let recognizer = UIPanGestureRecognizer(target: nil, action: nil)
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = self
        return recognizer
    }()

    init(outerScrollView: UIScrollView) {
        self.outerScrollView = outerScrollView
        super.init()
        outerScrollView.addGestureRecognizer(calendarPanRecognizer)
        outerScrollView.panGestureRecognizer.require(
            toFail: calendarPanRecognizer
        )
    }

    func activate(
        innerScrollView: UIScrollView,
        owner: AnyObject
    ) {
        self.innerScrollView = innerScrollView
        activeOwner = owner
    }

    func deactivate(owner: AnyObject) {
        if activeOwner === owner {
            innerScrollView = nil
            activeOwner = nil
        }
        if headerOwner === owner {
            headerView = nil
            headerOwner = nil
        }
    }

    func activateHeader(_ headerView: UIView, owner: AnyObject) {
        self.headerView = headerView
        headerOwner = owner
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        guard gestureRecognizer === calendarPanRecognizer else { return false }
        isHeaderTouch = false
        // The fixed title sits outside the inner date scroller. In a stacked
        // or large-text workspace, protect its month gesture from the page's
        // pan just as we protect date scrolling below it.
        if let headerView, touch.window === headerView.window,
           headerView.bounds.contains(touch.location(in: headerView)) {
            isHeaderTouch = true
            return true
        }
        guard let innerScrollView,
              touch.window === innerScrollView.window,
              let touchedView = touch.view,
              touchedView === innerScrollView
                || touchedView.isDescendant(of: innerScrollView) else {
            return false
        }
        let location = touch.location(in: innerScrollView)
        return innerScrollView.bounds.contains(location)
    }

    func gestureRecognizerShouldBegin(
        _ gestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === calendarPanRecognizer,
              let panGestureRecognizer = gestureRecognizer
                as? UIPanGestureRecognizer,
              let coordinateView = isHeaderTouch ? headerView : innerScrollView else {
            return false
        }
        let velocity = panGestureRecognizer.velocity(in: coordinateView)
        let direction = hypot(velocity.x, velocity.y) > 0.5
            ? velocity
            : panGestureRecognizer.translation(in: coordinateView)
        return abs(direction.y) > abs(direction.x)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === calendarPanRecognizer else {
            return false
        }
        if isHeaderTouch {
            // Observe alongside SwiftUI's title drag, but keep the outer page
            // waiting on this recognizer's existing failure dependency.
            return otherGestureRecognizer !== outerScrollView?.panGestureRecognizer
        }
        return otherGestureRecognizer === innerScrollView?.panGestureRecognizer
    }

}

private struct CalendarNestedScrollPriorityBridge: UIViewRepresentable {
    var protectsHeader = false

    final class Coordinator {
        private let protectsHeader: Bool
        private let owner = NSObject()
        private weak var installedArbitrator: CalendarScrollGestureArbitrator?
        private var isInstallationScheduled = false

        init(protectsHeader: Bool) {
            self.protectsHeader = protectsHeader
        }

        var needsInstallation: Bool {
            installedArbitrator == nil
        }

        func scheduleInstallation(from markerView: UIView) {
            guard !isInstallationScheduled else { return }
            isInstallationScheduled = true
            DispatchQueue.main.async { [weak self, weak markerView] in
                guard let self else { return }
                self.isInstallationScheduled = false
                guard let markerView else { return }
                self.installIfPossible(from: markerView)
            }
        }

        private func installIfPossible(from markerView: UIView) {
            var scrollViews: [UIScrollView] = []
            var ancestor = markerView.superview
            while let view = ancestor, scrollViews.count < 2 {
                if let scrollView = view as? UIScrollView {
                    scrollViews.append(scrollView)
                }
                ancestor = view.superview
            }

            let outerScrollView: UIScrollView
            if protectsHeader {
                guard let pageScrollView = scrollViews.first else { return }
                outerScrollView = pageScrollView
            } else {
                guard scrollViews.count == 2 else { return }
                outerScrollView = scrollViews[1]
            }

            let arbitrator: CalendarScrollGestureArbitrator
            if let installed = objc_getAssociatedObject(
                outerScrollView,
                &CalendarScrollGestureAssociation.key
            ) as? CalendarScrollGestureArbitrator {
                arbitrator = installed
            } else {
                arbitrator = CalendarScrollGestureArbitrator(
                    outerScrollView: outerScrollView
                )
                objc_setAssociatedObject(
                    outerScrollView,
                    &CalendarScrollGestureAssociation.key,
                    arbitrator,
                    .OBJC_ASSOCIATION_RETAIN_NONATOMIC
                )
            }

            if installedArbitrator !== arbitrator {
                installedArbitrator?.deactivate(owner: owner)
            }
            if protectsHeader {
                arbitrator.activateHeader(markerView, owner: owner)
            } else {
                arbitrator.activate(innerScrollView: scrollViews[0], owner: owner)
            }
            installedArbitrator = arbitrator
        }

        func deactivate() {
            installedArbitrator?.deactivate(owner: owner)
            installedArbitrator = nil
        }
    }
}

private final class CalendarNestedScrollMarkerView: UIView {
    var hierarchyDidChange: ((UIView) -> Void)?

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        hierarchyDidChange?(self)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        hierarchyDidChange?(self)
    }
}

private extension CalendarNestedScrollPriorityBridge {
    func makeCoordinator() -> Coordinator {
        Coordinator(protectsHeader: protectsHeader)
    }

    func makeUIView(context: Context) -> UIView {
        let markerView = CalendarNestedScrollMarkerView(frame: .zero)
        markerView.isUserInteractionEnabled = false
        markerView.hierarchyDidChange = { [weak coordinator = context.coordinator] view in
            coordinator?.scheduleInstallation(from: view)
        }
        context.coordinator.scheduleInstallation(from: markerView)
        return markerView
    }

    func updateUIView(_ markerView: UIView, context: Context) {
        if context.coordinator.needsInstallation {
            context.coordinator.scheduleInstallation(from: markerView)
        }
    }

    static func dismantleUIView(
        _ markerView: UIView,
        coordinator: Coordinator
    ) {
        (markerView as? CalendarNestedScrollMarkerView)?.hierarchyDidChange = nil
        coordinator.deactivate()
    }
}
#endif

enum IPadTracksWorkspaceLayout {
    static let minimumHeaderHeight = ShutterMapDesign.workspaceHeaderHeight
    static let contentInsets = EdgeInsets(
        top: IPadWorkspaceLayout.pageTopInset, leading: 0,
        bottom: IPadWorkspaceLayout.pageBottomInset, trailing: 0
    )
    static var verticalContentInset: CGFloat { contentInsets.top + contentInsets.bottom }
}

struct TracksView: View {
    @State private var workspaceCalendarHeight: CGFloat = 400
    @State private var workspaceSidebarHeaderHeight: CGFloat = IPadTracksWorkspaceLayout.minimumHeaderHeight
    @State private var workspaceMapHeaderHeight: CGFloat = IPadTracksWorkspaceLayout.minimumHeaderHeight
    @ScaledMetric(relativeTo: .body) private var workspaceMinimumHistoryHeight: CGFloat = 160
    @ScaledMetric(relativeTo: .body) private var workspaceDuoMinimumHistoryHeight: CGFloat = 144
    @ScaledMetric(relativeTo: .body) private var workspaceMinimumMapHeight: CGFloat = 240
    @EnvironmentObject private var store: TrackStore
    @EnvironmentObject private var cloud: CloudSyncService
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    @Environment(\.duoUsesSingleScreen) private var duoUsesSingleScreen
    @Environment(\.locale) private var locale
    @Environment(\.selectedGPXExportTrack) private var selectedGPXExportTrack
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    #endif
    @State private var selectedTrackID: DayTrack.ID?
    @State private var navigationPath: [DayTrack.ID] = []
    @State private var visibleCalendarMonth = TrackCalendarData.startOfMonth(containing: Date())
    @State private var isImportingGPX = false
    @State private var monthContext: TrackMonthContext = .empty
    @State private var handledTrackTimeZoneChangeGeneration: UInt64 = 0
    @State private var skipsNextSelectedMonthUpdate = false
    private let presentation: TracksPresentation
    private let calendar = Calendar.autoupdatingCurrent

    init(presentation: TracksPresentation = .standalone) {
        self.presentation = presentation
    }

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
        Group {
            #if os(iOS)
            if presentation == .workspace {
                workspace
            } else if isDuoWorkspace {
                GeometryReader { window in
                    adaptivePhoneBrowser(usesDuoWorkspaceColumns: !duoUsesSingleScreen
                        && !IPadWorkspaceLayout.usesStackedContent(for: window.size.width,
                            usesAccessibilityLayout: dynamicTypeSize.isAccessibilitySize))
                }
            } else {
                adaptivePhoneBrowser(usesDuoWorkspaceColumns: false)
            }
            #else
            if presentation == .workspace {
                workspace
            } else if store.isLoadingHistory {
                loadingTracksView
            } else if store.dayTracks.isEmpty {
                emptyTracksView
            } else {
                tracksBrowser
            }
            #endif
        }
        .onAppear {
            #if os(iOS)
            if selectedTrackID == nil, let restoredDay = selectedGPXExportTrack?.wrappedValue {
                selectedTrackID = restoredDay
                visibleCalendarMonth = TrackCalendarData.startOfMonth(containing: restoredDay)
            }
            #endif
            store.refreshTrackIndexForCurrentTimeZone()
            applyTrackTimeZoneChangeIfNeeded(store.trackTimeZoneChange)
            rebuildMonthContext(revision: store.changeRevision)
            reconcileSelection()
            #if os(iOS)
            selectedGPXExportTrack?.wrappedValue = selectedTrackID
            #endif
        }
        .onChange(of: store.trackTimeZoneChange) { _, change in
            applyTrackTimeZoneChangeIfNeeded(change)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            // Calendar updates its preferences automatically, but the cached
            // weekday header and date grid also need checking on return.
            rebuildMonthContext(revision: store.changeRevision)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSLocale.currentLocaleDidChangeNotification
            )
            .receive(on: DispatchQueue.main)
        ) { _ in
            rebuildMonthContext(revision: store.changeRevision)
        }
        .onChange(of: store.changeRevision) { _, revision in
            rebuildMonthContext(revision: revision)
            reconcileSelection()
        }
        .onChange(of: selectedTrackID) { _, day in
            #if os(iOS)
            selectedGPXExportTrack?.wrappedValue = day
            #endif
            if skipsNextSelectedMonthUpdate {
                skipsNextSelectedMonthUpdate = false
                return
            }
            if let day {
                visibleCalendarMonth = TrackCalendarData.startOfMonth(containing: day)
            }
        }
        .onChange(of: visibleCalendarMonth) { _, _ in
            updateMonthContextForVisibleMonth(revision: store.changeRevision)
        }
    }

    #if os(iOS)
    // Keep one navigation container and one detail view as an iPhone window
    // changes size. In particular, an expanded phone must not replace the
    // TabView with the iPad workspace or lose its current map selection.
    private func adaptivePhoneBrowser(usesDuoWorkspaceColumns: Bool) -> some View {
        let adaptivePhoneSizeClass: UserInterfaceSizeClass?
        if isDuoWorkspace {
            adaptivePhoneSizeClass = usesDuoWorkspaceColumns ? .regular : .compact
        } else {
            adaptivePhoneSizeClass = dynamicTypeSize.isAccessibilitySize ? .compact : horizontalSizeClass
        }
        let dateTitle = store.isLoadingHistory ? nil : selectedTrack?.day.formatted(date: .abbreviated, time: .omitted)
        let fitsDateInToolbar = isDuoWorkspace && !usesDuoWorkspaceColumns && dateTitle != nil
            && locale.language.languageCode == .chinese
        return NavigationSplitView(preferredCompactColumn: $preferredCompactColumn) {
            Group {
                if usesDuoWorkspaceColumns {
                    workspaceSidebar(headerHeight: workspaceHeaderHeight, showsActions: false)
                        .padding(.horizontal, IPadWorkspaceLayout.pageHorizontalInset)
                        .containerBackground(ShutterMapDesign.workspaceBackgroundStyle, for: .navigation)
                } else if store.isLoadingHistory {
                    locationHistoryLoadingView
                } else {
                    trackList
                }
            }
            .modifier(DuoWorkspaceBottomAlignment(isEnabled: isDuoWorkspace))
            .navigationTitle("轨迹")
            .toolbarTitleDisplayMode(.inlineLarge)
            .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 360)
            .background(ShutterMapDesign.workspaceBackground)
            .toolbar {
                if !usesDuoWorkspaceColumns,
                   adaptivePhoneSizeClass != .regular || dynamicTypeSize.isAccessibilitySize {
                    standaloneActionsToolbarItem()
                }
            }
            .toolbar(usesDuoWorkspaceColumns ? .hidden : .automatic, for: .navigationBar)
        } detail: {
            VStack(spacing: 0) {
                if usesDuoWorkspaceColumns {
                    workspaceMapHeader(showsActions: true)
                        .frame(height: workspaceHeaderHeight)
                        .padding(.horizontal, IPadWorkspaceLayout.pageHorizontalInset)
                }

                // This detail stays in the same slot while the optional wide
                // header appears. Folding only changes its surrounding chrome.
                Group {
                    if store.isLoadingHistory {
                        locationHistoryLoadingView
                    } else if let selectedTrack {
                        DayTrackMapView(track: selectedTrack)
                            .id(selectedTrack.id)
                    } else if let error = store.persistenceError {
                        TrackHistoryStorageErrorView(message: error)
                    } else {
                        ContentUnavailableView("还没有轨迹", systemImage: "location.slash",
                            description: emptyTrackGuidance)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(usesDuoWorkspaceColumns
                    ? ShutterMapDesign.workspaceCardBackground : AnyShapeStyle(Color.clear))
                .clipShape(RoundedRectangle(
                    cornerRadius: usesDuoWorkspaceColumns
                        ? ShutterMapDesign.workspaceCardCornerRadius : 0,
                    style: .continuous
                ))
                .padding(.horizontal, usesDuoWorkspaceColumns
                    ? IPadWorkspaceLayout.pageHorizontalInset : 0)
                .padding(.bottom, usesDuoWorkspaceColumns
                    ? IPadWorkspaceLayout.pageBottomInset : 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if usesDuoWorkspaceColumns {
                    ShutterMapDesign.workspaceCanvasBackground
                }
            }
            .modifier(DuoWorkspaceBottomAlignment(isEnabled: isDuoWorkspace))
            .navigationTitle(fitsDateInToolbar ? "" : dateTitle ?? L10n.text("轨迹"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // The folded Duo shares this bar with system status. Fit the
                // Chinese year, month and day in the space the title receives.
                if fitsDateInToolbar, let dateTitle {
                    ToolbarItem(placement: .principal) {
                        Text(dateTitle)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                if !usesDuoWorkspaceColumns {
                    standaloneActionsToolbarItem()
                }
            }
            .toolbar(usesDuoWorkspaceColumns ? .hidden : .automatic, for: .navigationBar)
        }
        .navigationSplitViewStyle(.balanced)
        // Large accessibility text needs the full page width for dates and
        // controls, even when the device otherwise offers regular columns.
        .environment(\.horizontalSizeClass, adaptivePhoneSizeClass)
    }

    #endif

    private func openTrack(_ day: DayTrack.ID) {
        selectedTrackID = day
        #if os(iOS)
        preferredCompactColumn = .detail
        #else
        navigationPath = [day]
        #endif
    }

    private var workspace: some View {
        GeometryReader { geometry in
            let contentWidth = max(0, geometry.size.width - 2 * IPadWorkspaceLayout.pageHorizontalInset)
            let usesStackedContent = IPadWorkspaceLayout.usesStackedContent(
                for: contentWidth,
                usesAccessibilityLayout: dynamicTypeSize.isAccessibilitySize
            )
            #if os(iOS)
            let usesCompactWorkspaceSpacing = isDuoWorkspace && usesStackedContent
                && horizontalSizeClass == .compact
                && !dynamicTypeSize.isAccessibilitySize
            let preservesVerticalScrollAxis = isDuoWorkspace
            #else
            let usesCompactWorkspaceSpacing = false
            let preservesVerticalScrollAxis = false
            #endif
            let responsiveLayout = usesStackedContent
                ? AnyLayout(VStackLayout(spacing: IPadWorkspaceLayout.columnSpacing))
                : AnyLayout(HStackLayout(spacing: IPadWorkspaceLayout.columnSpacing))

            let resolvedSidebarHeaderHeight = usesStackedContent
                ? workspaceSidebarHeaderHeight : workspaceHeaderHeight
            let resolvedMapHeaderHeight = usesStackedContent
                ? workspaceMapHeaderHeight : workspaceHeaderHeight
            let sidebarHeight = stackedSidebarHeight(
                for: geometry.size.height,
                headerHeight: resolvedSidebarHeaderHeight,
                usesCompactWorkspaceSpacing: usesCompactWorkspaceSpacing
            )
            let minimumMapPaneHeight = resolvedMapHeaderHeight + workspaceMinimumMapHeight
                + IPadTracksWorkspaceLayout.verticalContentInset
            let contentHeight = max(
                geometry.size.height,
                usesStackedContent
                    ? sidebarHeight + minimumMapPaneHeight + IPadWorkspaceLayout.columnSpacing
                    : max(sidebarHeight, minimumMapPaneHeight)
            )
            // Keep the same view hierarchy when resizing. A short stacked
            // workspace scrolls as a page instead of crushing the date list.
            ScrollViewReader { proxy in
                // Duo keeps a vertical axis while unfolding so the previous
                // stacked page offset can be reset after the wide layout lands.
                // A fitting wide page still has no bounce or scroll range.
                ScrollView(preservesVerticalScrollAxis || usesStackedContent
                           || contentHeight > geometry.size.height ? .vertical : []) {
                    VStack(spacing: 0) {
                        Color.clear
                            .frame(height: 0)
                            .id("tracks.workspace-top")
                            .accessibilityHidden(true)

                        responsiveLayout {
                            workspaceSidebar(headerHeight: resolvedSidebarHeaderHeight,
                                             showsActions: usesStackedContent,
                                             usesCompactWorkspaceSpacing: usesCompactWorkspaceSpacing)
                                .frame(
                                    width: usesStackedContent
                                        ? nil
                                        : workspaceSidebarWidth(for: contentWidth),
                                    height: usesStackedContent ? sidebarHeight : nil
                                )
                            workspaceMap(headerHeight: resolvedMapHeaderHeight,
                                         showsActions: !usesStackedContent)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(height: contentHeight)
                    }
                    .padding(.horizontal, IPadWorkspaceLayout.pageHorizontalInset)
                }
                .scrollIndicators(usesCompactWorkspaceSpacing ? .hidden : .automatic)
                .scrollBounceBehavior(.basedOnSize)
                .background(ShutterMapDesign.workspaceCanvasBackground)
                .task(id: usesStackedContent) {
                    guard preservesVerticalScrollAxis, !usesStackedContent else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        proxy.scrollTo("tracks.workspace-top", anchor: .top)
                    }
                }
            }
        }
    }

    private func workspaceSidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        min(max(totalWidth * 0.42, 280), 320)
    }

    private var workspaceHeaderHeight: CGFloat {
        max(workspaceSidebarHeaderHeight, workspaceMapHeaderHeight)
    }

    private func stackedSidebarHeight(
        for totalHeight: CGFloat,
        headerHeight: CGFloat,
        usesCompactWorkspaceSpacing: Bool = false
    ) -> CGFloat {
        let calendarHeight = store.isLoadingHistory || store.dayTracks.isEmpty
            ? 0 : workspaceCalendarHeight + ShutterMapDesign.trackSectionSpacing
        let minimumHeight = headerHeight + IPadTracksWorkspaceLayout.verticalContentInset
            + calendarHeight + workspaceHistoryMinimumHeight(
                usesCompactWorkspaceSpacing: usesCompactWorkspaceSpacing
            )
        if usesCompactWorkspaceSpacing { return minimumHeight }
        return max(minimumHeight, totalHeight * 0.58)
    }

    private func workspaceHistoryMinimumHeight(usesCompactWorkspaceSpacing: Bool) -> CGFloat {
        usesCompactWorkspaceSpacing ? workspaceDuoMinimumHistoryHeight : workspaceMinimumHistoryHeight
    }

    private var usesCompactWorkspaceCalendarSpacing: Bool {
        #if os(iOS)
        isDuoWorkspace && !dynamicTypeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    private func workspaceSidebar(
        headerHeight: CGFloat,
        showsActions: Bool,
        usesCompactWorkspaceSpacing: Bool = false
    ) -> some View {
        let headerLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        return VStack(spacing: 0) {
            headerLayout {
                Text("轨迹")
                    .font(ShutterMapDesign.workspaceTitleFont)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("tracks.workspace-title")
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 0)
                }
                if showsActions {
                    workspaceHeaderActions
                }
            }
            .padding(.horizontal, IPadTracksWorkspaceLayout.contentInsets.leading)
            .padding(.vertical, 6)
            .frame(minHeight: IPadTracksWorkspaceLayout.minimumHeaderHeight)
            .fixedSize(horizontal: false, vertical: true)
            // Measure intrinsic height before applying the shared side-by-side
            // height, so a wider window or smaller text can shrink it again.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard height > 0, height != workspaceSidebarHeaderHeight else { return }
                workspaceSidebarHeaderHeight = height
            }
            .frame(height: headerHeight)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("tracks.workspace-sidebar-header")

            workspaceSidebarContent(usesCompactWorkspaceSpacing: usesCompactWorkspaceSpacing)
                .padding(IPadTracksWorkspaceLayout.contentInsets)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func workspaceSidebarContent(usesCompactWorkspaceSpacing: Bool) -> some View {
        VStack(spacing: ShutterMapDesign.trackSectionSpacing) {
            if !store.isLoadingHistory, !store.dayTracks.isEmpty {
                TrackCalendarView(
                    tracksByDay: tracksByID,
                    availableMonths: availableMonths,
                    weekdaySymbols: monthContext.weekdaySymbols,
                    monthGridDates: monthContext.monthGridDates,
                    selectedDay: $selectedTrackID,
                    visibleMonth: $visibleCalendarMonth,
                    stabilizesGridHeight: true,
                    usesInteractiveMonthTransition: true,
                    usesWorkspaceAppearance: true,
                    usesCompactWorkspaceSpacing: usesCompactWorkspaceSpacing
                        || usesCompactWorkspaceCalendarSpacing,
                    contentInsets: EdgeInsets(
                        top: 0,
                        leading: 20,
                        bottom: 12,
                        trailing: 20
                    )
                ) { day in
                    selectedTrackID = day
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.size.height
                } action: { height in
                    workspaceCalendarHeight = height
                }
                .modifier(TrackSectionCardStyle())
                .accessibilityIdentifier("tracks.calendar-card")
            }

            ShutterMapWorkspaceCard(
                contentHorizontalPadding: 0
            ) {
                workspaceHistoryPanel
            }
            .containerShape(RoundedRectangle(
                cornerRadius: ShutterMapDesign.workspaceCardCornerRadius,
                style: .continuous
            ))
            .accessibilityIdentifier("tracks.history-card")
            .frame(minHeight: workspaceHistoryMinimumHeight(
                usesCompactWorkspaceSpacing: usesCompactWorkspaceSpacing
            ))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var workspaceHistoryPanel: some View {
        VStack(spacing: 0) {
            if store.isLoadingHistory {
                locationHistoryLoadingView
            } else if store.dayTracks.isEmpty, let error = store.persistenceError {
                TrackHistoryStorageErrorView(message: error)
            } else if store.dayTracks.isEmpty {
                ContentUnavailableView(
                    "还没有轨迹",
                    systemImage: "location.slash",
                    description: emptyTrackGuidance
                )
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
                .listStyle(.plain)
                #if os(iOS)
                .scrollIndicators(.hidden)
                #endif
                .scrollContentBackground(.hidden)
                .contentMargins(.vertical, 8, for: .scrollContent)
                .background(.clear)
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func workspaceMap(headerHeight: CGFloat, showsActions: Bool) -> some View {
        VStack(spacing: 0) {
            workspaceMapHeader(showsActions: showsActions)
                .frame(height: headerHeight)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("tracks.workspace-map-header")

            ZStack {
                workspaceMapContent
            }
            .frame(maxWidth: .infinity, minHeight: workspaceMinimumMapHeight, maxHeight: .infinity)
            .modifier(TrackSectionCardStyle())
            .padding(IPadTracksWorkspaceLayout.contentInsets)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func workspaceMapHeader(showsActions: Bool) -> some View {
        let headerLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return headerLayout {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    Text(selectedTrack?.day.formatted(date: .complete, time: .omitted)
                         ?? L10n.text("轨迹地图"))
                } else {
                    ViewThatFits(in: .horizontal) {
                        Text(selectedTrack?.day.formatted(date: .complete, time: .omitted)
                             ?? L10n.text("轨迹地图"))
                            .fixedSize(horizontal: true, vertical: false)
                        Text(selectedTrack?.day.formatted(date: .abbreviated, time: .omitted)
                             ?? L10n.text("轨迹地图"))
                    }
                }
            }
                .font(ShutterMapDesign.workspaceTitleFont)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(0.8)
                .accessibilityLabel(selectedTrack?.day.formatted(date: .complete, time: .omitted)
                                    ?? L10n.text("轨迹地图"))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("tracks.workspace-selected-day")
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 0)
            }
            if showsActions {
                workspaceHeaderActions
            }
        }
        .padding(.horizontal, IPadTracksWorkspaceLayout.contentInsets.leading)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: IPadTracksWorkspaceLayout.minimumHeaderHeight, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            guard height > 0, height != workspaceMapHeaderHeight else { return }
            workspaceMapHeaderHeight = height
        }
    }

    private var workspaceHeaderActions: some View {
        HStack(spacing: ShutterMapDesign.workspaceActionSpacing) {
            if dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 0)
            }
            WorkspaceSyncButtonSpace()
        }
    }

    @ViewBuilder
    private var workspaceMapContent: some View {
        if store.isLoadingHistory {
            locationHistoryLoadingView
        } else if let selectedTrack {
            DayTrackMapView(track: selectedTrack)
            .id(selectedTrack.id)
        } else if let error = store.persistenceError {
            TrackHistoryStorageErrorView(message: error)
        } else {
            ContentUnavailableView(
                cloud.status == .syncing
                    ? L10n.text("正在读取 iCloud")
                    : L10n.text("选择一天"),
                systemImage: cloud.status == .syncing ? "icloud.and.arrow.down" : "map",
                description: Text(
                    cloud.status == .syncing
                        ? L10n.text("同步完成后会自动显示最新日期。")
                        : L10n.text("在左侧选择日期查看当天轨迹。")
                )
            )
        }
    }

    private var tracksBrowser: some View {
                NavigationStack(path: $navigationPath) {
            trackList
                .navigationTitle("轨迹")
                #if os(iOS)
                .toolbarTitleDisplayMode(.inlineLarge)
                #endif
                .navigationDestination(for: DayTrack.ID.self) { day in
                    if let track = tracksByID[day] {
                        trackDetail(track)
                            .onAppear {
                                selectedTrackID = day
                            }
                    } else {
                        ContentUnavailableView("找不到轨迹", systemImage: "calendar.badge.exclamationmark")
                    }
                }
                .toolbar {
                    standaloneActionsToolbarItem()
                }
        }
    }

    private var emptyTrackGuidance: Text {
        if LocalLocationCapture.isSupported {
            Text("导入 GPX，或在 iPhone 上开启全天候低功耗或定时定位。")
        } else {
            Text("导入 GPX，或通过 iCloud 同步 iPhone 记录的地点。")
        }
    }

    private var emptyTracksView: some View {
        NavigationStack {
            Group {
                if let error = store.persistenceError {
                    TrackHistoryStorageErrorView(message: error)
                } else {
                    ContentUnavailableView(
                        "还没有轨迹",
                        systemImage: "location.slash",
                        description: emptyTrackGuidance
                    )
                }
            }
            #if os(iOS)
            .background {
                ShutterMapDesign.workspaceBackground
                    .ignoresSafeArea(.container)
            }
            #endif
            .navigationTitle("轨迹")
            #if os(iOS)
            .toolbarTitleDisplayMode(.inlineLarge)
            #endif
            .toolbar {
                standaloneActionsToolbarItem()
            }
        }
    }

    private var loadingTracksView: some View {
        NavigationStack {
            locationHistoryLoadingView
                #if os(iOS)
                .background {
                    ShutterMapDesign.workspaceBackground
                        .ignoresSafeArea(.container)
                }
                #endif
                .navigationTitle("轨迹")
                #if os(iOS)
                .toolbarTitleDisplayMode(.inlineLarge)
                .toolbar {
                    standaloneActionsToolbarItem()
                }
                #endif
        }
    }

    @ToolbarContentBuilder
    private func standaloneActionsToolbarItem() -> some ToolbarContent {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .primaryAction) {
                standaloneHeaderActions
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) {
                standaloneHeaderActions
            }
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            WorkspaceSyncButton()
        }
        #endif
    }

    #if os(iOS)
    private var standaloneHeaderActions: some View {
        HStack(spacing: 0) {
            WorkspaceSyncButton(hitAreaSize: ShutterMapDesign.workspaceToolbarButtonSize,
                                usesWorkspaceGlassStyle: true)
        }
        // Follow the calendar action's corner inset, while leaving the
        // circular button and its touch target square inside the toolbar.
        .padding(.trailing, ShutterMapDesign.trackCardActionInset)
    }
    #endif

    private var locationHistoryLoadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在载入地点…")
                .font(.headline)
            Text("载入完成后会显示轨迹和可用地点。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var trackList: some View {
        if store.dayTracks.isEmpty, let error = store.persistenceError {
            TrackHistoryStorageErrorView(message: error)
        } else if store.dayTracks.isEmpty {
            ContentUnavailableView(
                "还没有轨迹",
                systemImage: "location.slash",
                description: emptyTrackGuidance
            )
        } else {
            List {
                Section {
                    TrackCalendarView(
                        tracksByDay: tracksByID,
                        availableMonths: availableMonths,
                        weekdaySymbols: monthContext.weekdaySymbols,
                        monthGridDates: monthContext.monthGridDates,
                        selectedDay: $selectedTrackID,
                        visibleMonth: $visibleCalendarMonth,
                        stabilizesGridHeight: true,
                        usesInteractiveMonthTransition: true,
                        contentInsets: EdgeInsets(
                            top: 8,
                            leading: 20,
                            bottom: 12,
                            trailing: 20
                        )
                    ) { day in
                        openTrack(day)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowInsets(
                        EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
                    )
                    .listRowSeparator(.hidden)
                    .listRowBackground(TrackListSectionBackground())
                }

                Section {
                    if visibleMonthTracks.isEmpty {
                        Text("本月没有轨迹")
                            .foregroundStyle(.secondary)
                            .listRowSeparator(.hidden)
                            .listRowBackground(TrackListSectionBackground())
                    } else {
                        ForEach(visibleMonthTracks) { track in
                            Button {
                                openTrack(track.id)
                            } label: {
                                HStack(spacing: 12) {
                                    TrackDayRowContent(track: track)
                                        .foregroundStyle(.primary)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .buttonStyle(TrackDayNavigationButtonStyle())
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier(
                                "tracks.day-row-\(Int(track.day.timeIntervalSince1970))"
                            )
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(
                                top: 4, leading: 0,
                                bottom: 4, trailing: 0
                            ))
                            .listRowBackground(TrackListSectionBackground(
                                roundsTop: track.id == visibleMonthTracks.first?.id,
                                roundsBottom: track.id == visibleMonthTracks.last?.id
                            ))
                        }
                    }
                }
            }
            .modifier(StandaloneTracksListStyle())
            .accessibilityIdentifier("tracks.page-scroll")
        }
    }

    private func trackDetail(_ track: DayTrack) -> some View {
        DayTrackMapView(track: track)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(track.day.formatted(date: .abbreviated, time: .omitted))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            standaloneActionsToolbarItem()
        }
    }

    private func reconcileSelection() {
        let validIDs = monthContext.trackIDs
        #if os(iOS)
        if presentation == .standalone,
           isDuoWorkspace || dynamicTypeSize.isAccessibilitySize || horizontalSizeClass == .compact,
           !store.isLoadingHistory, let selectedTrackID,
           !validIDs.contains(selectedTrackID) {
            // A day can disappear while the Duo is expanded or on another tab.
            // Its next compact presentation should start at the calendar.
            preferredCompactColumn = .sidebar
        }
        #endif
        let reconciled = TrackSelectionPolicy.reconciledSelection(
            current: selectedTrackID,
            trackIDs: validIDs
        )
        let selectionChanged = reconciled != selectedTrackID
        selectedTrackID = reconciled

        if selectionChanged, let reconciled {
            visibleCalendarMonth = TrackCalendarData.startOfMonth(containing: reconciled)
        }

        navigationPath.removeAll { !validIDs.contains($0) }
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
        navigationPath = navigationPath.compactMap { pathDay in
            if pathDay == previousSelection {
                return reconciledSelection
            }
            guard let rebasedPathDay = TrackSelectionPolicy.rebasedCalendarDay(
                pathDay,
                from: previousTimeZone,
                to: currentTimeZone,
                calendar: calendar
            ), rebuiltContext.trackIDs.contains(rebasedPathDay) else {
                return nil
            }
            return rebasedPathDay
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

    private func updateMonthContextForVisibleMonth(revision: UInt64) {
        let currentCalendarSignature = TrackCalendarSignature(
            calendar: calendar
        )
        let normalizedMonth = TrackCalendarData.startOfMonth(
            containing: visibleCalendarMonth,
            calendar: calendar
        )
        guard normalizedMonth != monthContext.visibleMonth
                || currentCalendarSignature != monthContext.calendarSignature
        else { return }

        if monthContext.revision == revision,
           currentCalendarSignature == monthContext.calendarSignature {
            monthContext = monthContext.updatingVisibleMonth(
                to: normalizedMonth,
                calendar: calendar
            )
        } else {
            rebuildMonthContext(revision: revision)
        }
    }
}

enum TrackCalendarData {
    static let gestureRecognitionDistance: CGFloat = 10
    static let monthSwitchDistance: CGFloat = 28

    static func startOfMonth(
        containing date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        // A year is relative to its era in calendars such as the Japanese
        // calendar. Reconstructing only year/month can move a historical date.
        monthInterval(containing: date, calendar: calendar)?.start
            ?? calendar.startOfDay(for: date)
    }

    private static func monthInterval(
        containing date: Date,
        calendar: Calendar
    ) -> DateInterval? {
        guard calendar.identifier == .islamic else {
            return calendar.dateInterval(of: .month, for: date)
        }

        // ICU's astronomical Islamic month interval can disagree with its
        // components at local midnight. Keep the same civil-day identities as
        // TrackStore, and find boundaries from the displayed month components.
        let day = calendar.startOfDay(for: date)
        let fields: Set<Calendar.Component> = [.era, .year, .month, .isLeapMonth]
        let identity = calendar.dateComponents(fields, from: day)
        func belongsToMonth(_ candidate: Date) -> Bool {
            calendar.dateComponents(fields, from: candidate) == identity
        }
        func shiftedDay(_ candidate: Date, by offset: Int) -> Date? {
            calendar.date(byAdding: .day, value: offset, to: candidate).map {
                calendar.startOfDay(for: $0)
            }
        }

        let nominal = calendar.dateInterval(of: .month, for: day)
        var start = min(calendar.startOfDay(for: nominal?.start ?? day), day)
        // An Islamic month has at most 30 days. Bound correction even if a
        // future Foundation implementation returns an unusable interval.
        for _ in 0..<35 {
            if belongsToMonth(start) { break }
            guard let next = shiftedDay(start, by: 1), next > start, next <= day
            else { start = day; break }
            start = next
        }
        for _ in 0..<35 {
            guard let previous = shiftedDay(start, by: -1), previous < start,
                  belongsToMonth(previous) else { break }
            start = previous
        }

        guard let followingDay = shiftedDay(day, by: 1), followingDay > day else {
            return nil
        }
        var end = max(calendar.startOfDay(for: nominal?.end ?? followingDay), followingDay)
        for _ in 0..<35 {
            if !belongsToMonth(end) { break }
            guard let next = shiftedDay(end, by: 1), next > end else { return nil }
            end = next
        }
        for _ in 0..<35 {
            guard let previous = shiftedDay(end, by: -1), previous >= followingDay,
                  !belongsToMonth(previous) else { break }
            end = previous
        }
        guard belongsToMonth(start), !belongsToMonth(end), end > start else {
            return nil
        }
        return DateInterval(start: start, end: end)
    }

    static func gridDates(
        for month: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [Date?] {
        let monthStart = startOfMonth(containing: month, calendar: calendar)
        let firstDay: Date
        let dayCount: Int
        if calendar.identifier == .islamic {
            guard let interval = monthInterval(containing: monthStart, calendar: calendar),
                  let count = calendar.dateComponents(
                    [.day], from: interval.start, to: interval.end
                  ).day, count > 0 else { return [] }
            firstDay = interval.start
            dayCount = count
        } else {
            guard let dayRange = calendar.range(of: .day, in: .month, for: monthStart),
                  let first = calendar.date(
                bySetting: .day,
                value: dayRange.lowerBound,
                of: monthStart
                  ) else { return [] }
            firstDay = first
            dayCount = dayRange.count
        }

        let weekday = calendar.component(.weekday, from: firstDay)
        let leadingCount = (weekday - calendar.firstWeekday + 7) % 7
        let visibleCount = leadingCount + dayCount
        let trailingCount = (7 - (visibleCount % 7)) % 7
        guard let gridStart = calendar.date(
            byAdding: .day,
            value: -leadingCount,
            to: firstDay
        ) else {
            return []
        }

        // TrackStore keys each track by its civil day start. A grid anchored
        // on a skipped midnight can otherwise carry 01:00 into later cells.
        let dates = (0..<(visibleCount + trailingCount)).map { offset in
            calendar.date(byAdding: .day, value: offset, to: gridStart).map { calendar.startOfDay(for: $0) }
        }
        guard !hasAlignedWeekdays(dates, calendar: calendar) else { return dates }

        // A historical time-zone change can omit or repeat a whole civil day.
        // Keep ordinary months exactly as before, but reserve a blank weekday
        // slot for an omitted day instead of shifting every following date.
        return alignedMonthGridDates(containing: monthStart, calendar: calendar)
    }

    static func sixWeekGridDates(
        for month: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [Date?] {
        let dates = gridDates(for: month, calendar: calendar)
        guard dates.count < 42,
              let lastDate = dates.compactMap({ $0 }).last else {
            return dates
        }

        let additionalDates = (1...(42 - dates.count)).map { offset in
            calendar.date(byAdding: .day, value: offset, to: lastDate).map { calendar.startOfDay(for: $0) }
        }
        let extended = dates + additionalDates
        guard !hasAlignedWeekdays(extended, calendar: calendar) else { return extended }
        return appendingAlignedDays(to: dates, until: 42, calendar: calendar)
    }

    private static func weekdayColumn(for date: Date, calendar: Calendar) -> Int {
        (calendar.component(.weekday, from: date) - calendar.firstWeekday + 7) % 7
    }

    private static func hasAlignedWeekdays(
        _ dates: [Date?], calendar: Calendar
    ) -> Bool {
        dates.enumerated().allSatisfy { index, date in
            date.map { weekdayColumn(for: $0, calendar: calendar) == index % 7 } ?? true
        }
    }

    private static func adjacentCivilDay(
        to date: Date, direction: Int, calendar: Calendar
    ) -> Date? {
        // Civil midnights use the same time zone across display calendars.
        // Gregorian arithmetic avoids expensive historical lunar calculations.
        var civilCalendar = Calendar(identifier: .gregorian)
        civilCalendar.timeZone = calendar.timeZone
        // Do not repeatedly normalize a +1-day cursor: during a repeated day
        // startOfDay can resolve back to the same instant, as in Apia in 1892.
        // Probe from the original instant, and accept only a different day.
        for distance in 1...7 {
            guard let candidate = civilCalendar.date(
                byAdding: .day, value: distance * direction, to: date
            ) else { return nil }
            let day = civilCalendar.startOfDay(for: candidate)
            if direction > 0 ? day > date : day < date { return day }
        }
        return nil
    }

    private static func appendingAlignedDays(
        to dates: [Date?], until count: Int, calendar: Calendar
    ) -> [Date?] {
        var result = dates
        guard var previous = dates.compactMap({ $0 }).last else { return result }
        while result.count < count {
            guard let next = adjacentCivilDay(
                to: previous, direction: 1, calendar: calendar
            ) else { return result }
            let gap = (weekdayColumn(for: next, calendar: calendar)
                - result.count % 7 + 7) % 7
            result.append(contentsOf: repeatElement(nil, count: min(gap, count - result.count)))
            if result.count < count { result.append(next) }
            previous = next
        }
        return result
    }

    private static func alignedMonthGridDates(
        containing month: Date, calendar: Calendar
    ) -> [Date?] {
        guard let interval = monthInterval(containing: month, calendar: calendar) else {
            return []
        }
        let leadingCount = weekdayColumn(for: interval.start, calendar: calendar)
        var dates = [Date?](repeating: nil, count: leadingCount)
        var previous = interval.start
        var column = leadingCount
        while column > 0 {
            guard let day = adjacentCivilDay(
                to: previous, direction: -1, calendar: calendar
            ) else { break }
            let distance = (weekdayColumn(for: previous, calendar: calendar)
                - weekdayColumn(for: day, calendar: calendar) + 7) % 7
            column -= distance == 0 ? 7 : distance
            guard column >= 0 else { break }
            dates[column] = day
            previous = day
        }

        var day = interval.start
        // All supported calendar months fit within this bound, including a
        // historical repeated day. Keep correction bounded if Foundation fails.
        for _ in 0..<40 {
            guard day < interval.end else { break }
            let gap = (weekdayColumn(for: day, calendar: calendar)
                - dates.count % 7 + 7) % 7
            dates.append(contentsOf: repeatElement(nil, count: gap))
            dates.append(day)
            guard let next = adjacentCivilDay(
                to: day, direction: 1, calendar: calendar
            ) else { return [] }
            day = next
        }
        guard day >= interval.end else { return [] }
        let count = ((dates.count + 6) / 7) * 7
        return appendingAlignedDays(to: dates, until: count, calendar: calendar)
    }

    static func continuousMonthGridDates(
        for month: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [Date?] {
        let monthStart = startOfMonth(containing: month, calendar: calendar)
        guard let interval = monthInterval(containing: monthStart, calendar: calendar) else {
            return []
        }
        return gridDates(for: monthStart, calendar: calendar).map { date in
            guard let date,
                  date >= interval.start, date < interval.end else {
                return nil
            }
            return date
        }
    }

    static func continuousMonthMissingRowCount(
        for month: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Int {
        let rowCount = continuousMonthGridDates(
            for: month,
            calendar: calendar
        ).count / 7
        guard rowCount > 0 else { return 0 }
        return max(0, 6 - rowCount)
    }

    static func weekdaySymbols(
        calendar: Calendar = .autoupdatingCurrent
    ) -> [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        guard symbols.count == 7 else { return symbols }
        let firstIndex = max(min(calendar.firstWeekday - 1, 6), 0)
        return Array(symbols[firstIndex...] + symbols[..<firstIndex])
    }

    static func inclusiveMonths(
        availableMonths: [Date],
        visibleMonth: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [Date] {
        let visible = startOfMonth(
            containing: visibleMonth,
            calendar: calendar
        )
        let normalizedAvailable = Array(Set(availableMonths.map {
            startOfMonth(containing: $0, calendar: calendar)
        })).sorted()

        guard let availableFirst = normalizedAvailable.first,
              let availableLast = normalizedAvailable.last else {
            return [visible]
        }

        let first = min(availableFirst, visible)
        let last = max(availableLast, visible)
        return CalendarMonthRenderWindow.months(
            in: first...last, around: visible, calendar: calendar
        )
    }

    static func adjacentMonth(
        by offset: Int,
        from visibleMonth: Date,
        availableMonths: [Date],
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        guard let destination = addingMonths(
            offset,
            to: startOfMonth(containing: visibleMonth, calendar: calendar),
            calendar: calendar
        ), let first = availableMonths.first,
           let last = availableMonths.last else {
            return nil
        }

        let month = startOfMonth(containing: destination, calendar: calendar)
        let firstMonth = startOfMonth(containing: first, calendar: calendar)
        let lastMonth = startOfMonth(containing: last, calendar: calendar)
        guard month >= firstMonth, month <= lastMonth else { return nil }
        return month
    }

    static func addingMonths(
        _ offset: Int,
        to date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        guard calendar.identifier == .islamic else {
            return calendar.date(byAdding: .month, value: offset, to: date)
        }
        var month = startOfMonth(containing: date, calendar: calendar)
        var remaining = offset
        while remaining != 0 {
            guard let interval = monthInterval(containing: month, calendar: calendar)
            else { return nil }
            if remaining > 0 {
                month = interval.end
                remaining -= 1
            } else {
                guard let previousDay = calendar.date(
                    byAdding: .day, value: -1, to: interval.start
                ) else { return nil }
                month = startOfMonth(containing: previousDay, calendar: calendar)
                remaining += 1
            }
        }
        return month
    }

    static func verticalMonthSwipeOffset(
        horizontal: CGFloat,
        vertical: CGFloat,
        minimumDistance: CGFloat = TrackCalendarData.monthSwitchDistance
    ) -> Int? {
        guard abs(vertical) >= minimumDistance,
              abs(vertical) > abs(horizontal) else {
            return nil
        }
        return vertical < 0 ? 1 : -1
    }

}

#if os(macOS)
@MainActor
final class MacCalendarScrollTarget {
    private(set) weak var scrollView: NSScrollView?
    private weak var owner: NSView?
    private var mouseDragOrigin: NSPoint?

    var isMouseDragging: Bool { mouseDragOrigin != nil }

    func update(from marker: NSView) {
        guard marker.window != nil, let scrollView = marker.enclosingScrollView else {
            clear(ifOwnedBy: marker)
            return
        }
        if self.scrollView !== scrollView { mouseDragOrigin = nil }
        owner = marker
        self.scrollView = scrollView
    }

    func clear(ifOwnedBy marker: NSView) {
        guard owner === marker else { return }
        owner = nil
        scrollView = nil
        mouseDragOrigin = nil
    }

    func beginMouseDrag() -> Bool {
        guard mouseDragOrigin == nil, let scrollView,
              scrollView.window != nil, scrollView.documentView != nil else { return false }
        mouseDragOrigin = scrollView.contentView.bounds.origin
        return true
    }

    func dragVertically(by translation: CGFloat) {
        guard translation.isFinite, let origin = mouseDragOrigin,
              let scrollView, let document = scrollView.documentView else { return }
        let direction: CGFloat = document.isFlipped ? -1 : 1
        scroll(to: NSPoint(x: origin.x, y: origin.y + direction * translation),
               in: scrollView)
    }

    func finishMouseDrag(rowStride: CGFloat) -> (offset: CGFloat, viewportHeight: CGFloat)? {
        guard mouseDragOrigin != nil else { return nil }
        defer { mouseDragOrigin = nil }
        guard let scrollView, let document = scrollView.documentView else { return nil }
        let clip = scrollView.contentView
        let maximum = max(0, document.frame.height - clip.bounds.height)
        let current = document.isFlipped
            ? clip.bounds.minY - document.frame.minY
            : document.frame.maxY - clip.bounds.maxY
        let aligned = CalendarRowSnapPolicy.alignedOffset(
            proposedOffset: current, rowStride: rowStride, maximumOffset: maximum
        )
        let y = document.isFlipped
            ? document.frame.minY + aligned
            : document.frame.maxY - clip.bounds.height - aligned
        scroll(to: NSPoint(x: clip.bounds.minX, y: y), in: scrollView)
        return (aligned, clip.bounds.height)
    }

    private func scroll(to origin: NSPoint, in scrollView: NSScrollView) {
        let clip = scrollView.contentView
        let constrained = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size))
        clip.scroll(to: constrained.origin)
        scrollView.reflectScrolledClipView(clip)
    }
}

private struct MacCalendarDateScrollReader: NSViewRepresentable {
    let target: MacCalendarScrollTarget

    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        marker.target = target
        return marker
    }

    func updateNSView(_ marker: Marker, context: Context) {
        if marker.target !== target {
            marker.target?.clear(ifOwnedBy: marker)
            marker.target = target
        }
        target.update(from: marker)
    }

    static func dismantleNSView(_ marker: Marker, coordinator: ()) {
        marker.target?.clear(ifOwnedBy: marker)
        marker.target = nil
    }

    final class Marker: NSView {
        var target: MacCalendarScrollTarget?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            target?.update(from: self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            target?.update(from: self)
        }

        override func layout() {
            super.layout()
            target?.update(from: self)
        }
    }
}

private struct MacCalendarHeaderScrollForwarder: NSViewRepresentable {
    let target: MacCalendarScrollTarget

    func makeNSView(context: Context) -> HeaderRegion {
        let view = HeaderRegion()
        view.target = target
        return view
    }

    func updateNSView(_ view: HeaderRegion, context: Context) {
        view.target = target
    }

    static func dismantleNSView(_ view: HeaderRegion, coordinator: ()) {
        view.stopMonitoring()
        view.target = nil
    }

    final class HeaderRegion: NSView {
        var target: MacCalendarScrollTarget?
        private var monitor: Any?
        private var ownsScrollGesture = false

        // Observe wheel events without occupying the title, arrows or drag hits.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            ownsScrollGesture = false
            guard window != nil else {
                stopMonitoring()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let forwarded = MainActor.assumeIsolated {
                    self?.forwardToDateScrollView(event) ?? false
                }
                return forwarded ? nil : event
            }
        }

        private func forwardToDateScrollView(_ event: NSEvent) -> Bool {
            guard let window, event.window === window,
                  !isHiddenOrHasHiddenAncestor,
                  let scrollView = target?.scrollView,
                  scrollView.window === window else {
                ownsScrollGesture = false
                return false
            }
            let phase = event.phase
            let momentum = event.momentumPhase
            let startsGesture = phase.contains(.began) || phase.contains(.mayBegin)
            let isOrdinaryWheel = phase.isEmpty && momentum.isEmpty
            // A new gesture (including an ordinary mouse-wheel event) belongs
            // to its current region, not the previous header flick.
            if startsGesture || isOrdinaryWheel {
                ownsScrollGesture = false
            }
            let continuesOwnedGesture = ownsScrollGesture
                && (!phase.isEmpty || !momentum.isEmpty)
            let point = convert(event.locationInWindow, from: nil)
            let isInsideHeader = bounds.contains(point) && visibleRect.contains(point)
            let canStartHere = isInsideHeader && (startsGesture || isOrdinaryWheel)
            guard canStartHere || continuesOwnedGesture else {
                return false
            }
            if startsGesture && isInsideHeader {
                ownsScrollGesture = true
            }
            // Preserve the original deltas, phases and timestamp so AppKit
            // supplies the same continuous movement/inertia as the date area.
            scrollView.scrollWheel(with: event)
            if phase.contains(.cancelled)
                || momentum.contains(.ended) || momentum.contains(.cancelled) {
                ownsScrollGesture = false
            }
            return true
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            ownsScrollGesture = false
        }
    }
}
#endif

enum CalendarPagerMonthStructureAction: Equatable {
    case preserveProgrammatic(Date, generation: UInt)
    case preserveQueued(Date)
    case preserveInteractive(Date)
    case alignAuthoritative(Date)
}

/// Keep the rendered stream independent of the complete selectable date range.
/// Sparse or mistimed GPX points must not allocate every intervening month.
enum CalendarMonthRenderWindow {
    static let maximumMonthCount = 25
    static let edgeBuffer = 3

    struct Update: Equatable {
        let months: [Date]
        let includesRangeEnd: Bool
    }

    static func months(
        in validRange: ClosedRange<Date>,
        around anchor: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [Date] {
        let reference = min(max(
            TrackCalendarData.startOfMonth(containing: anchor, calendar: calendar),
            validRange.lowerBound
        ), validRange.upperBound)
        let radius = maximumMonthCount / 2
        let proposedFirst = TrackCalendarData.addingMonths(-radius, to: reference, calendar: calendar)
            ?? validRange.lowerBound
        var first = max(TrackCalendarData.startOfMonth(
            containing: proposedFirst, calendar: calendar
        ), validRange.lowerBound)
        let proposedLast = TrackCalendarData.addingMonths(
            maximumMonthCount - 1, to: first, calendar: calendar
        ) ?? validRange.upperBound
        if proposedLast > validRange.upperBound {
            let shiftedFirst = TrackCalendarData.addingMonths(
                -(maximumMonthCount - 1), to: validRange.upperBound, calendar: calendar
            ) ?? validRange.lowerBound
            first = max(validRange.lowerBound, TrackCalendarData.startOfMonth(
                containing: shiftedFirst, calendar: calendar
            ))
        }
        return (0..<maximumMonthCount).compactMap { offset in
            guard let date = TrackCalendarData.addingMonths(offset, to: first, calendar: calendar)
            else { return nil }
            let month = TrackCalendarData.startOfMonth(containing: date, calendar: calendar)
            return validRange.contains(month) ? month : nil
        }
    }

    /// Keep both row identities and the final filler frozen throughout a gesture.
    /// A history update can change the legal range without moving its viewport.
    static func update(
        _ currentMonths: [Date],
        includesRangeEnd: Bool,
        around anchor: Date,
        in validRange: ClosedRange<Date>,
        isScrolling: Bool,
        onlyIfTargetIsMissing: Bool = false,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Update? {
        guard !isScrolling else { return nil }
        if onlyIfTargetIsMissing, currentMonths.contains(anchor) { return nil }
        let nextMonths = needsUpdate(currentMonths, around: anchor, in: validRange)
            ? months(in: validRange, around: anchor, calendar: calendar)
            : currentMonths
        let nextIncludesEnd = nextMonths.last == validRange.upperBound
        guard nextMonths != currentMonths || nextIncludesEnd != includesRangeEnd
        else { return nil }
        return Update(months: nextMonths, includesRangeEnd: nextIncludesEnd)
    }

    static func needsUpdate(
        _ months: [Date], around anchor: Date, in validRange: ClosedRange<Date>
    ) -> Bool {
        guard let first = months.first, let last = months.last,
              validRange.contains(first), validRange.contains(last),
              let index = months.firstIndex(of: anchor) else { return true }
        let hasEarlierMonths = first > validRange.lowerBound
        let hasLaterMonths = last < validRange.upperBound
        if months.count < maximumMonthCount && (hasEarlierMonths || hasLaterMonths) {
            return true
        }
        return (index <= edgeBuffer && hasEarlierMonths)
            || (index >= months.count - 1 - edgeBuffer && hasLaterMonths)
    }
}

struct CalendarPagerViewportLayout: Equatable {
    let containerSize: CGSize
    let contentSize: CGSize

    var isUsable: Bool {
        [containerSize.width, containerSize.height,
         contentSize.width, contentSize.height].allSatisfy { $0.isFinite && $0 > 0 }
    }
}

final class CalendarPagerInteractionState {
    var isReady = false
    var scrollPhase: ScrollPhase = .idle
    var isScrolling = false
    var acceptsUserVisibilityChanges = false
    var initialTarget: Date?
    var visibleCandidate: Date?
    var visibleStreamMonths: [Date] = []
    var topVisibleStreamItem: CalendarMonthStreamItem?
    var deferredExternalMonth: Date?
    var pendingProgrammaticMonth: Date?
    var internallyCommittedMonth: Date?
    var programmaticRequestGeneration: UInt = 0
    var idleCommitTask: Task<Void, Never>?
    var pendingWindowReanchor: CalendarMonthStreamItem?
    private var viewportLayout: CalendarPagerViewportLayout?
    private var viewportLayoutGeneration: UInt = 0
    private var pendingViewportAlignment: UInt?

    func viewportLayoutDidChange(_ layout: CalendarPagerViewportLayout) -> UInt? {
        guard layout.isUsable else {
            // A transient empty content measurement during a window update
            // must not make an already-ready viewport look newly attached.
            if !isReady || pendingViewportAlignment != nil { viewportLayout = nil }
            invalidateViewportAlignment()
            return nil
        }
        guard viewportLayout != layout else { return nil }
        let needsAlignment = viewportLayout == nil
            || viewportLayout?.containerSize != layout.containerSize
            || !isReady || pendingViewportAlignment != nil
        viewportLayout = layout
        invalidateViewportAlignment()
        // A ready calendar already preserves its visible week when the render
        // window changes. Content growth alone must not replace that anchor.
        guard needsAlignment, !isScrolling, scrollPhase == .idle else { return nil }
        pendingViewportAlignment = viewportLayoutGeneration
        return viewportLayoutGeneration
    }

    func consumeViewportAlignment(_ generation: UInt) -> Bool {
        guard pendingViewportAlignment == generation,
              viewportLayoutGeneration == generation else { return false }
        pendingViewportAlignment = nil
        return !isScrolling && scrollPhase == .idle
    }

    func resetViewportLayoutTracking() {
        viewportLayout = nil
        invalidateViewportAlignment()
    }

    private func invalidateViewportAlignment() {
        viewportLayoutGeneration &+= 1
        pendingViewportAlignment = nil
    }

    func stageWindowReanchor(
        observedRow: CalendarMonthStreamItem?, explicitMonth: Date? = nil
    ) {
        // A synchronous scrollTo can precede SwiftUI's next position callback.
        // Explicit navigation must therefore never reuse the previous top row.
        pendingWindowReanchor = explicitMonth.map {
            .days($0, week: 0)
        } ?? observedRow
    }

    func takeWindowReanchor(
        queuedRequest: Date?, renderedItems: Set<CalendarMonthStreamItem>
    ) -> CalendarMonthStreamItem? {
        guard !isScrolling else { return nil }
        defer { pendingWindowReanchor = nil }
        guard queuedRequest == nil, pendingProgrammaticMonth == nil,
              deferredExternalMonth == nil,
              let anchor = pendingWindowReanchor,
              renderedItems.contains(anchor) else { return nil }
        return anchor
    }

    /// SwiftUI can briefly report idle between finger release and native
    /// deceleration. Committing/reanchoring in that gap cuts off the flick.
    /// Only a sustained idle interval may change the authoritative month.
    func scheduleIdleCommit(_ commit: @escaping @MainActor () -> Void) {
        cancelIdleCommit()
        idleCommitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.idleCommitTask = nil
            guard self.scrollPhase == .idle, !self.isScrolling,
                  self.pendingProgrammaticMonth == nil,
                  self.acceptsUserVisibilityChanges else { return }
            commit()
        }
    }

    func cancelIdleCommit() {
        idleCommitTask?.cancel()
        idleCommitTask = nil
    }

    func invalidateProgrammaticRequest() {
        pendingProgrammaticMonth = nil
        programmaticRequestGeneration &+= 1
    }

    func navigationReference(
        queuedRequest: Date?,
        authoritativeMonth: Date
    ) -> Date {
        queuedRequest
            ?? pendingProgrammaticMonth
            ?? visibleCandidate
            ?? authoritativeMonth
    }

    @discardableResult
    func beginProgrammaticRequest(to destination: Date) -> UInt {
        cancelIdleCommit()
        pendingWindowReanchor = nil
        deferredExternalMonth = nil
        acceptsUserVisibilityChanges = false
        programmaticRequestGeneration &+= 1
        pendingProgrammaticMonth = destination
        visibleCandidate = destination
        if !isReady {
            // A button can arrive before the first visibility callback. Keep
            // startup alignment on that explicit target instead of scrolling
            // back to the month selected when this view first appeared.
            initialTarget = destination
        }
        return programmaticRequestGeneration
    }

    func isCurrentProgrammaticRequest(
        _ destination: Date,
        generation: UInt
    ) -> Bool {
        programmaticRequestGeneration == generation
            && pendingProgrammaticMonth == destination
    }

    func beginUserInteraction(authoritativeMonth: Date) {
        cancelIdleCommit()
        invalidateViewportAlignment()
        pendingWindowReanchor = nil
        invalidateProgrammaticRequest()
        acceptsUserVisibilityChanges = true
        visibleCandidate = visibleStreamMonths.first ?? authoritativeMonth
        deferredExternalMonth = nil
    }

    func actionForMonthStructureChange(
        queuedRequest: Date?,
        authoritativeMonth: Date,
        validRange: ClosedRange<Date>
    ) -> CalendarPagerMonthStructureAction {
        if let queuedRequest, validRange.contains(queuedRequest) {
            return .preserveQueued(queuedRequest)
        }
        if let pendingProgrammaticMonth,
           validRange.contains(pendingProgrammaticMonth) {
            acceptsUserVisibilityChanges = false
            visibleCandidate = pendingProgrammaticMonth
            deferredExternalMonth = nil
            return .preserveProgrammatic(
                pendingProgrammaticMonth,
                generation: programmaticRequestGeneration
            )
        }
        if pendingProgrammaticMonth != nil {
            invalidateProgrammaticRequest()
        }
        if acceptsUserVisibilityChanges,
           let visibleCandidate,
           validRange.contains(visibleCandidate) {
            return .preserveInteractive(visibleCandidate)
        }

        acceptsUserVisibilityChanges = false
        let destination = min(
            max(authoritativeMonth, validRange.lowerBound),
            validRange.upperBound
        )
        return .alignAuthoritative(destination)
    }

    func targetForLayoutReset(
        queuedRequest: Date?,
        authoritativeMonth: Date,
        validRange: ClosedRange<Date>
    ) -> Date {
        if let queuedRequest, validRange.contains(queuedRequest) {
            return queuedRequest
        }
        if let pendingProgrammaticMonth,
           validRange.contains(pendingProgrammaticMonth) {
            return pendingProgrammaticMonth
        }
        if acceptsUserVisibilityChanges,
           let visibleCandidate,
           validRange.contains(visibleCandidate) {
            return visibleCandidate
        }
        return min(
            max(authoritativeMonth, validRange.lowerBound),
            validRange.upperBound
        )
    }
}

enum CalendarRowSnapPolicy {
    static func alignedOffset(
        proposedOffset: CGFloat,
        rowStride: CGFloat,
        maximumOffset: CGFloat
    ) -> CGFloat {
        guard proposedOffset.isFinite, rowStride.isFinite,
              maximumOffset.isFinite, rowStride > 0 else { return 0 }
        let lastRow = floor(max(0, maximumOffset) / rowStride + 0.000_001)
        let row = min(max((proposedOffset / rowStride).rounded(), 0), lastRow)
        return row * rowStride
    }
}

private struct CalendarRowScrollTargetBehavior: ScrollTargetBehavior {
    let rowStride: CGFloat

    @available(iOS 18.4, macOS 15.4, *)
    func properties(context: PropertiesContext) -> Properties {
        #if os(iOS)
        var properties = Properties()
        properties.limitsScrolls = false
        return properties
        #else
        return Properties()
        #endif
    }

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard context.axes.contains(.vertical) else { return }
        #if DEBUG && os(iOS)
        CalendarScrollDiagnostics.record("target proposed \(target.rect.minY) velocity \(context.velocity.dy) original \(context.originalTarget.rect.minY)")
        #endif
        // Round the system's projected resting position, never the current
        // offset or the previous row. Dragging stays continuous and a flick
        // retains its full travel; only the final endpoint shifts half a row.
        target.rect.origin.y = CalendarRowSnapPolicy.alignedOffset(
            proposedOffset: target.rect.minY,
            rowStride: rowStride,
            maximumOffset: context.contentSize.height - context.containerSize.height
        )
    }
}

#if DEBUG
private struct CalendarRowSnapTestGeometry: Equatable {
    var offset: CGFloat = 0
    var viewportHeight: CGFloat = 0
    var contentHeight: CGFloat = 0
    var coastStartedAt: TimeInterval = 0
    var coastDuration: TimeInterval = 0
    var coastPeakSpeed: CGFloat = 0
    var coastTail: [MotionSample] = []
    struct MotionSample: Equatable { let time: TimeInterval; let offset: CGFloat }
    var coastEndSpeed: CGFloat {
        guard let first = coastTail.first, let last = coastTail.last,
              last.time > first.time else { return 0 }
        return abs(last.offset - first.offset) / (last.time - first.time)
    }
    var fractionalDragSamples = 0
    var decelerationDistance: CGFloat = 0
}

private struct CalendarDateCellTestBounds: PreferenceKey {
    static let defaultValue: [Date: CGRect] = [:]

    static func reduce(value: inout [Date: CGRect], nextValue: () -> [Date: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct CalendarDateCellTestObserver: ViewModifier {
    let date: Date
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: CalendarDateCellTestBounds.self,
                        value: [date: geometry.frame(in: .named("calendar-date-viewport"))]
                    )
                }
            }
        } else {
            content
        }
    }
}

/// Geometry is published only in the explicitly enabled UI-test fixture.
private struct CalendarRowSnapTestObserver: ViewModifier {
    let enabled: Bool
    @Binding var geometry: CalendarRowSnapTestGeometry
    let rowStride: CGFloat
    let phase: () -> ScrollPhase

    func body(content: Content) -> some View {
        if enabled {
            content.onScrollGeometryChange(for: CalendarRowSnapTestGeometry.self) {
                CalendarRowSnapTestGeometry(
                    offset: $0.contentOffset.y,
                    viewportHeight: $0.containerSize.height,
                    contentHeight: $0.contentSize.height
                )
            } action: { previous, value in
                var sample = value
                sample.fractionalDragSamples = geometry.fractionalDragSamples
                sample.decelerationDistance = geometry.decelerationDistance
                sample.coastStartedAt = geometry.coastStartedAt
                sample.coastDuration = geometry.coastDuration
                sample.coastPeakSpeed = geometry.coastPeakSpeed
                sample.coastTail = geometry.coastTail
                if phase() == .interacting {
                    sample.coastStartedAt = 0
                    sample.coastDuration = 0
                    sample.coastPeakSpeed = 0
                    sample.coastTail = []
                }
                if phase() == .interacting, rowStride > 0 {
                    let row = value.offset / rowStride
                    if abs(row - row.rounded()) > 0.05 { sample.fractionalDragSamples += 1 }
                }
                if phase() == .decelerating {
                    sample.decelerationDistance += abs(value.offset - previous.offset)
                    let now = ProcessInfo.processInfo.systemUptime
                    if sample.coastStartedAt == 0 { sample.coastStartedAt = now }
                    sample.coastDuration = now - sample.coastStartedAt
                    if let last = sample.coastTail.last, now - last.time > 0.004 {
                        sample.coastPeakSpeed = max(sample.coastPeakSpeed,
                            abs(value.offset - last.offset) / (now - last.time))
                    }
                    sample.coastTail.append(.init(time: now, offset: value.offset))
                    sample.coastTail.removeAll { now - $0.time > 0.15 }
                }
                geometry = sample
            }
        } else {
            content
        }
    }
}
#endif

enum CalendarMonthStreamItem: Hashable {
    case boundary(Date)
    case days(Date, week: Int)
    case tail(Date, row: Int)

    var month: Date {
        switch self {
        case .boundary(let month), .days(let month, _), .tail(let month, _): month
        }
    }
}

/// Memoizes immutable date arithmetic for the bounded render window. Scroll
/// position and selection updates reuse this snapshot without publishing state.
@MainActor
final class CalendarMonthLayoutCache {
    struct Snapshot {
        let items: [CalendarMonthStreamItem]
        let datesByMonth: [Date: [Date?]]
    }
    private var months: [Date] = []
    private var includesRangeEnd = false
    private var signature: TrackCalendarSignature?
    private var cached = Snapshot(items: [], datesByMonth: [:])
    private(set) var rebuildCount = 0

    func snapshot(months: [Date], includesRangeEnd: Bool,
                  calendar: Calendar) -> Snapshot {
        let signature = TrackCalendarSignature(calendar: calendar)
        if self.months == months, self.includesRangeEnd == includesRangeEnd,
           self.signature == signature { return cached }
        var datesByMonth: [Date: [Date?]] = [:]
        var items: [CalendarMonthStreamItem] = []
        for month in months {
            let dates = TrackCalendarData.continuousMonthGridDates(for: month, calendar: calendar)
            datesByMonth[month] = dates
            items.append(.boundary(month))
            for week in 0..<(dates.count / 7) { items.append(.days(month, week: week)) }
        }
        if includesRangeEnd, let last = months.last {
            for row in 0..<TrackCalendarData.continuousMonthMissingRowCount(for: last, calendar: calendar) {
                items.append(.tail(last, row: row))
            }
        }
        self.months = months
        self.includesRangeEnd = includesRangeEnd
        self.signature = signature
        cached = Snapshot(items: items, datesByMonth: datesByMonth)
        rebuildCount += 1
        return cached
    }
}

enum CalendarViewportMonthPolicy {
    /// Visibility callbacks can arrive after the idle phase. Resolve the
    /// header from the settled scroll geometry instead of a stale callback.
    static func month(items: [CalendarMonthStreamItem], offset: CGFloat,
                      viewportHeight: CGFloat, rowStride: CGFloat) -> Date? {
        guard offset.isFinite, viewportHeight.isFinite, rowStride.isFinite,
              viewportHeight > 0, rowStride > 0, !items.isEmpty else { return nil }
        let top = max(0, offset)
        guard top < CGFloat(items.count) * rowStride else { return nil }
        let first = Int(floor(top / rowStride + 0.000_001))
        let end = Int(min(CGFloat(items.count), ceil((top + viewportHeight) / rowStride)))
        guard first < end else { return nil }
        for item in items[first..<end] {
            if case .days(let month, _) = item { return month }
        }
        return nil
    }
}

private struct CalendarDatePressStateKey: EnvironmentKey {
    static let defaultValue = false
}

private struct CalendarSliderSelection: Equatable {
    let day: Date?
    let thumbFrame: CGRect?
}

private struct CalendarSliderSelectionKey: EnvironmentKey {
    static let defaultValue: CalendarSliderSelection? = nil
}

private struct CalendarSliderActions {
    let touchStarted: (CGPoint) -> Void
    let canBegin: (CGPoint) -> Bool
    let changed: (CGPoint) -> Void
    let ended: (CGPoint) -> Void
    let cancelled: () -> Void
}

/// SwiftUI's Button can finish its own tap after UIKit ends a custom scrub.
/// Suppression lasts for that contact only; the next touch resets it. Semantic
/// accessibility actions do not pass through this physical-touch gate.
private final class CalendarDateActivationGate {
    var suppressButtonTap = false
}

private struct CalendarSliderActionsKey: EnvironmentKey {
    static let defaultValue: CalendarSliderActions? = nil
}

private extension EnvironmentValues {
    var calendarDateIsPressed: Bool {
        get { self[CalendarDatePressStateKey.self] }
        set { self[CalendarDatePressStateKey.self] = newValue }
    }

    var calendarSliderSelection: CalendarSliderSelection? {
        get { self[CalendarSliderSelectionKey.self] }
        set { self[CalendarSliderSelectionKey.self] = newValue }
    }

    var calendarSliderActions: CalendarSliderActions? {
        get { self[CalendarSliderActionsKey.self] }
        set { self[CalendarSliderActionsKey.self] = newValue }
    }
}

/// Pass native Button press state to the date marker without changing the
/// cell's layout, hit region, or the surrounding calendar's scroll gestures.
private struct CalendarDateButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.calendarDateIsPressed, configuration.isPressed)
    }
}

private struct CalendarDateGlassFeedback: ViewModifier {
    let date: Date
    let isSelected: Bool
    let normalColor: Color
    @Environment(\.calendarDateIsPressed) private var isPressed
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.calendarSliderSelection) private var sliderSelection

    @ViewBuilder
    func body(content: Content) -> some View {
        if let sliderSelection {
            // The label stays in place. Only the part covered by the moving
            // thumb becomes white, including while it is between two dates.
            content
                .fontWeight(sliderSelection.thumbFrame == nil && sliderSelection.day == date ? .semibold : .regular)
                .foregroundStyle(sliderSelection.thumbFrame == nil && sliderSelection.day == date ? Color.white : normalColor)
                .overlay {
                    if let thumb = sliderSelection.thumbFrame {
                        content
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.white)
                            .mask {
                                GeometryReader { geometry in
                                    let frame = geometry.frame(in: .named("calendar-date-viewport"))
                                    Capsule()
                                        .frame(width: thumb.width, height: thumb.height)
                                        .offset(x: thumb.minX - frame.minX,
                                            y: thumb.minY - frame.minY)
                                }
                            }
                    }
                }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: CalendarDateMarkerBounds.self,
                            value: isEnabled ? [date: geometry.frame(in: .named("calendar-date-viewport"))] : [:])
                    }
                }
        } else if #available(iOS 26.0, macOS 26.0, *), !reduceTransparency {
            content
                .foregroundStyle(isSelected ? Color.white : normalColor)
                .fontWeight(isSelected ? .semibold : .regular)
                .background {
                    Color.clear
                        .glassEffect(isSelected
                            ? .regular.tint(.accentColor).interactive(isEnabled)
                            : (isPressed && isEnabled ? .regular.interactive() : .identity),
                            in: Capsule())
                        .padding(.vertical, CalendarDateSliderPolicy.highlightVerticalInset)
                }
        } else {
            content
                .foregroundStyle(isSelected ? Color.white : normalColor)
                .fontWeight(isSelected ? .semibold : .regular)
                .background {
                    Capsule().fill(isSelected ? Color.accentColor
                        : Color.accentColor.opacity(isPressed && isEnabled ? 0.14 : 0))
                        .padding(.vertical, CalendarDateSliderPolicy.highlightVerticalInset)
                }
        }
    }
}

/// A single native glass surface moves behind the fixed date labels. Keeping
/// it alive avoids the materialize transition between separate date views.
private struct CalendarDateGlassThumb: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *), !reduceTransparency {
            Color.clear.glassEffect(.regular.tint(.accentColor).interactive(), in: Capsule())
        } else {
            Capsule().fill(Color.accentColor)
        }
    }
}

private struct CalendarNavigationButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var columnWidth: CGFloat = 44

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if #available(iOS 26.0, macOS 26.0, *) {
                configuration.label
                    .modifier(ShutterMapWorkspaceActionGlass(isEnabled: isEnabled))
            } else {
                configuration.label
                    .background(
                        configuration.isPressed && isEnabled
                            ? Color.accentColor.opacity(0.16)
                            : Color.clear,
                        in: Circle()
                    )
                    .opacity(isEnabled ? 1 : 0.35)
                    .animation(
                        .easeOut(duration: 0.12),
                        value: configuration.isPressed
                    )
            }
        }
        // Match the date column without overlapping the adjacent month action.
        .frame(width: columnWidth, height: 44)
        .contentShape(Rectangle())
    }
}

/// Only rendered, enabled date cells participate; blank days and offscreen
/// rows cannot become an accidental selection during a scrub.
enum CalendarDateSliderPolicy {
    enum Direction { case undecided, selection, scrolling }
    static let highlightVerticalInset: CGFloat = 3

    /// Leave room inside the date's existing layout for the glass rim. During
    /// scrubbing the thumb stops at the viewport edge instead of being cut off.
    static func highlightFrame(marker: CGRect, viewport: CGRect,
                               isScrubbing: Bool, reduceMotion: Bool) -> CGRect? {
        guard marker.width > 0, marker.height > highlightVerticalInset * 2,
              marker.intersects(viewport) else { return nil }
        var frame = marker.insetBy(dx: 0, dy: highlightVerticalInset)
        if isScrubbing {
            if !reduceMotion {
                frame = frame.insetBy(dx: -frame.width * 0.04, dy: -frame.height * 0.04)
            }
            let safe = viewport.insetBy(dx: 2, dy: 2)
            guard frame.width <= safe.width, frame.height <= safe.height else { return nil }
            frame.origin.x = min(max(frame.minX, safe.minX), safe.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, safe.minY), safe.maxY - frame.height)
        }
        return frame
    }

    static func direction(for translation: CGSize) -> Direction {
        guard translation.width.isFinite, translation.height.isFinite else { return .scrolling }
        guard max(abs(translation.width), abs(translation.height)) >= 6 else { return .undecided }
        return abs(translation.width) > abs(translation.height) ? .selection : .scrolling
    }

    static func date(at point: CGPoint, cells: [Date: CGRect], viewport: CGRect) -> Date? {
        guard point.x.isFinite, point.y.isFinite, viewport.contains(point) else { return nil }
        return cells
            .filter { _, frame in
                frame.width > 0 && frame.height > 0
                    && viewport.contains(CGPoint(x: frame.midX, y: frame.midY))
                    && frame.insetBy(dx: -2, dy: 0).contains(point)
            }
            .min { lhs, rhs in
                let l = hypot(lhs.value.midX - point.x, lhs.value.midY - point.y)
                let r = hypot(rhs.value.midX - point.x, rhs.value.midY - point.y)
                return l == r ? lhs.key < rhs.key : l < r
            }?.key
    }
}

private struct CalendarSelectableDateBounds: PreferenceKey {
    static let defaultValue: [Date: CGRect] = [:]

    static func reduce(value: inout [Date: CGRect], nextValue: () -> [Date: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

private struct CalendarDateMarkerBounds: PreferenceKey {
    static let defaultValue: [Date: CGRect] = [:]

    static func reduce(value: inout [Date: CGRect], nextValue: () -> [Date: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

private struct CalendarSelectableDateObserver: ViewModifier {
    let date: Date
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.background {
                GeometryReader { geometry in
                    Color.clear.preference(key: CalendarSelectableDateBounds.self,
                        value: [date: geometry.frame(in: .named("calendar-date-viewport"))])
                }
            }
        } else {
            content
        }
    }
}

/// The highlighted date is the slider thumb. Preview changes animate that
/// same glass shape; the application's selection is committed only on release.
private final class CalendarDateHitGeometry {
    var cells: [Date: CGRect] = [:]
    var markers: [Date: CGRect] = [:]
}

private struct CalendarDateSelectionSlider: ViewModifier {
    let selectedDay: Date?
    let onSelect: (Date) -> Void
    let activationGate: CalendarDateActivationGate
    var onVerticalDragChanged: (CGFloat) -> Void = { _ in }
    var onVerticalDragEnded: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Hit testing needs current geometry, but every moving cell must not
    // invalidate the view tree once per scroll frame.
    @State private var hitGeometry = CalendarDateHitGeometry()
    @State private var selectedMarker: CGRect?
    @State private var viewportSize: CGSize = .zero
    @State private var previewDay: Date?
    @State private var thumbDragFrame: CGRect?
    @State private var touchOrigin: CGPoint?
    @State private var markerOrigin: CGRect?
    @State private var isScrubbing = false
    #if os(macOS)
    @State private var dragDirection = CalendarDateSliderPolicy.Direction.undecided
    @GestureState private var dragging = false
    #endif

    private var actions: CalendarSliderActions {
        CalendarSliderActions(
            touchStarted: { point in
                activationGate.suppressButtonTap = false
                touchOrigin = point
                markerOrigin = target(at: point).flatMap { hitGeometry.markers[$0] }
            },
            canBegin: { target(at: $0) != nil },
            changed: { point in
                activationGate.suppressButtonTap = true
                previewDay = target(at: point)
                isScrubbing = true
                if previewDay != nil, let touchOrigin, let markerOrigin {
                    thumbDragFrame = markerOrigin.offsetBy(dx: point.x - touchOrigin.x,
                        dy: point.y - touchOrigin.y)
                } else {
                    thumbDragFrame = nil
                }
            },
            ended: { point in
                let selected = target(at: point)
                resetPreview()
                if let selected { onSelect(selected) }
            },
            cancelled: { resetPreview() }
        )
    }

    private func resetPreview() {
        previewDay = nil
        thumbDragFrame = nil
        touchOrigin = nil
        markerOrigin = nil
        isScrubbing = false
    }

    private var thumbFrame: CGRect? {
        guard let marker = thumbDragFrame ?? selectedMarker else { return nil }
        return CalendarDateSliderPolicy.highlightFrame(marker: marker,
            viewport: CGRect(origin: .zero, size: viewportSize),
            isScrubbing: isScrubbing && thumbDragFrame != nil, reduceMotion: reduceMotion)
    }

    private func target(at point: CGPoint) -> Date? {
        CalendarDateSliderPolicy.date(at: point, cells: hitGeometry.cells,
            viewport: CGRect(origin: .zero, size: viewportSize))
    }

    func body(content: Content) -> some View {
        content
            .background(alignment: .topLeading) {
                if let thumbFrame {
                    CalendarDateGlassThumb()
                        .frame(width: thumbFrame.width, height: thumbFrame.height)
                        .offset(x: thumbFrame.minX, y: thumbFrame.minY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .environment(\.calendarSliderSelection, CalendarSliderSelection(
                day: previewDay ?? selectedDay, thumbFrame: isScrubbing ? thumbFrame : nil))
            .environment(\.calendarSliderActions, actions)
            .onPreferenceChange(CalendarSelectableDateBounds.self) { hitGeometry.cells = $0 }
            .onPreferenceChange(CalendarDateMarkerBounds.self) { markers in
                hitGeometry.markers = markers
                let next = selectedDay.flatMap { markers[$0] }
                if selectedMarker != next { selectedMarker = next }
            }
            .onChange(of: selectedDay) { _, day in
                selectedMarker = day.flatMap { hitGeometry.markers[$0] }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
            .animation(reduceMotion || isScrubbing ? nil : .snappy(duration: 0.18), value: selectedDay)
            .animation(reduceMotion || isScrubbing ? nil : .snappy(duration: 0.18), value: isScrubbing)
            .onDisappear {
                #if os(macOS)
                if dragDirection == .scrolling { onVerticalDragEnded() }
                #endif
                resetPreview()
            }
            #if os(macOS)
            .highPriorityGesture(
                DragGesture(minimumDistance: 6)
                    .updating($dragging) { _, value, _ in value = true }
                    .onChanged { value in
                        if dragDirection == .undecided {
                            actions.touchStarted(value.startLocation)
                            dragDirection = actions.canBegin(value.startLocation)
                                ? CalendarDateSliderPolicy.direction(for: value.translation) : .scrolling
                        }
                        if dragDirection == .selection {
                            actions.changed(value.location)
                        } else if dragDirection == .scrolling {
                            activationGate.suppressButtonTap = true
                            onVerticalDragChanged(value.translation.height)
                        }
                    }
                    .onEnded { value in
                        if dragDirection == .selection { actions.ended(value.location) }
                        if dragDirection == .scrolling { onVerticalDragEnded() }
                        dragDirection = .undecided
                    }
            )
            .onChange(of: dragging) { _, isDragging in
                if !isDragging {
                    if dragDirection == .scrolling { onVerticalDragEnded() }
                    resetPreview()
                    dragDirection = .undecided
                }
            }
            #endif
    }

}

#if os(iOS)
/// Recognize horizontal date scrubbing before the scroll view's pan. A
/// vertical start fails immediately, leaving continuous month scrolling intact.
private final class CalendarDateSliderRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var actions: CalendarSliderActions?
    private var trackedTouch: UITouch?
    private var start: CGPoint?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    private func location(of touch: UITouch) -> CGPoint {
        let point = touch.location(in: view)
        return CGPoint(x: point.x - (view?.bounds.minX ?? 0), y: point.y - (view?.bounds.minY ?? 0))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard trackedTouch == nil else { return false }
        actions?.touchStarted(location(of: touch))
        return actions?.canBegin(location(of: touch)) == true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil, let touch = touches.first else { return }
        trackedTouch = touch
        start = location(of: touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let trackedTouch, touches.contains(trackedTouch), let start else { return }
        let point = location(of: trackedTouch)
        if state == .possible {
            switch CalendarDateSliderPolicy.direction(for: CGSize(width: point.x - start.x, height: point.y - start.y)) {
            case .undecided: return
            case .scrolling: state = .failed; return
            case .selection: state = .began
            }
        } else {
            state = .changed
        }
        actions?.changed(point)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let trackedTouch, touches.contains(trackedTouch) else { return }
        if state == .began || state == .changed {
            actions?.ended(location(of: trackedTouch))
            state = .ended
        } else {
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        actions?.cancelled()
        state = .cancelled
    }

    override func reset() {
        super.reset()
        trackedTouch = nil
        start = nil
        actions?.cancelled()
    }
}

#if DEBUG
private enum CalendarScrollDiagnostics {
    static func record(_ event: String) {
        guard ProcessInfo.processInfo.arguments.contains("-uiTestCalendarMotionTrace") else { return }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("calendar-settlement-events.txt")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + "\(ProcessInfo.processInfo.systemUptime): \(event)\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Frame-level evidence is opt-in and contains only synthetic UI-test offsets.
private final class CalendarScrollMotionProbe: NSObject {
    weak var scrollView: UIScrollView?
    private var displayLink: CADisplayLink?
    private var samples: [[String: Double]] = []
    private var stationaryFrames = 0

    @objc func panChanged(_ pan: UIPanGestureRecognizer) {
        CalendarScrollDiagnostics.record("pan \(pan.state.rawValue) velocity \(pan.velocity(in: pan.view).y) offset \(scrollView?.contentOffset.y ?? -1)")
        guard pan.state == .began else { return }
        stop()
        samples = []
        stationaryFrames = 0
        let link = CADisplayLink(target: self, selector: #selector(sample(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func sample(_ link: CADisplayLink) {
        guard let scrollView else { stop(); return }
        let y = scrollView.contentOffset.y
        let presentedY = scrollView.layer.presentation()?.bounds.minY ?? y
        stationaryFrames = samples.last?["presentationY"] == Double(presentedY) ? stationaryFrames + 1 : 0
        samples.append(["time": link.timestamp, "y": Double(y),
                        "rate": Double(scrollView.decelerationRate.rawValue),
                        "height": Double(scrollView.contentSize.height),
                        "presentationY": Double(presentedY),
                        "dragging": scrollView.isDragging ? 1 : 0,
                        "decelerating": scrollView.isDecelerating ? 1 : 0])
        if !scrollView.isDragging && stationaryFrames >= 12 {
            if let data = try? JSONSerialization.data(withJSONObject: samples) {
                try? data.write(to: URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("calendar-scroll-motion.json"), options: .atomic)
            }
            stop()
        }
    }

    func stop() { displayLink?.invalidate(); displayLink = nil }
}
#endif

/// Mounted inside the date scroll content, so the recognizer is scoped to
/// this scroll view and can never intercept the GPX list or a presented sheet.
private struct CalendarDateSliderTouchReader: UIViewRepresentable {
    @Environment(\.calendarSliderActions) private var actions

    final class Coordinator {
        let recognizer = CalendarDateSliderRecognizer()
        #if DEBUG
        private let motionProbe = CalendarScrollMotionProbe()
        #endif
        private var scheduled = false

        func schedule(from marker: UIView) {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self, weak marker] in
                guard let self else { return }
                self.scheduled = false
                guard let marker, marker.window != nil else { return }
                var ancestor = marker.superview
                while let view = ancestor {
                    if let scroll = view as? UIScrollView {
                        // This is only the calendar's inner scroll view. Keep
                        // normal native inertia even with an aligned endpoint.
                        if scroll.decelerationRate != .normal {
                            scroll.decelerationRate = .normal
                        }
                        if self.recognizer.view !== scroll {
                            self.detach()
                            scroll.addGestureRecognizer(self.recognizer)
                            #if DEBUG
                            if ProcessInfo.processInfo.arguments.contains("-uiTestCalendarMotionTrace") {
                                self.motionProbe.scrollView = scroll
                                scroll.panGestureRecognizer.addTarget(self.motionProbe,
                                    action: #selector(CalendarScrollMotionProbe.panChanged(_:)))
                            }
                            #endif
                            scroll.panGestureRecognizer.require(toFail: self.recognizer)
                        }
                        return
                    }
                    ancestor = view.superview
                }
            }
        }

        func detach() {
            #if DEBUG
            motionProbe.scrollView?.panGestureRecognizer.removeTarget(motionProbe, action: nil)
            motionProbe.stop()
            motionProbe.scrollView = nil
            #endif
            recognizer.view?.removeGestureRecognizer(recognizer)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let marker = CalendarNestedScrollMarkerView(frame: .zero)
        marker.isUserInteractionEnabled = false
        context.coordinator.recognizer.actions = actions
        marker.hierarchyDidChange = { [weak coordinator = context.coordinator] in
            coordinator?.schedule(from: $0)
        }
        context.coordinator.schedule(from: marker)
        return marker
    }

    func updateUIView(_ marker: UIView, context: Context) {
        context.coordinator.recognizer.actions = actions
        context.coordinator.schedule(from: marker)
    }

    static func dismantleUIView(_ marker: UIView, coordinator: Coordinator) {
        (marker as? CalendarNestedScrollMarkerView)?.hierarchyDidChange = nil
        coordinator.recognizer.actions = nil
        coordinator.detach()
    }
}
#endif

struct TrackCalendarView: View {
    @State private var dateActivationGate = CalendarDateActivationGate()
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    #endif
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Environment(\.displayScale) private var displayScale

    let tracksByDay: [Date: DayTrack]
    let availableMonths: [Date]
    let weekdaySymbols: [String]
    let monthGridDates: [Date?]
    @Binding var selectedDay: DayTrack.ID?
    @Binding var visibleMonth: Date
    let stabilizesGridHeight: Bool
    let usesInteractiveMonthTransition: Bool
    let usesWorkspaceAppearance: Bool
    let usesCompactWorkspaceSpacing: Bool
    let contentInsets: EdgeInsets
    let onSelect: (DayTrack.ID) -> Void

    @State private var pagerRequest: Date?
    @State private var pagerInteraction: CalendarPagerInteractionState
    @State private var calendarRowHeight: CGFloat = 44
    @State private var monthLayoutCache = CalendarMonthLayoutCache()
    @State private var renderedCalendarMonths: [Date]
    @State private var renderedCalendarIncludesRangeEnd: Bool
    #if os(macOS)
    @State private var macCalendarScrollTarget = MacCalendarScrollTarget()
    @State private var calendarColumnWidth: CGFloat = 44
    #endif
    #if DEBUG
    @State private var rowSnapTestGeometry = CalendarRowSnapTestGeometry()
    @State private var renderedDateCellTestBounds: [Date: CGRect] = [:]
    private let recordsRowSnapTestGeometry = ProcessInfo.processInfo.arguments
        .contains("-uiTestCalendarRowSnap")

    private var rowSnapTestAccessibilityValue: String {
        guard recordsRowSnapTestGeometry else { return "" }
        let viewportHeight = rowSnapTestGeometry.viewportHeight
        let visibleCells = renderedDateCellTestBounds.values.filter {
            $0.maxY > 1 && $0.minY < viewportHeight - 1
        }
        let visibleDates = renderedDateCellTestBounds.filter {
            $0.value.maxY > 1 && $0.value.minY < viewportHeight - 1
        }.keys
        let layoutValues: [CGFloat] = [rowSnapTestGeometry.offset, viewportHeight, calendarRowStride,
                visibleCells.map(\.minY).min() ?? .nan,
                visibleCells.map(\.maxY).max() ?? .nan,
                CGFloat(rowSnapTestGeometry.fractionalDragSamples),
                rowSnapTestGeometry.decelerationDistance,
                rowSnapTestGeometry.contentHeight,
                CGFloat(rowSnapTestGeometry.coastDuration),
                rowSnapTestGeometry.coastEndSpeed,
                rowSnapTestGeometry.coastPeakSpeed]
        let visibleDateValues: [Double] = [
            visibleDates.min()?.timeIntervalSince1970 ?? .nan,
            visibleDates.max()?.timeIntervalSince1970 ?? .nan
        ]
        return (layoutValues.map { Double($0) } + visibleDateValues)
            .map { String($0) }.joined(separator: ",")
    }
    #endif

    private let calendar = Calendar.autoupdatingCurrent
    private static let columnSpacing: CGFloat = 4
    private static let columns = Array(
        repeating: GridItem(.flexible(minimum: 0), spacing: columnSpacing),
        count: 7
    )

    init(
        tracksByDay: [Date: DayTrack],
        availableMonths: [Date],
        weekdaySymbols: [String],
        monthGridDates: [Date?],
        selectedDay: Binding<DayTrack.ID?>,
        visibleMonth: Binding<Date>,
        stabilizesGridHeight: Bool = false,
        usesInteractiveMonthTransition: Bool = true,
        usesWorkspaceAppearance: Bool = false,
        usesCompactWorkspaceSpacing: Bool = false,
        contentInsets: EdgeInsets = EdgeInsets(),
        onSelect: @escaping (DayTrack.ID) -> Void
    ) {
        self.tracksByDay = tracksByDay
        self.availableMonths = availableMonths
        self.weekdaySymbols = weekdaySymbols
        self.monthGridDates = monthGridDates
        _selectedDay = selectedDay
        _visibleMonth = visibleMonth
        self.stabilizesGridHeight = stabilizesGridHeight
        self.usesInteractiveMonthTransition = usesInteractiveMonthTransition
        self.usesWorkspaceAppearance = usesWorkspaceAppearance
        self.usesCompactWorkspaceSpacing = usesCompactWorkspaceSpacing
        self.contentInsets = contentInsets
        self.onSelect = onSelect

        let interaction = CalendarPagerInteractionState()
        interaction.initialTarget = TrackCalendarData.startOfMonth(
            containing: visibleMonth.wrappedValue,
            calendar: Calendar.autoupdatingCurrent
        )
        _pagerInteraction = State(initialValue: interaction)
        let initialMonths = TrackCalendarData.inclusiveMonths(
            availableMonths: availableMonths, visibleMonth: visibleMonth.wrappedValue,
            calendar: Calendar.autoupdatingCurrent
        )
        _renderedCalendarMonths = State(initialValue: initialMonths)
        let initialRangeEnd = TrackCalendarData.startOfMonth(
            containing: max(availableMonths.max() ?? visibleMonth.wrappedValue,
                            visibleMonth.wrappedValue),
            calendar: Calendar.autoupdatingCurrent
        )
        _renderedCalendarIncludesRangeEnd = State(
            initialValue: initialMonths.last == initialRangeEnd
        )
    }

    var body: some View {
        Group {
            if usesInteractiveMonthTransition {
                interactiveMonthPages
            } else {
                monthPage(for: visibleMonth, isAccessibilityPage: true)
                    .highPriorityGesture(discreteMonthGesture)
            }
        }
        #if os(macOS)
        .onGeometryChange(for: CGFloat.self) { geometry in
            let gaps = Self.columnSpacing * CGFloat(Self.columns.count - 1)
            return max(1, (geometry.size.width - gaps) / CGFloat(Self.columns.count))
        } action: { width in
            calendarColumnWidth = width
        }
        #endif
        .padding(effectiveContentInsets)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onDisappear {
            pagerInteraction.cancelIdleCommit()
            pagerInteraction.resetViewportLayoutTracking()
            pagerInteraction.isReady = false
            pagerInteraction.isScrolling = false
            pagerInteraction.acceptsUserVisibilityChanges = false
            pagerInteraction.initialTarget = nil
            pagerInteraction.visibleCandidate = nil
            pagerInteraction.visibleStreamMonths = []
            pagerInteraction.deferredExternalMonth = nil
            pagerInteraction.invalidateProgrammaticRequest()
            pagerInteraction.internallyCommittedMonth = nil
            pagerInteraction.pendingWindowReanchor = nil
            pagerInteraction.topVisibleStreamItem = nil
            pagerRequest = nil
        }
    }

    private var interactiveMonthPages: some View {
        let months = pagerMonths
        let streamItems = calendarMonthStreamItems(for: months)

        return monthPageSizingGuide
            .allowsHitTesting(false)
            .overlay {
                ScrollViewReader { proxy in
                    let monthScroll = ScrollView(.vertical) {
                        // The render window is capped at 25 months. Lay out
                        // every row so large-text remeasurement cannot leave
                        // estimated offscreen heights shifting the snap origin.
                        VStack(spacing: 0) {
                            ForEach(streamItems, id: \.self) { item in
                                calendarMonthStreamItem(item)
                                    .frame(height: calendarRowStride)
                                    .id(item)
                            }
                        }
                        .scrollTargetLayout()
                        .modifier(CalendarNestedScrollPriorityModifier())
                        #if os(iOS)
                        .background(CalendarDateSliderTouchReader())
                        #endif
                        #if os(macOS)
                        .background(MacCalendarDateScrollReader(target: macCalendarScrollTarget))
                        #endif
                    }
                    .scrollIndicators(.hidden)
                    .scrollTargetBehavior(CalendarRowScrollTargetBehavior(
                        rowStride: calendarRowStride
                    ))
                    .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .defaultScrollAnchor(.top, for: .sizeChanges)
                    #if os(iOS)
                    .onScrollGeometryChange(for: CalendarPagerViewportLayout.self) {
                        CalendarPagerViewportLayout(containerSize: $0.containerSize,
                                                    contentSize: $0.contentSize)
                    } action: { _, layout in
                        guard isDuoWorkspace,
                              let generation = pagerInteraction.viewportLayoutDidChange(layout) else { return }
                        #if DEBUG
                        CalendarScrollDiagnostics.record("viewport request \(generation) container \(layout.containerSize) content \(layout.contentSize) ready \(pagerInteraction.isReady)")
                        #endif
                        // Folding creates the sidebar before its native scroll
                        // container has finished layout. Retry from real geometry,
                        // without binding the scroll position or delaying a flick.
                        Task { @MainActor in
                            await Task.yield()
                            guard !Task.isCancelled,
                                  pagerInteraction.consumeViewportAlignment(generation) else { return }
                            #if DEBUG
                            CalendarScrollDiagnostics.record("viewport apply \(generation) container \(layout.containerSize) content \(layout.contentSize)")
                            #endif
                            resetPagerForLayoutChange(using: proxy)
                        }
                    }
                    #endif
                    .onAppear {
                        synchronizePagerPosition(using: proxy)
                    }
                    .task(id: streamItems) {
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        reconcilePagerMonths(using: proxy)
                    }
                    .onChange(of: visibleMonth) { _, month in
                        synchronizePagerPosition(
                            to: month,
                            using: proxy
                        )
                    }
                    .onChange(of: availableMonths) { _, _ in
                        // History arriving during a drag changes row contents,
                        // not the stream's identities or current scroll offset.
                        guard !pagerInteraction.isScrolling,
                              pagerInteraction.idleCommitTask == nil else { return }
                        updateRenderWindow(preservingVisibleRow: true)
                    }
                    .onChange(of: usesCondensedLayout) { _, _ in
                        resetPagerForLayoutChange(using: proxy)
                    }
                    .onChange(of: calendarGridRowSpacing) { _, _ in
                        resetPagerForLayoutChange(using: proxy)
                    }
                    .onChange(of: dynamicTypeSize) { _, _ in
                        resetPagerForLayoutChange(using: proxy)
                    }
                    .onChange(of: calendarRowHeight) { _, _ in
                        resetPagerForLayoutChange(using: proxy)
                    }
                    .onChange(of: pagerRequest) { _, request in
                        guard let request else { return }
                        if pagerInteraction.isScrolling,
                           pagerInteraction.pendingProgrammaticMonth == nil {
                            return
                        }
                        performPagerRequest(request, using: proxy)
                        pagerRequest = nil
                    }
                    .onScrollTargetVisibilityChange(
                        idType: CalendarMonthStreamItem.self,
                        threshold: 0.01
                    ) { visibleItems in
                        recordVisiblePagerMonth(
                            from: visibleItems,
                            using: proxy
                        )
                    }
                    .onScrollPhaseChange { _, phase, context in
                        #if os(macOS)
                        guard !macCalendarScrollTarget.isMouseDragging else { return }
                        #endif
                        #if DEBUG && os(iOS)
                        CalendarScrollDiagnostics.record("phase \(phase) offset \(context.geometry.contentOffset.y) ready \(pagerInteraction.isReady) accepts \(pagerInteraction.acceptsUserVisibilityChanges)")
                        #endif
                        pagerInteraction.scrollPhase = phase
                        let isScrolling = phase != .idle
                        pagerInteraction.isScrolling = isScrolling
                        if isScrolling {
                            pagerInteraction.cancelIdleCommit()
                            if phase == .interacting, pagerInteraction.isReady {
                                pagerRequest = nil
                                pagerInteraction.beginUserInteraction(
                                    authoritativeMonth: visibleMonth
                                )
                            } else if pagerInteraction.isReady,
                               pagerInteraction.pendingProgrammaticMonth == nil {
                                pagerInteraction.acceptsUserVisibilityChanges = true
                            }
                        } else if let queuedRequest = pagerRequest {
                            performPagerRequest(queuedRequest, using: proxy)
                            pagerRequest = nil
                        } else if let deferredMonth =
                            pagerInteraction.deferredExternalMonth {
                            pagerInteraction.deferredExternalMonth = nil
                            synchronizePagerPosition(
                                to: deferredMonth,
                                using: proxy
                            )
                        } else if let pendingMonth =
                            pagerInteraction.pendingProgrammaticMonth {
                            finishProgrammaticRequest(
                                pendingMonth,
                                generation: pagerInteraction
                                    .programmaticRequestGeneration,
                                using: proxy,
                                alignsPosition: false
                            )
                        } else if !pagerInteraction.isReady {
                            synchronizePagerPosition(using: proxy)
                        } else if pagerInteraction.acceptsUserVisibilityChanges {
                            scheduleIdlePagerCommit(settledMonth: CalendarViewportMonthPolicy.month(
                                items: streamItems,
                                offset: context.geometry.contentOffset.y + context.geometry.contentInsets.top,
                                viewportHeight: context.geometry.containerSize.height,
                                rowStride: calendarRowStride))
                        } else {
                            updateRenderWindow(preservingVisibleRow: true)
                        }
                    }
                    #if DEBUG
                    .modifier(CalendarRowSnapTestObserver(
                        enabled: recordsRowSnapTestGeometry,
                        geometry: $rowSnapTestGeometry,
                        rowStride: calendarRowStride,
                        phase: { pagerInteraction.scrollPhase }
                    ))
                    #endif

                    // All platforms use the same six-row viewport. The header
                    // is outside its coordinate space, so a snapped row is
                    // whole at both edges, including across month boundaries.
                    VStack(spacing: 0) {
                        interactiveCalendarChrome
                        monthScroll
                            .frame(height: calendarRowStride * 6)
                            .modifier(CalendarDateSelectionSlider(selectedDay: selectedDay,
                                onSelect: onSelect, activationGate: dateActivationGate,
                                onVerticalDragChanged: dragCalendarVertically,
                                onVerticalDragEnded: finishCalendarMouseDrag))
                            .clipped()
                            .coordinateSpace(name: "calendar-date-viewport")
                            #if DEBUG
                            .onPreferenceChange(CalendarDateCellTestBounds.self) {
                                renderedDateCellTestBounds = $0
                            }
                            #endif
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("track-calendar-region")
            #if DEBUG
            .accessibilityValue(Text(verbatim: rowSnapTestAccessibilityValue))
            #endif
            .accessibilityScrollAction { edge in
                switch edge {
                case .top:
                    moveMonth(by: -1)
                case .bottom:
                    moveMonth(by: 1)
                default:
                    break
                }
            }
    }

    private func dragCalendarVertically(by translation: CGFloat) {
        #if os(macOS)
        if !macCalendarScrollTarget.isMouseDragging {
            guard pagerInteraction.isReady, macCalendarScrollTarget.beginMouseDrag() else { return }
            pagerRequest = nil
            pagerInteraction.cancelIdleCommit()
            pagerInteraction.beginUserInteraction(authoritativeMonth: visibleMonth)
            pagerInteraction.isScrolling = true
            pagerInteraction.scrollPhase = .interacting
        }
        macCalendarScrollTarget.dragVertically(by: translation)
        #endif
    }

    private func finishCalendarMouseDrag() {
        #if os(macOS)
        guard let settled = macCalendarScrollTarget.finishMouseDrag(rowStride: calendarRowStride) else {
            return
        }
        pagerInteraction.isScrolling = false
        pagerInteraction.scrollPhase = .idle
        scheduleIdlePagerCommit(settledMonth: CalendarViewportMonthPolicy.month(
            items: calendarMonthStreamItems(for: pagerMonths), offset: settled.offset,
            viewportHeight: settled.viewportHeight, rowStride: calendarRowStride
        ))
        #endif
    }

    private var monthPageSizingGuide: some View {
        VStack(spacing: calendarChromeSpacing) {
            monthHeader(
                month: visibleMonth,
                isAccessibilityPage: false
            )
            .hidden()
            .accessibilityHidden(true)

            VStack(spacing: calendarGridRowSpacing) {
                Text("W")
                    .font(.caption2)
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(0.55)
                    .frame(maxWidth: .infinity)

                dayCellSizingGuide
                    .onGeometryChange(for: CGFloat.self) { geometry in
                        ceil(geometry.size.height * displayScale) / displayScale
                    } action: { height in
                        guard height > 0, height != calendarRowHeight else { return }
                        calendarRowHeight = height
                    }

                ForEach(1..<6, id: \.self) { _ in
                    dayCellSizingGuide
                }
            }
            .padding(.bottom, calendarGridRowSpacing)
        }
        .frame(maxWidth: .infinity)
        .hidden()
        .accessibilityHidden(true)
    }

    private var calendarChromeSpacing: CGFloat {
        usesCondensedLayout ? 2 : (usesCompactWorkspaceSpacing ? 8 : 12)
    }

    private var calendarGridRowSpacing: CGFloat {
        usesCondensedLayout || usesCompactWorkspaceSpacing ? 0 : 4
    }

    private var calendarRowStride: CGFloat {
        calendarRowHeight + calendarGridRowSpacing
    }

    private var interactiveCalendarChrome: some View {
        VStack(spacing: calendarChromeSpacing) {
            monthHeader(
                month: visibleMonth,
                isAccessibilityPage: true
            )
            weekdayHeader(isAccessibilityPage: true)
        }
        .padding(.bottom, calendarGridRowSpacing)
        .background(calendarChromeBackground)
        .contentShape(Rectangle())
        .highPriorityGesture(discreteMonthGesture)
        #if os(iOS)
        .background(CalendarNestedScrollPriorityBridge(protectsHeader: true))
        #endif
        #if os(macOS)
        .background(MacCalendarHeaderScrollForwarder(target: macCalendarScrollTarget))
        #endif
    }

    private var calendarChromeBackground: AnyShapeStyle {
        if usesWorkspaceAppearance { return AnyShapeStyle(Color.clear) }
        return ShutterMapDesign.workspaceCardBackground
    }

    private func calendarMonthStreamItems(
        for months: [Date]
    ) -> [CalendarMonthStreamItem] {
        monthLayoutCache.snapshot(months: months,
            includesRangeEnd: renderedCalendarIncludesRangeEnd, calendar: calendar).items
    }

    private var cachedMonthDates: [Date: [Date?]] {
        monthLayoutCache.snapshot(months: pagerMonths,
            includesRangeEnd: renderedCalendarIncludesRangeEnd, calendar: calendar).datesByMonth
    }

    @ViewBuilder
    private func calendarMonthStreamItem(
        _ item: CalendarMonthStreamItem
    ) -> some View {
        switch item {
        case .boundary(let month):
            monthBoundaryHeader(month)
        case .days(let month, let week):
            // Give the lazy stack one measured-height item per week. Mixing
            // whole-month grids with single-row labels lets estimated month
            // heights move the scroll origin between the date and count lines.
            monthDateRow(for: month, week: week)
            .padding(.bottom, calendarGridRowSpacing)
        case .tail:
            calendarTailRows
        }
    }

    private func monthDateRow(for month: Date, week: Int) -> some View {
        let dates = cachedMonthDates[month] ?? TrackCalendarData.continuousMonthGridDates(for: month, calendar: calendar)
        let exposesAccessibility = calendar.isDate(month, equalTo: visibleMonth, toGranularity: .month)
        return HStack(spacing: 4) {
            ForEach(0..<7, id: \.self) { weekday in
                dayCell(
                    dates[week * 7 + weekday],
                    tracksByDay: tracksByDay,
                    pageMonth: month,
                    isAccessibilityPage: false,
                    exposesAccessibility: exposesAccessibility
                )
                .frame(maxWidth: .infinity)
                .frame(height: calendarRowHeight)
            }
        }
    }

    private func monthBoundaryHeader(_ month: Date) -> some View {
        let firstDayColumn = cachedMonthDates[month]?.firstIndex(where: { $0 != nil }) ?? 0

        return HStack(spacing: 4) {
            ForEach(0..<7, id: \.self) { weekday in
                Color.clear
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .bottom) {
                        if weekday == firstDayColumn {
                            monthBoundaryLabel(month)
                        }
                    }
            }
        }
        // Use the date row's seven equal columns, including its empty leading
        // cells, so the month marker stays directly above the first day.
        .frame(height: calendarRowHeight, alignment: .bottom)
        .padding(.bottom, calendarGridRowSpacing)
        .accessibilityHidden(true)
    }

    private func monthBoundaryLabel(_ month: Date) -> some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                if calendar.component(.month, from: month) == 1 {
                    Text(month.formatted(.dateTime.year()))
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                }
                monthBoundaryMonthLabel(month)
            }
            .fixedSize(horizontal: false, vertical: true)

            // The fixed calendar title already includes the year. Keep the
            // month legible when large text cannot fit both in one row slot.
            monthBoundaryMonthLabel(month)
        }
        .font((usesCondensedLayout ? Font.caption : Font.subheadline).weight(.semibold))
        .foregroundStyle(Color.accentColor)
        .monospacedDigit()
        .frame(maxWidth: .infinity)
    }

    private func monthBoundaryMonthLabel(_ month: Date) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(monthBoundaryTitle(for: month))
                .fixedSize(horizontal: true, vertical: false)
            Text(month.formatted(.dateTime.month(.abbreviated)))
                .lineLimit(1)
                .allowsTightening(true)
                .minimumScaleFactor(0.72)
        }
    }

    private func monthBoundaryTitle(for month: Date) -> String {
        month.formatted(.dateTime.month(.wide))
    }

    private var calendarTailRows: some View {
        dayCellSizingGuide
            .frame(height: calendarRowHeight)
            .padding(.bottom, calendarGridRowSpacing)
            .hidden()
            .accessibilityHidden(true)
    }

    private var dayCellSizingGuide: some View {
        VStack(spacing: 1) {
            Text("31")
                .font(
                    (usesCondensedLayout ? Font.caption : Font.callout)
                        .weight(.regular)
                )
                .lineLimit(1)
                .allowsTightening(true)
                .minimumScaleFactor(0.55)
                .frame(
                    width: dayNumberDiameter,
                    height: dayNumberDiameter
                )

            if !usesCondensedLayout {
                Text(" ")
                    .font(.caption2)
                    .lineLimit(1)
            }
        }
        .frame(
            maxWidth: .infinity,
            minHeight: dayCellMinimumHeight
        )
    }

    private func monthPage(
        for month: Date,
        isAccessibilityPage: Bool
    ) -> some View {
        VStack(spacing: calendarChromeSpacing) {
            monthHeader(
                month: month,
                isAccessibilityPage: isAccessibilityPage
            )

            VStack(spacing: calendarGridRowSpacing) {
                weekdayHeader(isAccessibilityPage: isAccessibilityPage)
                monthDateGrid(
                    for: month,
                    isAccessibilityPage: isAccessibilityPage
                )
            }
        }
        .accessibilityElement(
            children: isAccessibilityPage ? .contain : .ignore
        )
        .accessibilityIdentifier(
            isAccessibilityPage ? "track-calendar-region" : ""
        )
        .accessibilityHidden(!isAccessibilityPage)
    }

    private func weekdayHeader(
        isAccessibilityPage: Bool
    ) -> some View {
        LazyVGrid(columns: Self.columns, spacing: 0) {
            ForEach(Array(weekdaySymbols.enumerated()), id: \.offset) { index, symbol in
                Text(symbol)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(0.55)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(
                        isAccessibilityPage
                            ? accessibleWeekdaySymbol(at: index)
                            : ""
                    )
                    .accessibilityHidden(!isAccessibilityPage)
            }
        }
    }

    private func monthDateGrid(
        for month: Date,
        isAccessibilityPage: Bool
    ) -> some View {
        LazyVGrid(columns: Self.columns, spacing: calendarGridRowSpacing) {
            ForEach(
                Array(displayedMonthGridDates(for: month).enumerated()),
                id: \.offset
            ) { _, date in
                dayCell(
                    date,
                    tracksByDay: tracksByDay,
                    pageMonth: month,
                    isAccessibilityPage: isAccessibilityPage
                )
                .frame(height: usesInteractiveMonthTransition ? calendarRowHeight : nil)
            }
        }
    }

    private func displayedMonthGridDates(for month: Date) -> [Date?] {
        if usesInteractiveMonthTransition {
            return TrackCalendarData.continuousMonthGridDates(
                for: month,
                calendar: calendar
            )
        }
        if stabilizesGridHeight {
            return TrackCalendarData.sixWeekGridDates(
                for: month,
                calendar: calendar
            )
        }
        if calendar.isDate(month, equalTo: visibleMonth, toGranularity: .month) {
            return monthGridDates
        }
        return TrackCalendarData.gridDates(for: month, calendar: calendar)
    }

    private var usesCondensedLayout: Bool {
        #if os(iOS)
        verticalSizeClass == .compact
        #else
        false
        #endif
    }

    private var dayNumberDiameter: CGFloat {
        let diameter: CGFloat = dynamicTypeSize.isAccessibilitySize
            ? 36 : (usesCondensedLayout ? 26 : 30)
        #if os(macOS)
        // A fixed date circle must not widen a narrow column past its weekday.
        return min(diameter, calendarColumnWidth)
        #else
        return diameter
        #endif
    }

    private var dayCellMinimumHeight: CGFloat {
        44
    }

    private var effectiveContentInsets: EdgeInsets {
        guard usesCondensedLayout || usesCompactWorkspaceSpacing else { return contentInsets }
        return EdgeInsets(
            top: min(contentInsets.top, 6),
            leading: contentInsets.leading,
            bottom: min(contentInsets.bottom, usesCondensedLayout ? 6 : 8),
            trailing: contentInsets.trailing
        )
    }

    @ViewBuilder
    private func monthHeader(
        month: Date,
        isAccessibilityPage: Bool
    ) -> some View {
        if usesWorkspaceAppearance {
            ShutterMapWorkspaceCardHeader(
                systemImage: nil,
                accessory: monthHeaderAccessory(
                    isAccessibilityPage: isAccessibilityPage
                )
            ) {
                monthTitle(month, isAccessibilityPage: isAccessibilityPage)
            }
            // The grid retains the shared 20-point content inset, while the
            // header spans the full card like matching cards.
            .padding(.leading, -contentInsets.leading)
            .padding(.trailing, -contentInsets.trailing)
        } else {
            HStack(spacing: 8) {
                monthTitle(
                    month,
                    isAccessibilityPage: isAccessibilityPage
                )
                Spacer(minLength: 4)

                #if os(macOS)
                monthNavigationButtons(
                    isAccessibilityPage: isAccessibilityPage
                )
                #endif
            }
            .frame(minHeight: 44)
        }
    }

    private func monthHeaderAccessory(isAccessibilityPage: Bool) -> AnyView? {
        #if os(macOS)
        AnyView(monthNavigationButtons(isAccessibilityPage: isAccessibilityPage))
        #else
        nil
        #endif
    }

    private func monthTitle(
        _ month: Date,
        isAccessibilityPage: Bool
    ) -> some View {
        Text(month.formatted(.dateTime.year().month(.wide)))
            .font(.headline)
            .monospacedDigit()
            .lineLimit(1)
            .allowsTightening(true)
            .minimumScaleFactor(
                dynamicTypeSize.isAccessibilitySize ? 0.45 : 0.78
            )
            .layoutPriority(1)
            .accessibilityIdentifier("track-calendar-month")
            .accessibilityHidden(!isAccessibilityPage)
    }

    #if os(macOS)
    private func monthNavigationButtons(
        isAccessibilityPage: Bool
    ) -> some View {
        HStack(spacing: monthNavigationButtonSpacing) {
            monthNavigationButton(
                systemName: "chevron.up",
                accessibilityLabel: "上个月",
                offset: -1,
                isAccessibilityPage: isAccessibilityPage
            )
            monthNavigationButton(
                systemName: "chevron.down",
                accessibilityLabel: "下个月",
                offset: 1,
                isAccessibilityPage: isAccessibilityPage
            )
        }
    }

    private var monthNavigationButtonSpacing: CGFloat {
        Self.columnSpacing
    }

    private func monthNavigationButton(
        systemName: String,
        accessibilityLabel: LocalizedStringKey,
        offset: Int,
        isAccessibilityPage: Bool
    ) -> some View {
        Button {
            moveMonth(by: offset)
        } label: {
            Image(systemName: systemName)
                .font(.system(size: ShutterMapDesign.actionIconSize, weight: .regular))
                .frame(width: min(ShutterMapDesign.actionIconCanvasSize, calendarColumnWidth),
                       height: ShutterMapDesign.actionIconCanvasSize)
                .frame(
                    width: min(32, calendarColumnWidth),
                    height: min(32, calendarColumnWidth)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(CalendarNavigationButtonStyle(columnWidth: calendarColumnWidth))
        .disabled(!canMoveMonth(by: offset))
        .accessibilityIdentifier(
            offset < 0
                ? "track-calendar-previous-month"
                : "track-calendar-next-month"
        )
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHidden(!isAccessibilityPage)
    }
    #endif

    @ViewBuilder
    private func dayCell(
        _ date: Date?,
        tracksByDay: [Date: DayTrack],
        pageMonth: Date,
        isAccessibilityPage: Bool,
        exposesAccessibility: Bool? = nil
    ) -> some View {
        if let date {
            let track = tracksByDay[date]
            let isAccessibilityExposed = exposesAccessibility ?? isAccessibilityPage
            let isSelected = selectedDay == date
            let isVisibleMonth = TrackCalendarData.startOfMonth(
                containing: date, calendar: calendar
            ) == TrackCalendarData.startOfMonth(
                containing: pageMonth, calendar: calendar
            )

            Button {
                guard track != nil else { return }
                #if os(iOS)
                guard isAccessibilityPage || !dateActivationGate.suppressButtonTap else { return }
                #endif
                onSelect(date)
            } label: {
                VStack(spacing: 1) {
                    Text("\(calendar.component(.day, from: date))")
                        .font(
                            (usesCondensedLayout ? Font.caption : Font.callout)
                                .weight(isSelected ? .semibold : .regular)
                        )
                        .lineLimit(1)
                        .allowsTightening(true)
                        .minimumScaleFactor(0.55)
                        .frame(
                            width: dayNumberDiameter,
                            height: dayNumberDiameter
                        )
                        .modifier(CalendarDateGlassFeedback(
                            date: date, isSelected: isSelected,
                            normalColor: dayNumberColor(isSelected: false,
                                isVisibleMonth: isVisibleMonth, hasTrack: track != nil)
                        ))

                    if !usesCondensedLayout {
                        // Reserve the same unscaled line height as the sizing
                        // guide, even when a long count shrinks in a narrow cell.
                        Text(" ")
                            .font(.caption2)
                            .hidden()
                            .frame(maxWidth: .infinity)
                            .overlay {
                                Text(track.map { "\($0.points.count)" } ?? " ")
                                    .font(.caption2)
                                    .foregroundStyle(
                                        track == nil
                                            ? Color.clear
                                            : pointCountColor(
                                                isVisibleMonth: isVisibleMonth
                                            )
                                    )
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .allowsTightening(true)
                                    .minimumScaleFactor(0.55)
                            }
                    }
                }
                .frame(
                    maxWidth: .infinity,
                    minHeight: dayCellMinimumHeight
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(CalendarDateButtonStyle())
            .disabled(track == nil)
            .modifier(CalendarSelectableDateObserver(date: date,
                enabled: track != nil && !isAccessibilityPage))
            #if DEBUG
            .modifier(CalendarDateCellTestObserver(
                date: date,
                enabled: recordsRowSnapTestGeometry && !isAccessibilityPage
            ))
            #endif
            .accessibilityIdentifier(
                isAccessibilityExposed
                    ? "track-calendar-day-\(Int(date.timeIntervalSince1970))"
                    : ""
            )
            .accessibilityLabel(
                isAccessibilityExposed
                    ? accessibilityLabel(for: date, track: track)
                    : ""
            )
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityHidden(!isAccessibilityExposed)
            .accessibilityAction {
                guard track != nil else { return }
                onSelect(date)
            }
        } else {
            Color.clear
                .frame(minHeight: dayCellMinimumHeight)
                .accessibilityHidden(true)
        }
    }

    private func pointCountColor(isVisibleMonth: Bool) -> Color {
        let color = Color.accentColor
        if isVisibleMonth || colorScheme == .dark {
            return color
        }
        return color.opacity(0.55)
    }

    private func dayNumberColor(
        isSelected: Bool,
        isVisibleMonth: Bool,
        hasTrack: Bool
    ) -> Color {
        if isSelected { return .white }
        if !isVisibleMonth {
            return Color.secondary.opacity(hasTrack ? 0.7 : 0.3)
        }
        return hasTrack ? .primary : Color.secondary.opacity(0.45)
    }

    private func accessibilityLabel(for day: Date, track: DayTrack?) -> String {
        let formattedDay = day.formatted(date: .complete, time: .omitted)
        guard let track else {
            return L10n.format("%@，无轨迹", formattedDay)
        }
        return L10n.format(
            "%@，%lld 个地点",
            formattedDay,
            Int64(track.points.count)
        )
    }

    private func accessibleWeekdaySymbol(at index: Int) -> String {
        let symbols = calendar.standaloneWeekdaySymbols
        guard symbols.count == 7 else {
            return weekdaySymbols.indices.contains(index)
                ? weekdaySymbols[index]
                : ""
        }
        let firstIndex = max(min(calendar.firstWeekday - 1, 6), 0)
        let orderedSymbols = Array(symbols[firstIndex...] + symbols[..<firstIndex])
        return orderedSymbols.indices.contains(index)
            ? orderedSymbols[index]
            : ""
    }

    private var discreteMonthGesture: some Gesture {
        DragGesture(
            minimumDistance: TrackCalendarData.gestureRecognitionDistance
        )
        .onEnded { value in
            guard let offset = TrackCalendarData.verticalMonthSwipeOffset(
                horizontal: value.translation.width,
                vertical: value.translation.height
            ) else { return }
            moveMonth(by: offset)
        }
    }

    private var pagerMonths: [Date] {
        renderedCalendarMonths
    }

    /// Window changes happen only while idle, after whole-row snapping. The
    /// stable top row (including its week index) survives the new stream.
    @discardableResult
    private func updateRenderWindow(
        around requestedMonth: Date? = nil,
        preservingVisibleRow: Bool,
        explicitAnchorMonth: Date? = nil,
        onlyIfTargetIsMissing: Bool = false
    ) -> Bool {
        let reference = TrackCalendarData.startOfMonth(
            containing: requestedMonth ?? pagerInteraction.topVisibleStreamItem?.month
                ?? pagerInteraction.visibleCandidate ?? visibleMonth,
            calendar: calendar
        )
        guard let update = CalendarMonthRenderWindow.update(
            renderedCalendarMonths,
            includesRangeEnd: renderedCalendarIncludesRangeEnd,
            around: reference, in: pagerMonthRange,
            isScrolling: pagerInteraction.isScrolling || pagerInteraction.idleCommitTask != nil,
            onlyIfTargetIsMissing: onlyIfTargetIsMissing,
            calendar: calendar
        ) else { return false }
        pagerInteraction.stageWindowReanchor(
            observedRow: preservingVisibleRow ? pagerInteraction.topVisibleStreamItem : nil,
            explicitMonth: explicitAnchorMonth
        )
        renderedCalendarMonths = update.months
        renderedCalendarIncludesRangeEnd = update.includesRangeEnd
        return true
    }

    private var pagerMonthRange: ClosedRange<Date> {
        let normalizedVisibleMonth = TrackCalendarData.startOfMonth(
            containing: visibleMonth,
            calendar: calendar
        )
        let firstAvailableMonth = availableMonths.first.map {
            TrackCalendarData.startOfMonth(containing: $0, calendar: calendar)
        } ?? normalizedVisibleMonth
        let lastAvailableMonth = availableMonths.last.map {
            TrackCalendarData.startOfMonth(containing: $0, calendar: calendar)
        } ?? normalizedVisibleMonth
        let lowerBound = min(firstAvailableMonth, normalizedVisibleMonth)
        let upperBound = max(lastAvailableMonth, normalizedVisibleMonth)
        return lowerBound...upperBound
    }

    private var monthNavigationReference: Date {
        guard usesInteractiveMonthTransition else { return visibleMonth }
        return pagerInteraction.navigationReference(
            queuedRequest: pagerRequest,
            authoritativeMonth: visibleMonth
        )
    }

    private func adjacentMonth(by offset: Int) -> Date? {
        guard let destination = TrackCalendarData.addingMonths(
            offset,
            to: TrackCalendarData.startOfMonth(
                containing: monthNavigationReference,
                calendar: calendar
            ),
            calendar: calendar
        ) else { return nil }
        let normalizedDestination = TrackCalendarData.startOfMonth(
            containing: destination,
            calendar: calendar
        )
        return pagerMonthRange.contains(normalizedDestination)
            ? normalizedDestination
            : nil
    }

    private func synchronizePagerPosition(
        to requestedMonth: Date? = nil,
        using proxy: ScrollViewProxy
    ) {
        #if DEBUG && os(iOS)
        CalendarScrollDiagnostics.record("synchronize month external \(requestedMonth != nil) scrolling \(pagerInteraction.isScrolling)")
        #endif
        let isExternalRequest = requestedMonth != nil
        let normalizedVisibleMonth = TrackCalendarData.startOfMonth(
            containing: requestedMonth ?? visibleMonth,
            calendar: calendar
        )
        let destination = min(
            max(normalizedVisibleMonth, pagerMonthRange.lowerBound),
            pagerMonthRange.upperBound
        )

        if let internallyCommittedMonth = pagerInteraction.internallyCommittedMonth,
           calendar.isDate(
               internallyCommittedMonth,
               equalTo: destination,
               toGranularity: .month
           ) {
            pagerInteraction.internallyCommittedMonth = nil
            if let deferredMonth = pagerInteraction.deferredExternalMonth,
               calendar.isDate(
                   deferredMonth,
                   equalTo: destination,
                   toGranularity: .month
               ) {
                pagerInteraction.deferredExternalMonth = nil
            }
            return
        }

        pagerInteraction.cancelIdleCommit()
        pagerInteraction.acceptsUserVisibilityChanges = false
        if isExternalRequest {
            pagerRequest = nil
            pagerInteraction.invalidateProgrammaticRequest()
            pagerInteraction.pendingWindowReanchor = nil
        }
        guard !pagerInteraction.isScrolling else {
            if isExternalRequest {
                pagerInteraction.deferredExternalMonth = destination
            }
            return
        }
        pagerInteraction.deferredExternalMonth = nil
        if !pagerInteraction.isReady {
            pagerInteraction.initialTarget = destination
        }
        pagerInteraction.visibleCandidate = destination
        if updateRenderWindow(
            around: destination, preservingVisibleRow: false,
            onlyIfTargetIsMissing: true
        ) { return }
        scrollPagerWithoutAnimation(to: destination, using: proxy)
    }

    private func reconcilePagerMonths(using proxy: ScrollViewProxy) {
        if let anchor = pagerInteraction.takeWindowReanchor(
            queuedRequest: pagerRequest,
            renderedItems: Set(calendarMonthStreamItems(for: pagerMonths))
        ) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            #if DEBUG && os(iOS)
            CalendarScrollDiagnostics.record("reanchor stream window")
            #endif
            withTransaction(transaction) { proxy.scrollTo(anchor, anchor: .top) }
            return
        }
        let authoritativeMonth = TrackCalendarData.startOfMonth(
            containing: visibleMonth,
            calendar: calendar
        )
        let action = pagerInteraction.actionForMonthStructureChange(
            queuedRequest: pagerRequest,
            authoritativeMonth: authoritativeMonth,
            validRange: pagerMonthRange
        )

        switch action {
        case .preserveProgrammatic(let destination, let generation):
            if !pagerInteraction.isScrolling {
                finishProgrammaticRequest(
                    destination,
                    generation: generation,
                    using: proxy
                )
            }
        case .preserveQueued:
            break
        case .preserveInteractive:
            if !pagerInteraction.isScrolling {
                scheduleIdlePagerCommit()
            }
        case .alignAuthoritative(let destination):
            if let pagerRequest, !pagerMonthRange.contains(pagerRequest) {
                self.pagerRequest = nil
            }
            if pagerInteraction.isScrolling {
                pagerInteraction.deferredExternalMonth = destination
            } else {
                synchronizePagerPosition(
                    to: destination,
                    using: proxy
                )
            }
        }
    }

    private func resetPagerForLayoutChange(using proxy: ScrollViewProxy) {
        let authoritativeMonth = TrackCalendarData.startOfMonth(
            containing: visibleMonth,
            calendar: calendar
        )
        let destination = pagerInteraction.targetForLayoutReset(
            queuedRequest: pagerRequest,
            authoritativeMonth: authoritativeMonth,
            validRange: pagerMonthRange
        )

        pagerInteraction.cancelIdleCommit()
        pagerInteraction.invalidateProgrammaticRequest()
        pagerInteraction.isReady = false
        pagerInteraction.isScrolling = false
        pagerInteraction.acceptsUserVisibilityChanges = false
        pagerInteraction.initialTarget = destination
        pagerInteraction.visibleCandidate = destination
        pagerInteraction.visibleStreamMonths = []
        pagerInteraction.deferredExternalMonth = nil
        pagerInteraction.internallyCommittedMonth = nil
        pagerInteraction.pendingWindowReanchor = nil
        pagerRequest = nil
        if updateRenderWindow(
            around: destination, preservingVisibleRow: false,
            onlyIfTargetIsMissing: true
        ) {
            commitPagerMonthIfNeeded(destination)
            return
        }
        scrollPagerWithoutAnimation(to: destination, using: proxy)
        commitPagerMonthIfNeeded(destination)
    }

    private func scrollPagerWithoutAnimation(
        to destination: Date,
        using proxy: ScrollViewProxy
    ) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(
                CalendarMonthStreamItem.days(destination, week: 0),
                anchor: .top
            )
        }
    }

    private func recordVisiblePagerMonth(
        from visibleItems: [CalendarMonthStreamItem],
        using proxy: ScrollViewProxy
    ) {
        // Observe the visible row without binding it back as a scroll command.
        // An ID binding can retarget a fast native flick to each newly visible
        // row when SwiftUI refreshes this view, abruptly cancelling its inertia.
        let visibleSet = Set(visibleItems)
        if let topRow = calendarMonthStreamItems(for: pagerMonths).first(where: visibleSet.contains) {
            pagerInteraction.topVisibleStreamItem = topRow
        }
        let visibleMonths: [Date] = visibleItems.compactMap { item in
            guard case .days(let month, _) = item else { return nil }
            return TrackCalendarData.startOfMonth(
                containing: month,
                calendar: calendar
            )
        }
        let normalizedMonths = Array(Set(visibleMonths)).sorted()
        pagerInteraction.visibleStreamMonths = normalizedMonths
        guard !normalizedMonths.isEmpty else { return }

        if !pagerInteraction.isReady {
            guard let initialTarget = pagerInteraction.initialTarget else {
                return
            }
            guard normalizedMonths.contains(where: {
                calendar.isDate(
                    $0,
                    equalTo: initialTarget,
                    toGranularity: .month
                )
            }) else {
                guard pagerInteraction.visibleCandidate != normalizedMonths.first else {
                    return
                }
                pagerInteraction.visibleCandidate = normalizedMonths.first
                scrollPagerWithoutAnimation(to: initialTarget, using: proxy)
                return
            }
            pagerInteraction.isReady = true
            pagerInteraction.initialTarget = nil
            pagerInteraction.visibleCandidate = initialTarget
            return
        }

        guard pagerInteraction.acceptsUserVisibilityChanges,
              pagerInteraction.pendingProgrammaticMonth == nil else { return }
        guard let normalizedCandidate = normalizedMonths.first,
              pagerMonthRange.contains(normalizedCandidate) else { return }
        pagerInteraction.visibleCandidate = normalizedCandidate
        if !pagerInteraction.isScrolling {
            scheduleIdlePagerCommit()
        }
    }

    private func scheduleIdlePagerCommit(settledMonth: Date? = nil) {
        let interaction = pagerInteraction
        interaction.scheduleIdleCommit {
            if let settledMonth { interaction.visibleCandidate = settledMonth }
            #if DEBUG && os(iOS)
            CalendarScrollDiagnostics.record("commit stable idle month")
            #endif
            commitPagerMonthIfNeeded(interaction.visibleCandidate)
            interaction.acceptsUserVisibilityChanges = false
            updateRenderWindow(preservingVisibleRow: true)
        }
    }

    private func commitPagerMonthIfNeeded(_ candidate: Date? = nil) {
        guard let candidate = candidate
            ?? pagerInteraction.pendingProgrammaticMonth
            ?? pagerInteraction.visibleCandidate else { return }
        let destination = TrackCalendarData.startOfMonth(
            containing: candidate,
            calendar: calendar
        )
        guard pagerMonthRange.contains(destination),
              !calendar.isDate(
                destination,
                equalTo: visibleMonth,
                toGranularity: .month
              ) else {
            return
        }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        pagerInteraction.internallyCommittedMonth = destination
        withTransaction(transaction) {
            visibleMonth = destination
        }
    }

    private func canMoveMonth(by offset: Int) -> Bool {
        adjacentMonth(by: offset) != nil
    }

    private func moveMonth(by offset: Int) {
        guard let destination = adjacentMonth(by: offset) else { return }

        guard usesInteractiveMonthTransition else {
            if accessibilityReduceMotion {
                visibleMonth = destination
            } else {
                withAnimation(.smooth(duration: 0.22)) {
                    visibleMonth = destination
                }
            }
            return
        }

        pagerRequest = destination
    }

    private func performPagerRequest(
        _ requestedMonth: Date,
        using proxy: ScrollViewProxy
    ) {
        let destination = TrackCalendarData.startOfMonth(
            containing: requestedMonth,
            calendar: calendar
        )
        guard pagerMonthRange.contains(destination) else { return }

        let requestGeneration = pagerInteraction.beginProgrammaticRequest(
            to: destination
        )
        // Install a distant target before asking ScrollViewReader to find its
        // row; the stream task resumes this same request generation.
        if updateRenderWindow(
            around: destination, preservingVisibleRow: false,
            onlyIfTargetIsMissing: true
        ) { return }

        if accessibilityReduceMotion {
            finishProgrammaticRequest(
                destination,
                generation: requestGeneration,
                using: proxy
            )
            return
        }

        withAnimation(
            .smooth(duration: 0.28),
            completionCriteria: .removed
        ) {
            proxy.scrollTo(
                CalendarMonthStreamItem.days(destination, week: 0),
                anchor: .top
            )
        } completion: {
            guard pagerInteraction.isCurrentProgrammaticRequest(
                destination,
                generation: requestGeneration
            ),
                  !pagerInteraction.isScrolling else { return }
            finishProgrammaticRequest(
                destination,
                generation: requestGeneration,
                using: proxy,
                alignsPosition: false
            )
        }
    }

    private func finishProgrammaticRequest(
        _ destination: Date,
        generation: UInt,
        using proxy: ScrollViewProxy,
        alignsPosition: Bool = true
    ) {
        guard pagerInteraction.isCurrentProgrammaticRequest(
            destination,
            generation: generation
        ),
              pagerMonthRange.contains(destination) else { return }
        if alignsPosition {
            scrollPagerWithoutAnimation(to: destination, using: proxy)
        }
        pagerInteraction.visibleCandidate = destination
        commitPagerMonthIfNeeded(destination)
        pagerInteraction.pendingProgrammaticMonth = nil
        pagerInteraction.acceptsUserVisibilityChanges = false
        pagerInteraction.deferredExternalMonth = nil
        updateRenderWindow(
            around: destination, preservingVisibleRow: false,
            explicitAnchorMonth: destination
        )
    }
}

enum TrackTimeGradient {
    struct Stop {
        let location: Double
        let red: Double
        let green: Double
        let blue: Double
    }

    static let stops = [
        Stop(location: 0.00, red: 0.23, green: 0.18, blue: 0.73),
        Stop(location: 0.25, red: 0.00, green: 0.48, blue: 1.00),
        Stop(location: 0.50, red: 0.19, green: 0.78, blue: 0.64),
        Stop(location: 0.75, red: 1.00, green: 0.58, blue: 0.00),
        Stop(location: 1.00, red: 1.00, green: 0.18, blue: 0.33)
    ]

    static func progress(
        for date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Double {
        guard let day = calendar.dateInterval(of: .day, for: date), day.duration > 0 else {
            return 0
        }
        return min(max(date.timeIntervalSince(day.start) / day.duration, 0), 1)
    }

    static func color(at progress: Double) -> Color {
        let value = min(max(progress, 0), 1)
        guard let upperIndex = stops.firstIndex(where: { $0.location >= value }) else {
            return color(from: stops[stops.count - 1])
        }
        guard upperIndex > 0 else { return color(from: stops[0]) }

        let lower = stops[upperIndex - 1]
        let upper = stops[upperIndex]
        let distance = upper.location - lower.location
        let fraction = distance > 0 ? (value - lower.location) / distance : 0
        return Color(
            red: lower.red + (upper.red - lower.red) * fraction,
            green: lower.green + (upper.green - lower.green) * fraction,
            blue: lower.blue + (upper.blue - lower.blue) * fraction
        )
    }

    static var gradient: Gradient {
        Gradient(stops: stops.map {
            Gradient.Stop(
                color: color(from: $0),
                location: $0.location
            )
        })
    }

    private static func color(from stop: Stop) -> Color {
        Color(red: stop.red, green: stop.green, blue: stop.blue)
    }
}

struct TrackMapViewportBounds: Sendable, Equatable {
    private static let worldWidth = MKMapSize.world.width

    let minX: Double
    let minY: Double
    let maxX: Double
    let maxY: Double

    init(_ rect: MKMapRect) {
        minX = rect.minX
        minY = rect.minY
        maxX = rect.maxX
        maxY = rect.maxY
    }

    init?<Point: TrackMapDisplayPoint>(points: [Point]) {
        guard let first = points.first else { return nil }
        let firstMapPoint = MKMapPoint(first.displayCoordinate)
        var minimumY = firstMapPoint.y
        var maximumY = firstMapPoint.y
        var xCoordinates = [firstMapPoint.x]
        xCoordinates.reserveCapacity(points.count)
        for point in points.dropFirst() {
            let mapPoint = MKMapPoint(point.displayCoordinate)
            xCoordinates.append(mapPoint.x)
            minimumY = min(minimumY, mapPoint.y)
            maximumY = max(maximumY, mapPoint.y)
        }
        let horizontalRange = Self.shortestWrappedRange(for: xCoordinates)
        minX = horizontalRange.lowerBound
        minY = minimumY
        maxX = horizontalRange.upperBound
        maxY = maximumY
    }

    var width: Double { maxX - minX }
    var height: Double { maxY - minY }

    var mapRect: MKMapRect {
        MKMapRect(
            x: minX,
            y: minY,
            width: max(width, 1),
            height: max(height, 1)
        )
    }

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        let point = MKMapPoint(coordinate)
        let x = unwrappedX(point.x)
        return x >= minX
            && x <= maxX
            && point.y >= minY
            && point.y <= maxY
    }

    func unwrappedX(_ rawX: Double) -> Double {
        let centerX = (minX + maxX) / 2
        return rawX + round((centerX - rawX) / Self.worldWidth) * Self.worldWidth
    }

    private static func shortestWrappedRange(
        for xCoordinates: [Double]
    ) -> ClosedRange<Double> {
        guard xCoordinates.count > 1 else {
            let x = xCoordinates[0]
            return x...x
        }

        let sorted = xCoordinates.sorted()
        var largestGap = -Double.infinity
        var rangeStartIndex = 0
        for index in sorted.indices {
            let next = index + 1 < sorted.count
                ? sorted[index + 1]
                : sorted[0] + worldWidth
            let gap = next - sorted[index]
            if gap > largestGap {
                largestGap = gap
                rangeStartIndex = (index + 1) % sorted.count
            }
        }

        let start = sorted[rangeStartIndex]
        let endIndex = (rangeStartIndex + sorted.count - 1) % sorted.count
        // Keep the observed endpoint itself. Reconstructing it as
        // start + (worldWidth - largestGap) can round one ULP inward.
        let end = sorted[endIndex] + (endIndex < rangeStartIndex ? worldWidth : 0)
        return start...end
    }
}

protocol TrackMapDisplayPoint {
    var displayCoordinate: CLLocationCoordinate2D { get }
}

struct DayTrackRenderPlan: @unchecked Sendable {
    struct RenderedPoint: Identifiable, @unchecked Sendable, TrackMapDisplayPoint {
        enum Role: Equatable, Sendable {
            case single
            case start
            case intermediate
            case end
        }

        let point: LocationPoint
        let displayCoordinate: CLLocationCoordinate2D
        let isDisplayCorrected: Bool
        let displayRunID: Int
        let sequenceIndex: Int
        let totalCount: Int

        var id: UUID { point.id }

        var role: Role {
            if totalCount == 1 { return .single }
            if sequenceIndex == 0 { return .start }
            if sequenceIndex == totalCount - 1 { return .end }
            return .intermediate
        }

        var roleLabel: String {
            switch role {
            case .single: L10n.text("地点")
            case .start: L10n.text("起点")
            case .intermediate: L10n.text("记录点")
            case .end: L10n.text("终点")
            }
        }
    }

    struct DisplayPolylineRun: Identifiable, @unchecked Sendable {
        let id: Int
        let coordinates: [CLLocationCoordinate2D]
    }

    struct TimedSegment: Identifiable, @unchecked Sendable {
        let id: Int
        let coordinates: [CLLocationCoordinate2D]
        let progress: Double
    }

    static let maximumDisplayPointCount = 1_200
    static let maximumGradientSegmentCount = 128
    static let empty = DayTrackRenderPlan()

    let isPrepared: Bool
    let sourcePointCount: Int
    let firstTimestamp: Date?
    let lastTimestamp: Date?
    let displayCoordinates: [CLLocationCoordinate2D]
    let displayPolylines: [[CLLocationCoordinate2D]]
    let displayPolylineRuns: [DisplayPolylineRun]
    let fallbackColoredSegments: [TimedSegment]
    let timedSegments: [TimedSegment]
    let renderedPoints: [RenderedPoint]
    let renderedPointByID: [UUID: RenderedPoint]
    let mapBounds: TrackMapViewportBounds?

    init(track: DayTrack, correctionEnabled: Bool = false) {
        let chronologicalPoints = track.chronologicalPoints
        // Assign runs before sampling: an omitted boundary point must not
        // reconnect separated runs that happen to use the same projection.
        var displayRunID = 0
        var previousCorrection: Bool?
        let renderedPoints = chronologicalPoints.enumerated().map { index, point in
            let projected = MapDisplayCoordinatePolicy.project(
                latitude: point.latitude,
                longitude: point.longitude,
                correctionEnabled: correctionEnabled
            )
            if let previousCorrection, previousCorrection != projected.corrected {
                displayRunID += 1
            }
            previousCorrection = projected.corrected
            return RenderedPoint(
                point: point,
                // Only the display projection changes. The original record is
                // still used for metadata, export, cloud sync and point details.
                displayCoordinate: CLLocationCoordinate2D(
                    latitude: projected.latitude,
                    longitude: projected.longitude
                ),
                isDisplayCorrected: projected.corrected,
                displayRunID: displayRunID,
                sequenceIndex: index,
                totalCount: chronologicalPoints.count
            )
        }
        let sampledRenderedPoints = Self.sampledPoints(
            renderedPoints,
            limit: Self.maximumDisplayPointCount
        )
        let coordinates = sampledRenderedPoints.map(\.displayCoordinate)

        isPrepared = true
        sourcePointCount = track.points.count
        firstTimestamp = track.chronologicalPoints.first?.timestamp
        lastTimestamp = track.chronologicalPoints.last?.timestamp
        displayCoordinates = coordinates
        let polylineRuns = Self.continuousDisplayRuns(sampledRenderedPoints)
            .filter { $0.count > 1 }
            .compactMap { run -> DisplayPolylineRun? in
                guard let first = run.first else { return nil }
                return DisplayPolylineRun(
                    id: first.displayRunID,
                    coordinates: run.map(\.displayCoordinate)
                )
            }
        displayPolylineRuns = polylineRuns
        displayPolylines = polylineRuns.map(\.coordinates)
        let segmentLayout = Self.makeTimedSegments(
            points: sampledRenderedPoints,
            coordinates: coordinates
        )
        timedSegments = segmentLayout.timed
        fallbackColoredSegments = segmentLayout.fallback
        self.renderedPoints = renderedPoints
        renderedPointByID = Dictionary(
            renderedPoints.map { ($0.id, $0) },
            uniquingKeysWith: { _, newest in newest }
        )
        mapBounds = TrackMapViewportBounds(points: renderedPoints)
    }

    private init() {
        isPrepared = false
        sourcePointCount = 0
        firstTimestamp = nil
        lastTimestamp = nil
        displayCoordinates = []
        displayPolylines = []
        displayPolylineRuns = []
        fallbackColoredSegments = []
        timedSegments = []
        renderedPoints = []
        renderedPointByID = [:]
        mapBounds = nil
    }

    private static func sampledPoints(
        _ points: [RenderedPoint],
        limit: Int
    ) -> [RenderedPoint] {
        guard points.count > limit, limit > 1 else { return points }
        let lastIndex = points.count - 1
        return (0..<limit).map { sampleIndex in
            points[sampleIndex * lastIndex / (limit - 1)]
        }
    }

    private static func makeTimedSegments(
        points: [RenderedPoint],
        coordinates: [CLLocationCoordinate2D]
    ) -> (timed: [TimedSegment], fallback: [TimedSegment]) {
        guard points.count > 1, coordinates.count == points.count else { return ([], []) }

        // Do not draw a fictitious jump where the display coordinate system
        // changes at a coverage boundary. Color segments follow the same runs
        // as the white route backing.
        let runs = continuousDisplayRuns(points).filter { $0.count > 1 }
        guard !runs.isEmpty else { return ([], []) }

        if runs.count <= maximumGradientSegmentCount {
            // Every run receives at least one gradient segment; distribute any
            // remaining budget proportionally across multi-edge runs so total
            // segments never exceed `maximumGradientSegmentCount` and no run is
            // dropped by rounding.
            let extraBudget = maximumGradientSegmentCount - runs.count
            let totalExtraEdges = runs.reduce(0) { $0 + max(0, $1.count - 2) }
            var budgets = Array(repeating: 1, count: runs.count)
            if extraBudget > 0, totalExtraEdges > 0 {
                var allocated = 0
                for index in runs.indices {
                    let extraEdges = max(0, runs[index].count - 2)
                    guard extraEdges > 0 else { continue }
                    let share = min(extraEdges, extraBudget * extraEdges / totalExtraEdges)
                    budgets[index] += share
                    allocated += share
                }
                var remaining = extraBudget - allocated
                if remaining > 0 {
                    for index in runs.indices where remaining > 0 {
                        let capacity = (runs[index].count - 1) - budgets[index]
                        guard capacity > 0 else { continue }
                        let add = min(capacity, remaining)
                        budgets[index] += add
                        remaining -= add
                    }
                }
            }
            var segments: [TimedSegment] = []
            for (run, budget) in zip(runs, budgets) {
                for segment in makeContinuousTimedSegments(points: run, limit: budget) {
                    segments.append(TimedSegment(
                        id: segments.count,
                        coordinates: segment.coordinates,
                        progress: segment.progress
                    ))
                }
            }
            return (segments, [])
        }

        // More independent runs than the gradient budget permits: retain a
        // representative 128-segment time gradient and provide a visible
        // fallback stroke for every remaining run without bridging boundaries.
        let allRunSegments = runs.enumerated().map { index, run in
            let midpointIndex = run.count / 2
            return TimedSegment(
                id: index,
                coordinates: run.map(\.displayCoordinate),
                progress: TrackTimeGradient.progress(
                    for: run[midpointIndex].point.timestamp
                )
            )
        }
        var selectedIndices = Set<Int>()
        var timed: [TimedSegment] = []
        timed.reserveCapacity(maximumGradientSegmentCount)
        for index in 0..<maximumGradientSegmentCount {
            let sourceIndex = index * (allRunSegments.count - 1) / (maximumGradientSegmentCount - 1)
            selectedIndices.insert(sourceIndex)
            let segment = allRunSegments[sourceIndex]
            timed.append(TimedSegment(
                id: index,
                coordinates: segment.coordinates,
                progress: segment.progress
            ))
        }
        var fallback: [TimedSegment] = []
        for (index, segment) in allRunSegments.enumerated() where !selectedIndices.contains(index) {
            fallback.append(TimedSegment(
                id: fallback.count,
                coordinates: segment.coordinates,
                progress: segment.progress
            ))
        }
        return (timed, fallback)
    }

    private static func continuousDisplayRuns(_ points: [RenderedPoint]) -> [[RenderedPoint]] {
        var runs: [[RenderedPoint]] = []
        for point in points {
            if let last = runs.last?.last,
               last.displayRunID == point.displayRunID {
                runs[runs.count - 1].append(point)
            } else {
                runs.append([point])
            }
        }
        return runs
    }

    private static func makeContinuousTimedSegments(
        points: [RenderedPoint],
        limit: Int
    ) -> [TimedSegment] {
        let coordinates = points.map(\.displayCoordinate)
        let edgeCount = points.count - 1
        let segmentCount = min(edgeCount, limit)
        return (0..<segmentCount).map { segmentIndex in
            let startIndex = segmentIndex * edgeCount / segmentCount
            let endIndex = (segmentIndex + 1) * edgeCount / segmentCount
            let midpointIndex = (startIndex + endIndex) / 2
            return TimedSegment(
                id: segmentIndex,
                coordinates: Array(coordinates[startIndex...endIndex]),
                progress: TrackTimeGradient.progress(
                    for: points[midpointIndex].point.timestamp
                )
            )
        }
    }
}

/// Selection used by the map marker and its point-detail controls.
struct TrackMapPointSelectionState: Equatable, Sendable {
    private(set) var selectedPointID: UUID?
    private(set) var followsLatest = true

    mutating func reconcile(orderedPointIDs: [UUID]) {
        if followsLatest || (selectedPointID.map { !orderedPointIDs.contains($0) } ?? true) {
            selectedPointID = orderedPointIDs.last
            followsLatest = true
        }
    }

    mutating func select(_ pointID: UUID, orderedPointIDs: [UUID]) {
        guard orderedPointIDs.contains(pointID) else { return }
        selectedPointID = pointID
        followsLatest = pointID == orderedPointIDs.last
    }
}

private struct TrackMapSelectedRecordProbe: ViewModifier {
    let point: LocationPoint

    func body(content: Content) -> some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-uiTestCoordinateCapture") {
            content
                .accessibilityIdentifier("tracks.map-selected-record")
                .accessibilityValue("\(point.id.uuidString)|\(point.latitude)|\(point.longitude)|\(point.timestamp.timeIntervalSince1970)")
        } else {
            content
        }
        #else
        content
        #endif
    }
}

enum TrackMapReservedRegionLayout {
    struct OverlayAdjustment: Equatable {
        var summaryTopInset: CGFloat = 0
        var summaryLeadingInset: CGFloat = 0
        var detailLeadingInset: CGFloat = 0
        var detailTrailingInset: CGFloat = 0
        var detailBottomInset: CGFloat = 0
    }

    static func adjustment(
        containerSize: CGSize,
        occlusions: [CGRect],
        divisions: [CGRect],
        summarySize: CGSize = .zero,
        detailHeight: CGFloat = 0,
        margin: CGFloat = 12
    ) -> OverlayAdjustment {
        guard containerSize.width > 0, containerSize.height > 0 else { return .init() }
        var result = OverlayAdjustment()
        let effectiveSummaryWidth = summarySize.width > 0
            ? min(summarySize.width, containerSize.width)
            : min(containerSize.width * 0.55, 260)
        let effectiveSummaryHeight = summarySize.height > 0
            ? min(summarySize.height, containerSize.height)
            : min(containerSize.height * 0.35, 110)
        let topLeadingZone = CGRect(
            x: margin,
            y: margin,
            width: effectiveSummaryWidth,
            height: effectiveSummaryHeight
        )
        for rect in occlusions + divisions where rect.width > 0 && rect.height > 0 && rect.intersects(topLeadingZone) {
            // Shift below a top-leading camera/Dynamic Island cutout or fold
            // unless clearing horizontally takes less space.
            let verticalPush = max(0, rect.maxY - margin)
            let horizontalPush = max(0, rect.maxX - margin)
            if verticalPush <= horizontalPush {
                result.summaryTopInset = max(result.summaryTopInset, verticalPush)
            } else {
                result.summaryLeadingInset = max(result.summaryLeadingInset, horizontalPush)
            }
        }
        let effectiveDetailHeight = detailHeight > 0 ? detailHeight : 104
        let requiredBottomRoom = effectiveDetailHeight + margin * 2
        let bottomDetailZone = CGRect(
            x: margin,
            y: max(0, containerSize.height - effectiveDetailHeight - margin),
            width: max(0, containerSize.width - margin * 2),
            height: effectiveDetailHeight
        )
        for rect in occlusions where rect.width > 0 && rect.height > 0 && rect.intersects(bottomDetailZone) {
            result.detailBottomInset = max(
                result.detailBottomInset,
                max(0, containerSize.height - rect.minY)
            )
        }
        for rect in divisions where rect.width > 0 && rect.height > 0 {
            if rect.height >= rect.width {
                // Vertical hinge divides left/right panes: keep the bottom detail
                // bar in whichever side offers more room so it never crosses the fold.
                let leftRoom = rect.minX
                let rightRoom = containerSize.width - rect.maxX
                if rightRoom >= leftRoom {
                    result.detailLeadingInset = max(result.detailLeadingInset, max(0, rect.maxX - margin))
                } else {
                    result.detailTrailingInset = max(
                        result.detailTrailingInset,
                        max(0, containerSize.width - rect.minX - margin)
                    )
                }
            } else {
                // Horizontal hinge divides top/bottom panes: keep bottom controls
                // inside the lower segment or lift above a fold that leaves less
                // than the measured detail panel height plus margins.
                let bottomRoom = containerSize.height - rect.maxY
                if bottomRoom < requiredBottomRoom {
                    result.detailBottomInset = max(
                        result.detailBottomInset,
                        max(0, containerSize.height - rect.minY)
                    )
                }
            }
        }
        return result
    }
}

struct DayTrackMapView: View {
    let track: DayTrack
    #if DEBUG
    // Test receipts observe the exact plan installed in this map view.
    // Release builds do not expose the verification callback.
    var onRenderPlanPrepared: (@MainActor (UUID, Bool, DayTrackRenderPlan) -> Void)? = nil
    #endif

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var accessibilityReduceTransparency
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var renderPlan = DayTrackRenderPlan.empty
    @State private var preparedRenderInputID: String?
    @State private var preparedMapDisplayCorrectionEnabled: Bool?
    @State private var pointSelection = TrackMapPointSelectionState()
    @State private var isPointDetailPresented = true
    @State private var isPointNumberPickerPresented = false
    @State private var summaryBadgeSize: CGSize = .zero
    @State private var detailPanelHeight: CGFloat = 0

    private var selectedPointID: UUID? { pointSelection.selectedPointID }

    private var selectedPoint: DayTrackRenderPlan.RenderedPoint? {
        selectedPointID.flatMap { renderPlan.renderedPointByID[$0] }
    }

    private var renderInputID: String {
        "\(track.renderID)-\(settings.mapDisplayCorrectionEnabled)-\(MapDisplayCoordinatePolicy.schemaRevision)"
    }

    var body: some View {
        Group {
            if renderPlan.isPrepared {
                trackMap
            } else {
                ProgressView("正在准备轨迹…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .clipShape(RoundedRectangle(
            cornerRadius: ShutterMapDesign.workspaceCardCornerRadius,
            style: .continuous
        ))
        .task(id: renderInputID) {
            let inputID = renderInputID
            // A collapsed navigation column can appear again without new
            // input. Keep the user's camera and closed point details intact.
            guard preparedRenderInputID != inputID || !renderPlan.isPrepared else { return }
            let hadPreparedPlan = renderPlan.isPrepared
            let previousCorrection = preparedMapDisplayCorrectionEnabled
            let input = track
            let correctionEnabled = settings.mapDisplayCorrectionEnabled
            let prepared = await Task.detached(priority: .userInitiated) {
                DayTrackRenderPlan(track: input, correctionEnabled: correctionEnabled)
            }.value
            guard !Task.isCancelled else { return }
            renderPlan = prepared
            preparedRenderInputID = inputID
            preparedMapDisplayCorrectionEnabled = correctionEnabled
            if prepared.sourcePointCount <= 1 {
                isPointNumberPickerPresented = false
            }
            pointSelection.reconcile(orderedPointIDs: prepared.renderedPoints.map(\.id))
            if !hadPreparedPlan {
                isPointDetailPresented = selectedPointID != nil
            } else if selectedPointID == nil {
                isPointDetailPresented = false
            }
            if !hadPreparedPlan || previousCorrection != correctionEnabled {
                cameraPosition = fittedCameraPosition(for: prepared)
            }
            #if DEBUG
            onRenderPlanPrepared?(input.renderID, correctionEnabled, prepared)
            #endif
        }
        .accessibilityLabel("\(track.day.formatted(date: .complete, time: .omitted))轨迹地图")
    }

    private var trackMap: some View {
        GeometryReader { geometry in
            let overlayAdjustment = reservedRegionAdjustment(in: geometry)
            Map(position: $cameraPosition) {
                ForEach(renderPlan.displayPolylineRuns) { run in
                    MapPolyline(coordinates: run.coordinates)
                        .stroke(
                            .white.opacity(0.82),
                            style: StrokeStyle(
                                lineWidth: 8,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )
                }

                ForEach(renderPlan.fallbackColoredSegments) { segment in
                    MapPolyline(coordinates: segment.coordinates)
                        .stroke(
                            TrackTimeGradient.color(at: segment.progress),
                            style: StrokeStyle(
                                lineWidth: 5,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )
                }

                ForEach(renderPlan.timedSegments) { segment in
                    MapPolyline(coordinates: segment.coordinates)
                        .stroke(
                            TrackTimeGradient.color(at: segment.progress),
                            style: StrokeStyle(
                                lineWidth: 5,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )
                }

                if let selectedPoint {
                    Annotation(
                        L10n.text("当前记录"),
                        coordinate: selectedPoint.displayCoordinate,
                        anchor: .center
                    ) {
                        if selectedPoint.role == .intermediate {
                            intermediatePointButton(selectedPoint)
                                .modifier(TrackMapSelectedRecordProbe(point: selectedPoint.point))
                        } else {
                            endpointButton(selectedPoint)
                                .modifier(TrackMapSelectedRecordProbe(point: selectedPoint.point))
                        }
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(elevation: .realistic))
            .mapControls {
                MapCompass()
                MapScaleView()
            }
            .overlay(alignment: .topLeading) {
                trackSummaryBadge
                    .onGeometryChange(for: CGSize.self) { proxy in
                        proxy.size
                    } action: { newSize in
                        if abs(newSize.width - summaryBadgeSize.width) > 0.5
                            || abs(newSize.height - summaryBadgeSize.height) > 0.5 {
                            summaryBadgeSize = newSize
                        }
                    }
                    .padding(.top, 12 + overlayAdjustment.summaryTopInset)
                    .padding(.leading, 12 + overlayAdjustment.summaryLeadingInset)
                    .padding(.trailing, 12)
                    .padding(.bottom, 12)
            }
            .overlay(alignment: .bottom) {
                if let selectedPoint, isPointDetailPresented {
                    pointDetailPanel(selectedPoint)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { newHeight in
                            if abs(newHeight - detailPanelHeight) > 0.5 {
                                detailPanelHeight = newHeight
                            }
                        }
                        .padding(.leading, 12 + overlayAdjustment.detailLeadingInset)
                        .padding(.trailing, 12 + overlayAdjustment.detailTrailingInset)
                        .padding(.bottom, 12 + overlayAdjustment.detailBottomInset)
                        .transition(
                            accessibilityReduceMotion
                                ? .opacity
                                : .move(edge: .bottom).combined(with: .opacity)
                        )
                }
            }
            .animation(
                accessibilityReduceMotion ? nil : .snappy(duration: 0.3),
                value: isPointDetailPresented
            )
        }
    }

    private func reservedRegionAdjustment(
        in geometry: GeometryProxy
    ) -> TrackMapReservedRegionLayout.OverlayAdjustment {
        #if os(iOS) && compiler(>=6.4)
        if #available(iOS 27.1, *) {
            let occlusions = geometry.reservedRegions(kind: .occlusion)
                .filter(\.isActive)
                .map(\.frame)
            let divisions = geometry.reservedRegions(kind: .division)
                .filter(\.isActive)
                .map(\.frame)
            return TrackMapReservedRegionLayout.adjustment(
                containerSize: geometry.size,
                occlusions: occlusions,
                divisions: divisions,
                summarySize: summaryBadgeSize,
                detailHeight: detailPanelHeight
            )
        }
        #endif
        return .init()
    }

    private func endpointButton(
        _ point: DayTrackRenderPlan.RenderedPoint
    ) -> some View {
        let isSelected = selectedPointID == point.id
        let appearance: (symbol: String, tint: Color) = switch point.role {
        case .single: ("mappin.and.ellipse", .blue)
        case .start: ("flag.fill", .green)
        case .end: ("flag.checkered", .red)
        case .intermediate: ("circle.fill", .blue)
        }

        return Button {
            withAnimation(accessibilityReduceMotion ? nil : .snappy(duration: 0.25)) {
                pointSelection.select(point.id, orderedPointIDs: renderPlan.renderedPoints.map(\.id))
                isPointDetailPresented = true
            }
        } label: {
            Image(systemName: appearance.symbol)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(appearance.tint, in: Circle())
                .overlay {
                    Circle()
                        .stroke(.white, lineWidth: isSelected ? 3 : 1.5)
                }
                .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                .scaleEffect(isSelected ? 1.14 : 1)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pointAccessibilityLabel(point))
        .accessibilityHint("显示这个保存地点的详细信息")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func intermediatePointButton(
        _ point: DayTrackRenderPlan.RenderedPoint
    ) -> some View {
        let isSelected = selectedPointID == point.id
        return Button {
            withAnimation(accessibilityReduceMotion ? nil : .snappy(duration: 0.25)) {
                pointSelection.select(point.id, orderedPointIDs: renderPlan.renderedPoints.map(\.id))
                isPointDetailPresented = true
            }
        } label: {
            Circle()
                .fill(TrackTimeGradient.color(
                    at: TrackTimeGradient.progress(for: point.point.timestamp)
                ))
                .frame(width: isSelected ? 13 : 8, height: isSelected ? 13 : 8)
                .overlay {
                    Circle()
                        .stroke(.white, lineWidth: isSelected ? 2.5 : 1.5)
                }
                .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pointAccessibilityLabel(point))
        .accessibilityHint("显示这个保存地点的详细信息")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func pointDetailPanel(
        _ renderedPoint: DayTrackRenderPlan.RenderedPoint
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let content = pointDetailContent(renderedPoint)
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 720)

        Group {
            if accessibilityReduceTransparency {
                content
                    .background(ShutterMapDesign.workspaceCardBackground, in: shape)
                    .overlay {
                        shape
                            .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
            } else if #available(iOS 26.0, macOS 26.0, *) {
                content.glassEffect(.regular.interactive(), in: shape)
            } else {
                content.background(.regularMaterial, in: shape)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tracks.map-point-controls")
        .modifier(TrackMapSelectedRecordProbe(point: renderedPoint.point))
    }

    @ViewBuilder
    private func pointDetailContent(
        _ renderedPoint: DayTrackRenderPlan.RenderedPoint
    ) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            pointDetailStack(renderedPoint)
        } else {
            ViewThatFits(in: .horizontal) {
                pointDetailRow(renderedPoint, showsTimeLabel: true)
                pointDetailStack(renderedPoint)
            }
        }
    }

    private func pointDetailStack(
        _ renderedPoint: DayTrackRenderPlan.RenderedPoint
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(pointDetailTimeLabel(
                renderedPoint.point.timestamp,
                showsLabel: true
            ))
            .font(.subheadline.weight(.medium))
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    pointDetailStepButton(renderedPoint, offset: -1)
                    pointNumberPicker(renderedPoint)
                    pointDetailStepButton(renderedPoint, offset: 1)
                    pointDetailCloseButton
                }
                .fixedSize(horizontal: true, vertical: false)

                VStack(alignment: .trailing, spacing: 6) {
                    pointNumberPicker(renderedPoint)
                    HStack(spacing: 6) {
                        pointDetailStepButton(renderedPoint, offset: -1)
                        pointDetailStepButton(renderedPoint, offset: 1)
                        pointDetailCloseButton
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func pointDetailRow(
        _ renderedPoint: DayTrackRenderPlan.RenderedPoint,
        showsTimeLabel: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Text(pointDetailTimeLabel(
                renderedPoint.point.timestamp,
                showsLabel: showsTimeLabel
            ))
            .font(.subheadline.weight(.medium))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 2)

            pointDetailStepButton(renderedPoint, offset: -1)
            pointNumberPicker(renderedPoint)
            pointDetailStepButton(renderedPoint, offset: 1)
            pointDetailCloseButton
        }
    }

    private func pointDetailTimeLabel(
        _ timestamp: Date,
        showsLabel: Bool
    ) -> String {
        let time = timestamp.formatted(date: .omitted, time: .standard)
        return showsLabel ? L10n.format("记录时间 %@", time) : time
    }

    private func selectPoint(_ target: DayTrackRenderPlan.RenderedPoint) {
        withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.25)) {
            pointSelection.select(target.id, orderedPointIDs: renderPlan.renderedPoints.map(\.id))
            isPointDetailPresented = true
            focusMap(on: target)
        }
    }

    private func selectPoint(at index: Int) {
        guard renderPlan.renderedPoints.indices.contains(index) else { return }
        selectPoint(renderPlan.renderedPoints[index])
    }

    @ViewBuilder
    private func pointDetailStepButton(
        _ point: DayTrackRenderPlan.RenderedPoint,
        offset: Int
    ) -> some View {
        let targetIndex = point.sequenceIndex + offset
        let canSelect = renderPlan.renderedPoints.indices.contains(targetIndex)
        let isPrevious = offset < 0

        if point.totalCount > 1 {
            Button {
                selectPoint(at: targetIndex)
            } label: {
                Image(systemName: isPrevious ? "chevron.left" : "chevron.right")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .background(
                        Color.primary.opacity(accessibilityReduceTransparency ? 0.12 : 0.08),
                        in: Circle()
                    )
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSelect)
            .opacity(canSelect ? 1 : 0.35)
            .accessibilityLabel(
                isPrevious ? L10n.text("上一个记录点") : L10n.text("下一个记录点")
            )
            .accessibilityHint(
                canSelect
                    ? L10n.text("切换并在地图上定位这个记录点")
                    : (isPrevious
                        ? L10n.text("当前已经是第一个记录点")
                        : L10n.text("当前已经是最后一个记录点"))
            )
        }
    }

    private var pointDetailCloseButton: some View {
        Button {
            withAnimation(accessibilityReduceMotion ? nil : .snappy(duration: 0.25)) {
                isPointNumberPickerPresented = false
                isPointDetailPresented = false
            }
        } label: {
            Image(systemName: "xmark")
                .font(.body.weight(.semibold))
                .frame(width: 36, height: 36)
                .background(
                    Color.primary.opacity(accessibilityReduceTransparency ? 0.12 : 0.08),
                    in: Circle()
                )
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭地点详情")
        .accessibilityHint("地点标记会保留在地图上，点击后可重新打开")
    }

    @ViewBuilder
    private func pointNumberPicker(
        _ point: DayTrackRenderPlan.RenderedPoint
    ) -> some View {
        if point.totalCount == 1 {
            Text("\(point.sequenceIndex + 1)/\(point.totalCount)")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .fixedSize()
                .accessibilityLabel("第 \(point.sequenceIndex + 1) 个，共 \(point.totalCount) 个")
                .accessibilityIdentifier("tracks.single-point-number")
        } else {
            Button {
                isPointNumberPickerPresented = true
            } label: {
                pointNumberPickerLabel(point)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $isPointNumberPickerPresented, arrowEdge: .bottom) {
                Group {
                    #if os(iOS)
                    pointNumberWheel
                        .presentationCompactAdaptation(.popover)
                    #else
                    pointNumberWheel
                    #endif
                }
            }
            .accessibilityLabel("选择地点序号")
            .accessibilityValue("第 \(point.sequenceIndex + 1) 个，共 \(point.totalCount) 个")
            .accessibilityHint("打开数字滚轮并直接选择地点")
        }
    }

    private func pointNumberPickerLabel(
        _ point: DayTrackRenderPlan.RenderedPoint
    ) -> some View {
        HStack(spacing: 4) {
            Text("\(point.sequenceIndex + 1)/\(point.totalCount)")
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .font(.subheadline.weight(.semibold))
        .monospacedDigit()
        .padding(.horizontal, 10)
        .frame(minWidth: 68, minHeight: 44)
        .background(
            Color.primary.opacity(accessibilityReduceTransparency ? 0.12 : 0.08),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .stroke(
                    Color.primary.opacity(accessibilityReduceTransparency ? 0.18 : 0.10),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
        }
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle())
    }

    private var pointNumberWheel: some View {
        VStack(spacing: 8) {
            HStack {
                Text("选择地点")
                    .font(.headline)
                Spacer()
                Button("完成") {
                    isPointNumberPickerPresented = false
                }
                .fontWeight(.semibold)
            }

            #if os(iOS)
            Picker("选择地点序号", selection: selectedPointIDBinding) {
                ForEach(renderPlan.renderedPoints) { point in
                    Text("\(point.sequenceIndex + 1)/\(renderPlan.renderedPoints.count)")
                        .monospacedDigit()
                        .tag(Optional(point.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.wheel)
            .frame(height: 190)
            .clipped()
            #else
            macPointNumberScroller
            #endif
        }
        .padding(16)
        .frame(width: 250)
    }

    #if os(macOS)
    private var macPointNumberScroller: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(renderPlan.renderedPoints) { point in
                        let isSelected = selectedPoint?.id == point.id
                        Button {
                            selectPoint(point)
                            withAnimation(accessibilityReduceMotion ? nil : .snappy(duration: 0.2)) {
                                proxy.scrollTo(point.id, anchor: .center)
                            }
                        } label: {
                            Text("\(point.sequenceIndex + 1)/\(renderPlan.renderedPoints.count)")
                                .font(.body.weight(isSelected ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? .white : .primary)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .background(
                                    isSelected ? Color.accentColor : .clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .id(point.id)
                    }
                }
                .padding(.vertical, 72)
            }
            .scrollIndicators(.hidden)
            .frame(height: 190)
            .mask {
                LinearGradient(
                    colors: [.clear, .black, .black, .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .onAppear {
                if let targetID = selectedPoint?.id ?? renderPlan.renderedPoints.first?.id {
                    proxy.scrollTo(targetID, anchor: .center)
                }
            }
            .onChange(of: selectedPoint?.id) { _, id in
                guard let id else { return }
                withAnimation(accessibilityReduceMotion ? nil : .snappy(duration: 0.2)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }
    #endif

    private var selectedPointIDBinding: Binding<UUID?> {
        Binding(
            get: { selectedPoint?.id },
            set: { id in
                guard let id, let target = renderPlan.renderedPointByID[id] else { return }
                selectPoint(target)
            }
        )
    }

    private func focusMap(on point: DayTrackRenderPlan.RenderedPoint) {
        cameraPosition = .region(MKCoordinateRegion(
            center: point.displayCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.008, longitudeDelta: 0.008)
        ))
    }

    private func pointAccessibilityLabel(
        _ point: DayTrackRenderPlan.RenderedPoint
    ) -> String {
        let status = point.point.canBeWrittenToGPX
            ? L10n.text("有效 GPX 记录点")
            : L10n.text("无法写入 GPX")
        return L10n.format(
            "%@，第 %lld 个，%@，%@",
            point.roleLabel,
            Int64(point.sequenceIndex + 1),
            point.point.timestamp.formatted(date: .omitted, time: .standard),
            status
        )
    }

    @ViewBuilder
    private var trackSummaryBadge: some View {
        let locationCount = Label(
            "\(renderPlan.sourcePointCount) 个地点",
            systemImage: "mappin.and.ellipse"
        )
        let coordinateInfo = ShutterMapInfoButton(
            accessibilityLabel: "了解地图坐标",
            title: "地图坐标",
            message: "仅调整地图显示，原始 GPS 坐标不变。"
        )
        let content = VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    locationCount
                    Text(timeRange)
                    coordinateInfo
                }
                .fixedSize(horizontal: true, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        locationCount
                            .fixedSize(horizontal: false, vertical: true)
                        coordinateInfo
                    }
                    Text(timeRange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 7) {
                Text("0时")
                Capsule()
                    .fill(LinearGradient(
                        gradient: TrackTimeGradient.gradient,
                        startPoint: .leading,
                        endPoint: .trailing
                    ))
                    .frame(width: 112, height: 5)
                Text("24时")
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("轨迹颜色从零时到二十四时变化")
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)

        Group {
            if accessibilityReduceTransparency {
                content
                    .background(ShutterMapDesign.workspaceCardBackground, in: RoundedRectangle(cornerRadius: 16))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    }
            } else if #available(iOS 26.0, macOS 26.0, *) {
                content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            } else {
                content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tracks.map-summary")
    }

    private var timeRange: String {
        DayTrack.shortTimeRangeText(
            first: renderPlan.firstTimestamp, last: renderPlan.lastTimestamp, count: renderPlan.sourcePointCount
        )
    }

    private func fittedCameraPosition(for plan: DayTrackRenderPlan) -> MapCameraPosition {
        guard let first = plan.renderedPoints.first else { return .automatic }

        if plan.renderedPoints.count == 1 {
            return .region(MKCoordinateRegion(
                center: first.displayCoordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
            ))
        }

        guard let bounds = plan.mapBounds else { return .automatic }
        let rect = bounds.mapRect

        let horizontalPadding = max(rect.size.width * 0.2, 2_000)
        let verticalPadding = max(rect.size.height * 0.2, 2_000)
        return .rect(rect.insetBy(dx: -horizontalPadding, dy: -verticalPadding))
    }

}
