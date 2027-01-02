import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum SettingsPresentation {
    case standalone
    case workspace
}

enum SettingsWorkspaceLayout {
    static let maximumContentWidth: CGFloat = ShutterMapDesign.formMaxWidth
}

private struct SettingsMenuValueLabel: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    var showsProgress = false

    var body: some View {
        HStack(spacing: ShutterMapDesign.actionLabelSpacing) {
            if showsProgress {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
            Text(title)
                .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(ShutterMapDesign.rowTitleFont)
        .fontWeight(.regular)
        #if os(macOS)
        .frame(
            minWidth: 44,
            minHeight: ShutterMapDesign.compactControlHeight,
            alignment: .trailing
        )
        #else
        .frame(minHeight: ShutterMapDesign.compactControlHeight)
        #endif
        .contentShape(Rectangle())
    }
}

private struct SettingsValueMenuStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            #endif
            .buttonStyle(.plain)
    }
}

/// Sizes the settings titles from their localized text so labels start at
/// the same inset and help buttons share one column on every platform.
private struct SettingsStorageRow<Title: View, Value: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let helpAccessibilityLabel: String
    let helpTitle: String
    let helpMessage: String
    @ViewBuilder let title: () -> Title
    @ViewBuilder let value: () -> Value

    private var titleColumn: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Text("匹配范围")
                    Text("保存位置")
                    Text("iCloud")
                    Text("GPX 文件")
                }
                .hidden()
                .accessibilityHidden(true)

                title()
            }
            .fixedSize(horizontal: false, vertical: true)

            ShutterMapInfoButton(
                accessibilityLabel: helpAccessibilityLabel,
                title: helpTitle,
                message: helpMessage
            )
            .fixedSize()
        }
    }

    private var stackedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            titleColumn
                .frame(maxWidth: .infinity, alignment: .leading)
            value()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 8)
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stackedRow
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        titleColumn.fixedSize()
                        Spacer(minLength: 8)
                        value().fixedSize()
                    }
                    stackedRow
                }
            }
        }
        .shutterMapFormRow()
    }
}

struct SettingsSyncInteractionPolicy: Equatable {
    let isChangingStorageMode: Bool
    let isRefreshingICloud: Bool
    let cloudIsSyncing: Bool
    let isLoadingHistory: Bool

    var storageModeControlIsDisabled: Bool {
        isChangingStorageMode || isRefreshingICloud || isLoadingHistory
    }

    /// Both automatic and manual syncs keep the user's recovery entry point.
    /// The same button becomes "stop waiting" while a request is active.
    var cloudActionIsDisabled: Bool {
        isChangingStorageMode
    }

    var cloudRefreshShowsProgress: Bool {
        isRefreshingICloud || cloudIsSyncing
    }
}

/// The status is also the recovery action. Local-only location storage must
/// never borrow the metadata service's last successful sync timestamp.
@MainActor
enum SettingsCloudStatusPresentation: Equatable {
    case ready
    case locationNotSyncing
    case syncing
    case continuing
    case waitingToStop
    case failed(String)
    case synced(Date)

    static func resolve(
        usesLocationCloud: Bool,
        showsProgress: Bool,
        canStop: Bool,
        locationStatus: CloudSyncService.Status,
        metadataStatus: MetadataCloudSyncService.Status,
        progressWindowExpired: Bool = false
    ) -> Self {
        guard usesLocationCloud else { return .locationNotSyncing }
        if showsProgress {
            if progressWindowExpired { return .continuing }
            return canStop ? .waitingToStop : .syncing
        }
        if canStop { return .waitingToStop }
        if case .unavailable(let message) = metadataStatus {
            return .failed(message)
        }
        if case .unavailable(let message) = locationStatus {
            return .failed(message)
        }
        if case .success(let locationDate) = locationStatus,
           case .success(let metadataDate) = metadataStatus {
            return .synced(min(locationDate, metadataDate))
        }
        return .ready
    }

    var label: String {
        switch self {
        case .ready: return L10n.text("立即同步")
        case .locationNotSyncing: return L10n.text("不同步")
        case .syncing: return L10n.text("正在同步…")
        case .continuing: return L10n.text("同步较慢")
        case .waitingToStop: return L10n.text("暂停本次同步")
        case .failed: return L10n.text("重试同步")
        case .synced(let date):
            return L10n.format(
                "已同步 %@", date.formatted(date: .omitted, time: .shortened)
            )
        }
    }

    var failureMessage: String? {
        guard case .failed(let message) = self else { return nil }
        return message
    }
}

/// One visible interval spans both services and automatic retries. Only a
/// completed refresh or an explicit new user action starts a fresh interval.
struct SettingsCloudProgressWindow {
    private(set) var startedAt: ContinuousClock.Instant?

    mutating func beginIfNeeded(now: ContinuousClock.Instant = .now) {
        if startedAt == nil { startedAt = now }
    }

    mutating func reset() { startedAt = nil }

    func deadline(after duration: Duration) -> ContinuousClock.Instant? {
        startedAt?.advanced(by: duration)
    }
}

/// A cancelled settings task may finish after the user has already retried.
/// Only the current session may clear the new task's progress and ownership.
struct SettingsCloudRefreshSessionState: Equatable {
    private(set) var currentID: UUID?

    var isRefreshing: Bool { currentID != nil }

    mutating func begin() -> UUID {
        let id = UUID()
        currentID = id
        return id
    }

    func isCurrent(_ id: UUID) -> Bool {
        currentID == id
    }

    @discardableResult
    mutating func finish(_ id: UUID) -> Bool {
        guard isCurrent(id) else { return false }
        currentID = nil
        return true
    }

    mutating func stop() {
        currentID = nil
    }
}

@MainActor
enum SettingsCloudRefreshSequence {
    struct Outcome: Equatable {
        let metadataResult: MetadataCloudSyncService.UserInteractionResult
        let locationSucceeded: Bool?
    }

    static func run(
        usesLocationCloud: Bool,
        canContinue: () -> Bool = { true },
        refreshLocation: () async -> Bool,
        refreshMetadata: () async
            -> MetadataCloudSyncService.UserInteractionResult
    ) async -> Outcome {
        guard !Task.isCancelled, canContinue() else {
            return stoppedOutcome
        }
        // Confirm the user's location retry first. A metadata timeout must
        // not turn this explicit action into a fire-and-forget location
        // request that remains behind its existing automatic backoff.
        let locationSucceeded: Bool? = usesLocationCloud
            ? await refreshLocation()
            : nil
        // A late result after Stop must never launch a second CloudKit pass.
        guard !Task.isCancelled, canContinue() else { return stoppedOutcome }
        let metadataResult = await refreshMetadata()
        guard !Task.isCancelled, canContinue() else { return stoppedOutcome }
        return Outcome(
            metadataResult: metadataResult,
            locationSucceeded: locationSucceeded
        )
    }

    private static var stoppedOutcome: Outcome {
        Outcome(
            metadataResult: .failed(L10n.text("同步已暂停，将稍后重试")),
            locationSucceeded: nil
        )
    }
}

enum PhotoMatchRangeOptions {
    static let values: [Double] = stride(
        from: 0.5,
        through: 12,
        by: 0.5
    ).map { $0 }

    static func label(for hours: Double) -> String {
        hours == hours.rounded()
            ? L10n.format("前后 %lld 小时", Int64(hours))
            : L10n.format("前后 %.1f 小时", hours)
    }
}

enum ShutterMapVersionInfo {
    static var currentDisplayValue: String {
        formatted(
            marketingVersion: Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String,
            buildNumber: Bundle.main.object(
                forInfoDictionaryKey: "CFBundleVersion"
            ) as? String
        )
    }

    static func formatted(
        marketingVersion: String?,
        buildNumber: String?
    ) -> String {
        let version = marketingVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let build = buildNumber?.trimmingCharacters(in: .whitespacesAndNewlines)
        let visibleVersion = version.flatMap { $0.isEmpty ? nil : $0 } ?? "—"

        guard let build, !build.isEmpty else { return visibleVersion }
        return L10n.format("%@（%@）", visibleVersion, build)
    }
}

enum LancetStudioInfo {
    static let name = "Lancet Studio"
    static let website = "https://lancet.studio"
    static let privacyPolicy = "https://lancet.studio/privacy/shuttermap/"
    static let supportEmail = "support@lancet.studio"

    static let websiteURL = URL(string: website)!
    static let privacyPolicyURL = URL(string: privacyPolicy)!
    static let supportEmailURL = URL(string: "mailto:\(supportEmail)")!
}

struct SettingsView: View {
    #if os(iOS)
    @Environment(\.isDuoWorkspace) private var isDuoWorkspace
    @Environment(\.duoUsesSingleScreen) private var duoUsesSingleScreen
    @State private var didResetLocationAccuracyNotice = false
    @State private var isUpdatingSavedGPX = false
    @State private var savedGPXResult: String?
    #endif
    @Environment(\.purchaseOfferPresentationTarget) private var purchaseOfferPresentationTarget
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var cloud: CloudSyncService
    @EnvironmentObject private var metadataCloud: MetadataCloudSyncService
    @EnvironmentObject private var store: TrackStore
    @EnvironmentObject private var purchase: PurchaseManager
    @EnvironmentObject private var dailyGPX: DailyGPXExportService

    @State private var didRestorePopupPrompts = false
    private let replacementNoticeDefaults: UserDefaults
    @State private var restoreMessage: String?
    @State private var purchaseMessageTitle: LocalizedStringKey = "恢复购买"
    @State private var isChangingStorageMode = false
    @State private var cloudRefreshSession = SettingsCloudRefreshSessionState()
    @State private var cloudRefreshTask: Task<Void, Never>?
    @State private var cloudProgressWindow = SettingsCloudProgressWindow()
    @State private var cloudProgressWindowExpired = false
    @State private var cloudRefreshMetadataLease:
        MetadataCloudSyncService.AutomaticRefreshDeferralLease?
    @State private var storageModeMessage: String?
    @State private var cloudRefreshMessage: String?
    @State private var isShowingLocationZoneRecoveryConfirmation = false
    @State private var gpxCleanupPlan: DailyGPXExportService.CleanupPlan?
    @State private var gpxCleanupMessage: String?
    @State private var isPreparingGPXCleanup = false
    @State private var isShowingProductIntroduction = false
    @State private var isShowingCameraTime = false
    #if DEBUG
    @State private var navigationLatencyMilliseconds: Double?
    #endif
    private let presentation: SettingsPresentation

    init(presentation: SettingsPresentation = .standalone) {
        self.presentation = presentation
        var noticeDefaults = UserDefaults.standard
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-uiTestCalendarGesture"),
           let session = ProcessInfo.processInfo.environment["SHUTTERMAP_UI_REPLACEMENT_NOTICE_SESSION"],
           UUID(uuidString: session) != nil,
           let defaults = UserDefaults(suiteName: "ShutterMap-ReplacementNotice-" + session) {
            noticeDefaults = defaults
        }
        #endif
        self.replacementNoticeDefaults = noticeDefaults
    }

    var body: some View {
        instrumentedPageContent
            .onAppear {
                #if DEBUG
                navigationLatencyMilliseconds = SettingsNavigationTestProbe.finishIfEnabled()
                #endif
            }
            .confirmationDialog(
                "删除其他分组的 GPX 文件？",
                isPresented: Binding(
                    get: { gpxCleanupPlan != nil },
                    set: { if !$0 { gpxCleanupPlan = nil } }
                ),
                titleVisibility: .visible,
                presenting: gpxCleanupPlan
            ) { plan in
                Button(
                    "删除 \(plan.filenames.count) 个 GPX 文件",
                    role: .destructive
                ) {
                    deleteUnusedGPXFiles(plan)
                }
                Button("取消", role: .cancel) {}
            } message: { plan in
                Text(gpxCleanupConfirmationMessage(for: plan))
            }
            .alert(
                "GPX 文件",
                isPresented: Binding(
                    get: { gpxCleanupMessage != nil },
                    set: { if !$0 { gpxCleanupMessage = nil } }
                )
            ) {
                Button("好", role: .cancel) {}
            } message: {
                Text(gpxCleanupMessage ?? "")
            }
            .alert(
                purchaseMessageTitle,
                isPresented: Binding(
                    get: { restoreMessage != nil },
                    set: { if !$0 { restoreMessage = nil } }
                )
            ) {
                Button("好", role: .cancel) {}
            } message: {
                Text(restoreMessage ?? "")
            }
            .alert(
                "保存位置",
                isPresented: Binding(
                    get: { storageModeMessage != nil },
                    set: { if !$0 { storageModeMessage = nil } }
                )
            ) {
                Button("好", role: .cancel) {}
            } message: {
                Text(storageModeMessage ?? "")
            }
            .alert(
                "iCloud 同步",
                isPresented: Binding(
                    get: { cloudRefreshMessage != nil },
                    set: { if !$0 { cloudRefreshMessage = nil } }
                )
            ) {
                Button("好", role: .cancel) {}
            } message: {
                Text(cloudRefreshMessage ?? "")
            }
            .confirmationDialog(
                "重新启用 iCloud 同步？",
                isPresented: $isShowingLocationZoneRecoveryConfirmation,
                titleVisibility: .visible
            ) {
                if store.points.isEmpty {
                    Button("重新启用 iCloud 同步") {
                        startLocationZoneRecovery(mode: .keepLocalDataAndReenable)
                    }
                    .accessibilityIdentifier("settings.cloudRecoverZone.confirm")
                } else {
                    Button("保留本机地点并重新启用") {
                        startLocationZoneRecovery(mode: .keepLocalDataAndReenable)
                    }
                    .accessibilityIdentifier("settings.cloudRecoverZone.keepLocal")
                    Button("清除本机缓存并重新启用", role: .destructive) {
                        startLocationZoneRecovery(mode: .clearLocalCacheAndReenable)
                    }
                    .accessibilityIdentifier("settings.cloudRecoverZone.clearLocal")
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(locationZoneRecoveryConfirmationMessage)
            }
            .productIntroduction(isPresented: $isShowingProductIntroduction) {}
            #if os(macOS)
            .sheet(isPresented: $purchase.isShowingSettingsWindowOffer) {
                PurchaseOfferView()
                    .environmentObject(purchase)
            }
            .onDisappear {
                purchase.isShowingSettingsWindowOffer = false
            }
            #endif
            .task(id: syncInteractionPolicy.cloudRefreshShowsProgress) {
                guard syncInteractionPolicy.cloudRefreshShowsProgress else { return }
                cloudProgressWindow.beginIfNeeded()
                guard let deadline = cloudProgressWindow.deadline(after: visibleCloudProgressDuration) else { return }
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                cloudProgressWindowExpired = true
            }
            .onChange(of: cloud.status) { _, _ in resetCloudProgressAfterCompletion() }
            .onChange(of: metadataCloud.status) { _, _ in resetCloudProgressAfterCompletion() }
            .onChange(of: isRefreshingICloud) { _, _ in resetCloudProgressAfterCompletion() }
            .onChange(of: settings.locationStorageMode) { _, mode in
                if !mode.usesICloud {
                    cloudRefreshMessage = nil
                    isShowingLocationZoneRecoveryConfirmation = false
                    cloudProgressWindow.reset()
                    cloudProgressWindowExpired = false
                }
            }
            .onChange(of: cloud.requiresLocationZoneRecovery) { _, required in
                if !required {
                    isShowingLocationZoneRecoveryConfirmation = false
                }
            }
    }

    @ViewBuilder
    private var instrumentedPageContent: some View {
        #if DEBUG
        pageContent.overlay(alignment: .topLeading) {
            if let navigationLatencyMilliseconds {
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityIdentifier("settingsNavigationLatency")
                    .accessibilityLabel("设置切换延迟")
                    .accessibilityValue(String(format: "%.3f", navigationLatencyMilliseconds))
            }
        }
        #else
        pageContent
        #endif
    }

    @ViewBuilder
    private var pageContent: some View {
        if usesDuoPresentation {
            duoContent
        } else {
            switch presentation {
            case .standalone:
                NavigationStack {
                    settingsForm
                        .navigationTitle("设置")
                        #if os(iOS)
                        .toolbarTitleDisplayMode(.inlineLarge)
                        #endif
                        .navigationDestination(isPresented: $isShowingCameraTime) {
                            cameraTimeDestination
                        }
                }
            case .workspace:
                workspaceSettings
            }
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
        // Attach the destination to a stable stack root, outside either
        // presentation. Camera Time and its picker remain open when folding.
        NavigationStack {
            Group {
                if duoUsesSingleScreen {
                    settingsForm
                        .navigationTitle("设置")
                        .toolbarTitleDisplayMode(.inlineLarge)
                        .toolbar(.visible, for: .navigationBar)
                        .transition(.opacity)
                } else {
                    ShutterMapWorkspacePage(
                        title: "设置",
                        wrapsNavigationStack: false,
                        maximumContentWidth: SettingsWorkspaceLayout.maximumContentWidth
                    ) {
                        workspaceCards
                    }
                    .transition(.opacity)
                }
            }
            .navigationDestination(isPresented: $isShowingCameraTime) {
                cameraTimeDestination
            }
        }
        #endif
    }

    private var settingsForm: some View {
        #if os(macOS)
        ScrollView {
            workspaceCards
                .frame(maxWidth: SettingsWorkspaceLayout.maximumContentWidth)
                .padding(.horizontal, ShutterMapDesign.sheetContentInset)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(ShutterMapDesign.workspaceBackground)
        #else
        Form {
            matchingFormSection
            storageFormSection
            purchaseFormSection
            aboutFormSection
            Section { reminderResetRows }
        }
        .shutterMapFormLayout()
        .contentMargins(.top, 8, for: .scrollContent)
        #endif
    }

    private var workspaceSettings: some View {
        ShutterMapWorkspacePage(
            title: "设置",
            maximumContentWidth: SettingsWorkspaceLayout.maximumContentWidth
        ) {
            workspaceCards
                .navigationDestination(isPresented: $isShowingCameraTime) {
                    cameraTimeDestination
                }
        }
    }

    private var workspaceCards: some View {
        singleColumnWorkspaceCards
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.workspace-cards")
    }

    private var singleColumnWorkspaceCards: some View {
        LazyVStack(spacing: ShutterMapDesign.trackSectionSpacing) {
            matchingWorkspaceCard
            storageWorkspaceCard
            purchaseWorkspaceCard
            aboutWorkspaceCard
            singleColumnSettingsCard { reminderResetRows }
        }
    }

    private func singleColumnSettingsCard<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        ShutterMapWorkspaceCard {
            #if os(iOS)
            VStack(alignment: .leading, spacing: 0, content: content)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            #else
            content()
            #endif
        }
    }

    private var matchingFormSection: some View {
        Section {
            cameraTimeLink
            matchRangeRow
            mapDisplayRow
        }
    }

    private var storageFormSection: some View {
        Section {
            storageLocationRow
            cloudStatusRow
            gpxFileGroupingRow
            savedLocationsGPXRow
            cleanupUnusedGPXFilesButton
        }
    }

    private var purchaseFormSection: some View {
        Section {
            purchaseStatusRow
            purchaseButtons
        }
    }

    private var aboutFormSection: some View {
        Section {
            productIntroductionRow
            developerRow
            websiteRow
            privacyPolicyRow
            supportEmailRow
            versionRow
        }
    }

    private var matchingWorkspaceCard: some View {
        singleColumnSettingsCard {
            cameraTimeLink
            matchRangeRow
            mapDisplayRow
        }
    }

    private var storageWorkspaceCard: some View {
        singleColumnSettingsCard {
            storageLocationRow
            cloudStatusRow
            gpxFileGroupingRow
            savedLocationsGPXRow
            cleanupUnusedGPXFilesButton
        }
    }

    private var purchaseWorkspaceCard: some View {
        singleColumnSettingsCard {
            purchaseStatusRow
            purchaseButtons
        }
    }

    private var aboutWorkspaceCard: some View {
        singleColumnSettingsCard {
            productIntroductionRow
            developerRow
            websiteRow
            privacyPolicyRow
            supportEmailRow
            versionRow
        }
    }

    @ViewBuilder
    private var reminderResetRows: some View {
        restorePopupPromptsRow
        #if os(iOS)
        if LocalLocationCapture.isSupported { resetLocationAccuracyNoticeRow }
        #endif
    }

    private var restorePopupPromptsRow: some View {
        Button {
            PhotoReplacementNotice.restorePrompts(defaults: replacementNoticeDefaults)
            didRestorePopupPrompts = true
        } label: {
            ShutterMapAdaptiveRow {
                Text("重置照片替换提醒")
                    .foregroundStyle(.tint)
            } trailing: {
                if didRestorePopupPrompts {
                    Text("已重置")
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel("重置照片替换提醒")
        .accessibilityValue(didRestorePopupPrompts ? L10n.text("已重置") : "")
        .accessibilityIdentifier("settings.restore-popup-prompts")
        .shutterMapFormRow()
    }

    #if os(iOS)
    private var resetLocationAccuracyNoticeRow: some View {
        Button {
            LocationRecorder.shared.resetApproximateLocationNotice()
            didResetLocationAccuracyNotice = true
        } label: {
            ShutterMapAdaptiveRow {
                Text("重置定位精度提醒")
                    .foregroundStyle(.tint)
            } trailing: {
                if didResetLocationAccuracyNotice {
                    Text("已重置")
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel("重置定位精度提醒")
        .accessibilityValue(didResetLocationAccuracyNotice ? L10n.text("已重置") : "")
        .accessibilityIdentifier("settings.reset-location-accuracy-notice")
        .shutterMapFormRow()
    }
    #endif

    private var productIntroductionRow: some View {
        Button {
            isShowingProductIntroduction = true
        } label: {
            ShutterMapAdaptiveRow {
                Text("产品介绍")
                    .foregroundStyle(.primary)
            } trailing: {
                Text("查看")
                    .foregroundStyle(.tint)
            }
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityIdentifier("productIntroductionButton")
        .shutterMapFormRow()
    }

    private var developerRow: some View {
        ShutterMapAdaptiveRow {
            Text("开发者")
        } trailing: {
            Text(LancetStudioInfo.name)
                .foregroundStyle(.secondary)
        }
        .shutterMapFormRow()
    }

    private var websiteRow: some View {
        ShutterMapAdaptiveRow {
            Text("网站")
        } trailing: {
            Link(LancetStudioInfo.website, destination: LancetStudioInfo.websiteURL)
                .fixedSize(horizontal: false, vertical: true)
        }
        .shutterMapFormRow()
    }

    private var supportEmailRow: some View {
        ShutterMapAdaptiveRow {
            Text("邮箱")
        } trailing: {
            Link(
                LancetStudioInfo.supportEmail,
                destination: LancetStudioInfo.supportEmailURL
            )
            .fixedSize(horizontal: false, vertical: true)
        }
        .shutterMapFormRow()
    }

    private var privacyPolicyRow: some View {
        ShutterMapAdaptiveRow {
            Text("隐私政策")
        } trailing: {
            Link("查看", destination: LancetStudioInfo.privacyPolicyURL)
                .accessibilityLabel("隐私政策")
        }
        .shutterMapFormRow()
    }

    private var versionRow: some View {
        ShutterMapAdaptiveRow {
            Text("版本")
        } trailing: {
            Text(ShutterMapVersionInfo.currentDisplayValue)
                .foregroundStyle(.secondary)
        }
        .shutterMapFormRow()
    }

    private var cloudStatusRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingsStorageRow(
                helpAccessibilityLabel: SettingsHelpTopic.iCloud.accessibilityLabel,
                helpTitle: SettingsHelpTopic.iCloud.title,
                helpMessage: helpMessage(for: .iCloud)
            ) {
                Text("iCloud")
                    .foregroundStyle(.primary)
            } value: {
                #if os(iOS)
                if LocalLocationCapture.isSupported && !displayedStorageMode.usesICloud {
                    Text(cloudStatusPresentation.label)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: ShutterMapDesign.compactControlHeight)
                        .accessibilityRepresentation { cloudRefreshButton }
                } else {
                    cloudRefreshButton
                }
                #else
                cloudRefreshButton
                #endif
            }
            if let message = cloudStatusDetailMessage {
                Text(message)
                    .font(ShutterMapDesign.rowDetailFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, showsLocationZoneRecoveryAction ? 4 : 8)
                    .accessibilityIdentifier("settings.cloudFailureReason")
            }
            if showsLocationZoneRecoveryAction {
                Button {
                    isShowingLocationZoneRecoveryConfirmation = true
                } label: {
                    Text("重新启用 iCloud 同步")
                        .font(ShutterMapDesign.rowDetailFont.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .disabled(cloudActionIsDisabled || cloudSyncCanBeStopped)
                .padding(.bottom, 8)
                .accessibilityIdentifier("settings.cloudRecoverZone")
            }
        }
        // Form applies insets to its direct row, not the nested storage row.
        .shutterMapFormRow()
    }

    private var cloudRefreshButton: some View {
        let presentation = cloudStatusPresentation
        return Button {
            startICloudRefresh()
        } label: {
            HStack(spacing: ShutterMapDesign.actionLabelSpacing) {
                if presentation == .syncing
                    || (presentation == .waitingToStop
                        && syncInteractionPolicy.cloudRefreshShowsProgress) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.accentColor)
                        .accessibilityHidden(true)
                } else if presentation == .continuing {
                    Image(systemName: "hourglass")
                        .accessibilityHidden(true)
                } else if presentation.failureMessage != nil {
                    Image(systemName: "arrow.clockwise")
                        .accessibilityHidden(true)
                }
                Text(presentation.label)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(
            displayedStorageMode.usesICloud ? Color.accentColor : Color.secondary
        )
        .disabled(cloudActionIsDisabled)
        .help(presentation.failureMessage ?? cloudRefreshButtonTitle)
        .accessibilityHint(cloudRefreshButtonTitle)
        .accessibilityIdentifier("settings.cloudRefresh")
    }

    private var cloudStatusPresentation: SettingsCloudStatusPresentation {
        SettingsCloudStatusPresentation.resolve(
            usesLocationCloud: displayedStorageMode.usesICloud,
            showsProgress: syncInteractionPolicy.cloudRefreshShowsProgress,
            canStop: cloudSyncCanBeStopped,
            locationStatus: cloud.status,
            metadataStatus: metadataCloud.status,
            progressWindowExpired: cloudProgressWindowExpired
        )
    }

    private var showsLocationZoneRecoveryAction: Bool {
        displayedStorageMode.usesICloud && cloud.requiresLocationZoneRecovery
    }

    private var locationZoneRecoveryConfirmationMessage: String {
        if store.points.isEmpty {
            return L10n.text("检测到此前在系统设置中清除了 ShutterMap 的 iCloud 地点数据。确认后将重新创建 iCloud 地点同步空间并恢复同步。")
        }
        return L10n.text("检测到此前在系统设置中清除了 ShutterMap 的 iCloud 地点数据。请选择是否保留本机已保存的地点并重新同步到 iCloud，或清除本机缓存后从空白重新开始。")
    }

    private var cloudStatusDetailMessage: String? {
        guard displayedStorageMode.usesICloud else { return nil }
        // A peer's activity must not hide the reason another service failed.
        if case .unavailable(let message) = metadataCloud.status {
            if metadataCloud.userInitiatedRetryWaitMessage == nil,
               let retryDate = metadataCloud.nextAutomaticRetryDate,
               retryDate > Date() {
                return message + "\n" + L10n.format(
                    "下次自动重试：%@",
                    retryDate.formatted(date: .omitted, time: .shortened)
                )
            }
            return message
        }
        if case .unavailable(let message) = cloud.status { return message }
        if cloudStatusPresentation == .continuing {
            return L10n.text("同步仍在进行，完成后会自动更新。可点按右侧暂停。")
        }
        return nil
    }

    private var visibleCloudProgressDuration: Duration {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-uiTestSettingsSlowProgress") {
            return .seconds(2)
        }
        #endif
        return .seconds(CloudSyncService.visibleSyncTimeout)
    }

    private func resetCloudProgressAfterCompletion() {
        guard !cloudSyncCanBeStopped else { return }
        let state = SettingsCloudStatusPresentation.resolve(
            usesLocationCloud: settings.locationStorageMode.usesICloud,
            showsProgress: false, canStop: false,
            locationStatus: cloud.status, metadataStatus: metadataCloud.status
        )
        if case .synced = state {
            cloudProgressWindow.reset()
            cloudProgressWindowExpired = false
        } else if case .locationNotSyncing = state {
            cloudProgressWindow.reset()
            cloudProgressWindowExpired = false
        }
    }

    private var cameraTimeLink: some View {
        Button {
            isShowingCameraTime = true
        } label: {
            ShutterMapAdaptiveRow {
                Text("相机时间")
                    .foregroundStyle(Color.primary)
            } trailing: {
                Text(
                    TimeZoneDisplay.regionName(
                        for: settings.cameraTimeZoneIdentifier
                    )
                )
                .foregroundStyle(Color.accentColor)
            }
            .frame(minHeight: ShutterMapDesign.formRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .shutterMapFormRow()
    }

    private var cameraTimeDestination: some View {
        CameraTimeSettingsView(
            timeZoneIdentifier: $settings.cameraTimeZoneIdentifier,
            clockOffsetSeconds: $settings.cameraClockOffsetSeconds
        )
    }

    private var matchRangeRow: some View {
        SettingsStorageRow(
            helpAccessibilityLabel: SettingsHelpTopic.photoMatching.accessibilityLabel,
            helpTitle: SettingsHelpTopic.photoMatching.title,
            helpMessage: helpMessage(for: .photoMatching)
        ) {
            Text("匹配范围")
        } value: {
            matchRangePicker
        }
    }

    private var matchRangePicker: some View {
        Menu {
            Picker("匹配范围", selection: $settings.maxMatchHours) {
                ForEach(PhotoMatchRangeOptions.values, id: \.self) { hours in
                    Text(PhotoMatchRangeOptions.label(for: hours))
                        .tag(hours)
                }
            }
            .pickerStyle(.inline)
        } label: {
            SettingsMenuValueLabel(title: maxMatchLabel)
        }
        .modifier(SettingsValueMenuStyle())
        .accessibilityLabel("匹配范围")
        .accessibilityValue(maxMatchLabel)
        .accessibilityHint("轻点选择照片时间前后的匹配范围")
        .accessibilityIdentifier("settings.matchRange")
    }

    private var mapDisplayRow: some View {
        SettingsStorageRow(
            helpAccessibilityLabel: "了解地图显示",
            helpTitle: "地图显示",
            helpMessage: "按地区适配：根据轨迹所在地区调整地图显示。\n标准：使用原始坐标显示。\n底图可能因设备所在地区或网络环境而不同。若出现明显偏移，可切换为标准显示核对。\n保存的 GPS 坐标不变。"
        ) {
            Text("地图显示")
        } value: {
            mapDisplayPicker
        }
    }

    private var mapDisplayPicker: some View {
        let label = settings.mapDisplayCorrectionEnabled
            ? L10n.text("按地区适配")
            : L10n.text("标准")
        return Menu {
            Picker("地图显示", selection: $settings.mapDisplayCorrectionEnabled) {
                Text("标准").tag(false)
                Text("按地区适配").tag(true)
            }
            .pickerStyle(.inline)
            Link("© OpenStreetMap contributors · ODbL",
                 destination: URL(string: "https://www.openstreetmap.org/copyright")!)
            if let dataURL = Bundle.main.url(forResource: MapDisplayCoordinatePolicy.resourceName,
                                            withExtension: "json") {
                ShareLink(item: dataURL) {
                    Label("导出地区边界数据", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            SettingsMenuValueLabel(title: label)
        }
        .modifier(SettingsValueMenuStyle())
        .accessibilityLabel("地图显示")
        .accessibilityValue(label)
        .accessibilityIdentifier("settings.mapDisplay")
    }

    private var storageLocationRow: some View {
        SettingsStorageRow(
            helpAccessibilityLabel: SettingsHelpTopic.storage.accessibilityLabel,
            helpTitle: SettingsHelpTopic.storage.title,
            helpMessage: helpMessage(for: .storage)
        ) {
            storageModeTitleMenu
        } value: {
            storageModeValueMenu
        }
    }

    private var storageModeTitleMenu: some View {
        Menu {
            storageModeMenuContent
        } label: {
            Text("保存位置")
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(storageModeControlIsDisabled)
        // VoiceOver uses the value menu below; this second visual target lets
        // sighted users tap the row title without creating a duplicate element.
        .accessibilityHidden(true)
    }

    private var storageModeValueMenu: some View {
        Menu {
            storageModeMenuContent
        } label: {
            SettingsMenuValueLabel(
                title: storageModeDisplayLabel,
                showsProgress: isChangingStorageMode
            )
        }
        .modifier(SettingsValueMenuStyle())
        .disabled(storageModeControlIsDisabled)
        .accessibilityLabel("保存位置")
        .accessibilityValue(storageModeDisplayLabel)
        .accessibilityHint("轻点选择地点保存位置")
        .accessibilityIdentifier("settings.storageMode")
    }

    @ViewBuilder
    private var storageModeMenuContent: some View {
        ForEach(LocationStorageMode.allCases) { mode in
            Button {
                selectStorageMode(mode)
            } label: {
                if mode == settings.locationStorageMode {
                    Label(mode.label, systemImage: "checkmark")
                } else {
                    Text(mode.label)
                }
            }
        }
    }

    private var gpxFileGroupingRow: some View {
        SettingsStorageRow(
            helpAccessibilityLabel: SettingsHelpTopic.gpxFiles.accessibilityLabel,
            helpTitle: SettingsHelpTopic.gpxFiles.title,
            helpMessage: helpMessage(for: .gpxFiles)
        ) {
            Text("GPX 文件")
        } value: {
            Menu {
                Picker("GPX 文件", selection: $settings.gpxFileGrouping) {
                    ForEach(GPXFileGrouping.allCases) { grouping in
                        Text(grouping.label).tag(grouping)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                SettingsMenuValueLabel(title: settings.gpxFileGrouping.label)
            }
            .modifier(SettingsValueMenuStyle())
            .accessibilityLabel("GPX 文件保存方式")
            .accessibilityValue(settings.gpxFileGrouping.label)
            .accessibilityIdentifier("settings.gpxGrouping")
        }
    }

    @ViewBuilder
    private var savedLocationsGPXRow: some View {
        #if os(iOS)
        if !LocalLocationCapture.isSupported {
            Button {
                guard !isUpdatingSavedGPX else { return }
                isUpdatingSavedGPX = true
                Task {
                    await dailyGPX.updateGPXFromSavedLocations {
                        cloud.requestLifecycleRefresh()
                    }
                    savedGPXResult = dailyGPX.status.label
                    isUpdatingSavedGPX = false
                }
            } label: {
                ShutterMapAdaptiveRow {
                    Label("手动更新 GPX", systemImage: "arrow.clockwise")
                        .labelStyle(ShutterMapActionLabelStyle())
                        .foregroundStyle(.tint)
                } trailing: {
                    if isUpdatingSavedGPX {
                        Text("更新中…").foregroundStyle(.secondary)
                    } else if let savedGPXResult {
                        Text(savedGPXResult).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .shutterMapFormRow()
            .buttonStyle(.plain)
            .disabled(isUpdatingSavedGPX || dailyGPX.status == .exporting)
            .accessibilityHint("使用已保存的地点更新 GPX 文件")
            .accessibilityIdentifier("settings.updateGPX")
        }
        #endif
    }

    private var cleanupUnusedGPXFilesButton: some View {
        Button(role: .destructive) {
            prepareUnusedGPXFilesForDeletion()
        } label: {
            Label("清理其他分组的 GPX 文件", systemImage: "trash")
                .labelStyle(ShutterMapActionLabelStyle())
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .shutterMapFormRow()
        .buttonStyle(.plain)
        .disabled(isPreparingGPXCleanup || store.isLoadingHistory)
        .accessibilityHint("先检查当前分组的文件是否完整，再选择是否删除 ShutterMap 为其他分组生成的文件")
    }

    private var purchaseStatusRow: some View {
        ShutterMapAdaptiveRow {
            VStack(alignment: .leading, spacing: 4) {
                if purchase.showsPurchaseControls {
                    Text("完整功能")
                    if purchase.accessState == .lifetime && !hasPermanentlyUnlockedAccess {
                        Text(purchase.statusLabel)
                            .font(ShutterMapDesign.rowDetailFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("开源版本")
                }
            }
        } trailing: {
            if !purchase.showsPurchaseControls {
                Text("Apache 2.0 开源免费版")
                    .foregroundStyle(.secondary)
            } else if hasPermanentlyUnlockedAccess {
                Text("已永久解锁")
                    .foregroundStyle(.secondary)
            } else {
                restorePurchasesButton
            }
        }
        .shutterMapFormRow()
    }

    @ViewBuilder
    private var purchaseButtons: some View {
        if purchase.showsPurchaseControls && !hasPermanentlyUnlockedAccess {
            VStack(spacing: 0) {
                if purchase.accessState != .lifetime {
                    Button("试用与购买") {
                        #if os(macOS)
                        purchase.presentOffer(in: .settingsWindow)
                        #else
                        purchase.presentOffer(in: purchaseOfferPresentationTarget)
                        #endif
                    }
                    .frame(
                        maxWidth: .infinity,
                        minHeight: ShutterMapDesign.formRowHeight,
                        alignment: .leading
                    )
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .accessibilityIdentifier("purchase.settings-offer")
                }

            }
            .shutterMapFormRow()
        }
    }

    private var restorePurchasesButton: some View {
        Button {
            Task {
                await purchase.restorePurchases()
                purchaseMessageTitle = "恢复购买"
                restoreMessage = purchase.message
            }
        } label: {
            HStack(spacing: ShutterMapDesign.actionLabelSpacing) {
                if purchase.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
                Text("恢复购买")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minHeight: ShutterMapDesign.formRowHeight)
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .disabled(purchase.isLoading)
        .accessibilityValue(purchase.isLoading ? L10n.text("正在处理…") : "")
        .accessibilityIdentifier("purchase.restore")
    }

    private var hasPermanentlyUnlockedAccess: Bool {
        purchase.accessState == .lifetime && purchase.hasFullAccess
    }

    private var maxMatchLabel: String {
        PhotoMatchRangeOptions.label(for: settings.maxMatchHours)
    }

    private var storageModeDisplayLabel: String {
        displayedStorageMode.label
    }

    private var displayedStorageMode: LocationStorageMode {
        settings.locationStorageMode
    }

    private var cloudRefreshButtonTitle: String {
        guard displayedStorageMode.usesICloud else {
            return L10n.text("仅本机时不同步")
        }
        if cloudSyncCanBeStopped {
            return L10n.text("暂停本次同步")
        }
        if cloud.userInitiatedRetryWaitMessage != nil
            || metadataCloud.userInitiatedRetryWaitMessage != nil {
            return L10n.text("查看重试时间")
        }
        if case .unavailable = cloud.status {
            return L10n.text("重试同步")
        }
        if case .unavailable = metadataCloud.status {
            return L10n.text("重试同步")
        }
        return L10n.text("立即同步")
    }

    private var storageModeControlIsDisabled: Bool {
        syncInteractionPolicy.storageModeControlIsDisabled
    }

    private var cloudActionIsDisabled: Bool {
        !displayedStorageMode.usesICloud
            || syncInteractionPolicy.cloudActionIsDisabled
    }

    private var isRefreshingICloud: Bool {
        cloudRefreshSession.isRefreshing
    }

    private var cloudSyncCanBeStopped: Bool {
        isRefreshingICloud
            || (settings.locationStorageMode.usesICloud && metadataCloud.hasActiveSync)
            || (settings.locationStorageMode.usesICloud && cloud.hasActiveSync)
    }

    private var syncInteractionPolicy: SettingsSyncInteractionPolicy {
        SettingsSyncInteractionPolicy(
            isChangingStorageMode: isChangingStorageMode,
            isRefreshingICloud: isRefreshingICloud,
            cloudIsSyncing: (settings.locationStorageMode.usesICloud
                && metadataCloud.status == .syncing)
                || (settings.locationStorageMode.usesICloud && cloud.status == .syncing),
            isLoadingHistory: store.isLoadingHistory
        )
    }

    private var cloudRefreshFailureMessage: String {
        if case .unavailable(let message) = cloud.status {
            return message
        }
        return L10n.text("未能完成 iCloud 同步，请检查 iCloud 登录与网络后重试。")
    }

    private func selectStorageMode(_ newMode: LocationStorageMode) {
        guard newMode != settings.locationStorageMode,
              !storageModeControlIsDisabled else { return }
        isChangingStorageMode = true
        Task {
            defer {
                isChangingStorageMode = false
            }
            let succeeded = await cloud
                .updateLocationStorageModeForUserInteraction(newMode)
            if !succeeded {
                storageModeMessage = cloudRefreshFailureMessage
            }
        }
    }

    private func startICloudRefresh() {
        guard settings.locationStorageMode.usesICloud,
              !cloudActionIsDisabled else { return }
        if cloudSyncCanBeStopped {
            stopICloudRefresh()
            return
        }
        if let waitMessage = cloud.userInitiatedRetryWaitMessage {
            cloudRefreshMessage = waitMessage
            return
        }
        if let waitMessage = metadataCloud.userInitiatedRetryWaitMessage {
            cloud.requestLifecycleRefresh()
            cloudRefreshMessage = waitMessage
            return
        }
        cloudProgressWindow.reset()
        cloudProgressWindow.beginIfNeeded()
        cloudProgressWindowExpired = false
        let locationStopGeneration = cloud.userRequestStopGeneration
        let metadataStopGeneration = metadataCloud.userRequestStopGeneration
        let sessionID = cloudRefreshSession.begin()
        let metadataLease = metadataCloud.beginAutomaticRefreshDeferral()
        cloudRefreshMetadataLease = metadataLease
        cloudRefreshTask = Task {
            defer {
                // Ending an already-stopped lease is intentionally idempotent;
                // never release a lease belonging to a later manual request.
                metadataCloud.endAutomaticRefreshDeferral(metadataLease)
                if cloudRefreshSession.finish(sessionID) {
                    cloudRefreshTask = nil
                    cloudRefreshMetadataLease = nil
                }
            }
            guard !Task.isCancelled,
                  cloudRefreshSession.isCurrent(sessionID) else { return }
            settings.refreshICloudSettingsIfNeeded()

            // The shared CloudKit arbiter serializes both passes. Confirm the
            // location retry even if the metadata request later times out.
            let outcome = await SettingsCloudRefreshSequence.run(
                usesLocationCloud: true,
                canContinue: {
                    cloud.userRequestStopGeneration == locationStopGeneration
                        && metadataCloud.userRequestStopGeneration == metadataStopGeneration
                },
                refreshLocation: {
                    await cloud.refreshNowForUserInteraction()
                },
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
            if outcome.locationSucceeded == false, !cloud.hasActiveSync {
                cloudRefreshMessage = cloudRefreshFailureMessage
                return
            }
            _ = applyMetadataRefreshResult(
                outcome.metadataResult,
                locationSucceeded: outcome.locationSucceeded
            )
        }
    }

    private func startLocationZoneRecovery(
        mode: CloudSyncService.LocationZoneRecoveryMode
    ) {
        guard settings.locationStorageMode.usesICloud,
              cloud.requiresLocationZoneRecovery,
              !cloudActionIsDisabled,
              !cloudSyncCanBeStopped else { return }
        if let waitMessage = cloud.userInitiatedRetryWaitMessage {
            cloudRefreshMessage = waitMessage
            return
        }
        cloudProgressWindow.reset()
        cloudProgressWindow.beginIfNeeded()
        cloudProgressWindowExpired = false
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
                usesLocationCloud: true,
                canContinue: {
                    cloud.userRequestStopGeneration == locationStopGeneration
                        && metadataCloud.userRequestStopGeneration == metadataStopGeneration
                },
                refreshLocation: {
                    await cloud.reestablishLocationZoneForUserInteraction(mode: mode)
                },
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
            if outcome.locationSucceeded == false, !cloud.hasActiveSync {
                cloudRefreshMessage = cloudRefreshFailureMessage
                return
            }
            _ = applyMetadataRefreshResult(
                outcome.metadataResult,
                locationSucceeded: outcome.locationSucceeded
            )
        }
    }

    private func stopICloudRefresh() {
        let stoppedTask = cloudRefreshTask
        let stoppedLease = cloudRefreshMetadataLease
        cloudRefreshTask = nil
        cloudRefreshMetadataLease = nil
        cloudRefreshSession.stop()
        stoppedTask?.cancel()

        // Both services share the private CloudKit container. Stopping only
        // location work leaves a stalled metadata owner blocking the retry.
        metadataCloud.stopActiveSyncForUserRequest()
        if settings.locationStorageMode.usesICloud, cloud.hasActiveSync {
            cloud.stopActiveSyncForUserRequest()
        }
        if let stoppedLease {
            // Release this session immediately so an immediate retry does not
            // compete with its cancelled predecessor's deferral ownership.
            metadataCloud.endAutomaticRefreshDeferral(stoppedLease)
        }
        cloudRefreshMessage = L10n.text("同步已暂停，将稍后重试")
    }

    @discardableResult
    private func applyMetadataRefreshResult(
        _ result: MetadataCloudSyncService.UserInteractionResult,
        locationSucceeded: Bool?
    ) -> Bool {
        switch result {
        case .succeeded:
            return true
        case .continuing:
            // The same worker still owns this refresh. Its live status keeps
            // the progress/Stop action visible until the actual result arrives.
            return false
        case .failed(let message), .timedOut(let message):
            cloudRefreshMessage = locationSucceeded == true
                ? L10n.format("地点已同步；写入信息同步未完成：%@", message)
                : message
            return false
        }
    }

    private func helpMessage(for topic: SettingsHelpTopic) -> String {
        switch topic {
        case .iCloud:
            return L10n.text("选择“仅本机”后，GPX 文件保存在当前设备，写入信息不再同步到 iCloud。此前上传的云端内容不会自动删除。")
        case .photoMatching:
            return L10n.text("选择拍摄前后查找地点的时间范围；范围内没有记录，就不匹配。")
        case .storage:
            return L10n.text("仅本机：地点只保存在当前设备。\n仅 iCloud：地点上传后，不保留本机副本。\n本机与 iCloud：地点同时保存在当前设备和 iCloud。")
        case .gpxFiles:
            return L10n.text("将全部地点保存为一个 GPX 文件，或按日、周、月分别生成文件。")
        }
    }

    private func gpxCleanupConfirmationMessage(for plan: DailyGPXExportService.CleanupPlan) -> String {
        let filenames = plan.filenames
        let visibleNames = filenames.prefix(6).joined(separator: "\n")
        let remaining = filenames.count - min(filenames.count, 6)
        let remainder = remaining > 0
            ? "\n" + L10n.format("另有 %lld 个文件", Int64(remaining))
            : ""
        return L10n.format(
            "已确认“%@”分组的文件包含全部地点。将删除 ShutterMap 为其他分组生成的以下文件：\n%@%@\n\n应用内地点、当前分组的 GPX 文件、照片及其他文档均会保留。",
            plan.grouping.label,
            visibleNames,
            remainder
        )
    }

    private func prepareUnusedGPXFilesForDeletion() {
        guard !isPreparingGPXCleanup else { return }
        isPreparingGPXCleanup = true
        Task { @MainActor in
            defer { isPreparingGPXCleanup = false }
            do {
                guard let plan = try await dailyGPX.prepareUnusedGeneratedGPXFiles() else {
                    gpxCleanupMessage = L10n.text("其他分组中没有需要清理的 GPX 文件。")
                    return
                }
                gpxCleanupPlan = plan
            } catch {
                gpxCleanupMessage = error.localizedDescription
            }
        }
    }

    private func deleteUnusedGPXFiles(_ plan: DailyGPXExportService.CleanupPlan) {
        guard !isPreparingGPXCleanup else { return }
        isPreparingGPXCleanup = true
        Task { @MainActor in
            defer { isPreparingGPXCleanup = false }
            do {
                let deletedCount = try await dailyGPX.deleteUnusedGeneratedGPXFiles(plan)
                gpxCleanupMessage = deletedCount == 0
                    ? L10n.text("这些文件已经不存在，没有执行删除。")
                    : L10n.format(
                        "已删除其他分组的 %lld 个 GPX 文件。应用内地点和当前分组的文件均已保留。",
                        Int64(deletedCount)
                    )
            } catch {
                gpxCleanupMessage = error.localizedDescription
            }
        }
    }

}

private struct CameraTimeSettingsView: View {
    @Binding var timeZoneIdentifier: String
    @Binding var clockOffsetSeconds: Int

    var body: some View {
        Group {
            #if os(macOS)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ShutterMapWorkspaceCard {
                        cameraTimeRows
                    }
                    cameraTimeFooter
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, ShutterMapDesign.formContentInset)
                }
                .frame(maxWidth: ShutterMapDesign.formMaxWidth)
                .padding(.horizontal, ShutterMapDesign.sheetContentInset)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea(.container))
            #else
            Form {
                Section {
                    cameraTimeRows
                } footer: {
                    cameraTimeFooter
                }
            }
            .shutterMapFormLayout()
            #endif
        }
        .navigationTitle("相机时间")
        #if os(iOS)
        .toolbar(.visible, for: .navigationBar)
        #endif
    }

    private var cameraTimeFooter: some View {
        Text("相机时间准确时保持“无”。")
            .font(ShutterMapDesign.rowDetailFont)
    }

    @ViewBuilder
    private var cameraTimeRows: some View {
        NavigationLink {
            CameraTimeZonePickerView(selection: $timeZoneIdentifier)
        } label: {
            ShutterMapAdaptiveRow {
                Text("相机时区")
                    .foregroundStyle(.primary)
            } trailing: {
                Text(TimeZoneDisplay.selectionLabel(for: timeZoneIdentifier))
                    .foregroundStyle(Color.accentColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
        .shutterMapFormRow()

        ShutterMapAdaptiveRow {
            ShutterMapInfoLabel(
                title: "时钟校正",
                accessibilityLabel: "了解时钟校正",
                helpTitle: L10n.text("时钟校正"),
                message: L10n.text("相机时间慢了用正值补足，快了用负值扣除；时间准确时选“无”。")
            )
        } trailing: {
            HStack(spacing: 12) {
                Text(offsetLabel)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Stepper(
                    "时钟校正",
                    value: $clockOffsetSeconds,
                    in: -43_200...43_200,
                    step: 60
                )
                .labelsHidden()
                .fixedSize()
            }
        }
        .shutterMapFormRow()
    }

    private var offsetLabel: String {
        let sign = clockOffsetSeconds >= 0 ? "+" : "−"
        let absolute = abs(clockOffsetSeconds)
        guard absolute > 0 else { return L10n.text("无") }
        let hours = absolute / 3_600
        let minutes = (absolute % 3_600) / 60
        if hours == 0 { return L10n.format("%@%lld 分钟", sign, minutes) }
        if minutes == 0 { return L10n.format("%@%lld 小时", sign, hours) }
        return L10n.format("%@%lld 小时 %lld 分钟", sign, hours, minutes)
    }
}

private enum SettingsHelpTopic {
    case iCloud
    case photoMatching
    case storage
    case gpxFiles

    var title: String {
        switch self {
        case .iCloud: L10n.text("iCloud 同步")
        case .photoMatching: L10n.text("匹配范围")
        case .storage: L10n.text("地点保存位置")
        case .gpxFiles: L10n.text("GPX 文件保存方式")
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .iCloud: L10n.text("了解 iCloud 同步")
        case .photoMatching: L10n.text("了解照片匹配设置")
        case .storage: L10n.text("了解地点保存位置")
        case .gpxFiles: L10n.text("了解 GPX 文件保存方式")
        }
    }
}

private struct CameraTimeZonePickerView: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private static let allIdentifiers: [String] = {
        TimeZone.knownTimeZoneIdentifiers
            .filter {
                $0.contains("/")
                    && !$0.hasPrefix("Etc/")
                    && !$0.hasPrefix("SystemV/")
                    && !$0.hasPrefix("US/")
                    && !$0.hasPrefix("Canada/")
            }
            .sorted {
                TimeZoneDisplay.regionName(for: $0)
                    .localizedStandardCompare(TimeZoneDisplay.regionName(for: $1)) == .orderedAscending
            }
    }()

    private static let commonIdentifiers = [
        "Asia/Shanghai",
        "Asia/Hong_Kong",
        "Asia/Taipei",
        "Asia/Singapore",
        "Asia/Tokyo",
        "Asia/Seoul",
        "Europe/London",
        "Europe/Paris",
        "America/New_York",
        "America/Los_Angeles",
        "Australia/Sydney"
    ]

    private static let commonIdentifierSet = Set(commonIdentifiers)

    private static let nonCommonIdentifiers = allIdentifiers.filter {
        !commonIdentifierSet.contains($0)
    }

    private static let stableSearchTextByIdentifier: [String: String] =
        Dictionary(uniqueKeysWithValues: allIdentifiers.map { identifier in
            (
                identifier,
                [
                    TimeZoneDisplay.regionName(for: identifier),
                    TimeZoneDisplay.standardName(for: identifier),
                    identifier
                ].joined(separator: " ")
            )
        })

    var body: some View {
        List {
            if searchText.isEmpty {
                Section {
                    ForEach(Self.commonIdentifiers, id: \.self) { identifier in
                        timeZoneRow(identifier)
                    }
                } header: {
                    Text("常用地区")
                        .font(ShutterMapDesign.sectionTitleFont)
                        .textCase(nil)
                }

                Section {
                    ForEach(Self.nonCommonIdentifiers, id: \.self) { identifier in
                        timeZoneRow(identifier)
                    }
                } header: {
                    Text("全部地区")
                        .font(ShutterMapDesign.sectionTitleFont)
                        .textCase(nil)
                }
            } else if filteredIdentifiers.isEmpty {
                ContentUnavailableView.search(text: searchText)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(filteredIdentifiers, id: \.self) { identifier in
                    timeZoneRow(identifier)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .frame(maxWidth: ShutterMapDesign.formMaxWidth)
        .frame(maxWidth: .infinity)
        .background(ShutterMapDesign.workspaceBackground.ignoresSafeArea(.container))
        .navigationTitle("选择相机时区")
        .searchable(text: $searchText, prompt: "搜索城市、时区或 UTC+8")
    }

    @ViewBuilder
    private func timeZoneRow(_ identifier: String) -> some View {
        Button {
            selection = identifier
            dismiss()
        } label: {
            ShutterMapAdaptiveRow {
                VStack(alignment: .leading, spacing: 4) {
                    Text(TimeZoneDisplay.regionName(for: identifier))
                        .font(ShutterMapDesign.rowTitleFont)
                        .foregroundStyle(.primary)
                    Text(TimeZoneDisplay.standardName(for: identifier))
                        .font(ShutterMapDesign.rowDetailFont)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            } trailing: {
                HStack(spacing: ShutterMapDesign.actionLabelSpacing) {
                    Text(TimeZoneDisplay.offsetLabel(for: identifier))
                        .font(ShutterMapDesign.rowTitleFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .frame(width: ShutterMapDesign.actionIconColumnWidth)
                        .opacity(selection == identifier ? 1 : 0)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .shutterMapFormRow()
        .accessibilityAddTraits(selection == identifier ? .isSelected : [])
    }

    private var allIdentifiers: [String] {
        Self.allIdentifiers
    }

    private var filteredIdentifiers: [String] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return allIdentifiers }
        return allIdentifiers.filter { identifier in
            TimeZoneDisplay.matchesSearchQuery(
                query,
                for: identifier,
                stableSearchText: Self.stableSearchTextByIdentifier[identifier]
            )
        }
    }
}

enum TimeZoneDisplay {
    private static let chineseNames: [String: String] = [
        "Asia/Shanghai": "上海 / 北京",
        "Asia/Hong_Kong": "香港",
        "Asia/Macau": "澳门",
        "Asia/Taipei": "台北",
        "Asia/Singapore": "新加坡",
        "Asia/Tokyo": "东京",
        "Asia/Seoul": "首尔",
        "Europe/London": "伦敦",
        "Europe/Paris": "巴黎",
        "America/New_York": "纽约",
        "America/Los_Angeles": "洛杉矶",
        "Australia/Sydney": "悉尼"
    ]

    static func selectionLabel(for identifier: String) -> String {
        "\(regionName(for: identifier)) · \(offsetLabel(for: identifier))"
    }

    static func regionName(for identifier: String) -> String {
        if let localizedNameKey = chineseNames[identifier] {
            return L10n.text(localizedNameKey)
        }
        return identifier
            .split(separator: "/")
            .last
            .map(String.init)?
            .replacingOccurrences(of: "_", with: " ")
            ?? identifier
    }

    static func standardName(for identifier: String) -> String {
        guard let timeZone = TimeZone(identifier: identifier) else { return identifier }
        return timeZone.localizedName(
            for: .standard,
            locale: .current
        ) ?? identifier
    }

    static func matchesSearchQuery(
        _ query: String,
        for identifier: String,
        stableSearchText: String? = nil,
        at date: Date = Date()
    ) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let searchableText = stableSearchText ?? [
            regionName(for: identifier), standardName(for: identifier), identifier
        ].joined(separator: " ")
        if searchableText.localizedCaseInsensitiveContains(query) { return true }

        // Normalize keyboard signs and decimal digits only for the offset
        // branch. City names and identifiers retain their original spelling.
        let offsetQuery = query.unicodeScalars.map { scalar -> String in
            if scalar == "-" { return "−" }
            guard scalar.properties.generalCategory == .decimalNumber,
                  let digit = Character(String(scalar)).wholeNumberValue else {
                return String(scalar)
            }
            return String(digit)
        }.joined()
        let compact = offsetLabel(for: identifier, at: date)
        if compact.localizedCaseInsensitiveContains(offsetQuery) {
            return true
        }
        // The compact display omits leading zeroes and whole-hour minutes.
        // A fully specified query must match the actual offset, not just its hour.
        let queryUpper = offsetQuery.uppercased()
        guard queryUpper.hasPrefix("UTC"), queryUpper.contains(":"),
              let zone = TimeZone(identifier: identifier) else { return false }
        let seconds = zone.secondsFromGMT(for: date)
        let prefix = seconds >= 0 ? "UTC+" : "UTC−"
        let hours = abs(seconds) / 3_600, minutes = (abs(seconds) % 3_600) / 60
        return queryUpper == prefix + String(format: "%02d:%02d", hours, minutes)
            || queryUpper == prefix + String(format: "%d:%02d", hours, minutes)
    }

    static func offsetLabel(for identifier: String, at date: Date = Date()) -> String {
        guard let timeZone = TimeZone(identifier: identifier) else { return "UTC" }
        let seconds = timeZone.secondsFromGMT(for: date)
        let sign = seconds >= 0 ? "+" : "−"
        let absolute = abs(seconds)
        let hours = absolute / 3_600
        let minutes = (absolute % 3_600) / 60
        return minutes == 0
            ? "UTC\(sign)\(hours)"
            : "UTC\(sign)\(hours):\(String(format: "%02d", minutes))"
    }
}
