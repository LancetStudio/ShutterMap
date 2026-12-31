import Combine
import Foundation
#if SHUTTERMAP_APPSTORE
import StoreKit
import StoreKitTest
#endif
@testable import ShutterMap
import XCTest

@MainActor
final class PurchaseAuditRegressionTests: XCTestCase {
    private func order(_ id: String = "paid", original: String? = nil,
                       revoked: Bool = false, environment: String = "Production") -> LifetimePurchaseObservation {
        .init(transactionID: id, originalTransactionID: original ?? id,
              environment: environment, isRevoked: revoked)
    }

    func testTrialKeepsPendingPurchaseNoticeUntilLifetimeApproval() async {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        await manager.startTrial()
        manager.isShowingSettingsWindowOffer = true
        manager.recordPendingPurchase()
        await manager.refreshEntitlements()
        XCTAssertTrue(manager.hasFullAccess)
        XCTAssertEqual(manager.displayedMessage, L10n.text("购买正在等待确认。"))

        manager.receiveVerifiedTransactionForTesting(order())
        XCTAssertEqual(manager.accessState, .lifetime)
        XCTAssertNil(manager.displayedMessage)
        XCTAssertTrue(manager.isShowingSettingsWindowOffer)
        manager.receiveVerifiedTransactionForTesting(order(revoked: true))
        XCTAssertNil(manager.displayedMessage)
    }

    func testLatePendingPurchaseDoesNotReplaceRestoreConfirmation() async {
        let paid = order()
        let manager = PurchaseManager(testing: .init(synchronize: {},
            lifetimeSnapshot: { .init(current: [paid], latest: nil) }))
        await manager.restorePurchases()
        XCTAssertEqual(manager.accessState, .lifetime)
        manager.recordPendingPurchase()
        manager.receiveVerifiedTransactionForTesting(paid)
        XCTAssertEqual(manager.displayedMessage, L10n.text("购买已恢复。"))
    }

    func testFirstLaunchLetsUsersExploreBeforeOfferingPurchaseChoices() {
        func show(_ state: PurchaseAccessState = .locked, ready: Bool = true,
                  resolved: Bool = true, introduced: Bool = true,
                  shown: Bool = false, anotherPrompt: Bool = false) -> Bool {
            InitialPurchaseOfferPolicy.shouldPresent(accessState: state, isReady: ready,
                isAccessResolved: resolved, hasCompletedIntroduction: introduced,
                hasPresentedOffer: shown, isAnotherPromptPresented: anotherPrompt)
        }
        XCTAssertFalse(show(), "Onboarding must not stack an automatic purchase modal immediately after introduction")
        XCTAssertFalse(show(ready: false))
        XCTAssertFalse(show(resolved: false))
        XCTAssertFalse(show(introduced: false))
        XCTAssertFalse(show(shown: true))
        XCTAssertFalse(show(anotherPrompt: true))
        XCTAssertFalse(show(.lifetime))
        XCTAssertFalse(show(.trial(endDate: Date().addingTimeInterval(3600))))
        XCTAssertFalse(show(.trialExpired), "Trial expiry has its own one-time notice")
    }

    func testConcurrentLaunchPreparationResolvesSettingsOwnershipOnceWithoutBlockingItsSheet() async {
        let snapshotGate = PurchaseTestGate<LifetimePurchaseSnapshot>()
        let snapshotStarted = expectation(description: "passive ownership read started")
        let catalogLoaded = expectation(description: "catalog loaded")
        var snapshotReads = 0
        var catalogReads = 0
        let paid = order()
        let manager = PurchaseManager(testing: .init(
            synchronize: { XCTFail("Launch must not request restoration or authentication") },
            lifetimeSnapshot: {
                snapshotReads += 1
                snapshotStarted.fulfill()
                return await snapshotGate.wait()
            },
            products: { ids in
                XCTAssertEqual(ids, [PurchaseManager.lifetimeProductID])
                catalogReads += 1
                XCTAssertEqual(catalogReads, 1)
                catalogLoaded.fulfill()
                return []
            }
        ))
        let mainLaunch = Task { await manager.prepareForLaunch() }
        let settingsLaunch = Task { await manager.prepareForLaunch() }
        await fulfillment(of: [snapshotStarted], timeout: 1)
        XCTAssertFalse(manager.isReady)
        XCTAssertFalse(manager.isLoading, "Passive launch must keep recovery controls available")
        XCTAssertEqual(catalogReads, 0, "Resolve access before starting a catalog lookup")
        manager.isShowingSettingsWindowOffer = true
        XCTAssertTrue(manager.isShowingSettingsWindowOffer,
                      "Settings can present its sheet while the passive read is pending")
        mainLaunch.cancel()
        snapshotGate.open(.init(current: [paid], latest: nil))
        await mainLaunch.value
        await settingsLaunch.value
        await fulfillment(of: [catalogLoaded], timeout: 1)
        XCTAssertEqual(manager.accessState, .lifetime)
        XCTAssertTrue(manager.isReady)
        XCTAssertTrue(manager.isAccessResolved)
        XCTAssertFalse(manager.isLoading)
        XCTAssertEqual(snapshotReads, 1,
                       "A disappearing main window must not cancel or restart settings preparation")
        await manager.prepareForLaunch()
        await manager.prepareForLaunch()
        XCTAssertEqual(snapshotReads, 1, "Reopening settings must reuse completed launch preparation")
        XCTAssertEqual(catalogReads, 1)
    }

    func testPreviouslyUnlockedLaunchDoesNotWaitForPassiveReadOrCatalog() async {
        let snapshotGate = PurchaseTestGate<LifetimePurchaseSnapshot>()
        let catalogGate = PurchaseTestGate<[PurchaseStoreProduct]>()
        let snapshotStarted = expectation(description: "background ownership read started")
        let catalogStarted = expectation(description: "background catalog started")
        let snapshotFinished = expectation(description: "background ownership read finished")
        let catalogFinished = expectation(description: "background catalog finished")
        var snapshotReads = 0
        var catalogReads = 0
        let manager = PurchaseManager(testing: .init(
            synchronize: { XCTFail("Cached access must not request restoration") },
            lifetimeSnapshot: {
                snapshotReads += 1
                snapshotStarted.fulfill()
                let snapshot = await snapshotGate.wait()
                snapshotFinished.fulfill()
                return snapshot
            },
            products: { _ in
                catalogReads += 1
                catalogStarted.fulfill()
                let products = await catalogGate.wait()
                catalogFinished.fulfill()
                return products
            }
        ))
        manager.receiveVerifiedTransactionForTesting(order())
        await manager.prepareForLaunch()
        XCTAssertTrue(manager.isReady)
        XCTAssertTrue(manager.hasFullAccess)
        XCTAssertFalse(manager.isLoading)
        await fulfillment(of: [snapshotStarted, catalogStarted], timeout: 1)
        await manager.prepareForLaunch()
        XCTAssertTrue(manager.hasFullAccess)
        XCTAssertEqual(snapshotReads, 1)
        XCTAssertEqual(catalogReads, 1)
        snapshotGate.open(.init())
        catalogGate.open([])
        await fulfillment(of: [snapshotFinished, catalogFinished], timeout: 1)
        XCTAssertTrue(manager.hasFullAccess, "An empty passive read must preserve the retained unlock")
    }

    func testSettingsOfferOwnsItsSheetAndMainPromptsCannotTakeItOver() {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        manager.isShowingSettingsWindowOffer = true

        XCTAssertTrue(manager.isShowingOffer)
        XCTAssertTrue(manager.isShowingSettingsWindowOffer)
        XCTAssertFalse(manager.isShowingMainWindowOffer)
        manager.presentOffer()
        XCTAssertEqual(manager.offerPresentationTarget, .settingsWindow)
        XCTAssertFalse(InitialPurchaseOfferPolicy.shouldPresent(
            accessState: .locked, isReady: true, isAccessResolved: true,
            hasCompletedIntroduction: true, hasPresentedOffer: false,
            isAnotherPromptPresented: manager.isShowingOffer
        ), "Onboarding must recognize the offer in the settings window")
    }

    func testMovingOfferToSettingsIgnoresLateMainWindowDismissal() {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        manager.isShowingMainWindowOffer = true
        XCTAssertEqual(manager.offerPresentationTarget, .mainWindow)

        manager.isShowingSettingsWindowOffer = true
        XCTAssertFalse(manager.isShowingMainWindowOffer)
        XCTAssertTrue(manager.isShowingSettingsWindowOffer)
        manager.isShowingMainWindowOffer = false
        XCTAssertEqual(manager.offerPresentationTarget, .settingsWindow,
                       "Closing the previous host must not dismiss the current host's sheet")

        manager.isShowingSettingsWindowOffer = false
        XCTAssertFalse(manager.isShowingOffer)
        manager.isShowingMainWindowOffer = true
        manager.isShowingSettingsWindowOffer = false
        XCTAssertEqual(manager.offerPresentationTarget, .mainWindow,
                       "A late settings-window close must not dismiss a new main-window offer")
        manager.isShowingMainWindowOffer = false
        XCTAssertNil(manager.offerPresentationTarget)
    }

    func testMainWindowOfferUsesSelectedOwnerAndSurvivesOtherWindowClosing() {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        let first = UUID(), second = UUID(), third = UUID()
        manager.registerMainWindow(first)
        manager.registerMainWindow(second)
        manager.activateMainWindow(second)
        manager.isShowingMainWindowOffer = true

        XCTAssertFalse(manager.isShowingMainWindowOffer(for: first))
        XCTAssertTrue(manager.isShowingMainWindowOffer(for: second))
        XCTAssertEqual(manager.offerPresentationTarget, .mainWindowOwner(second))
        manager.unregisterMainWindow(first)
        manager.setMainWindowOffer(false, for: first)
        manager.registerMainWindow(third)
        manager.activateMainWindow(third)
        XCTAssertEqual(manager.offerPresentationTarget, .mainWindowOwner(second),
                       "Closing or focusing another window must not dismiss or move an existing offer")
    }

    func testMovingOfferBetweenMainOwnersIgnoresLatePreviousDismissal() {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        let first = UUID(), second = UUID()
        manager.registerMainWindow(first)
        manager.registerMainWindow(second)
        manager.setMainWindowOffer(true, for: first)
        manager.setMainWindowOffer(true, for: second)
        manager.setMainWindowOffer(false, for: first)
        manager.unregisterMainWindow(first)
        XCTAssertFalse(manager.isShowingMainWindowOffer(for: first))
        XCTAssertTrue(manager.isShowingMainWindowOffer(for: second))
        manager.setMainWindowOffer(false, for: second)
        XCTAssertFalse(manager.isShowingOffer)
    }

    func testFeatureGateUsesRequestingSceneRegardlessOfGlobalFocusAndLateDismissal() {
        let manager = PurchaseManager(testing: .init(
            synchronize: { XCTFail("A feature gate must not restore or authenticate") },
            lifetimeSnapshot: { .init() }, products: { _ in [] }
        ))
        let first = UUID(), second = UUID()
        manager.registerMainWindow(first)
        manager.registerMainWindow(second)
        manager.activateMainWindow(second)

        XCTAssertFalse(manager.requireFullAccess(in: .mainWindowOwner(first)))
        XCTAssertEqual(manager.offerPresentationTarget, .mainWindowOwner(first),
                       "A scene's feature gate must not use another scene's last focus")
        XCTAssertTrue(manager.isShowingMainWindowOffer(for: first))
        XCTAssertFalse(manager.isShowingMainWindowOffer(for: second))

        manager.activateMainWindow(first)
        XCTAssertFalse(manager.requireFullAccess(in: .mainWindowOwner(second)))
        manager.setMainWindowOffer(false, for: first)
        manager.unregisterMainWindow(first)
        XCTAssertEqual(manager.offerPresentationTarget, .mainWindowOwner(second),
                       "A late dismissal or closed previous scene must not dismiss the current offer")
        manager.setMainWindowOffer(false, for: second)
        XCTAssertNil(manager.offerPresentationTarget)
        XCTAssertFalse(manager.requireFullAccess(in: .mainWindowOwner(first)))
        XCTAssertNil(manager.offerPresentationTarget,
                     "A disconnected scene's late feature request must not create an unhosted offer")
    }

    func testUnlockedFeatureGateDoesNotCreateAnOfferInAnotherScene() {
        let manager = PurchaseManager(testing: .init(
            synchronize: { XCTFail("An unlocked feature must not authenticate") },
            lifetimeSnapshot: { .init() }, products: { _ in [] }
        ))
        let first = UUID(), second = UUID()
        manager.registerMainWindow(first)
        manager.registerMainWindow(second)
        manager.activateMainWindow(second)
        manager.receiveVerifiedTransactionForTesting(order())
        XCTAssertTrue(manager.requireFullAccess(in: .mainWindowOwner(first)))
        XCTAssertNil(manager.offerPresentationTarget)
    }

    func testClosingOfferOwnerReleasesItAndRejectsItsLatePresentation() {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        let first = UUID(), second = UUID()
        manager.registerMainWindow(first)
        manager.registerMainWindow(second)
        manager.activateMainWindow(first)
        manager.isShowingMainWindowOffer = true
        manager.unregisterMainWindow(first)
        XCTAssertFalse(manager.isMainWindowRegistered(first))
        XCTAssertTrue(manager.isMainWindowRegistered(second))
        XCTAssertNil(manager.offerPresentationTarget)
        manager.setMainWindowOffer(true, for: first)
        XCTAssertNil(manager.offerPresentationTarget,
                     "A closed window cannot leave an offer with no presenter")
        manager.isShowingMainWindowOffer = true
        XCTAssertEqual(manager.offerPresentationTarget, .mainWindowOwner(second))
    }

    func testUnhostedMainRequestIsClaimedByOnlyOneRegisteredWindow() {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        let first = UUID(), second = UUID()
        manager.isShowingMainWindowOffer = true
        manager.registerMainWindow(first)
        manager.registerMainWindow(second)
        XCTAssertTrue(manager.isShowingMainWindowOffer(for: first))
        XCTAssertFalse(manager.isShowingMainWindowOffer(for: second))
    }

    func testSettingsOfferSurvivesAllMainOwnersClosingAndReopensWithoutMain() {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        let first = UUID(), second = UUID()
        manager.registerMainWindow(first)
        manager.registerMainWindow(second)
        manager.setMainWindowOffer(true, for: first)
        manager.isShowingSettingsWindowOffer = true
        manager.setMainWindowOffer(true, for: second)
        manager.unregisterMainWindow(first)
        manager.unregisterMainWindow(second)
        XCTAssertEqual(manager.offerPresentationTarget, .settingsWindow)
        manager.isShowingSettingsWindowOffer = false
        manager.isShowingSettingsWindowOffer = true
        XCTAssertTrue(manager.isShowingSettingsWindowOffer)
        XCTAssertFalse(manager.isShowingMainWindowOffer)
    }

    func testOwnedMainOfferReleasesAfterTrialOrVerifiedRestoration() async {
        let paid = order()
        for restore in [false, true] {
            let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: {
                .init(current: [paid], latest: nil)
            }))
            let owner = UUID()
            manager.registerMainWindow(owner)
            manager.setMainWindowOffer(true, for: owner)
            if restore { await manager.restorePurchases() }
            else { await manager.startTrial() }
            XCTAssertTrue(manager.hasFullAccess)
            XCTAssertNil(manager.offerPresentationTarget)
            XCTAssertFalse(manager.isShowingMainWindowOffer(for: owner))
        }
    }

    func testStartingTrialFromSettingsDismissesItsOffer() async {
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }))
        manager.isShowingSettingsWindowOffer = true
        await manager.startTrial()
        XCTAssertTrue(manager.hasFullAccess)
        XCTAssertNil(manager.offerPresentationTarget)
        XCTAssertFalse(manager.isShowingOffer)
        XCTAssertFalse(manager.isShowingSettingsWindowOffer)
    }

    func testSettingsRestoreDismissesOfferOnlyWhenOwnershipIsVerified() async {
        let paid = order()
        for hasPurchase in [false, true] {
            let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: {
                hasPurchase ? .init(current: [paid], latest: nil) : .init()
            }))
            manager.isShowingSettingsWindowOffer = true
            await manager.restorePurchases()
            XCTAssertEqual(manager.hasFullAccess, hasPurchase)
            XCTAssertEqual(manager.isShowingSettingsWindowOffer, !hasPurchase)
            XCTAssertEqual(manager.isShowingOffer, !hasPurchase)
            XCTAssertFalse(manager.isShowingMainWindowOffer)
        }
    }

    func testFailedSettingsRestoreKeepsItsRecoverySheetAvailable() async {
        let manager = PurchaseManager(testing: .init(
            synchronize: { throw URLError(.notConnectedToInternet) },
            lifetimeSnapshot: { XCTFail("Failed sync must not read ownership"); return .init() }
        ))
        manager.isShowingSettingsWindowOffer = true
        await manager.restorePurchases()
        XCTAssertFalse(manager.isLoading)
        XCTAssertEqual(manager.offerPresentationTarget, .settingsWindow)
        XCTAssertFalse(manager.isShowingMainWindowOffer)
        XCTAssertNotNil(manager.message)
    }

    #if os(macOS)
    func testMacSettingsPurchaseSheetDoesNotDependOnMainWindowHost() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let root = try String(contentsOf: repository.appendingPathComponent(
            "ShutterMap/Views/RootView.swift"
        ), encoding: .utf8)
        let settings = try String(contentsOf: repository.appendingPathComponent(
            "ShutterMap/Views/SettingsView.swift"
        ), encoding: .utf8)
        let app = try String(contentsOf: repository.appendingPathComponent(
            "ShutterMap/App/ShutterMapApp.swift"
        ), encoding: .utf8)
        let settingsStart = try XCTUnwrap(app.range(of: "Window(\"ShutterMap 设置\", id: ShutterMapWindowID.settings)"))
        let settingsEnd = try XCTUnwrap(app.range(of: "\n        .defaultSize", range: settingsStart.upperBound..<app.endIndex))
        let settingsScene = String(app[settingsStart.lowerBound..<settingsEnd.lowerBound])
        XCTAssertTrue(settingsScene.contains(".task { await purchase.prepareForLaunch() }"),
                      "A restored settings-only scene must passively resolve ownership without a main window")
        XCTAssertTrue(root.contains(".sheet(isPresented: mainWindowOffer)"))
        XCTAssertTrue(root.contains("purchase.isShowingMainWindowOffer(for: purchaseOfferOwner)"))
        XCTAssertTrue(root.contains("purchase.setMainWindowOffer($0, for: purchaseOfferOwner)"))
        XCTAssertFalse(root.contains("$purchase.isShowingMainWindowOffer"),
                       "Every iPad scene must bind only to its own purchase presenter")
        XCTAssertFalse(root.contains(".sheet(isPresented: $purchase.isShowingOffer)"),
                       "Global offer visibility must not attach the settings offer to the main window")
        XCTAssertTrue(settings.contains(".sheet(isPresented: $purchase.isShowingSettingsWindowOffer)"))
        XCTAssertTrue(settings.contains("purchase.presentOffer(in: .settingsWindow)"))
        XCTAssertTrue(settings.contains(".accessibilityIdentifier(\"purchase.settings-offer\")"))
        XCTAssertTrue(settings.contains("purchase.isShowingSettingsWindowOffer = false"))
        XCTAssertTrue(root.contains("purchase.unregisterMainWindow(purchaseOfferOwner)"))
        XCTAssertTrue(root.contains("NSWindow.didBecomeKeyNotification"))
        XCTAssertTrue(root.contains("NSWindow.willCloseNotification"))
        XCTAssertTrue(root.contains("purchase.isMainWindowRegistered(purchaseOfferOwner)"))
        XCTAssertTrue(root.contains("guard isPurchaseOfferPresenterAvailable else { return }"))
        XCTAssertTrue(root.contains("purchase.registerMainWindow(purchaseOfferOwner)\n            presentAccessPromptIfNeeded(ready: purchase.isReady)"),
                      "An initial prompt skipped before appearance must retry after the owner registers")
    }
    #endif

    func testChoosingTrialUnlocksWithoutAppleAuthenticationOrPurchase() async {
        let manager = PurchaseManager(testing: .init(
            synchronize: { XCTFail("Trial must not ask for Apple authentication") },
            lifetimeSnapshot: { XCTFail("Starting trial must not require a purchase transaction"); return .init() }
        ))
        await manager.startTrial()
        XCTAssertTrue(manager.hasFullAccess)
        guard case .trial(let end) = manager.accessState else { return XCTFail("Expected trial") }
        await manager.startTrial()
        XCTAssertEqual(manager.accessState, .trial(endDate: end), "Repeated taps must not restart trial")
    }

    func testVerifiedPurchaseImmediatelyUnlocksAndEmptyRefreshDoesNotRelock() async {
        let manager = PurchaseManager(testing: .init(synchronize: { XCTFail("No automatic sync") }, lifetimeSnapshot: { .init() }))
        manager.receiveVerifiedTransactionForTesting(order())
        XCTAssertTrue(manager.hasFullAccess)
        await manager.refreshEntitlements()
        XCTAssertTrue(manager.hasFullAccess)
        XCTAssertEqual(manager.statusLabel, L10n.text("已永久解锁"))
        XCTAssertTrue(manager.requireFullAccess())
    }

    func testRestoreReadsFreshPurchaseAfterExactlyOneSync() async {
        var syncs = 0
        var reads = 0
        let observation = order()
        let manager = PurchaseManager(testing: .init(synchronize: { syncs += 1 }, lifetimeSnapshot: {
            reads += 1
            return syncs == 1 ? .init(current: [], latest: observation) : .init()
        }))
        await manager.refreshEntitlements()
        XCTAssertFalse(manager.hasFullAccess)
        await manager.restorePurchases()
        XCTAssertEqual(syncs, 1)
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(manager.hasFullAccess)
        XCTAssertFalse(manager.isLoading)
        XCTAssertEqual(manager.message, L10n.text("购买已恢复。"))
    }

    func testRestoreDistinguishesUnverifiedHistoryWithoutChangingVerifiedAccess() async {
        var unverified = LifetimePurchaseSnapshot()
        unverified.hasUnverifiedLifetimeTransaction = true
        var snapshot = unverified
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { snapshot }))

        await manager.restorePurchases()
        XCTAssertEqual(manager.message, L10n.text("暂时无法验证购买记录，请稍后再试。"))
        XCTAssertEqual(manager.accessState, .locked)

        snapshot = .init()
        await manager.restorePurchases()
        XCTAssertEqual(manager.message, L10n.text("没有找到可恢复的购买。"))

        snapshot = unverified
        snapshot.purchases = [order()]
        await manager.restorePurchases()
        XCTAssertEqual(manager.message, L10n.text("购买已恢复。"))
        XCTAssertEqual(manager.accessState, .lifetime)

        snapshot = unverified
        await manager.restorePurchases()
        XCTAssertEqual(manager.message, L10n.text("购买已恢复。"))
        XCTAssertEqual(manager.accessState, .lifetime)

        snapshot.revocations = [order(revoked: true)]
        await manager.restorePurchases()
        XCTAssertEqual(manager.message, L10n.text("没有找到可恢复的购买。"))
        XCTAssertFalse(manager.hasFullAccess)
    }

    func testFreshInstallAndTrialDoNotReportRestoredPurchaseWithoutProof() async {
        for trialStart in [Optional<Date>.none, Date().addingTimeInterval(-60)] {
            let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }), trialStartDate: trialStart)
            await manager.restorePurchases()
            XCTAssertNotEqual(manager.accessState, .lifetime)
            XCTAssertEqual(manager.message, L10n.text("没有找到可恢复的购买。"))
        }
    }

    func testRestoreFailureAndCancellationPreservePreviouslyUnlockedAccess() async {
        #if SHUTTERMAP_APPSTORE
        let errors: [Error] = [URLError(.notConnectedToInternet), StoreKitError.userCancelled]
        #else
        let errors: [Error] = [URLError(.notConnectedToInternet), CancellationError()]
        #endif
        for error in errors {
            let manager = PurchaseManager(testing: .init(synchronize: { throw error }, lifetimeSnapshot: { XCTFail("Do not read after sync failure"); return .init() }))
            manager.receiveVerifiedTransactionForTesting(order())
            await manager.restorePurchases()
            XCTAssertTrue(manager.hasFullAccess)
            XCTAssertFalse(manager.isLoading)
            XCTAssertNotEqual(manager.message, L10n.text("购买已恢复。"))
        }
    }

    func testRefundBlocksLatePurchaseButIndependentNewOrderUnlocks() async {
        let stale = order("old-copy", original: "original")
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init(current: [], latest: stale) }), trialStartDate: Date())
        manager.receiveVerifiedTransactionForTesting(stale)
        manager.receiveVerifiedTransactionForTesting(order("refund", original: "original", revoked: true))
        XCTAssertEqual(manager.accessState, .revoked)
        await manager.refreshEntitlements()
        XCTAssertFalse(manager.hasFullAccess)
        manager.receiveVerifiedTransactionForTesting(order("new-order"))
        XCTAssertTrue(manager.hasFullAccess)
    }

    func testLatestRefundWinsOverCurrentAndEnvironmentsAreIndependent() {
        let snapshot = LifetimePurchaseSnapshot(current: [order("old", original: "root"), order("independent")],
                                               latest: order("refund", original: "root", revoked: true))
        XCTAssertEqual(snapshot.purchases.map(\.transactionID), ["independent"])
        var record = InstallationPurchaseRecord()
        record.merge(.init(current: [order("same", revoked: true, environment: "Sandbox")], latest: order("same")))
        XCTAssertTrue(record.hasAccess)
    }

    func testRestoreSyncTimeoutReleasesButtonAndDoesNotReadLateResult() async {
        let gate = PurchaseTestGate<Void>()
        var reads = 0
        let manager = PurchaseManager(testing: .init(synchronize: { await gate.wait() }, lifetimeSnapshot: { reads += 1; return .init() }), recoveryRequestTimeout: 0.03)
        await manager.restorePurchases()
        XCTAssertFalse(manager.isLoading)
        XCTAssertFalse(manager.hasFullAccess)
        XCTAssertEqual(reads, 0)
        gate.open(())
        await Task.yield()
        XCTAssertEqual(reads, 0)
    }

    func testTimedOutSnapshotCannotUndoRefundOrGrantLateAccess() async {
        let gate = PurchaseTestGate<LifetimePurchaseSnapshot>()
        let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { await gate.wait() }), recoveryRequestTimeout: 0.03)
        await manager.refreshEntitlements()
        XCTAssertFalse(manager.hasFullAccess)
        gate.open(.init(current: [order()], latest: nil))
        await Task.yield()
        XCTAssertFalse(manager.hasFullAccess)
    }

    func testRestoreAfterPendingEmptyReadRequestsAnotherSnapshot() async {
        let gate = PurchaseTestGate<LifetimePurchaseSnapshot>()
        let entered = expectation(description: "first read")
        var calls = 0
        let observation = order()
        let manager = PurchaseManager(testing: .init(synchronize: { gate.open(.init()) }, lifetimeSnapshot: {
            calls += 1
            if calls == 1 { entered.fulfill(); return await gate.wait() }
            return .init(current: [observation], latest: nil)
        }))
        let refresh = Task { await manager.refreshEntitlements() }
        await fulfillment(of: [entered], timeout: 1)
        await manager.restorePurchases()
        await refresh.value
        XCTAssertGreaterThanOrEqual(calls, 2)
        XCTAssertTrue(manager.hasFullAccess)
    }

    func testConcurrentRestoreOnlySynchronizesOnce() async {
        let gate = PurchaseTestGate<Void>()
        let entered = expectation(description: "sync started")
        var calls = 0
        let observation = order()
        let manager = PurchaseManager(testing: .init(synchronize: { calls += 1; entered.fulfill(); await gate.wait() }, lifetimeSnapshot: { .init(current: [observation], latest: nil) }))
        let first = Task { await manager.restorePurchases() }
        await fulfillment(of: [entered], timeout: 1)
        await manager.restorePurchases()
        gate.open(())
        await first.value
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(manager.hasFullAccess)
    }
}

@MainActor
private final class PurchaseTestGate<Value: Sendable> {
    private var value: Value?
    private var continuations: [CheckedContinuation<Value, Never>] = []
    func wait() async -> Value {
        if let value { return value }
        return await withCheckedContinuation { continuations.append($0) }
    }
    func open(_ value: Value) {
        self.value = value
        let pending = continuations
        continuations = []
        pending.forEach { $0.resume(returning: value) }
    }
}

#if DEBUG && SHUTTERMAP_APPSTORE
/// Uses Xcode's local StoreKit session only; never charges or contacts a customer account.
final class PurchaseStoreKitBoundaryTests: XCTestCase {
    @MainActor
    func testActualPurchasePersistsUnlockAndActualRefundSurvivesRestart() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_STOREKIT_NATIVE"] == "1")
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ShutterMap", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let keychain = InstallationPurchaseStore.keychain(service: AppIdentity.namespace + ".native-test." + UUID().uuidString)
        let store = try InstallationPurchaseStore(directory: directory, scope: "Xcode", storage: keychain)
        defer {
            session.clearTransactions(); session.resetToDefaultState()
            store.invalidate()
            try? FileManager.default.removeItem(at: directory)
        }
        var purchaseEnvironment: String?
        let manager = PurchaseManager(testing: .live, openUnlockStore: { environment, create in
            guard let environment else { return nil }
            XCTAssertTrue(create)
            purchaseEnvironment = environment
            return environment == store.scope ? store : nil
        })
        XCTAssertFalse(manager.hasFullAccess)
        XCTAssertNil(purchaseEnvironment)
        manager.isShowingSettingsWindowOffer = true
        await manager.purchaseLifetime()
        XCTAssertEqual(purchaseEnvironment, "Xcode")
        XCTAssertTrue(manager.hasFullAccess, manager.message ?? "No purchase message")
        XCTAssertNil(manager.offerPresentationTarget,
                     "A successful StoreKit purchase must dismiss the settings-window offer")
        XCTAssertFalse(manager.isShowingOffer)
        let restarted = PurchaseManager(testing: .init(synchronize: { XCTFail("Restart is offline") }, lifetimeSnapshot: { .init() }), unlockStore: store)
        XCTAssertTrue(restarted.hasFullAccess, "Actual verified purchase must persist through Keychain")
        await restarted.refreshEntitlements()
        XCTAssertTrue(restarted.hasFullAccess)
        let all = session.allTransactions()
        let transaction = try XCTUnwrap(all.first)
        try session.refundTransaction(identifier: UInt(transaction.identifier))
        var refund = await LifetimePurchaseSnapshot.current()
        for _ in 0..<30 where refund.revocations.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
            refund = await LifetimePurchaseSnapshot.current()
        }
        let revoked = try XCTUnwrap(refund.revocations.first)
        restarted.receiveVerifiedTransactionForTesting(revoked)
        XCTAssertFalse(restarted.hasFullAccess)
        let afterRefund = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }), unlockStore: store)
        XCTAssertEqual(afterRefund.accessState, .revoked)

        // Exercise Apple's actual local StoreKit repurchase, rather than
        // assuming a synthetic same-originalID transaction is a new order.
        let repurchase = PurchaseManager(testing: .live, unlockStore: store)
        await repurchase.purchaseLifetime()
        XCTAssertTrue(repurchase.hasFullAccess, repurchase.message ?? "Repurchase stayed locked")
        let snapshotStartedAt = ProcessInfo.processInfo.systemUptime
        var repurchasedSnapshot = await LifetimePurchaseSnapshot.current()
        var snapshotPolls = 0
        func recordRepurchaseSnapshot(_ stage: String) {
            let diagnostic: [String: Any] = [
                "stage": stage,
                "elapsedSeconds": ProcessInfo.processInfo.systemUptime - snapshotStartedAt,
                "polls": snapshotPolls,
                "purchases": repurchasedSnapshot.purchases.map {
                    ["transactionID": $0.transactionID, "originalTransactionID": $0.originalTransactionID]
                },
                "revocations": repurchasedSnapshot.revocations.map {
                    ["transactionID": $0.transactionID, "originalTransactionID": $0.originalTransactionID]
                },
                "sessionTransactionIDs": session.allTransactions().map { String($0.identifier) }
            ]
            if let data = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.sortedKeys]) {
                print("STOREKIT_REPURCHASE_SNAPSHOT " + String(decoding: data, as: UTF8.self))
            }
        }
        recordRepurchaseSnapshot("immediate")
        // Product.purchase supplies verified ownership before the local
        // current/latest transaction caches necessarily expose the new order.
        for _ in 0..<50 where repurchasedSnapshot.purchases.isEmpty {
            let remaining = 5 - (ProcessInfo.processInfo.systemUptime - snapshotStartedAt)
            guard remaining > 0 else { break }
            try await Task.sleep(for: .seconds(min(0.1, remaining)))
            guard ProcessInfo.processInfo.systemUptime - snapshotStartedAt < 5 else { break }
            repurchasedSnapshot = await LifetimePurchaseSnapshot.current()
            snapshotPolls += 1
        }
        recordRepurchaseSnapshot("final")
        let second = try XCTUnwrap(repurchasedSnapshot.purchases.first)
        XCTAssertNotEqual(second.originalTransactionID, revoked.originalTransactionID,
                          "Record the local StoreKit identity contract; production requires separate evidence")
        let offlineAfterRepurchase = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }), unlockStore: store)
        XCTAssertEqual(offlineAfterRepurchase.accessState, .lifetime)
        offlineAfterRepurchase.receiveVerifiedTransactionForTesting(revoked)
        XCTAssertEqual(offlineAfterRepurchase.accessState, .lifetime,
                       "A late refund from the old order must not revoke the new purchase")
    }

    @MainActor
    func testNativeNonConsumableLatestProofAndRefund() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHUTTERMAP_STOREKIT_NATIVE"] == "1",
                          "Requires the isolated, debug-entitled local StoreKit test runner")
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ShutterMap", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let empty = await LifetimePurchaseSnapshot.current()
        XCTAssertTrue(empty.purchases.isEmpty)
        let transaction = try await session.buyProduct(identifier: PurchaseManager.lifetimeProductID)
        var latestResult = await Transaction.latest(for: PurchaseManager.lifetimeProductID)
        for _ in 0..<50 where latestResult == nil {
            try await Task.sleep(for: .milliseconds(100))
            latestResult = await Transaction.latest(for: PurchaseManager.lifetimeProductID)
        }
        let result = try XCTUnwrap(latestResult)
        let verified = try result.payloadValue
        print("STOREKIT_VERIFIED_CONTEXT appBundleID=\(verified.appBundleID) expectedBundleID=\(PurchaseManager.expectedBundleID) productID=\(verified.productID) environment=\(String(describing: verified.environment))")
        let order = try XCTUnwrap(LifetimePurchaseObservation(verified: verified))
        XCTAssertEqual(order.transactionID, String(transaction.id))
        XCTAssertFalse(order.isRevoked)
        // Exercise the omission that caused the bug using a real StoreKit test proof.
        let recovered = LifetimePurchaseSnapshot(current: [], latest: order)
        let manager = PurchaseManager(testing: .init(
            synchronize: {}, lifetimeSnapshot: { recovered }
        ))
        await manager.refreshEntitlements()
        XCTAssertTrue(manager.hasFullAccess)
        let live = await LifetimePurchaseSnapshot.current()
        XCTAssertEqual(live.purchases.map(\.transactionID), [order.transactionID])
        try session.refundTransaction(identifier: UInt(transaction.id))
        var refunded = await LifetimePurchaseSnapshot.current()
        for _ in 0..<20 where refunded.revocations.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
            refunded = await LifetimePurchaseSnapshot.current()
        }
        XCTAssertTrue(refunded.purchases.isEmpty)
        XCTAssertTrue(refunded.revocations.contains { $0.transactionID == order.transactionID })
    }
}
#endif

extension PurchaseAuditRegressionTests {
    func testProductionTrialAnchorReadingDistinguishesMissingAndMalformedValues() throws {
        let suite = "TrialAnchorAudit-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        XCTAssertNil(TrialStartAnchorPolicy.earliestDate(in: [nil, nil]))
        for malformed in [0, -1, Double.nan, Double.infinity, -Double.infinity,
                          true, "not-a-date", "1700000000"] as [Any] {
            defaults.set(malformed, forKey: "trial")
            let date = TrialStartAnchorPolicy.earliestDate(in: [defaults.object(forKey: "trial"), nil])
            XCTAssertNotNil(date, "Present invalid markers cannot become an unused trial")
            XCTAssertEqual(PurchaseAccessPolicy.state(hasLifetimePurchase: false,
                trialPurchaseDate: date, now: now), .trialExpired)
            XCTAssertEqual(PurchaseAccessPolicy.state(hasLifetimePurchase: true,
                trialPurchaseDate: date, now: now), .lifetime)
        }
        let old = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 20 * 86400)
        defaults.set(old.timeIntervalSince1970, forKey: "trial")
        XCTAssertEqual(TrialStartAnchorPolicy.earliestDate(in: [defaults.object(forKey: "trial"), now.timeIntervalSince1970]), old)
        XCTAssertEqual(TrialStartAnchorPolicy.earliestDate(in: [nil, old.timeIntervalSince1970]), old,
                       "A surviving iCloud marker prevents a fresh local installation resetting the trial")
    }

    func testInvalidTrialDatesNeverGrantAccessOrRestartTrial() async {
        let now = Date()
        for date in [now.addingTimeInterval(60), now.addingTimeInterval(365 * 86400),
                     Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: -.infinity),
                     Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: 0)] {
            XCTAssertEqual(PurchaseAccessPolicy.state(hasLifetimePurchase: false,
                trialPurchaseDate: date, now: now), .trialExpired)
            let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }), trialStartDate: date)
            await manager.refreshEntitlements()
            await manager.startTrial()
            XCTAssertFalse(manager.hasFullAccess)
            XCTAssertEqual(manager.accessState, .trialExpired)
        }
    }

    func testInvalidTrialMarkerCannotBlockVerifiedPurchaseOrRestore() async {
        for date in [Date().addingTimeInterval(365 * 86400), Date(timeIntervalSince1970: .nan)] {
            let paid = LifetimePurchaseObservation(transactionID: "fresh-paid", originalTransactionID: "fresh-paid",
                environment: "Production", isRevoked: false)
            let manager = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: {
                .init(current: [paid], latest: nil)
            }), trialStartDate: date)
            await manager.restorePurchases()
            XCTAssertEqual(manager.accessState, .lifetime)
            XCTAssertTrue(manager.hasFullAccess)
            XCTAssertFalse(manager.isLoading)
            XCTAssertEqual(manager.message, L10n.text("购买已恢复。"))
            XCTAssertEqual(PurchaseAccessPolicy.state(hasLifetimePurchase: false, trialPurchaseDate: date,
                hasRevokedPurchase: true), .revoked)
        }
    }
}


extension PurchaseAuditRegressionTests {
    func testStorefrontChangeReplacesPendingCatalogWithoutLosingRetainedUnlock() async {
        for oldRequestFails in [false, true] {
            let events = AsyncStream<Void>.makeStream()
            defer { events.continuation.finish() }
            let oldGate = PurchaseTestGate<Bool>()
            let newGate = PurchaseTestGate<Void>()
            let oldStarted = expectation(description: "old storefront lookup")
            let newStarted = expectation(description: "new storefront lookup")
            let newFinished = expectation(description: "new storefront settled")
            var reads = 0
            let manager = PurchaseManager(testing: .init(
                synchronize: { XCTFail("Storefront changes must never authenticate") },
                lifetimeSnapshot: { .init() },
                products: { _ in
                    reads += 1
                    if reads == 1 {
                        oldStarted.fulfill()
                        if await oldGate.wait() { throw URLError(.notConnectedToInternet) }
                    } else {
                        XCTAssertEqual(reads, 2, "One replacement lookup must serve all callers")
                        newStarted.fulfill()
                        await newGate.wait()
                    }
                    return []
                },
                storefrontUpdates: { events.stream }
            ))
            manager.receiveVerifiedTransactionForTesting(order())
            await manager.prepareForLaunch()
            XCTAssertTrue(manager.isReady)
            XCTAssertTrue(manager.hasFullAccess)
            await fulfillment(of: [oldStarted], timeout: 1)
            let observation = manager.$isLoadingProducts.sink { loading in
                if !loading, reads == 2 { newFinished.fulfill() }
            }
            defer { observation.cancel() }
            events.continuation.yield(())
            await fulfillment(of: [newStarted], timeout: 1)
            oldGate.open(oldRequestFails)
            await Task.yield()
            XCTAssertTrue(manager.isLoadingProducts, "An old completion cannot stop the current spinner")
            XCTAssertNil(manager.productLoadMessage, "An old region's error cannot replace the current result")
            XCTAssertTrue(manager.hasFullAccess)
            newGate.open(())
            await fulfillment(of: [newFinished], timeout: 1)
            XCTAssertFalse(manager.isLoadingProducts)
            XCTAssertNil(manager.productLoadMessage)
            XCTAssertTrue(manager.hasFullAccess, "A country change does not revoke a verified purchase")
            XCTAssertEqual(reads, 2)
        }
    }

    func testEveryOfferAndForegroundRefreshesCatalogWithoutRestoringPurchases() async {
        let initialLoaded = expectation(description: "initial catalog")
        let reopenedLoaded = expectation(description: "reopened catalog")
        let foregroundLoaded = expectation(description: "foreground catalog")
        var reads = 0
        var completedReads = 0
        let manager = PurchaseManager(testing: .init(
            synchronize: { XCTFail("Browsing a price must never restore or authenticate") },
            lifetimeSnapshot: { .init() },
            products: { _ in reads += 1; return [] }
        ))
        let observation = manager.$isLoadingProducts.sink { loading in
            guard !loading, reads > completedReads else { return }
            completedReads = reads
            switch reads {
            case 1: initialLoaded.fulfill()
            case 2: reopenedLoaded.fulfill()
            case 3: foregroundLoaded.fulfill()
            default: XCTFail("Unexpected duplicate catalog lookup")
            }
        }
        defer { observation.cancel() }
        manager.presentOffer(in: .settingsWindow)
        await fulfillment(of: [initialLoaded], timeout: 1)
        XCTAssertEqual(reads, 1)
        manager.isShowingSettingsWindowOffer = false
        manager.presentOffer(in: .settingsWindow)
        await fulfillment(of: [reopenedLoaded], timeout: 1)
        XCTAssertEqual(reads, 2)
        manager.setApplicationActive(false)
        XCTAssertEqual(reads, 2)
        manager.setApplicationActive(true)
        await fulfillment(of: [foregroundLoaded], timeout: 1)
        XCTAssertEqual(reads, 3)
        XCTAssertFalse(manager.isLoadingProducts)
        XCTAssertFalse(manager.isLoading)
    }

    func testPurchaseWaitsForCurrentCatalogWhenStorefrontChangesDuringLookup() async {
        let events = AsyncStream<Void>.makeStream()
        defer { events.continuation.finish() }
        let firstGate = PurchaseTestGate<Void>()
        let secondGate = PurchaseTestGate<Void>()
        let firstStarted = expectation(description: "purchase catalog started")
        let secondStarted = expectation(description: "replacement catalog started")
        var reads = 0
        let manager = PurchaseManager(testing: .init(
            synchronize: { XCTFail("Purchase lookup must not restore") },
            lifetimeSnapshot: { .init() },
            products: { _ in
                reads += 1
                if reads == 1 { firstStarted.fulfill(); await firstGate.wait() }
                else {
                    XCTAssertEqual(reads, 2)
                    secondStarted.fulfill(); await secondGate.wait()
                }
                return []
            }, storefrontUpdates: { events.stream }
        ))
        let purchase = Task { await manager.purchaseLifetime() }
        await fulfillment(of: [firstStarted], timeout: 1)
        events.continuation.yield(())
        // A purchase can own a lookup before launch or a sheet exists. The
        // waiting purchase must itself start the replacement in this case.
        await fulfillment(of: [secondStarted], timeout: 1)
        firstGate.open(())
        await Task.yield()
        XCTAssertTrue(manager.isLoading)
        XCTAssertNil(manager.message)
        secondGate.open(())
        await purchase.value
        XCTAssertEqual(reads, 2)
        XCTAssertFalse(manager.isLoading)
        XCTAssertFalse(manager.isLoadingProducts)
        XCTAssertEqual(manager.message, L10n.text("该购买项目暂不可用，请稍后重试。"))
    }
}
