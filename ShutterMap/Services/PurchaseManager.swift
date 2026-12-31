import Combine
import Foundation
import OSLog
import Security
#if SHUTTERMAP_APPSTORE
import StoreKit
#endif

#if SHUTTERMAP_APPSTORE
typealias PurchaseStoreProduct = Product
#else
struct PurchaseStoreProduct: Sendable {
    let id: String
    let displayPrice: String
}
#endif

/// Only StoreKit's verified product transactions cross this boundary.
/// Purchase and restoration use Apple StoreKit without an additional activation service.
@MainActor
struct PurchaseStoreClient {
    var synchronize: () async throws -> Void
    var lifetimeSnapshot: () async -> LifetimePurchaseSnapshot
    #if SHUTTERMAP_APPSTORE
    var products: ([String]) async throws -> [PurchaseStoreProduct] = {
        try await Product.products(for: $0)
    }
    #else
    var products: ([String]) async throws -> [PurchaseStoreProduct] = { _ in [] }
    #endif
    var storefrontUpdates: () -> AsyncStream<Void> = { AsyncStream { $0.finish() } }
    var verifiedAppEnvironment: (@MainActor () async -> String?)?

    static var live: PurchaseStoreClient {
        #if SHUTTERMAP_APPSTORE
        .init(synchronize: { try await AppStore.sync() },
              lifetimeSnapshot: { await LifetimePurchaseSnapshot.current() },
              storefrontUpdates: {
                  AsyncStream { continuation in
                      let task = Task {
                          for await _ in Storefront.updates {
                              guard !Task.isCancelled else { break }
                              continuation.yield(())
                          }
                          continuation.finish()
                      }
                      continuation.onTermination = { _ in task.cancel() }
                  }
              },
              verifiedAppEnvironment: {
                  guard case .verified(let app) = try? await AppTransaction.shared,
                        app.bundleID == PurchaseManager.expectedBundleID else { return nil }
                  return app.environment.rawValue
              })
        #else
        .init(synchronize: {},
              lifetimeSnapshot: { .init() },
              products: { _ in [] },
              storefrontUpdates: { AsyncStream { $0.finish() } },
              verifiedAppEnvironment: nil)
        #endif
    }
}

private enum PurchaseRecoveryDeadlineError: Error { case timedOut }

/// StoreKit may ignore cancellation. Release the caller at the deadline and
/// discard late responses instead of leaving the recovery buttons disabled.
private final class PurchaseRecoveryResult<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var continuation: CheckedContinuation<Value, Error>?
    private var tasks: [Task<Void, Never>] = []

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        let completed = result
        if completed == nil { self.continuation = continuation }
        lock.unlock()
        if let completed { continuation.resume(with: completed) }
    }

    func track(_ tasks: [Task<Void, Never>]) {
        lock.lock()
        let completed = result != nil
        if !completed { self.tasks = tasks }
        lock.unlock()
        if completed { tasks.forEach { $0.cancel() } }
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation
        let tasks = self.tasks
        self.continuation = nil
        self.tasks = []
        lock.unlock()
        continuation?.resume(with: result)
        tasks.forEach { $0.cancel() }
    }
}

@MainActor
private enum PurchaseRecoveryDeadline {
    static func run<Value: Sendable>(
        timeout: TimeInterval,
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        let result = PurchaseRecoveryResult<Value>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                result.install(continuation)
                let request = Task { @MainActor in
                    do {
                        try Task.checkCancellation()
                        result.resolve(.success(try await operation()))
                    } catch { result.resolve(.failure(error)) }
                }
                let timer = Task { @MainActor in
                    do {
                        try await Task.sleep(for: .seconds(timeout))
                        result.resolve(.failure(PurchaseRecoveryDeadlineError.timedOut))
                    } catch { /* Completion or cancellation already resolved the caller. */ }
                }
                result.track([request, timer])
            }
        } onCancel: {
            result.resolve(.failure(CancellationError()))
        }
    }
}

enum PurchaseRecoveryErrorPolicy {
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        #if SHUTTERMAP_APPSTORE
        if let storeError = error as? StoreKitError,
           case .userCancelled = storeError { return true }
        let nsError = error as NSError
        return nsError.domain == SKErrorDomain
            && nsError.code == SKError.paymentCancelled.rawValue
        #else
        return false
        #endif
    }
}

enum PurchaseOfferPresentationTarget: Equatable {
    case mainWindow
    case mainWindowOwner(UUID)
    case settingsWindow

    var isMainWindow: Bool {
        switch self {
        case .mainWindow, .mainWindowOwner: true
        case .settingsWindow: false
        }
    }
}

@MainActor
final class PurchaseManager: ObservableObject {
    #if SHUTTERMAP_APPSTORE
    static let isAppStoreChannel = true
    #else
    static let isAppStoreChannel = false
    #endif

    static let shared = PurchaseManager()
    static let lifetimeProductID = AppIdentity.lifetimeProductID
    static let expectedBundleID = AppIdentity.namespace
    private static let trialStartKey = AppIdentity.trialStartKey
    private static let trialSyncQueue = DispatchQueue(
        label: AppIdentity.trialSyncQueueLabel,
        qos: .utility
    )
    nonisolated static let maximumTrialExpirySleep: TimeInterval = 24 * 60 * 60

    @Published private(set) var accessState: PurchaseAccessState = .locked
    @Published private(set) var products: [PurchaseStoreProduct] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingProducts = false
    @Published private(set) var isReady = false
    @Published private(set) var isAccessResolved = false
    private enum PurchaseFeedback {
        case pending
        case notice(String)
    }
    @Published private var feedback: PurchaseFeedback?
    @Published private(set) var productLoadMessage: String?
    @Published private(set) var offerPresentationTarget: PurchaseOfferPresentationTarget?

    private let storeClient: PurchaseStoreClient
    private let openUnlockStore: (_ environment: String?, _ createIfMissing: Bool) throws -> InstallationPurchaseStore?
    private let hasRecoverableInstallation: () -> Bool
    private var unlockStore: InstallationPurchaseStore?
    private var verifiedStoreEnvironment: String?
    private let recoveryRequestTimeout: TimeInterval
    private var retained = InstallationPurchaseRecord()
    private var transactionUpdatesTask: Task<Void, Never>?
    private var launchPreparationTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var catalogTask: Task<Void, Never>?
    private var catalogGeneration: UInt64 = 0
    private var completedCatalogGeneration: UInt64?
    private var storefrontUpdatesTask: Task<Void, Never>?
    private var entitlementReconciliationTask: Task<Void, Never>?
    private var reconciliationGeneration: UInt64 = 0
    private var trialExpiryTask: Task<Void, Never>?
    private var trialCloudObserver: NSObjectProtocol?
    private var hasScheduledDeferredTrialSync = false
    private var usesIsolatedTestState = false
    private var testTrialStartDate: Date?
    #if DEBUG
    private var externalTrialStartDateProvider: (() -> Date?)?
    private var onReconcileEntitledServices: ((Bool) -> Void)?
    #endif
    private var purchaseLookupMessage: String?
    private var mainWindowOwners: [UUID] = []
    private var activeMainWindowOwner: UUID?

    var showsPurchaseControls: Bool {
        Self.isAppStoreChannel || usesIsolatedTestState
    }

    private var bypassesStoreKitForOpenSourceBuild: Bool {
        !Self.isAppStoreChannel && !usesIsolatedTestState
    }

    private init() {
        storeClient = .live
        recoveryRequestTimeout = 30
        openUnlockStore = InstallationPurchaseStore.live
        hasRecoverableInstallation = { InstallationPurchaseStore.hasRecoverableInstallation() }
        #if SHUTTERMAP_APPSTORE
        unlockStore = try? openUnlockStore(nil, false)
        retained = (try? unlockStore?.load()) ?? InstallationPurchaseRecord()
        recomputePurchaseAccess(now: Date())
        isAccessResolved = retained.hasAccess
        transactionUpdatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                if case .verified(let transaction) = result,
                   let observation = LifetimePurchaseObservation(verified: transaction) {
                    self.accept(.init(current: [observation], latest: nil))
                    await transaction.finish()
                }
            }
        }
        observeStorefrontChanges()
        observeExternalTrialChanges()
        #else
        accessState = .lifetime
        isReady = true
        isAccessResolved = true
        #endif
    }

    #if DEBUG
    init(testing storeClient: PurchaseStoreClient,
         unlockStore: InstallationPurchaseStore? = nil,
         openUnlockStore: @escaping (String?, Bool) throws -> InstallationPurchaseStore? = { _, _ in nil },
         hasRecoverableInstallation: @escaping () -> Bool = { false },
         trialStartDate: Date? = nil,
         externalTrialStartDateProvider: (() -> Date?)? = nil,
         onReconcileEntitledServices: ((Bool) -> Void)? = nil,
         recoveryRequestTimeout: TimeInterval = 30) {
        self.storeClient = storeClient
        self.openUnlockStore = openUnlockStore
        self.hasRecoverableInstallation = hasRecoverableInstallation
        self.unlockStore = unlockStore ?? (try? openUnlockStore(nil, false))
        self.recoveryRequestTimeout = recoveryRequestTimeout
        usesIsolatedTestState = true
        testTrialStartDate = trialStartDate
        self.externalTrialStartDateProvider = externalTrialStartDateProvider
        self.onReconcileEntitledServices = onReconcileEntitledServices
        retained = (try? self.unlockStore?.load()) ?? InstallationPurchaseRecord()
        recomputePurchaseAccess(now: Date())
        isAccessResolved = retained.hasAccess
        observeStorefrontChanges()
    }

    func receiveVerifiedTransactionForTesting(_ observation: LifetimePurchaseObservation) {
        accept(.init(current: [observation], latest: nil))
    }

    func handleExternalTrialChangeForTesting(now: Date = Date()) {
        reconcileExternalTrialChange(now: now)
    }
    #endif

    deinit {
        if let trialCloudObserver {
            NotificationCenter.default.removeObserver(trialCloudObserver)
        }
        storefrontUpdatesTask?.cancel()
        catalogTask?.cancel()
    }

    private func observeExternalTrialChanges() {
        guard !usesIsolatedTestState,
              ICloudCapability.hasKeyValueStoreEntitlement else { return }
        trialCloudObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileExternalTrialChange()
            }
        }
    }

    private func scheduleDeferredTrialSyncIfNeeded() {
        guard !usesIsolatedTestState,
              ICloudCapability.hasKeyValueStoreEntitlement,
              !hasScheduledDeferredTrialSync else { return }
        hasScheduledDeferredTrialSync = true
        Self.trialSyncQueue.async { [weak self] in
            _ = NSUbiquitousKeyValueStore.default.synchronize()
            Task { @MainActor [weak self] in
                self?.reconcileExternalTrialChange()
            }
        }
    }

    private func reconcileExternalTrialChange(now: Date = Date()) {
        #if DEBUG
        if !usesIsolatedTestState,
           ProcessInfo.processInfo.arguments.contains("-uiTestTrialExpired") {
            return
        }
        #endif
        let previous = accessState
        recomputePurchaseAccess(now: now)
        guard previous != accessState else { return }
        let wasTrial: Bool
        if case .trial = previous {
            wasTrial = true
        } else {
            wasTrial = false
        }
        // Preserve unresolved StoreKit access so an unrelated or empty KVS
        // notification never discards a buffered background location event
        // before StoreKit confirms lifetime ownership.
        if wasTrial || hasFullAccess || isAccessResolved {
            reconcileEntitledServices()
        }
        scheduleTrialExpiryReconciliation()
    }

    private func observeStorefrontChanges() {
        let updates = storeClient.storefrontUpdates()
        storefrontUpdatesTask = Task { @MainActor [weak self] in
            for await _ in updates {
                guard !Task.isCancelled else { return }
                self?.invalidateProductCatalog()
                if let self, self.isReady || self.isShowingOffer {
                    Task { await self.loadProducts() }
                }
            }
        }
    }

    private func invalidateProductCatalog() {
        catalogGeneration &+= 1
        catalogTask?.cancel()
        catalogTask = nil
        completedCatalogGeneration = nil
        products = []
        productLoadMessage = nil
        isLoadingProducts = false
    }

    var hasFullAccess: Bool { accessState.hasFullAccess }
    var isShowingOffer: Bool { offerPresentationTarget != nil }

    // Each sheet owns only its target. A late dismissal from the main window
    // cannot dismiss an offer that the user has moved to the settings window.
    var isShowingMainWindowOffer: Bool {
        get { offerPresentationTarget?.isMainWindow == true }
        set {
            if newValue {
                setOfferPresentation(for: resolvedPresentationTarget(.mainWindow), isPresented: true)
            } else if let target = offerPresentationTarget, target.isMainWindow {
                setOfferPresentation(for: target, isPresented: false)
            }
        }
    }

    var isShowingSettingsWindowOffer: Bool {
        get { offerPresentationTarget == .settingsWindow }
        set { setOfferPresentation(for: .settingsWindow, isPresented: newValue) }
    }

    func registerMainWindow(_ owner: UUID) {
        if !mainWindowOwners.contains(owner) { mainWindowOwners.append(owner) }
        if activeMainWindowOwner == nil { activeMainWindowOwner = owner }
        if offerPresentationTarget == .mainWindow {
            offerPresentationTarget = .mainWindowOwner(activeMainWindowOwner ?? owner)
        }
    }

    func activateMainWindow(_ owner: UUID) {
        guard mainWindowOwners.contains(owner) else { return }
        activeMainWindowOwner = owner
    }

    func isMainWindowRegistered(_ owner: UUID) -> Bool {
        mainWindowOwners.contains(owner)
    }

    func unregisterMainWindow(_ owner: UUID) {
        mainWindowOwners.removeAll { $0 == owner }
        if activeMainWindowOwner == owner { activeMainWindowOwner = mainWindowOwners.last }
        if offerPresentationTarget == .mainWindowOwner(owner) { offerPresentationTarget = nil }
    }

    func isShowingMainWindowOffer(for owner: UUID) -> Bool {
        offerPresentationTarget == .mainWindowOwner(owner)
    }

    func setMainWindowOffer(_ isPresented: Bool, for owner: UUID) {
        setOfferPresentation(for: .mainWindowOwner(owner), isPresented: isPresented)
    }

    private func resolvedPresentationTarget(
        _ target: PurchaseOfferPresentationTarget
    ) -> PurchaseOfferPresentationTarget {
        if target == .mainWindow, let activeMainWindowOwner {
            return .mainWindowOwner(activeMainWindowOwner)
        }
        return target
    }

    var message: String? {
        switch feedback {
        case .pending: L10n.text("购买正在等待确认。")
        case .notice(let text): text
        case nil: nil
        }
    }
    var displayedMessage: String? { message ?? productLoadMessage }
    var lifetimeProduct: PurchaseStoreProduct? { products.first { $0.id == Self.lifetimeProductID } }
    var lifetimeButtonTitle: String {
        guard let lifetimeProduct else { return L10n.text("永久解锁") }
        return L10n.format("永久解锁 · %@", lifetimeProduct.displayPrice)
    }
    var statusLabel: String {
        switch accessState {
        case .locked: L10n.text("可试用 14 天")
        case .trial(let endDate): Date() < endDate
            ? L10n.format("试用剩余 %lld 天", Int64(remainingTrialDays(until: endDate)))
            : L10n.text("试用已结束")
        case .trialExpired: L10n.text("试用已结束")
        case .revoked: L10n.text("购买已撤销")
        case .lifetime: L10n.text("已永久解锁")
        }
    }

    func presentOffer(in target: PurchaseOfferPresentationTarget = .mainWindow) {
        guard !bypassesStoreKitForOpenSourceBuild else { return }
        let target = resolvedPresentationTarget(target)
        setOfferPresentation(for: target, isPresented: true)
        guard offerPresentationTarget == target else { return }
        feedback = nil
        // Refresh every presentation as well as observing StoreKit updates:
        // an account can change while this scene is in the background.
        invalidateProductCatalog()
        Task { await loadProducts() }
    }

    private func setOfferPresentation(
        for target: PurchaseOfferPresentationTarget,
        isPresented: Bool
    ) {
        if isPresented {
            // Main-window onboarding and feature gates must not take an
            // already presented offer away from the settings window.
            if target.isMainWindow, offerPresentationTarget == .settingsWindow { return }
            if case .mainWindowOwner(let owner) = target,
               !mainWindowOwners.contains(owner) { return }
            offerPresentationTarget = target
        } else if offerPresentationTarget == target {
            offerPresentationTarget = nil
        }
    }

    @discardableResult
    func requireFullAccess(in target: PurchaseOfferPresentationTarget = .mainWindow) -> Bool {
        guard hasFullAccess else { presentOffer(in: target); return false }
        return true
    }

    func reload() async {
        guard !bypassesStoreKitForOpenSourceBuild else { return }
        if let reloadTask { await reloadTask.value; return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshEntitlements()
            await self.loadProducts()
        }
        reloadTask = task
        await task.value
        reloadTask = nil
    }

    func prepareForLaunch() async {
        guard !bypassesStoreKitForOpenSourceBuild else {
            isReady = true
            isAccessResolved = true
            return
        }
        if let launchPreparationTask { await launchPreparationTask.value; return }
        guard !isReady else { return }
        // Main and settings scenes share one access-first launch pass. A
        // disappearing window must not cancel another window's preparation.
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.preparePurchaseAccessForLaunch()
        }
        launchPreparationTask = task
        await task.value
        launchPreparationTask = nil
    }

    /// Synchronously reconciles verified offline Keychain ownership or an
    /// active local trial at app launch so a background location wake does not
    /// stall behind a multi-second StoreKit XPC check before persisting points.
    /// `refreshEntitlements()` still runs immediately afterward to verify
    /// revocations or trial expiry.
    func reconcileCachedLaunchAccessIfAvailable() {
        guard hasFullAccess else { return }
        if retained.hasAccess {
            isAccessResolved = true
        }
        reconcileEntitledServices()
    }

    private func preparePurchaseAccessForLaunch() async {
        // An already activated installation is available immediately offline.
        if retained.hasAccess {
            isReady = true
            isAccessResolved = true
            reconcileEntitledServices()
            Task { await refreshEntitlements() }
        } else {
            if hasFullAccess {
                // Active trial users already have full access locally; align
                // LocationRecorder immediately instead of blocking toggles
                // while passive StoreKit verification finishes.
                reconcileEntitledServices()
            }
            await refreshEntitlements()
            isReady = true
        }
        guard reloadTask == nil else { return }
        reloadTask = Task { @MainActor [weak self] in
            await self?.loadProducts()
            self?.reloadTask = nil
        }
    }

    private func loadProducts() async {
        if let catalogTask {
            await catalogTask.value
            return
        }
        catalogGeneration &+= 1
        let generation = catalogGeneration
        isLoadingProducts = true
        productLoadMessage = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let lookup = self.storeClient.products
                let loaded = try await PurchaseRecoveryDeadline.run(timeout: self.recoveryRequestTimeout) {
                    try await lookup([Self.lifetimeProductID])
                }
                guard self.catalogGeneration == generation else { return }
                self.products = loaded
            } catch {
                guard self.catalogGeneration == generation else { return }
                self.productLoadMessage = L10n.text("暂时无法连接 App Store，请稍后重试。")
            }
            guard self.catalogGeneration == generation else { return }
            self.completedCatalogGeneration = generation
            self.isLoadingProducts = false
            self.catalogTask = nil
        }
        catalogTask = task
        await task.value
    }

    private func loadCurrentProductsForPurchase() async {
        if catalogTask == nil, !products.isEmpty { return }
        // A storefront update can replace the task while a caller is awaiting
        // it. Wait for the current generation before selecting a product.
        while true {
            await loadProducts()
            if catalogTask == nil, completedCatalogGeneration == catalogGeneration { return }
            if Task.isCancelled { return }
        }
    }

    func refreshEntitlements(now: Date? = nil) async {
        guard !bypassesStoreKitForOpenSourceBuild else {
            accessState = .lifetime
            isAccessResolved = true
            return
        }
        #if DEBUG
        if !usesIsolatedTestState, ProcessInfo.processInfo.arguments.contains("-uiTestTrialExpired") {
            accessState = .trialExpired
            isAccessResolved = true
            reconcileEntitledServices()
            return
        }
        #endif
        scheduleDeferredTrialSyncIfNeeded()
        if let entitlementReconciliationTask {
            await entitlementReconciliationTask.value
            return
        }
        reconciliationGeneration &+= 1
        let generation = reconciliationGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.unlockStore == nil,
               let recovered = try? self.openUnlockStore(nil, false) {
                self.unlockStore = recovered
                if let saved = try? recovered.load(),
                   !saved.orders.isEmpty || !saved.revokedOrders.isEmpty {
                    self.retained.merge(saved)
                    self.recomputePurchaseAccess(now: now ?? Date())
                    self.reconcileEntitledServices()
                }
            }
            let snapshot = self.storeClient.lifetimeSnapshot
            let timeout = min(5, self.recoveryRequestTimeout)
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            let productRead = Task {
                try await PurchaseRecoveryDeadline.run(timeout: timeout) { await snapshot() }
            }
            async let cachedEnvironment = self.environmentForCachedPurchase(
                after: productRead, deadline: deadline, reserve: min(1, timeout / 4)
            )
            let value: LifetimePurchaseSnapshot
            do {
                value = try await productRead.value
                self.purchaseLookupMessage = value.hasUnverifiedLifetimeTransaction
                    && value.purchases.isEmpty && value.revocations.isEmpty
                    ? L10n.text("暂时无法验证购买记录，请稍后再试。") : nil
            } catch {
                self.purchaseLookupMessage = L10n.text("暂时无法连接 App Store，请稍后重试。")
                value = .init()
            }
            var appEnvironment: String?
            if value.purchases.isEmpty, value.revocations.isEmpty {
                appEnvironment = await cachedEnvironment
            }
            self.accept(value, appEnvironment: appEnvironment, now: now ?? Date())
            self.isAccessResolved = true
            self.scheduleTrialExpiryReconciliation()
        }
        entitlementReconciliationTask = task
        await task.value
        if reconciliationGeneration == generation { entitlementReconciliationTask = nil }
    }

    private func environmentForCachedPurchase(after productRead: Task<LifetimePurchaseSnapshot, Error>,
                                              deadline: TimeInterval, reserve: TimeInterval) async -> String? {
        guard unlockStore == nil, verifiedStoreEnvironment == nil,
              let lookup = storeClient.verifiedAppEnvironment, hasRecoverableInstallation() else { return nil }
        // Give product evidence priority. Only an existing installation can use the
        // reserved tail of this same timeout to recover its cache if StoreKit stalls.
        let waitForProduct = deadline - ProcessInfo.processInfo.systemUptime - reserve
        if waitForProduct > 0,
           let proof = try? await PurchaseRecoveryDeadline.run(timeout: waitForProduct, operation: { try await productRead.value }),
           !proof.purchases.isEmpty || !proof.revocations.isEmpty {
            return nil
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0, !Task.isCancelled, unlockStore == nil, verifiedStoreEnvironment == nil,
              hasRecoverableInstallation() else { return nil }
        return try? await PurchaseRecoveryDeadline.run(timeout: remaining) { await lookup() }
    }

    private func accept(_ snapshot: LifetimePurchaseSnapshot, appEnvironment: String? = nil, now: Date = Date()) {
        let observedEnvironment = (snapshot.revocations.first ?? snapshot.purchases.first)?.environment
        if let scope = observedEnvironment ?? verifiedStoreEnvironment ?? appEnvironment {
            verifiedStoreEnvironment = scope
            if unlockStore?.scope != scope {
                retained = retained.scoped(to: scope)
                // A failed open must leave no path to a previous environment's
                // Keychain entry. Keep the verified scope for a storage retry.
                let hasPurchaseEvidence = observedEnvironment != nil || !retained.orders.isEmpty || !retained.revokedOrders.isEmpty
                unlockStore = try? openUnlockStore(scope, hasPurchaseEvidence)
            }
        } else if unlockStore == nil {
            unlockStore = try? openUnlockStore(nil, false)
        }
        var canPersistToUnlockStore = true
        var persistedRecord = InstallationPurchaseRecord()
        if let store = unlockStore {
            do {
                persistedRecord = try store.load()
                retained.merge(persistedRecord)
            } catch is DecodingError {
                // Corrupt local cache never grants access and may be replaced
                // by a freshly verified StoreKit proof.
                canPersistToUnlockStore = true
            } catch InstallationPurchaseStore.StorageError.invalidRecord {
                canPersistToUnlockStore = true
            } catch {
                // Transient Keychain read failure: do not overwrite an unread
                // persisted record with partial in-memory state, which could
                // erase another valid order or an existing revocation tombstone.
                canPersistToUnlockStore = false
            }
        }
        retained.merge(snapshot)
        let hasScopedRevocation = snapshot.revocations.contains(where: { $0.environment == unlockStore?.scope })
        // Only invalidate persisted storage when leaving the existing disk record
        // could actually resurrect an order now known to be revoked.
        let diskCouldResurrectRevokedOrder: Bool
        if canPersistToUnlockStore {
            diskCouldResurrectRevokedOrder = !persistedRecord.orders.isDisjoint(with: retained.revokedOrders)
        } else {
            // If another verified order still grants lifetime access, invalidating the
            // unreadable cache would destroy valid offline entitlement without improving security.
            diskCouldResurrectRevokedOrder = !retained.hasAccess && hasScopedRevocation
        }
        // An empty or timed-out lookup supplies no ownership change to write.
        // In particular, do not replace a temporarily unreadable cache with an empty record,
        // and skip redundant writes when the persisted record is already identical (unless
        // the installation marker is missing and needs to be recreated).
        do {
            if !retained.orders.isEmpty || !retained.revokedOrders.isEmpty {
                if canPersistToUnlockStore {
                    if retained != persistedRecord || (unlockStore?.isMarkerMissing == true) {
                        try unlockStore?.save(retained)
                    }
                } else {
                    if diskCouldResurrectRevokedOrder {
                        unlockStore?.invalidate()
                    }
                    Logger(subsystem: Self.expectedBundleID, category: "Purchases")
                        .error("Purchase retention skipped save after transient read failure")
                }
            }
        }
        catch {
            if diskCouldResurrectRevokedOrder {
                unlockStore?.invalidate()
            }
            // Current verified ownership still works. Never report persisted
            // activation if Keychain is unavailable, and never undo a refund.
            Logger(subsystem: Self.expectedBundleID, category: "Purchases")
                .error("Purchase retention unavailable: secure_storage")
        }
        recomputePurchaseAccess(now: now)
        reconcileEntitledServices()
    }

    private func recomputePurchaseAccess(now: Date) {
        accessState = PurchaseAccessPolicy.state(
            hasLifetimePurchase: retained.hasAccess,
            trialPurchaseDate: earliestTrialStartDate(), now: now,
            hasRevokedPurchase: !retained.revokedOrders.isEmpty
        )
        if accessState == .lifetime, case .pending = feedback {
            feedback = nil
        }
    }

    func setApplicationActive(_ active: Bool) {
        guard active, !bypassesStoreKitForOpenSourceBuild else { return }
        // Passive StoreKit reads never present authentication. Empty results
        // or a changed Apple account do not erase this installation's unlock.
        Task { await refreshEntitlements() }
        if isShowingOffer {
            invalidateProductCatalog()
            Task { await loadProducts() }
        }
    }

    func startTrial() async {
        guard !bypassesStoreKitForOpenSourceBuild else { return }
        guard !isLoading else { return }
        let now = Date()
        let previous = accessState
        recomputePurchaseAccess(now: now)
        guard accessState == .locked else {
            if previous != accessState {
                let wasTrial: Bool
                if case .trial = previous { wasTrial = true } else { wasTrial = false }
                if wasTrial || hasFullAccess || isAccessResolved {
                    reconcileEntitledServices()
                }
                scheduleTrialExpiryReconciliation()
            }
            if hasFullAccess { offerPresentationTarget = nil }
            return
        }
        storeTrialStartDateIfEarlier(now)
        recomputePurchaseAccess(now: now)
        reconcileEntitledServices()
        scheduleTrialExpiryReconciliation()
        if hasFullAccess { offerPresentationTarget = nil }
    }

    func purchaseLifetime() async {
        guard !bypassesStoreKitForOpenSourceBuild else { return }
        await purchase(productID: Self.lifetimeProductID)
    }

    func restorePurchases() async {
        guard !bypassesStoreKitForOpenSourceBuild else { return }
        guard !isLoading else { return }
        isLoading = true
        feedback = nil
        defer { isLoading = false }
        do {
            let synchronize = storeClient.synchronize
            try await PurchaseRecoveryDeadline.run(timeout: recoveryRequestTimeout) {
                try await synchronize()
            }
            try Task.checkCancellation()
            // Finish a pre-existing passive read before requesting a fresh
            // snapshot, so a pre-sync empty response cannot decide restoration.
            if let pending = entitlementReconciliationTask { await pending.value }
            reconciliationGeneration &+= 1
            entitlementReconciliationTask = nil
            await refreshEntitlements()
            try Task.checkCancellation()
            if retained.hasAccess {
                feedback = .notice(L10n.text("购买已恢复。"))
                offerPresentationTarget = nil
            } else if let purchaseLookupMessage {
                feedback = .notice(purchaseLookupMessage)
            } else {
                feedback = .notice(L10n.text("没有找到可恢复的购买。"))
            }
        } catch {
            feedback = .notice(PurchaseRecoveryErrorPolicy.isCancellation(error)
                ? L10n.text("已取消恢复购买，可稍后重试。")
                : L10n.text("恢复失败，请稍后重试。"))
        }
    }

    private func purchase(productID: String) async {
        guard !isLoading else { return }
        isLoading = true
        feedback = nil

        if products.isEmpty, let reloadTask {
            // Reuse the launch/catalog lookup instead of starting a duplicate
            // Product.products request while its network callback is pending.
            await reloadTask.value
        }
        await loadCurrentProductsForPurchase()
        guard !Task.isCancelled else { isLoading = false; return }
        let product = products.first { $0.id == productID }

        guard let product else {
            if message == nil {
                feedback = .notice(productLoadMessage ?? L10n.text("该购买项目暂不可用，请稍后重试。"))
            }
            isLoading = false
            return
        }

        #if SHUTTERMAP_APPSTORE
        do {
            switch try await product.purchase() {
            case .success(let verification):
                guard case .verified(let transaction) = verification else {
                    feedback = .notice(L10n.text("购买验证失败，请稍后重试。"))
                    isLoading = false
                    return
                }
                guard let observation = LifetimePurchaseObservation(
                    verified: transaction
                ) else {
                    feedback = .notice(L10n.text("购买验证失败，请稍后重试。"))
                    isLoading = false
                    return
                }
                accept(.init(current: [observation], latest: nil))
                await transaction.finish()
                // The just-verified purchase is authoritative even when the
                // currentEntitlements cache has not caught up yet.
                await refreshEntitlements()
                if hasFullAccess {
                    offerPresentationTarget = nil
                }
            case .pending:
                recordPendingPurchase()
            case .userCancelled:
                break
            @unknown default:
                feedback = .notice(L10n.text("购买没有完成，请稍后重试。"))
            }
        } catch {
            feedback = .notice(L10n.text("购买失败，请稍后重试。"))
        }
        #else
        feedback = .notice(L10n.text("该购买项目暂不可用，请稍后重试。"))
        #endif

        isLoading = false
    }


    func recordPendingPurchase() {
        // Transaction.updates can deliver approval before purchase() returns.
        guard accessState != .lifetime else { return }
        feedback = .pending
    }

    private func reconcileEntitledServices() {
        #if DEBUG
        if let onReconcileEntitledServices {
            onReconcileEntitledServices(hasFullAccess)
            return
        }
        #endif
        guard !usesIsolatedTestState else { return }
        LocationRecorder.shared.reconcilePurchaseAccess(hasFullAccess: hasFullAccess)
    }

    nonisolated static func trialExpirySleepNanoseconds(
        until endDate: Date,
        now: Date
    ) -> UInt64 {
        let rawDelay = endDate.timeIntervalSince(now)
        let boundedDelay: TimeInterval
        if rawDelay.isFinite {
            boundedDelay = min(max(rawDelay, 0), maximumTrialExpirySleep)
        } else {
            boundedDelay = rawDelay == .infinity
                ? maximumTrialExpirySleep
                : 0
        }
        return UInt64(boundedDelay * 1_000_000_000)
    }

    private func scheduleTrialExpiryReconciliation() {
        guard !usesIsolatedTestState else { return }
        trialExpiryTask?.cancel()
        trialExpiryTask = nil

        guard case .trial(let endDate) = accessState else { return }
        let nanoseconds = Self.trialExpirySleepNanoseconds(
            until: endDate,
            now: Date()
        )
        trialExpiryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.trialExpiryTask = nil
            await self.refreshEntitlements()
        }
    }

    private func remainingTrialDays(until endDate: Date) -> Int {
        max(1, Int(ceil(endDate.timeIntervalSinceNow / (24 * 60 * 60))))
    }

    private func earliestTrialStartDate() -> Date? {
        if usesIsolatedTestState {
            #if DEBUG
            if let externalTrialStartDateProvider {
                let earliest = TrialStartAnchorPolicy.earliestDate(
                    in: [
                        testTrialStartDate?.timeIntervalSince1970,
                        externalTrialStartDateProvider()?.timeIntervalSince1970
                    ]
                )
                // Monotonically latch an accepted earlier remote trial start so
                // a subsequent later KVS write cannot reactivate an expired trial.
                if let earliest, testTrialStartDate == nil || earliest < testTrialStartDate! {
                    testTrialStartDate = earliest
                }
                return earliest
            }
            #endif
            return testTrialStartDate
        }
        let defaultsTimestamp = UserDefaults.standard.object(forKey: Self.trialStartKey)
        let localDate = TrialStartAnchorPolicy.earliestDate(in: [defaultsTimestamp])
        // Read cached iCloud KVS state without synchronously blocking launch on
        // syncdefaultsd. Deferred sync and external-change notifications keep
        // remote trial anchors reconciled asynchronously.
        let iCloudTimestamp = ICloudCapability.hasKeyValueStoreEntitlement
            ? NSUbiquitousKeyValueStore.default.object(forKey: Self.trialStartKey)
            : nil
        let earliest = TrialStartAnchorPolicy.earliestDate(in: [defaultsTimestamp, iCloudTimestamp])
        if let earliest, localDate == nil || earliest < localDate! {
            UserDefaults.standard.set(earliest.timeIntervalSince1970, forKey: Self.trialStartKey)
        }
        return earliest
    }

    private func storeTrialStartDateIfEarlier(_ date: Date) {
        if usesIsolatedTestState {
            testTrialStartDate = min(earliestTrialStartDate() ?? date, date)
            return
        }
        let storedDate = min(earliestTrialStartDate() ?? date, date)
        let timestamp = storedDate.timeIntervalSince1970

        UserDefaults.standard.set(timestamp, forKey: Self.trialStartKey)
        if ICloudCapability.hasKeyValueStoreEntitlement {
            NSUbiquitousKeyValueStore.default.set(timestamp, forKey: Self.trialStartKey)
            NSUbiquitousKeyValueStore.default.synchronize()
        }
    }
}

/// Only populated from observations that have passed StoreKit verification.
/// Absence is not a refund. Refund tombstones prevent late callbacks from
/// resurrecting an older transaction from the same original order.
struct InstallationPurchaseRecord: Codable, Equatable {
    struct Order: Codable, Hashable {
        let originalID: String
        let environment: String
    }
    var orders: Set<Order> = []
    var revokedOrders: Set<Order> = []
    var hasAccess: Bool { !orders.subtracting(revokedOrders).isEmpty }

    mutating func merge(_ snapshot: LifetimePurchaseSnapshot) {
        for observation in snapshot.revocations {
            revokedOrders.insert(.init(originalID: observation.originalTransactionID,
                                       environment: observation.environment))
        }
        for observation in snapshot.purchases where !observation.isRevoked {
            guard !observation.originalTransactionID.isEmpty,
                  ["Production", "Sandbox", "Xcode"].contains(observation.environment) else { continue }
            orders.insert(.init(originalID: observation.originalTransactionID,
                                environment: observation.environment))
        }
        orders.subtract(revokedOrders)
    }

    mutating func merge(_ other: Self) {
        orders.formUnion(other.orders)
        revokedOrders.formUnion(other.revokedOrders)
        orders.subtract(revokedOrders)
    }

    func scoped(to environment: String) -> Self {
        .init(orders: orders.filter { $0.environment == environment },
              revokedOrders: revokedOrders.filter { $0.environment == environment })
    }
}

/// Installation UUID is kept in non-backed-up app storage, not in defaults or
/// iCloud. The grant itself lives only in the app's device-only Keychain. A fresh
/// installation cannot find a previous installation's grant by guessing "true".
final class InstallationPurchaseStore {
    struct SecureStorage {
        var read: (String) throws -> Data?
        var write: (String, Data) throws -> Void
        var delete: (String) throws -> Void
    }
    enum StorageError: Error { case invalidRecord, keychain(OSStatus) }
    private struct Envelope: Codable {
        var version = 1
        let installationID: String
        let scope: String
        let bundleID: String
        let productID: String
        let record: InstallationPurchaseRecord
    }
    private let marker: URL
    private let installationID: String
    let scope: String
    private let storage: SecureStorage
    private var account: String { scope + ":" + installationID }

    private static let supportedScopes = ["Production", "Sandbox", "Xcode"]

    static func markerURL(for scope: String, in directory: URL) -> URL {
        // Keep the existing "installation-id" filename for Production installs
        // so upgrades preserve offline access, while isolating Sandbox/Xcode
        // markers so a non-Production invalidation never clears Production.
        if scope == "Production" {
            return directory.appendingPathComponent("installation-id")
        }
        return directory.appendingPathComponent("installation-id-\(scope.lowercased())")
    }

    init(directory: URL, scope: String, storage: SecureStorage, createIfMissing: Bool = true) throws {
        self.scope = scope
        self.storage = storage
        marker = Self.markerURL(for: scope, in: directory)
        if let existing = try Self.existingInstallationID(at: marker) {
            installationID = existing
        } else {
            guard createIfMissing else { throw StorageError.invalidRecord }
            // Corruption never grants access, but must not prevent a fresh,
            // verified restoration from persisting a new installation grant.
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            installationID = UUID().uuidString.lowercased()
            try Data(installationID.utf8).write(to: marker, options: .atomic)
        }
        if createIfMissing {
            var excludedDirectory = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try excludedDirectory.setResourceValues(values)
        }
    }

    private static func existingInstallationID(at marker: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: marker.path),
              let value = String(data: try Data(contentsOf: marker), encoding: .utf8),
              UUID(uuidString: value) != nil else { return nil }
        return value
    }

    static func hasRecoverableInstallation(in directory: URL? = nil) -> Bool {
        guard let directory = directory ?? (try? liveDirectory()) else { return false }
        return supportedScopes.contains { scope in
            (try? existingInstallationID(at: markerURL(for: scope, in: directory))) != nil
        }
    }

    var isMarkerMissing: Bool {
        !FileManager.default.fileExists(atPath: marker.path)
    }

    func load() throws -> InstallationPurchaseRecord {
        guard let data = try storage.read(account) else { return .init() }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version == 1, envelope.installationID == installationID,
              envelope.scope == scope,
              envelope.bundleID == AppIdentity.namespace,
              envelope.productID == AppIdentity.lifetimeProductID,
              envelope.record.orders.allSatisfy({ !$0.originalID.isEmpty && $0.environment == scope }),
              envelope.record.revokedOrders.allSatisfy({ !$0.originalID.isEmpty && $0.environment == scope }) else {
            throw StorageError.invalidRecord
        }
        return envelope.record
    }

    func save(_ record: InstallationPurchaseRecord) throws {
        if FileManager.default.fileExists(atPath: marker.path) {
            guard try Data(contentsOf: marker) == Data(installationID.utf8) else {
                throw StorageError.invalidRecord
            }
        }
        let scoped = record.scoped(to: scope)
        let envelope = Envelope(installationID: installationID, scope: scope,
                                bundleID: AppIdentity.namespace,
                                productID: AppIdentity.lifetimeProductID, record: scoped)
        try storage.write(account, JSONEncoder().encode(envelope))
        // Recreate an invalidated marker only AFTER the refund/new grant was
        // safely persisted. Never make a stale Keychain grant reachable first.
        if !FileManager.default.fileExists(atPath: marker.path) {
            try Data(installationID.utf8).write(to: marker, options: .atomic)
        }
    }

    func invalidate() {
        // If a refund cannot be persisted, remove both possible routes back to
        // the stale grant. Failure in one store must not skip the other.
        try? storage.delete(account)
        try? FileManager.default.removeItem(at: marker)
    }

    private static func liveDirectory() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: false)
            .appendingPathComponent("PurchaseUnlock-v1", isDirectory: true)
    }

    private static var defaultIsDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    static func live(environment: String?, createIfMissing: Bool) throws -> InstallationPurchaseStore? {
        try openStore(directory: liveDirectory(), storage: keychain(),
                      receiptURL: Bundle.main.appStoreReceiptURL,
                      environment: environment, createIfMissing: createIfMissing)
    }

    /// Opens the scoped Keychain cache for this installation.
    ///
    /// When an explicit StoreKit-verified environment or on-disk receipt
    /// identifies the scope, that scope is used directly. When neither exists
    /// during a read-only Release launch (for example, StoreKit 2 installs on
    /// iOS 18+ or after switching Apple Accounts), falls back to reading an
    /// existing non-empty cache for `cachedRecoveryScope` so an already
    /// verified installation keeps access offline without calling
    /// `AppTransaction.shared`.
    static func openStore(
        directory: URL,
        storage: SecureStorage,
        receiptURL: URL?,
        environment: String?,
        createIfMissing: Bool,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) throws -> InstallationPurchaseStore? {
        if let scope = environment ?? receiptEnvironment(at: receiptURL, isDebugBuild: isDebugBuild) {
            guard ["Production", "Sandbox", "Xcode"].contains(scope) else { return nil }
            return try .init(directory: directory, scope: scope, storage: storage,
                             createIfMissing: createIfMissing)
        }
        guard !createIfMissing,
              let fallbackScope = cachedRecoveryScope(at: receiptURL, isDebugBuild: isDebugBuild),
              (try? existingInstallationID(at: markerURL(for: fallbackScope, in: directory))) != nil
        else { return nil }
        let store = try InstallationPurchaseStore(
            directory: directory, scope: fallbackScope, storage: storage, createIfMissing: false
        )
        let record = try store.load()
        guard !record.orders.isEmpty || !record.revokedOrders.isEmpty else { return nil }
        return store
    }

    /// Safe fallback scope for recovering an already persisted Release
    /// installation cache when no receipt file exists on disk.
    ///
    /// A Sandbox or Xcode transaction can never write into `"Production"`, and
    /// `"Sandbox"` is selected here only when a non-Debug receipt URL itself
    /// ends in `"sandboxReceipt"` (TestFlight).
    static func cachedRecoveryScope(
        at url: URL?,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) -> String? {
        if let receiptScope = receiptEnvironment(at: url, isDebugBuild: isDebugBuild) {
            return receiptScope
        }
        guard !isDebugBuild else { return nil }
        if url?.lastPathComponent == "sandboxReceipt" {
            return "Sandbox"
        }
        return "Production"
    }

    // A present receipt preserves immediate, offline access to an existing
    // installation's cache. Its absence does not identify a store environment.
    static func receiptEnvironment(
        at url: URL?,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) -> String? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        if url.lastPathComponent == "sandboxReceipt" {
            if isDebugBuild, url.deletingLastPathComponent().lastPathComponent == "StoreKit" {
                return nil
            }
            return "Sandbox"
        }
        guard url.lastPathComponent == "receipt" else { return nil }
        #if os(macOS)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        if data.range(of: Data("ProductionSandbox".utf8)) != nil ||
            data.range(of: Data("ProductionVPPSandbox".utf8)) != nil { return "Sandbox" }
        #endif
        return isDebugBuild ? nil : "Production"
    }

    static func keychain(service: String = AppIdentity.installationUnlockKeychainService) -> SecureStorage {
        func query(_ account: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword,
             kSecAttrService as String: service,
             kSecAttrAccount as String: account,
             kSecAttrSynchronizable as String: false,
             kSecUseDataProtectionKeychain as String: true]
        }
        return SecureStorage(read: { account in
            var request = query(account)
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var value: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &value)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = value as? Data else {
                throw StorageError.keychain(status)
            }
            return data
        }, write: { account, data in
            let attributes: [String: Any] = [kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                let item = query(account).merging(attributes) { _, new in new }
                let added = SecItemAdd(item as CFDictionary, nil)
                guard added == errSecSuccess else { throw StorageError.keychain(added) }
            } else if status != errSecSuccess { throw StorageError.keychain(status) }
        }, delete: { account in
            let status = SecItemDelete(query(account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw StorageError.keychain(status)
            }
        })
    }
}
