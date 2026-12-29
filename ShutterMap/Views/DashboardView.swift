import Combine
import SwiftUI
#if os(iOS)
import UIKit
#endif

enum DashboardPresentation {
    case standalone
    case workspace
}

#if os(iOS)
private struct DashboardLocationAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let isAutomatic: Bool
    let approximatePoint: LocationPoint?
    let accuracyNoticeGeneration: UUID?
    let accuracyNoticeResetGeneration: UUID?
    let gpxFailureMessage: String?
}
#endif

/// Recording modes share the action symbol geometry. Text-only fields use
/// the same content inset as forms on the other pages.
private struct DashboardRowLabel<Title: View>: View {
    let systemImage: String?
    let isActive: Bool
    @ViewBuilder let title: Title

    init(
        systemImage: String? = nil,
        isActive: Bool = false,
        @ViewBuilder title: () -> Title
    ) {
        self.systemImage = systemImage
        self.isActive = isActive
        self.title = title()
    }

    var body: some View {
        Group {
            if let systemImage {
                Label {
                    title.foregroundStyle(.primary)
                } icon: {
                    Image(systemName: systemImage)
                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                }
                .labelStyle(ShutterMapActionLabelStyle())
            } else {
                title.foregroundStyle(.primary)
            }
        }
        .font(ShutterMapDesign.rowTitleFont)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Keep help beside its title while the switch stays at the trailing edge.
/// Long titles can wrap without pushing the switch down.
private struct DashboardModeRow<Title: View, Help: View, Control: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder let title: () -> Title
    @ViewBuilder let help: () -> Help
    @ViewBuilder let control: () -> Control

    private var titleWithHelp: some View {
        HStack(spacing: 0) {
            title()
            help().fixedSize()
        }
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    titleWithHelp
                    control().fixedSize().frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 8) {
                    titleWithHelp.frame(maxWidth: .infinity, alignment: .leading)
                    control().fixedSize()
                }
            }
        }
        .font(ShutterMapDesign.rowTitleFont)
    }
}

#if os(iOS)
/// Keep the two unit choices close to their trigger without the system menu's
/// wide minimum width. Intrinsic sizing also lets larger text remain readable.
private struct DashboardTimeUnitPicker: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var unit: ContinuousRecordingDurationUnit
    let displayLabel: String
    let identifier: String
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            HStack(spacing: 4) {
                Text(displayLabel)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
            .font(ShutterMapDesign.rowTitleFont)
            .fontWeight(.regular)
            .foregroundStyle(.primary)
            .fixedSize()
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("时间单位")
        .accessibilityValue(displayLabel)
        .accessibilityIdentifier(identifier + "-unit")
        .popover(isPresented: $isPresented, attachmentAnchor: .rect(.bounds)) {
            VStack(spacing: 0) {
                ForEach(ContinuousRecordingDurationUnit.inputUnits) { choice in
                    Button {
                        unit = choice
                        isPresented = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .imageScale(.small)
                                .foregroundStyle(.primary)
                                .opacity(unit == choice ? 1 : 0)
                                .accessibilityHidden(true)
                            Text(choice.label)
                        }
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(unit == choice ? .isSelected : [])
                    .accessibilityIdentifier(identifier + "-unit-" + choice.rawValue)
                }
            }
            .font(ShutterMapDesign.rowTitleFont)
            .fontWeight(.regular)
            .foregroundStyle(.primary)
            .dynamicTypeSize(dynamicTypeSize)
            .padding(4)
            .frame(minWidth: 112)
            .fixedSize()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier + "-unit-popover")
            .presentationCompactAdaptation(.popover)
        }
    }
}
#endif

private struct DashboardBrandLayout {
    let isHorizontal: Bool
    let markSize: CGFloat
    let height: CGFloat
    let spacing: CGFloat
    let titleFont: Font
    let subtitleFont: Font

    init(
        availableSize: CGSize,
        usesAccessibilityLayout: Bool,
        dynamicTypeScale: CGFloat = 1
    ) {
        let usesTabletCanvas = availableSize.width >= 600
            && availableSize.height >= 700

        if !usesTabletCanvas {
            isHorizontal = !usesAccessibilityLayout
            height = availableSize.width > availableSize.height ? 72 : 104
            markSize = 56
            spacing = 6
            titleFont = .largeTitle.bold()
            subtitleFont = ShutterMapDesign.rowTitleFont
            return
        }

        if usesAccessibilityLayout {
            height = min(max(availableSize.height - 620, 88), 132)
        } else {
            // Seven standard form rows and compact section spacing reserve the
            // controls footprint. The brand receives the entire remainder.
            let controlsFootprint: CGFloat = usesTabletCanvas ? 470 : 532
            let proposedHeight = availableSize.height - controlsFootprint
            let maximumHeight = usesTabletCanvas
                ? min(availableSize.height * 0.56, 560)
                : min(availableSize.height * 0.42, 380)
            height = min(max(proposedHeight, 88), maximumHeight)
        }

        if usesAccessibilityLayout || height < 150 {
            isHorizontal = true
            // Keep the compact header at the same height, but let the brand
            // carry the same visual weight as the root navigation titles.
            markSize = min(max(height - 12, 56), min(84, availableSize.width * 0.20))
            spacing = 6
            titleFont = .largeTitle.bold()
            subtitleFont = .body.weight(.medium)
        } else {
            isHorizontal = false
            let maximumMarkSize: CGFloat = usesTabletCanvas ? 300 : 208
            let widthFraction: CGFloat = usesTabletCanvas ? 0.42 : 0.46
            markSize = min(
                height * 0.58,
                min(maximumMarkSize, availableSize.width * widthFraction)
            )
            spacing = 8
            let scale = max(1, dynamicTypeScale)
            let maximumTitleSize: CGFloat = usesTabletCanvas ? 56 : 50
            let titleSize = min(max(markSize * 0.24, 34), maximumTitleSize) * scale
            let subtitleSize = min(max(titleSize / scale * 0.46, 17), 23) * scale
            titleFont = .system(size: titleSize, weight: .bold)
            subtitleFont = .system(size: subtitleSize, weight: .medium)
        }
    }
}

struct DashboardView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .body) private var timeInputWidth: CGFloat = 48
    @ScaledMetric(relativeTo: .body) private var brandBodyReferenceSize: CGFloat = 17
    #if os(iOS)
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    @Environment(\.duoUsesSingleScreen) private var duoUsesSingleScreen
    #endif
    @Environment(\.purchaseOfferPresentationTarget) private var purchaseOfferPresentationTarget
    @EnvironmentObject private var store: TrackStore
    @EnvironmentObject private var recorder: LocationRecorder
    @EnvironmentObject private var dailyGPX: DailyGPXExportService
    @EnvironmentObject private var cloud: CloudSyncService
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var purchase: PurchaseManager

    @State private var isUpdatingGPX = false
    @State private var workspaceTrackDate = Date()
    @State private var manualGPXStatus: DailyGPXExportService.Status?
    @State private var gpxIntervalPreference = ContinuousRecordingDurationUnitPreference(
        defaultsKey: "gpxUpdateIntervalUnit"
    )
    @State private var lowPowerIntervalPreference = ContinuousRecordingDurationUnitPreference(
        defaultsKey: "lowPowerStationaryUpdateIntervalUnit"
    )
    @State private var gpxIntervalDraft = ""
    @State private var lowPowerIntervalDraft = ""
    @State private var gpxIntervalSelection: TextSelection?
    @State private var lowPowerIntervalSelection: TextSelection?
    @State private var gpxIntervalError: String?
    @State private var lowPowerIntervalError: String?
    @FocusState private var gpxIntervalIsFocused: Bool
    @FocusState private var lowPowerIntervalIsFocused: Bool
    #if os(iOS)
    @State private var continuousDurationPreference = ContinuousRecordingDurationUnitPreference()
    @State private var continuousDurationDraft = ""
    @State private var continuousDurationSelection: TextSelection?
    @State private var continuousDurationError: String?
    @FocusState private var continuousDurationIsFocused: Bool
    @State private var isDashboardVisible = false
    @State private var locationAlert: DashboardLocationAlert?
    @State private var pendingManualLocationAlert: DashboardLocationAlert?
    #endif
    @State private var settingChangeWorkItem: Task<Void, Never>?
    private let presentation: DashboardPresentation
    private let showsWorkspaceTrack: Bool
    init(presentation: DashboardPresentation = .standalone,
         showsWorkspaceTrack: Bool = false) {
        self.presentation = presentation
        self.showsWorkspaceTrack = showsWorkspaceTrack
    }

    var body: some View {
        #if os(iOS)
        if LocalLocationCapture.isSupported {
            recordingDashboard
        } else {
            TracksView(presentation: presentation == .workspace ? .workspace : .standalone)
        }
        #else
        recordingDashboard
        #endif
    }

    private var recordingDashboard: some View {
        Group {
            if usesDuoPresentation {
                duoContent
            } else if presentation == .workspace {
                workspaceDashboard
            } else {
                NavigationStack {
                    GeometryReader { geometry in
                        standaloneDashboard(availableSize: geometry.size)
                    }
                    #if os(macOS)
                    .navigationTitle(navigationTitle)
                    #endif
                }
            }
        }
        .onAppear {
            refreshGPXIntervalDraft()
            #if os(iOS)
            isDashboardVisible = isEnabled
            refreshLowPowerIntervalDraft()
            refreshContinuousDurationDraft()
            if settings.automaticGPXExportEnabled {
                // A setting restored from iCloud can already be enabled before
                // this view exists, so no `onChange` event is guaranteed. The
                // location screen is the contextual place to resume the
                // idempotent When-In-Use -> Always authorization preparation.
                recorder.prepareAutomaticGPXBackgroundAuthorization()
            }
            presentLocationNoticeIfNeeded()
            #endif
        }
        #if os(iOS)
        .onDisappear {
            isDashboardVisible = false
        }
        .onChange(of: isEnabled) { _, enabled in
            // A capture can finish while the screen is disabled. Read the
            // latest visibility when deciding whether to show its result.
            isDashboardVisible = enabled
            if enabled { presentLocationNoticeIfNeeded() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { presentLocationNoticeIfNeeded() }
        }
        .onChange(of: recorder.approximateLocationNotice) { _, point in
            if point == nil, locationAlert?.isAutomatic == true {
                locationAlert = nil
            } else {
                presentLocationNoticeIfNeeded()
            }
        }
        .onChange(of: recorder.approximateLocationNoticeResetGeneration) { _, _ in
            if let notice = locationAlert {
                locationAlert = currentPrecisionNotice(notice)
            }
            if let notice = pendingManualLocationAlert {
                pendingManualLocationAlert = currentPrecisionNotice(notice)
            }
            presentLocationNoticeIfNeeded()
        }
        .onChange(of: locationAlert?.id) { _, alertID in
            if alertID == nil {
                presentLocationNoticeIfNeeded()
            }
        }
        .alert(item: $locationAlert) { notice in
            Alert(
                title: Text(notice.title),
                message: Text(notice.message),
                primaryButton: .default(Text(L10n.text("知道了"))) {
                    acknowledgeLocationNotice(notice)
                },
                secondaryButton: .default(Text(L10n.text("重新定位"))) {
                    acknowledgeLocationNotice(notice)
                    updateGPX()
                }
            )
        }
        #endif
        .onChange(of: settings.gpxUpdateIntervalSeconds) { _, _ in
            if !gpxIntervalIsFocused { refreshGPXIntervalDraft() }
            #if os(iOS)
            recorder.scheduledLocationIntervalDidChange()
            #endif
            scheduleDashboardSettingWork()
        }
        .onChange(of: settings.lowPowerStationaryUpdateIntervalSeconds) { _, _ in
            if !lowPowerIntervalIsFocused { refreshLowPowerIntervalDraft() }
            scheduleDashboardSettingWork()
        }
        .onChange(of: gpxIntervalIsFocused) { _, focused in
            if !focused { _ = commitGPXInterval() }
        }
        .onChange(of: lowPowerIntervalIsFocused) { _, focused in
            if !focused { _ = commitLowPowerInterval() }
        }
        #if os(iOS)
        .onChange(of: settings.continuousRecordingDurationSeconds) { _, _ in
            if !continuousDurationIsFocused {
                refreshContinuousDurationDraft()
            }
        }
        .onChange(of: continuousDurationIsFocused) { _, focused in
            if !focused { _ = commitContinuousDuration() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if gpxIntervalIsFocused || lowPowerIntervalIsFocused || continuousDurationIsFocused {
                HStack {
                    Spacer()
                    Button("完成") {
                        if gpxIntervalIsFocused {
                            if commitGPXInterval() { gpxIntervalIsFocused = false }
                        } else if lowPowerIntervalIsFocused {
                            if commitLowPowerInterval() { lowPowerIntervalIsFocused = false }
                        } else if commitContinuousDuration() {
                            continuousDurationIsFocused = false
                        }
                    }
                    .accessibilityIdentifier(
                        gpxIntervalIsFocused ? "dashboard.gpx-interval-done"
                        : lowPowerIntervalIsFocused ? "dashboard.stationary-interval-done"
                        : "dashboard.recording-duration-done"
                    )
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        #endif
        .onChange(of: recorder.isLowPowerRecordingEnabled) { _, enabled in
            scheduleDashboardSettingWork(shouldRefresh: enabled)
        }
        .onChange(of: settings.automaticGPXExportEnabled) { _, enabled in
            #if os(iOS)
            recorder.automaticGPXSettingDidChange(enabled: enabled)
            #endif
            scheduleDashboardSettingWork(shouldRefresh: enabled)
        }
    }

    private var usesDuoPresentation: Bool {
        #if os(iOS)
        isDuoWorkspace
        #else
        false
        #endif
    }

    @ViewBuilder
    private var duoContent: some View {
        #if os(iOS)
        NavigationStack {
            Group {
                if duoUsesSingleScreen {
                    duoSingleScreenContent
                        .transition(.opacity)
                } else {
                    workspaceDashboardPage(wrapsNavigationStack: false)
                        .transition(.opacity)
                }
            }
        }
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    private var duoSingleScreenContent: some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            DuoSingleScreenDashboardHost { verticalRailEdge in
                if let verticalRailEdge {
                    duoOuterRailDashboard(railEdge: verticalRailEdge)
                } else {
                    GeometryReader { geometry in
                        standaloneDashboard(availableSize: geometry.size)
                    }
                }
            }
        } else {
            GeometryReader { geometry in
                standaloneDashboard(availableSize: geometry.size)
            }
        }
        #else
        GeometryReader { geometry in
            standaloneDashboard(availableSize: geometry.size)
        }
        #endif
    }

    /// On iPhone Duo's folded outer display, the native vertical tab rail sits
    /// along the leading or trailing edge with a 24-point bottom margin, and
    /// its safe area already reserves the rail gutter. Mirror the unfolded
    /// Duo column's proportional card distribution so all four cards expand
    /// gently to align flush with the rail's bottom edge in portrait while
    /// keeping natural scrollable heights in landscape or accessibility sizes.
    @available(iOS 27.1, *)
    private func duoOuterRailDashboard(railEdge: HorizontalEdge) -> some View {
        let leadingPadding: CGFloat = railEdge == .leading ? 0 : ShutterMapDesign.formContentInset
        let trailingPadding: CGFloat = railEdge == .trailing ? 0 : ShutterMapDesign.formContentInset

        return GeometryReader { geometry in
            let fillsHeight = !dynamicTypeSize.isAccessibilitySize
                && geometry.size.height >= geometry.size.width

            ScrollView {
                VStack(alignment: .leading, spacing: ShutterMapDesign.trackSectionSpacing) {
                    brandHeader(availableSize: geometry.size)

                    DuoOuterProportionalCardColumn(
                        spacing: ShutterMapDesign.trackSectionSpacing,
                        fillsHeight: fillsHeight
                    ) {
                        duoOuterBalancedCard(fillsHeight: fillsHeight) {
                            lowPowerRows(separated: true)
                        }
                        duoOuterBalancedCard(fillsHeight: fillsHeight) {
                            timedLocationRows(separated: true)
                        }
                        duoOuterBalancedCard(fillsHeight: fillsHeight) {
                            continuousRecordingRows(separated: true)
                        }
                        duoOuterBalancedCard(fillsHeight: fillsHeight, expandsSingleAction: true) {
                            manualGPXRow(fillsHeight: fillsHeight, usesCardPressStyle: true)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil)
                }
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .padding(.top, 4)
                .padding(.bottom, 24)
                .frame(maxWidth: ShutterMapDesign.formMaxWidth)
                .frame(
                    maxWidth: .infinity,
                    minHeight: fillsHeight ? geometry.size.height : nil,
                    alignment: .top
                )
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea(.container))
            .toolbar(.hidden, for: .navigationBar)
        }
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private func duoOuterBalancedCard<Content: View>(
        fillsHeight: Bool,
        expandsSingleAction: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: ShutterMapDesign.workspaceCardCornerRadius,
            style: .continuous
        )
        return VStack(alignment: .leading, spacing: 0) {
            if fillsHeight && !expandsSingleAction {
                Spacer(minLength: 0)
            }
            content()
            if fillsHeight && !expandsSingleAction {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, expandsSingleAction ? 0 : ShutterMapDesign.formContentInset)
        .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .leading)
        .background(ShutterMapDesign.workspaceCardBackground, in: shape)
        .clipShape(shape)
        .accessibilityElement(children: .contain)
    }
    #endif

    private func standaloneDashboard(availableSize: CGSize) -> some View {
        Form {
            brandHeader(availableSize: availableSize)
            lowPowerRecordingSection
            timedLocationSection
            continuousRecordingSection
            manualGPXSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: ShutterMapDesign.formMaxWidth)
        .frame(maxWidth: .infinity)
        .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea(.container))
        #if os(iOS)
        .listSectionSpacing(ShutterMapDesign.trackSectionSpacing)
        .contentMargins(
            .bottom,
            bottomContentMargin(for: availableSize),
            for: .scrollContent
        )
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    private var workspaceDashboard: some View {
        workspaceDashboardPage(wrapsNavigationStack: true)
    }

    private func workspaceDashboardPage(wrapsNavigationStack: Bool) -> some View {
        ShutterMapWorkspacePage(
            title: "定位",
            horizontalInset: IPadWorkspaceLayout.pageHorizontalInset,
            wrapsNavigationStack: wrapsNavigationStack
        ) {
            if showsWorkspaceTrack {
                ShutterMapWorkspaceColumns(fillsColumns: true, primaryColumnFraction: 0.42) {
                    workspaceRecordingCards
                } secondary: {
                    workspaceTodayTrack
                }
            } else {
                workspaceRecordingCards
            }
        }
    }

    private var workspaceRecordingCards: some View {
        Group {
            if showsWorkspaceTrack {
                ShutterMapWorkspaceColumn { workspaceRecordingCardContent }
            } else {
                LazyVStack(spacing: ShutterMapDesign.trackSectionSpacing) {
                    workspaceRecordingCardContent
                }
            }
        }
    }

    @ViewBuilder
    private var workspaceRecordingCardContent: some View {
            ShutterMapWorkspaceCard {
                lowPowerRows(separated: true)
            }

            ShutterMapWorkspaceCard {
                timedLocationRows(separated: true)
            }

            ShutterMapWorkspaceCard {
                continuousRecordingRows(separated: true)
            }

            ShutterMapWorkspaceCard {
                manualGPXRows
            }
    }

    private var workspaceTodayTrack: some View {
        let track = store.dayTrack(containing: workspaceTrackDate)
        return VStack(spacing: 0) {
            HStack {
                Text("今日轨迹")
                    .font(ShutterMapDesign.rowTitleFont)
                Spacer(minLength: 8)
                Text("\(track?.points.count ?? 0) 个地点")
                    .font(ShutterMapDesign.rowTitleFont)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, ShutterMapDesign.formContentInset)
            .frame(minHeight: 60)

            Group {
                if let track {
                    DayTrackMapView(track: track)
                        .id(track.id)
                } else {
                    ContentUnavailableView(
                        "今天还没有轨迹",
                        systemImage: "map",
                        description: Text("开启定位后，今天的轨迹会在这里显示。")
                    )
                }
            }
            .frame(maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
        }
        .modifier(TrackSectionCardStyle())
        .accessibilityIdentifier("dashboard.workspace-today-track")
        .onReceive(
            NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
                .receive(on: DispatchQueue.main)
        ) { _ in
            workspaceTrackDate = Date()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)
                .receive(on: DispatchQueue.main)
        ) { _ in
            workspaceTrackDate = Date()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { workspaceTrackDate = Date() }
        }
    }

    private let navigationTitle = "ShutterMap"

    private func bottomContentMargin(for availableSize: CGSize) -> CGFloat {
        #if os(iOS)
        guard presentation == .standalone || (isDuoWorkspace && duoUsesSingleScreen) else { return 16 }
        #else
        guard presentation == .standalone else { return 16 }
        #endif
        #if os(iOS)
        // A short, wide phone display can place its native navigation at the
        // side. Use the current viewport, not a phone/tablet model check.
        return availableSize.width > availableSize.height ? 20 : 88
        #else
        return 16
        #endif
    }

    private func scheduleDashboardSettingWork(shouldRefresh: Bool = true) {
        settingChangeWorkItem?.cancel()
        settingChangeWorkItem = Task { [shouldRefresh] in
            do {
                try await Task.sleep(for: .milliseconds(220))
            } catch {
                return
            }
            guard !Task.isCancelled, shouldRefresh else {
                if !Task.isCancelled {
                    rescheduleBackgroundWork()
                }
                return
            }
            await cloud.refreshGPXIfDue(captureContext: .foreground)
            rescheduleBackgroundWork()
        }
    }

    private func brandHeader(availableSize: CGSize) -> some View {
        let layout = DashboardBrandLayout(
            availableSize: availableSize,
            usesAccessibilityLayout: dynamicTypeSize.isAccessibilitySize,
            dynamicTypeScale: brandBodyReferenceSize / 17
        )

        return Group {
            if layout.isHorizontal {
                HStack(spacing: 12) {
                    brandMark(size: layout.markSize)
                    brandText(layout: layout, alignment: .leading)
                }
            } else {
                VStack(alignment: .leading, spacing: layout.spacing) {
                    brandMark(size: layout.markSize)
                    brandText(layout: layout, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: dynamicTypeSize.isAccessibilitySize ? nil : layout.height, alignment: .center)
        .frame(minHeight: layout.height)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("ShutterMap，快门地图")
    }

    private func brandMark(size: CGFloat) -> some View {
        Image("BrandMark")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(
                RoundedRectangle(
                    cornerRadius: size * 0.22,
                    style: .continuous
                )
            )
    }

    private func brandText(
        layout: DashboardBrandLayout,
        alignment: HorizontalAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text("ShutterMap")
                .font(layout.titleFont)
                .lineLimit(1)
                .minimumScaleFactor(0.82)

            Text("快门地图")
                .font(layout.subtitleFont)
                .fontWeight(.regular)
                .foregroundStyle(.secondary)
        }
    }

    private var lowPowerRecordingSection: some View {
        Section {
            lowPowerRows(separated: false)
        }
    }

    @ViewBuilder
    private func lowPowerRows(separated: Bool) -> some View {
        #if os(iOS)
        DashboardModeRow {
            DashboardRowLabel(
                systemImage: recordingPresentation.systemImage,
                isActive: recorder.isLowPowerRecordingEnabled
            ) {
                Text(recordingPresentation.title)
            }
        } help: {
            dashboardHelpButton(for: .lowPower)
        } control: {
            Toggle("", isOn: Binding(
                get: { recorder.isLowPowerRecordingEnabled },
                set: { enabled in
                    if !enabled || purchase.requireFullAccess(in: purchaseOfferPresentationTarget) {
                        if enabled {
                            guard commitLowPowerInterval() else { return }
                            lowPowerIntervalIsFocused = false
                        }
                        recorder.setRecordingEnabled(enabled)
                        if enabled {
                            recorder.requestInitialLowPowerLocationIfNeeded()
                        }
                    }
                }
            ))
            .labelsHidden()
            .accessibilityLabel(recordingPresentation.title)
            .accessibilityIdentifier("dashboard.lowPower-toggle")
        }
        .shutterMapFormRow()

        ShutterMapAdaptiveRow {
            DashboardRowLabel {
                Text("静止记录间隔")
                    .font(ShutterMapDesign.rowTitleFont)
                    .foregroundStyle(.primary)
            }
            .contentShape(Rectangle())
            .onTapGesture { lowPowerIntervalIsFocused = true }
        } trailing: {
            intervalInputControl(
                title: "静止记录间隔", draft: $lowPowerIntervalDraft,
                selection: $lowPowerIntervalSelection,
                unit: lowPowerIntervalUnitBinding, focus: $lowPowerIntervalIsFocused,
                identifier: "dashboard.stationary-interval",
                commit: commitLowPowerInterval,
                clearError: { lowPowerIntervalError = nil }
            )
        }
        .shutterMapFormRow()
        if let lowPowerIntervalError {
            Text(lowPowerIntervalError)
                .font(ShutterMapDesign.rowTitleFont)
                .foregroundStyle(.red)
                .accessibilityIdentifier("dashboard.stationary-interval-error")
                .shutterMapFormRow()
        }

        if let guidance = recorder.preciseLocationGuidance,
           guidance != recorder.lastError,
           recorder.isLowPowerRecordingEnabled
            || settings.automaticGPXExportEnabled
            || recorder.timedRecordingEndsAt != nil
            || isUpdatingGPX {
            ShutterMapStatusLabel(
                title: guidance,
                systemImage: "location.slash",
                color: .orange
            )
            .font(ShutterMapDesign.rowTitleFont)
            .shutterMapFormRow()
        }

        if let alwaysGuidance = recorder.lowPowerAlwaysAuthorizationGuidance,
           alwaysGuidance != recorder.lastError {
            ShutterMapStatusLabel(
                title: alwaysGuidance,
                systemImage: "location.slash",
                color: .orange
            )
            .font(ShutterMapDesign.rowTitleFont)
            .shutterMapFormRow()
        }

        if let refreshGuidance = recorder.lowPowerBackgroundRefreshGuidance,
           refreshGuidance != recorder.lastError {
            ShutterMapStatusLabel(
                title: refreshGuidance,
                systemImage: "info.circle",
                color: .secondary
            )
            .font(ShutterMapDesign.rowTitleFont)
            .shutterMapFormRow()
        }

        if let error = recorder.lastError {
            ShutterMapStatusLabel(
                title: error,
                systemImage: "exclamationmark.triangle.fill",
                color: .orange
            )
                .font(ShutterMapDesign.rowTitleFont)
                .shutterMapFormRow()
        }

        if let persistenceError = store.persistenceError {
            ShutterMapStatusLabel(
                title: persistenceError,
                systemImage: "externaldrive.badge.exclamationmark",
                color: .red
            )
                .font(ShutterMapDesign.rowTitleFont)
                .shutterMapFormRow()
        }
        #else
        LabeledContent {
            Text(L10n.text("请在移动设备设置"))
        } label: {
            DashboardRowLabel(systemImage: "location") {
                Text("全天候低功耗")
            }
        }
        .shutterMapFormRow()
        #endif
    }

    #if os(iOS)
    private var recordingPresentation: AllDayRecordingPresentation {
        AllDayRecordingPresentation(
            isEnabled: recorder.isLowPowerRecordingEnabled,
            isRecording: recorder.isRecording,
            hasAlwaysAuthorization: recorder.authorizationStatus == .authorizedAlways,
            backgroundAvailability: recorder.backgroundLocationAvailability
        )
    }

    #endif

    private var timedLocationSection: some View {
        Section {
            timedLocationRows(separated: false)
        }
    }

    @ViewBuilder
    private func timedLocationRows(separated: Bool) -> some View {
        DashboardModeRow {
            DashboardRowLabel(
                systemImage: "clock.arrow.circlepath",
                isActive: purchase.hasFullAccess && settings.automaticGPXExportEnabled
            ) {
                Text("定时定位")
            }
        } help: {
            dashboardHelpButton(for: .timedLocation)
        } control: {
            Toggle("", isOn: Binding(
                get: {
                    purchase.hasFullAccess && settings.automaticGPXExportEnabled
                },
                set: { enabled in
                    if !enabled || purchase.requireFullAccess(in: purchaseOfferPresentationTarget) {
                        if enabled {
                            guard commitGPXInterval() else { return }
                            gpxIntervalIsFocused = false
                        }
                        settings.automaticGPXExportEnabled = enabled
                    }
                }
            ))
            .labelsHidden()
            .accessibilityLabel("定时定位")
            .accessibilityIdentifier("dashboard.timedLocation-toggle")
        }
        .shutterMapFormRow()

        ShutterMapAdaptiveRow {
            DashboardRowLabel {
                Text("定位间隔")
                    .font(ShutterMapDesign.rowTitleFont)
                    .foregroundStyle(.primary)
            }
            .contentShape(Rectangle())
            .onTapGesture { gpxIntervalIsFocused = true }
        } trailing: {
            intervalInputControl(
                title: "定位间隔", draft: $gpxIntervalDraft,
                selection: $gpxIntervalSelection,
                unit: gpxIntervalUnitBinding, focus: $gpxIntervalIsFocused,
                identifier: "dashboard.gpx-interval",
                commit: commitGPXInterval,
                clearError: { gpxIntervalError = nil }
            )
        }
        .shutterMapFormRow()
        if let gpxIntervalError {
            Text(gpxIntervalError)
                .font(ShutterMapDesign.rowTitleFont)
                .foregroundStyle(.red)
                .accessibilityIdentifier("dashboard.gpx-interval-error")
                .shutterMapFormRow()
        }
    }

    private var continuousRecordingSection: some View {
        Section {
            continuousRecordingRows(separated: false)
        }
    }

    @ViewBuilder
    private func continuousRecordingRows(separated: Bool) -> some View {
        #if os(iOS)
        DashboardModeRow {
            DashboardRowLabel(
                systemImage: "location.fill.viewfinder",
                isActive: continuousRecordingBinding.wrappedValue
            ) {
                Text("连续记录")
            }
        } help: {
            dashboardHelpButton(for: .continuousRecording)
        } control: {
            Toggle("", isOn: continuousRecordingBinding)
                .labelsHidden()
                .accessibilityLabel("连续记录")
                .accessibilityIdentifier("dashboard.continuousRecording-toggle")
        }
        .shutterMapFormRow()

        ShutterMapAdaptiveRow {
            DashboardRowLabel {
                VStack(alignment: .leading, spacing: 2) {
                    Text("记录时长")
                        .font(ShutterMapDesign.rowTitleFont)
                        .foregroundStyle(.primary)
                    if let endDate = recorder.timedRecordingEndsAt {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(remainingTime(until: endDate, now: context.date))
                                .font(ShutterMapDesign.rowTitleFont)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { continuousDurationIsFocused = true }
        } trailing: {
            intervalInputControl(
                title: "记录时长", draft: $continuousDurationDraft,
                selection: $continuousDurationSelection,
                unit: continuousDurationUnitBinding, focus: $continuousDurationIsFocused,
                identifier: "dashboard.recording-duration",
                commit: commitContinuousDuration,
                clearError: { continuousDurationError = nil }
            )
        }
        .shutterMapFormRow()
        if let continuousDurationError {
            Text(continuousDurationError)
                .font(ShutterMapDesign.rowTitleFont)
                .foregroundStyle(.red)
                .accessibilityIdentifier("dashboard.recording-duration-error")
                .shutterMapFormRow()
        }
        #else
        LabeledContent {
            Text(L10n.text("请在移动设备使用"))
        } label: {
            DashboardRowLabel(systemImage: "location.fill.viewfinder") {
                Text("连续记录")
            }
        }
        .shutterMapFormRow()
        #endif
    }

    private var manualGPXSection: some View {
        Section {
            manualGPXRows
        }
    }

    private var manualGPXRows: some View {
        manualGPXRow(fillsHeight: false, usesCardPressStyle: false)
    }

    @ViewBuilder
    private func manualGPXRow(
        fillsHeight: Bool,
        usesCardPressStyle: Bool = false
    ) -> some View {
        let isExportingGPX = isUpdatingGPX || dailyGPX.status == .exporting
        let button = Button(action: updateGPX) {
            ShutterMapAdaptiveRow {
                Label {
                    Text("手动更新 GPX").font(ShutterMapDesign.rowTitleFont)
                } icon: {
                    if isExportingGPX {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                    .labelStyle(ShutterMapActionLabelStyle())
                    .foregroundStyle(.tint)
                    .fixedSize(horizontal: false, vertical: true)
            } trailing: {
                Text(isExportingGPX ? L10n.text("更新中…") : compactGPXStatus)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, usesCardPressStyle ? ShutterMapDesign.formContentInset : 0)
            .frame(
                maxWidth: .infinity,
                minHeight: ShutterMapDesign.formRowHeight,
                maxHeight: fillsHeight ? .infinity : nil,
                alignment: .leading
            )
            .contentShape(Rectangle())
        }
        .shutterMapFormRow()
        .frame(maxHeight: fillsHeight ? .infinity : nil)
        .disabled(isExportingGPX)
        .accessibilityLabel("手动更新 GPX")
        .accessibilityValue(
            isExportingGPX ? L10n.text("更新中") : compactGPXStatus
        )
        .accessibilityHint("记录当前位置并更新当天 GPX 文件")

        if usesCardPressStyle {
            button.buttonStyle(DuoOuterCardRowButtonStyle())
        } else {
            button.buttonStyle(.plain)
        }
    }

    private var compactGPXStatus: String {
        guard let manualGPXStatus else { return "" }
        switch manualGPXStatus {
        case .idle:
            return ""
        case .exporting:
            return L10n.text("更新中…")
        case .success(let date, _, let storage):
            let destination = storage == .iCloudDrive ? "iCloud" : L10n.text("本机")
            return "\(date.formatted(date: .omitted, time: .shortened)) · \(destination)"
        case .upToDate:
            return manualGPXStatus.label
        case .unavailable(let message):
            return message
        }
    }

    private func intervalInputControl(
        title: LocalizedStringKey,
        draft: Binding<String>,
        selection: Binding<TextSelection?>,
        unit: Binding<ContinuousRecordingDurationUnit>,
        focus: FocusState<Bool>.Binding,
        identifier: String,
        commit: @escaping () -> Bool,
        clearError: @escaping () -> Void
    ) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 4))
        let displayLabel = unit.wrappedValue.displayLabel(for: draft.wrappedValue, locale: locale)
        return layout {
            TextField("时长", text: draft, selection: selection)
                #if os(iOS)
                .keyboardType(UIDevice.current.userInterfaceIdiom == .pad ? .numbersAndPunctuation : .decimalPad)
                #endif
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.plain)
                .font(ShutterMapDesign.rowTitleFont)
                .fontWeight(.regular)
                .foregroundStyle(.primary)
                .monospacedDigit()
                .frame(width: timeInputWidth)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .focused(focus)
                .onTapGesture { focus.wrappedValue = true }
                .onChange(of: focus.wrappedValue) { _, focused in
                    if focused {
                        // Select once on entry so typing replaces the old value.
                        // Further taps while editing retain normal cursor control.
                        let text = draft.wrappedValue
                        selection.wrappedValue = TextSelection(range: text.startIndex..<text.endIndex)
                    } else {
                        selection.wrappedValue = nil
                    }
                }
                .submitLabel(.done)
                .onSubmit {
                    if commit() { focus.wrappedValue = false }
                }
                .onChange(of: draft.wrappedValue) { _, _ in clearError() }
                .accessibilityLabel(title)
                .accessibilityIdentifier(identifier)
            #if os(iOS)
            DashboardTimeUnitPicker(unit: unit, displayLabel: displayLabel, identifier: identifier)
            #else
            Picker("时间单位", selection: unit) {
                ForEach(ContinuousRecordingDurationUnit.inputUnits) { choice in
                    Text(choice == unit.wrappedValue ? displayLabel : choice.label).tag(choice)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .font(ShutterMapDesign.rowTitleFont)
            .fontWeight(.regular)
            .tint(.primary)
            .frame(minHeight: 44)
            .accessibilityLabel("时间单位")
            .accessibilityValue(displayLabel)
            .accessibilityIdentifier(identifier + "-unit")
            #endif
        }
    }

    private var gpxIntervalUnitBinding: Binding<ContinuousRecordingDurationUnit> {
        Binding(
            get: { gpxIntervalPreference.unit },
            set: { unit in
                if let seconds = ContinuousRecordingDurationInput.seconds(
                    from: gpxIntervalDraft, unit: gpxIntervalPreference.unit,
                    minimumSeconds: 60
                ) {
                    gpxIntervalPreference.select(unit)
                    gpxIntervalDraft = ContinuousRecordingDurationInput.text(for: seconds, unit: unit)
                    gpxIntervalError = nil
                    if !gpxIntervalIsFocused { _ = commitGPXInterval() }
                    return
                }
                gpxIntervalPreference.select(unit)
                if ContinuousRecordingDurationInput.seconds(
                    from: gpxIntervalDraft, unit: unit, minimumSeconds: 60
                ) != nil {
                    gpxIntervalError = nil
                    if !gpxIntervalIsFocused { _ = commitGPXInterval() }
                } else {
                    gpxIntervalError = L10n.text("请输入 1 分钟至 24 小时内的有效间隔。")
                }
            }
        )
    }

    private var lowPowerIntervalUnitBinding: Binding<ContinuousRecordingDurationUnit> {
        Binding(
            get: { lowPowerIntervalPreference.unit },
            set: { unit in
                if let seconds = ContinuousRecordingDurationInput.seconds(
                    from: lowPowerIntervalDraft, unit: lowPowerIntervalPreference.unit,
                    minimumSeconds: 60
                ) {
                    lowPowerIntervalPreference.select(unit)
                    lowPowerIntervalDraft = ContinuousRecordingDurationInput.text(for: seconds, unit: unit)
                    lowPowerIntervalError = nil
                    if !lowPowerIntervalIsFocused { _ = commitLowPowerInterval() }
                    return
                }
                lowPowerIntervalPreference.select(unit)
                if ContinuousRecordingDurationInput.seconds(
                    from: lowPowerIntervalDraft, unit: unit, minimumSeconds: 60
                ) != nil {
                    lowPowerIntervalError = nil
                    if !lowPowerIntervalIsFocused { _ = commitLowPowerInterval() }
                } else {
                    lowPowerIntervalError = L10n.text("请输入 1 分钟至 24 小时内的有效间隔。")
                }
            }
        )
    }

    private func refreshGPXIntervalDraft() {
        gpxIntervalDraft = ContinuousRecordingDurationInput.text(
            for: settings.gpxUpdateIntervalSeconds, unit: gpxIntervalPreference.unit
        )
        gpxIntervalError = nil
    }

    private func refreshLowPowerIntervalDraft() {
        lowPowerIntervalDraft = ContinuousRecordingDurationInput.text(
            for: settings.lowPowerStationaryUpdateIntervalSeconds, unit: lowPowerIntervalPreference.unit
        )
        lowPowerIntervalError = nil
    }

    @discardableResult
    private func commitGPXInterval() -> Bool {
        guard let seconds = ContinuousRecordingDurationInput.seconds(
            from: gpxIntervalDraft, unit: gpxIntervalPreference.unit,
            minimumSeconds: 60
        ) else {
            gpxIntervalError = L10n.text("请输入 1 分钟至 24 小时内的有效间隔。")
            return false
        }
        if seconds != settings.gpxUpdateIntervalSeconds {
            settings.gpxUpdateIntervalSeconds = seconds
        }
        refreshGPXIntervalDraft()
        return true
    }

    @discardableResult
    private func commitLowPowerInterval() -> Bool {
        guard let seconds = ContinuousRecordingDurationInput.seconds(
            from: lowPowerIntervalDraft, unit: lowPowerIntervalPreference.unit,
            minimumSeconds: 60
        ) else {
            lowPowerIntervalError = L10n.text("请输入 1 分钟至 24 小时内的有效间隔。")
            return false
        }
        if seconds != settings.lowPowerStationaryUpdateIntervalSeconds {
            settings.lowPowerStationaryUpdateIntervalSeconds = seconds
        }
        refreshLowPowerIntervalDraft()
        return true
    }

    #if os(iOS)
    private var continuousDurationUnitBinding: Binding<ContinuousRecordingDurationUnit> {
        Binding(
            get: { continuousDurationPreference.unit },
            set: { unit in
                if let seconds = ContinuousRecordingDurationInput.seconds(
                    from: continuousDurationDraft,
                    unit: continuousDurationPreference.unit
                ) {
                    continuousDurationPreference.select(unit)
                    continuousDurationDraft = ContinuousRecordingDurationInput.text(
                        for: seconds, unit: unit
                    )
                    continuousDurationError = nil
                    if !continuousDurationIsFocused {
                        _ = commitContinuousDuration()
                    }
                    return
                }
                continuousDurationPreference.select(unit)
                if ContinuousRecordingDurationInput.seconds(
                    from: continuousDurationDraft, unit: unit
                ) != nil {
                    continuousDurationError = nil
                    if !continuousDurationIsFocused {
                        _ = commitContinuousDuration()
                    }
                } else {
                    continuousDurationError = L10n.text("请输入有效时长，最长 24 小时。")
                }
            }
        )
    }

    private func refreshContinuousDurationDraft() {
        continuousDurationDraft = ContinuousRecordingDurationInput.text(
            for: settings.continuousRecordingDurationSeconds,
            unit: continuousDurationPreference.unit
        )
        continuousDurationError = nil
    }

    @discardableResult
    private func commitContinuousDuration() -> Bool {
        guard let seconds = ContinuousRecordingDurationInput.seconds(
            from: continuousDurationDraft,
            unit: continuousDurationPreference.unit
        ) else {
            continuousDurationError = L10n.text("请输入有效时长，最长 24 小时。")
            return false
        }
        if seconds != settings.continuousRecordingDurationSeconds {
            settings.continuousRecordingDurationSeconds = seconds
            if recorder.timedRecordingEndsAt != nil {
                recorder.updateTimedRecordingDuration(for: TimeInterval(seconds))
            }
        }
        refreshContinuousDurationDraft()
        return true
    }

    private var continuousRecordingBinding: Binding<Bool> {
        Binding(
            get: { recorder.timedRecordingEndsAt != nil },
            set: { enabled in
                if enabled {
                    guard purchase.requireFullAccess(in: purchaseOfferPresentationTarget) else { return }
                    guard commitContinuousDuration() else { return }
                    continuousDurationIsFocused = false
                    recorder.startTimedRecording(
                        for: TimeInterval(
                            settings.continuousRecordingDurationSeconds
                        )
                    )
                } else {
                    recorder.stopTimedRecording()
                }
            }
        )
    }
    #endif

    private func rescheduleBackgroundWork() {
        #if os(iOS)
        BackgroundScheduler.shared.scheduleNext()
        #endif
    }

    private func updateGPX() {
        guard !isUpdatingGPX else { return }
        manualGPXStatus = .exporting
        isUpdatingGPX = true
        #if os(iOS)
        pendingManualLocationAlert = nil
        #endif
        Task {
            #if os(iOS)
            let capture = await recorder.requestManualGPXCaptureAndWait()
            let capturedCurrentLocation = capture.succeeded
            let capturedPoint = capture.point
            let captureFailureMessage = capture.error
            let capturedNoticeGeneration = recorder.approximateLocationNoticeGeneration
            let capturedNoticeResetGeneration = recorder.approximateLocationNoticeResetGeneration
            #else
            let capturedCurrentLocation = true
            let captureFailureMessage: String? = nil
            #endif
            let updatedGPX = await dailyGPX.performManualUpdate(
                didCaptureCurrentLocation: capturedCurrentLocation,
                captureFailureMessage: capturedCurrentLocation ? nil : captureFailureMessage
            ) {
                await dailyGPX.exportManualUpdateInBackground()
            } requestSync: {
                cloud.requestLifecycleRefresh()
            }
            let completedStatus = dailyGPX.status
            manualGPXStatus = completedStatus
            isUpdatingGPX = false
            #if os(iOS)
            prepareManualLocationNotice(
                didCaptureCurrentLocation: capturedCurrentLocation,
                point: capturedPoint,
                updatedGPX: updatedGPX,
                status: completedStatus,
                accuracyNoticeGeneration: capturedNoticeGeneration,
                accuracyNoticeResetGeneration: capturedNoticeResetGeneration
            )
            #endif
        }
    }

    #if os(iOS)
    private func prepareManualLocationNotice(
        didCaptureCurrentLocation: Bool,
        point: LocationPoint?,
        updatedGPX: Bool,
        status: DailyGPXExportService.Status,
        accuracyNoticeGeneration: UUID,
        accuracyNoticeResetGeneration: UUID
    ) {
        if didCaptureCurrentLocation, let point, point.isApproximateLocation,
           accuracyNoticeResetGeneration == recorder.approximateLocationNoticeResetGeneration {
            pendingManualLocationAlert = DashboardLocationAlert(
                title: L10n.text("已保存近似位置"),
                message: approximateLocationMessage(for: point) + "\n\n"
                    + manualGPXOutcomeMessage(updatedGPX: updatedGPX, status: status),
                isAutomatic: false,
                approximatePoint: point,
                accuracyNoticeGeneration: accuracyNoticeGeneration,
                accuracyNoticeResetGeneration: accuracyNoticeResetGeneration,
                gpxFailureMessage: updatedGPX ? nil : manualGPXOutcomeMessage(updatedGPX: false, status: status)
            )
        } else if !didCaptureCurrentLocation {
            let reason: String
            if case .unavailable(let message) = status {
                reason = message
            } else {
                reason = L10n.text("未取得新位置，请稍后重试")
            }
            pendingManualLocationAlert = DashboardLocationAlert(
                title: L10n.text("定位未完成"),
                message: reason,
                isAutomatic: false,
                approximatePoint: nil,
                accuracyNoticeGeneration: nil,
                accuracyNoticeResetGeneration: nil,
                gpxFailureMessage: nil
            )
        } else if !updatedGPX {
            pendingManualLocationAlert = DashboardLocationAlert(
                title: L10n.text("GPX 尚未更新"),
                message: manualGPXOutcomeMessage(updatedGPX: false, status: status),
                isAutomatic: false,
                approximatePoint: nil,
                accuracyNoticeGeneration: nil,
                accuracyNoticeResetGeneration: nil,
                gpxFailureMessage: nil
            )
        }
        presentLocationNoticeIfNeeded()
    }

    private func presentLocationNoticeIfNeeded() {
        guard isDashboardVisible, isEnabled, scenePhase == .active,
              !isUpdatingGPX, locationAlert == nil else { return }
        if let notice = pendingManualLocationAlert {
            pendingManualLocationAlert = currentPrecisionNotice(notice)
        }
        if let pendingManualLocationAlert {
            locationAlert = pendingManualLocationAlert
            self.pendingManualLocationAlert = nil
        } else if let point = recorder.approximateLocationNotice {
            locationAlert = DashboardLocationAlert(
                title: L10n.text(recorder.approximateLocationNoticeIsSaved
                    ? "已保存近似位置" : "定位精度暂时降低"),
                message: approximateLocationMessage(for: point),
                isAutomatic: true,
                approximatePoint: point,
                accuracyNoticeGeneration: recorder.approximateLocationNoticeGeneration,
                accuracyNoticeResetGeneration: recorder.approximateLocationNoticeResetGeneration,
                gpxFailureMessage: nil
            )
        }
    }

    private func acknowledgeLocationNotice(_ notice: DashboardLocationAlert) {
        // A result from before a recovery cannot acknowledge a later period
        // of poor reception. Background samples remain pending until shown.
        if let point = notice.approximatePoint, let generation = notice.accuracyNoticeGeneration {
            recorder.acknowledgeApproximateLocationNotice(for: point, generation: generation)
        }
    }

    private func currentPrecisionNotice(_ notice: DashboardLocationAlert) -> DashboardLocationAlert? {
        guard let generation = notice.accuracyNoticeResetGeneration,
              generation != recorder.approximateLocationNoticeResetGeneration else { return notice }
        guard let failure = notice.gpxFailureMessage else { return nil }
        // Resetting an explanation must not hide an operation's GPX failure.
        return DashboardLocationAlert(
            title: L10n.text("GPX 尚未更新"), message: failure,
            isAutomatic: false, approximatePoint: nil,
            accuracyNoticeGeneration: nil, accuracyNoticeResetGeneration: nil,
            gpxFailureMessage: nil
        )
    }

    private func approximateLocationMessage(for point: LocationPoint) -> String {
        let accuracy = point.horizontalAccuracy >= 1_000
            ? L10n.format("%.1f 公里", point.horizontalAccuracy / 1_000)
            : L10n.format("%.0f 米", point.horizontalAccuracy)
        return L10n.format(
            "系统估计误差约 %@。后续仍会优先获取更精确的位置；用于照片定位时请留意偏差。",
            accuracy
        )
    }

    private func manualGPXOutcomeMessage(
        updatedGPX: Bool,
        status: DailyGPXExportService.Status
    ) -> String {
        if updatedGPX {
            if case .success(_, _, let storage) = status {
                return L10n.format("GPX 文件已更新（%@）。", storage.label)
            }
            return L10n.text("GPX 文件已更新。")
        }
        if case .unavailable(let message) = status { return message }
        return L10n.text("GPX 尚未更新，当前位置已保存，请稍后重试。")
    }
    #endif

    private func remainingTime(until endDate: Date, now: Date) -> String {
        let remainingSeconds = max(0, Int(ceil(endDate.timeIntervalSince(now))))
        if remainingSeconds < 60 {
            return L10n.format("剩余 %lld 秒", Int64(remainingSeconds))
        }
        let remainingMinutes = (remainingSeconds + 59) / 60
        if remainingMinutes >= 60 {
            let hours = remainingMinutes / 60
            let minutes = remainingMinutes % 60
            return minutes == 0
                ? L10n.format("剩余 %lld 小时", Int64(hours))
                : L10n.format(
                    "剩余 %lld 小时 %lld 分钟",
                    Int64(hours),
                    Int64(minutes)
                )
        }
        return L10n.format("剩余 %lld 分钟", Int64(remainingMinutes))
    }

    private func helpMessage(for topic: DashboardHelpTopic) -> String {
        switch topic {
        case .lowPower:
            #if os(iOS)
            return recordingPresentation.helpMessage
            #else
            return L10n.text("iPhone 记录地点，Mac 通过 iCloud 同步地点并更新 GPX。")
            #endif
        case .timedLocation:
            #if os(macOS)
            return L10n.text("iPhone 记录地点，Mac 通过 iCloud 同步地点并更新 GPX。")
            #else
            return L10n.text("按设定间隔尝试定位，保存地点并更新 GPX。后台运行时可能延迟。耗电水平通常适中。")
            #endif
        case .continuousRecording:
            #if os(macOS)
            return L10n.text("iPhone 记录地点，Mac 通过 iCloud 同步地点并更新 GPX。")
            #else
            return L10n.text("取得当前位置后更新 GPX，记录期间持续更新，到时自动停止。耗电较高。")
            #endif
        }
    }

    private func dashboardHelpButton(for topic: DashboardHelpTopic) -> some View {
        ShutterMapInfoButton(
            accessibilityLabel: topic.accessibilityLabel,
            title: topic.title,
            message: helpMessage(for: topic)
        )
        .accessibilityIdentifier("dashboard.help.\(topic.rawValue)")
    }
}

enum DuoOuterProportionalCardLayoutMath {
    static func cardHeights(
        naturalHeights: [CGFloat],
        availableHeight: CGFloat,
        spacing: CGFloat,
        fillsHeight: Bool
    ) -> [CGFloat] {
        guard !naturalHeights.isEmpty else { return [] }
        guard fillsHeight else { return naturalHeights }
        let totalSpacing = spacing * CGFloat(max(0, naturalHeights.count - 1))
        let naturalSum = naturalHeights.reduce(0, +)
        let extra = max(0, availableHeight - naturalSum - totalSpacing)
        guard extra > 0 else { return naturalHeights }
        return naturalHeights.map { height in
            let share = naturalSum > 0
                ? height / naturalSum
                : 1 / CGFloat(naturalHeights.count)
            return height + extra * share
        }
    }
}

private struct DuoOuterCardRowButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.65 : 1)
            .background(Color.primary.opacity(configuration.isPressed ? 0.06 : 0))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

#if os(iOS)
#if compiler(>=6.4)
@available(iOS 27.1, *)
private struct DuoSingleScreenDashboardHost<Content: View>: View {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    @ViewBuilder let content: (HorizontalEdge?) -> Content

    var body: some View {
        content(toolbarVerticalEdge)
    }
}
#endif

private struct DuoOuterProportionalCardColumn: Layout {
    let spacing: CGFloat
    let fillsHeight: Bool

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let naturalHeights = subviews.map {
            $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        let naturalTotal = naturalHeights.reduce(0, +)
            + spacing * CGFloat(max(0, naturalHeights.count - 1))
        let proposedHeight = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? naturalTotal
        return CGSize(
            width: width,
            height: fillsHeight ? max(naturalTotal, proposedHeight) : naturalTotal
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let naturalHeights = subviews.map {
            $0.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        }
        let allocatedHeights = DuoOuterProportionalCardLayoutMath.cardHeights(
            naturalHeights: naturalHeights,
            availableHeight: bounds.height,
            spacing: spacing,
            fillsHeight: fillsHeight
        )
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let height = allocatedHeights[index]
            subview.place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: height)
            )
            y += height + spacing
        }
    }
}
#endif

private enum DashboardHelpTopic: String, Identifiable, Equatable {
    case lowPower
    case timedLocation
    case continuousRecording

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lowPower: L10n.text("全天候低功耗")
        case .timedLocation: L10n.text("定时定位")
        case .continuousRecording: L10n.text("连续记录")
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .lowPower: L10n.text("了解全天候低功耗")
        case .timedLocation: L10n.text("了解定时定位")
        case .continuousRecording: L10n.text("了解连续记录")
        }
    }
}

enum AllDayRecordingPresentation: Equatable {
    case off
    case active
    case needsAlwaysAuthorization
    case backgroundUnavailable

    init(
        isEnabled: Bool,
        isRecording: Bool,
        hasAlwaysAuthorization: Bool,
        backgroundAvailability: BackgroundLocationAvailability = .available
    ) {
        if !isEnabled {
            self = .off
        } else if isRecording, hasAlwaysAuthorization {
            self = .active
        } else if !backgroundAvailability.permitsBackgroundExecution, hasAlwaysAuthorization {
            self = .backgroundUnavailable
        } else {
            self = .needsAlwaysAuthorization
        }
    }

    var title: String {
        L10n.text("全天候低功耗")
    }

    var systemImage: String {
        self == .active ? "location.fill" : "location"
    }

    var helpMessage: String {
        L10n.text("明显移动、到达或离开时记录位置。静止时按设定间隔补记上次地点，不重新定位。耗电水平通常较低。")
    }
}
