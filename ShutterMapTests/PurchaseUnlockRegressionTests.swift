import Foundation
@testable import ShutterMap
import XCTest

/// Installation-local Keychain retention replaces the old custom-server gate.
@MainActor
final class PurchaseUnlockRegressionTests: XCTestCase {
    private var root: URL!
    private var data: [String: Data] = [:]
    private var failReads = false
    private var failWrites = false
    private var failDeletes = false

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func secureStorage() -> InstallationPurchaseStore.SecureStorage {
        .init(
            read: { [self] account in
                if failReads { throw InstallationPurchaseStore.StorageError.keychain(errSecInteractionNotAllowed) }
                return data[account]
            },
            write: { [self] account, value in
                if failWrites { throw CocoaError(.fileWriteNoPermission) }
                data[account] = value
            },
            delete: { [self] account in
                if failDeletes { throw CocoaError(.fileWriteNoPermission) }
                data.removeValue(forKey: account)
            }
        )
    }

    private func store(scope: String = "Production", directory: URL? = nil,
                       createIfMissing: Bool = true) throws -> InstallationPurchaseStore {
        try .init(directory: directory ?? root, scope: scope,
                  storage: secureStorage(), createIfMissing: createIfMissing)
    }
    private func order(_ id: String = "paid", revoked: Bool = false, environment: String = "Production") -> LifetimePurchaseObservation {
        .init(transactionID: id, originalTransactionID: id, environment: environment,
              isRevoked: revoked)
    }
    private func manager(_ store: InstallationPurchaseStore) -> PurchaseManager {
        .init(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }), unlockStore: store)
    }

    func testNewInstallationSkipsSignedEnvironmentOnLaunchAndForeground() async {
        var snapshotReads = 0
        var environmentReads = 0
        let secondRead = expectation(description: "foreground checks lifetime transactions")
        let client = PurchaseStoreClient(synchronize: { XCTFail("No restore requested") }, lifetimeSnapshot: {
            snapshotReads += 1
            if snapshotReads == 2 { secondRead.fulfill() }
            return .init()
        }, products: { _ in [] }, verifiedAppEnvironment: {
            environmentReads += 1
            return nil
        })
        let fresh = PurchaseManager(testing: client, hasRecoverableInstallation: { [self] in
            InstallationPurchaseStore.hasRecoverableInstallation(in: root)
        })
        await fresh.prepareForLaunch()
        fresh.setApplicationActive(true)
        await fulfillment(of: [secondRead], timeout: 2)
        await fresh.refreshEntitlements()
        XCTAssertEqual(environmentReads, 0)
        XCTAssertFalse(fresh.hasFullAccess)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testVerifiedPurchaseAndRefundSkipSignedAppEnvironment() async throws {
        for revoked in [false, true] {
            var environmentReads = 0
            let observation = order(revoked: revoked, environment: "Sandbox")
            let client = PurchaseStoreClient(synchronize: {}, lifetimeSnapshot: {
                await Task.yield()
                return .init(current: [observation], latest: nil)
            }, verifiedAppEnvironment: {
                environmentReads += 1
                return "Production"
            })
            let current = PurchaseManager(testing: client, openUnlockStore: { [self] scope, create in
                guard let scope else { return nil }
                return try store(scope: scope, createIfMissing: create)
            }, hasRecoverableInstallation: { true })
            await current.refreshEntitlements()
            XCTAssertEqual(environmentReads, 0)
            XCTAssertEqual(current.accessState, revoked ? .revoked : .lifetime)
        }
    }

    func testOpeningCacheForRecoveryNeverCreatesOrRepairsInstallationMarker() throws {
        XCTAssertFalse(InstallationPurchaseStore.hasRecoverableInstallation(in: root))
        XCTAssertThrowsError(try store(createIfMissing: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("installation-id")
        let invalid = Data("invalid-id".utf8)
        try invalid.write(to: marker)
        XCTAssertFalse(InstallationPurchaseStore.hasRecoverableInstallation(in: root))
        XCTAssertThrowsError(try store(createIfMissing: false))
        XCTAssertEqual(try Data(contentsOf: marker), invalid)
        _ = try store()
        XCTAssertTrue(InstallationPurchaseStore.hasRecoverableInstallation(in: root))
    }

    func testTimedOutSnapshotWithoutMarkerDoesNotStartEnvironmentLookup() async {
        var environmentReads = 0
        let client = PurchaseStoreClient(synchronize: {}, lifetimeSnapshot: {
            try? await Task.sleep(for: .seconds(5))
            return .init()
        }, verifiedAppEnvironment: { environmentReads += 1; return "Sandbox" })
        let current = PurchaseManager(testing: client, recoveryRequestTimeout: 0.03)
        await current.refreshEntitlements()
        XCTAssertTrue(current.isAccessResolved)
        XCTAssertEqual(environmentReads, 0)
    }

    func testTimedOutSnapshotRecoversExistingSandboxPurchaseWithinLaunchPass() async throws {
        manager(try store(scope: "Sandbox")).receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        var environmentReads = 0
        let client = PurchaseStoreClient(synchronize: {}, lifetimeSnapshot: {
            try? await Task.sleep(for: .seconds(5))
            return .init()
        }, products: { _ in [] }, verifiedAppEnvironment: {
            environmentReads += 1
            return "Sandbox"
        })
        let current = PurchaseManager(testing: client, openUnlockStore: { [self] scope, create in
            guard let scope else { return nil }
            XCTAssertFalse(create)
            return try store(scope: scope, createIfMissing: create)
        }, hasRecoverableInstallation: { [self] in InstallationPurchaseStore.hasRecoverableInstallation(in: root) },
        recoveryRequestTimeout: 0.5)
        await current.prepareForLaunch()
        XCTAssertTrue(current.isReady)
        XCTAssertTrue(current.hasFullAccess)
        XCTAssertEqual(environmentReads, 1)
    }

    func testProductAndAppEnvironmentShareOneDeadline() async throws {
        manager(try store(scope: "Sandbox")).receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        var environmentReads = 0
        let client = PurchaseStoreClient(synchronize: {}, lifetimeSnapshot: {
            try? await Task.sleep(for: .milliseconds(350))
            return .init()
        }, verifiedAppEnvironment: {
            environmentReads += 1
            try? await Task.sleep(for: .milliseconds(800))
            return "Sandbox"
        })
        let current = PurchaseManager(testing: client, openUnlockStore: { [self] scope, create in
            guard let scope else { return nil }
            return try store(scope: scope, createIfMissing: create)
        }, hasRecoverableInstallation: { true }, recoveryRequestTimeout: 1)
        await current.refreshEntitlements()
        XCTAssertEqual(environmentReads, 1)
        XCTAssertFalse(current.hasFullAccess)
    }

    func testVerifiedRefundArrivingDuringCacheLookupWinsOverOldGrant() async throws {
        manager(try store(scope: "Sandbox")).receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        let refund = order(revoked: true, environment: "Sandbox")
        let (stream, sender) = AsyncStream<LifetimePurchaseSnapshot>.makeStream()
        defer { sender.finish() }
        let client = PurchaseStoreClient(synchronize: {}, lifetimeSnapshot: {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() ?? .init()
        }, verifiedAppEnvironment: {
            sender.yield(.init(current: [refund], latest: nil))
            return "Production"
        })
        let current = PurchaseManager(testing: client, openUnlockStore: { [self] scope, create in
            guard let scope else { return nil }
            return try store(scope: scope, createIfMissing: create)
        }, hasRecoverableInstallation: { true }, recoveryRequestTimeout: 0.5)
        await current.refreshEntitlements()
        XCTAssertEqual(current.accessState, .revoked)
        XCTAssertEqual(manager(try store(scope: "Sandbox")).accessState, .revoked)
    }

    func testActivatedInstallationSurvivesRestartEmptyAccountAndOffline() async throws {
        let first = manager(try store())
        first.receiveVerifiedTransactionForTesting(order())
        XCTAssertTrue(first.hasFullAccess)
        let restart = manager(try store())
        XCTAssertTrue(restart.hasFullAccess, "Unlock is loaded before any StoreKit/network read")
        await restart.refreshEntitlements()
        XCTAssertTrue(restart.hasFullAccess, "An empty new account is not a refund")
    }

    func testReinstallRequiresNewProofEvenIfKeychainSurvives() throws {
        manager(try store()).receiveVerifiedTransactionForTesting(order())
        XCTAssertFalse(data.isEmpty)
        try FileManager.default.removeItem(at: root)
        let fresh = manager(try store())
        XCTAssertFalse(fresh.hasFullAccess)
        fresh.receiveVerifiedTransactionForTesting(order())
        XCTAssertTrue(manager(try store()).hasFullAccess)
    }

    func testRetainedSandboxGrantCannotUnlockProduction() throws {
        manager(try store(scope: "Sandbox")).receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        XCTAssertTrue(manager(try store(scope: "Sandbox")).hasFullAccess)
        XCTAssertFalse(manager(try store(scope: "Production")).hasFullAccess)
        let fresh = manager(try store(scope: "Production"))
        fresh.receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        XCTAssertTrue(fresh.hasFullAccess, "Fresh verified ownership never needs another receipt gate")
        XCTAssertFalse(manager(try store(scope: "Production")).hasFullAccess, "Sandbox proof cannot create a production cache")
    }

    func testFirstSandboxPurchaseBeforeReceiptPersistsForOfflineRestartAndRefund() async throws {
        let receipt = root.appendingPathComponent("sandboxReceipt")
        let openStore: (String?, Bool) throws -> InstallationPurchaseStore? = { [self] signedEnvironment, create in
            guard let scope = signedEnvironment ?? InstallationPurchaseStore.receiptEnvironment(at: receipt)
            else { return nil }
            return try store(scope: scope, createIfMissing: create)
        }
        let offline = PurchaseStoreClient(synchronize: { XCTFail("No restore requested") },
                                         lifetimeSnapshot: { .init() })
        let first = PurchaseManager(testing: offline, openUnlockStore: openStore)
        XCTAssertFalse(first.hasFullAccess)
        XCTAssertNil(InstallationPurchaseStore.receiptEnvironment(at: receipt))
        first.receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        XCTAssertTrue(try store(scope: "Sandbox").load().hasAccess)
        XCTAssertFalse(try store(scope: "Production").load().hasAccess)
        XCTAssertFalse(try store(scope: "Xcode").load().hasAccess)

        try Data().write(to: receipt)
        let restart = PurchaseManager(testing: offline, openUnlockStore: openStore)
        XCTAssertTrue(restart.hasFullAccess)
        await restart.refreshEntitlements()
        XCTAssertTrue(restart.hasFullAccess)

        try FileManager.default.removeItem(at: receipt)
        let refund = PurchaseManager(testing: offline, openUnlockStore: openStore)
        refund.receiveVerifiedTransactionForTesting(order(revoked: true, environment: "Sandbox"))
        let afterRefund = manager(try store(scope: "Sandbox"))
        afterRefund.receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        XCTAssertEqual(afterRefund.accessState, .revoked)
    }

    func testMissingReceiptUsesOnlyVerifiedAppEnvironmentForCachedAccess() async throws {
        manager(try store(scope: "Sandbox")).receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        let debugStoreKitDirectory = root.appendingPathComponent("StoreKit", isDirectory: true)
        try FileManager.default.createDirectory(at: debugStoreKitDirectory, withIntermediateDirectories: true)
        let ambiguousReceipt = debugStoreKitDirectory.appendingPathComponent("sandboxReceipt")
        try Data().write(to: ambiguousReceipt)
        XCTAssertNil(InstallationPurchaseStore.receiptEnvironment(at: ambiguousReceipt))
        let environments: [String?] = [nil, "Production", "Xcode", "Sandbox"]
        for environment in environments {
            var calls: [String] = []
            let offline = PurchaseStoreClient(synchronize: { XCTFail("No restore requested") },
                                             lifetimeSnapshot: { calls.append("snapshot"); return .init() },
                                             verifiedAppEnvironment: { calls.append("environment"); return environment })
            let restart = PurchaseManager(testing: offline, openUnlockStore: { [self] scope, create in
                guard let scope else { return nil }
                XCTAssertFalse(create)
                return try store(scope: scope, createIfMissing: create)
            }, hasRecoverableInstallation: { [self] in InstallationPurchaseStore.hasRecoverableInstallation(in: root) })
            XCTAssertFalse(restart.hasFullAccess)
            await restart.refreshEntitlements()
            XCTAssertEqual(restart.hasFullAccess, environment == "Sandbox")
            XCTAssertEqual(calls, ["snapshot", "environment"])
        }
    }

    func testFailedSandboxStoreOpenDuringRefundPreservesProductionCache() async throws {
        let production = try store(scope: "Production")
        manager(production).receiveVerifiedTransactionForTesting(order())
        let productionData = data
        var canOpenSandbox = false
        let session = PurchaseManager(testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }),
                                      unlockStore: production, openUnlockStore: { [self] scope, create in
            guard scope == "Sandbox", canOpenSandbox else { throw CocoaError(.fileReadNoPermission) }
            return try store(scope: "Sandbox", createIfMissing: create)
        })
        failWrites = true
        session.receiveVerifiedTransactionForTesting(order(revoked: true, environment: "Sandbox"))
        XCTAssertEqual(session.accessState, .revoked)
        await session.refreshEntitlements()
        XCTAssertEqual(session.accessState, .revoked)
        XCTAssertEqual(data, productionData)
        XCTAssertTrue(manager(try store(scope: "Production")).hasFullAccess)

        failWrites = false
        canOpenSandbox = true
        await session.refreshEntitlements()
        XCTAssertEqual(manager(try store(scope: "Sandbox")).accessState, .revoked)
        XCTAssertTrue(manager(try store(scope: "Production")).hasFullAccess)
    }

    func testRefundPersistsAcrossRestartAndBlocksLateOrder() throws {
        let first = manager(try store())
        first.receiveVerifiedTransactionForTesting(order())
        first.receiveVerifiedTransactionForTesting(order(revoked: true))
        let restart = manager(try store())
        restart.receiveVerifiedTransactionForTesting(order())
        XCTAssertEqual(restart.accessState, .revoked)
        restart.receiveVerifiedTransactionForTesting(order("new-independent-order"))
        XCTAssertTrue(manager(try store()).hasFullAccess)
    }

    func testRefundWriteAndKeychainDeleteFailureInvalidatesOldInstallationMarker() throws {
        let first = manager(try store())
        first.receiveVerifiedTransactionForTesting(order())
        failWrites = true
        failDeletes = true
        first.receiveVerifiedTransactionForTesting(order(revoked: true))
        XCTAssertFalse(first.hasFullAccess)
        XCTAssertFalse(manager(try store()).hasFullAccess, "Old secure grant is unreachable without its installation marker")
    }

    func testStorageFailureDoesNotDenyCurrentVerifiedPurchaseOrPretendPersistence() throws {
        failWrites = true
        let first = manager(try store())
        first.receiveVerifiedTransactionForTesting(order())
        XCTAssertTrue(first.hasFullAccess)
        XCTAssertFalse(manager(try store()).hasFullAccess)
        failWrites = false
        first.receiveVerifiedTransactionForTesting(order())
        XCTAssertTrue(manager(try store()).hasFullAccess)
    }

    func testCorruptCacheNeverUnlocksAndFreshVerifiedPurchaseRepairsIt() throws {
        manager(try store()).receiveVerifiedTransactionForTesting(order())
        for key in data.keys { data[key] = Data("true".utf8) }
        let repair = manager(try store())
        XCTAssertFalse(repair.hasFullAccess)
        repair.receiveVerifiedTransactionForTesting(order())
        XCTAssertTrue(manager(try store()).hasFullAccess)
    }

    func testCopiedCacheDoesNotMatchNewInstallationIdentity() throws {
        manager(try store()).receiveVerifiedTransactionForTesting(order())
        let oldData = try XCTUnwrap(data.values.first)
        let directory = root.appendingPathComponent("new-install")
        let copied = try InstallationPurchaseStore(directory: directory, scope: "Production", storage: .init(
            read: { _ in oldData }, write: { _, _ in }, delete: { _ in }
        ))
        XCTAssertThrowsError(try copied.load())
        XCTAssertFalse(manager(copied).hasFullAccess)
    }

    func testMarkerIsExcludedFromBackupAndDoesNotContainPurchase() throws {
        manager(try store()).receiveVerifiedTransactionForTesting(order())
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let marker = try String(contentsOf: root.appendingPathComponent("installation-id"), encoding: .utf8)
        XCTAssertNotNil(UUID(uuidString: marker))
        XCTAssertFalse(marker.contains("paid"))
    }

    func testCorruptMarkerAllowsFreshRestorationToPersist() throws {
        manager(try store()).receiveVerifiedTransactionForTesting(order())
        try Data("broken-marker".utf8).write(to: root.appendingPathComponent("installation-id"))
        let repaired = manager(try store())
        XCTAssertFalse(repaired.hasFullAccess)
        repaired.receiveVerifiedTransactionForTesting(order())
        XCTAssertTrue(manager(try store()).hasFullAccess)
    }

    func testRefundStorageRecoveryCanPersistIndependentRepurchaseWithoutRestart() throws {
        let current = manager(try store())
        current.receiveVerifiedTransactionForTesting(order())
        failWrites = true
        failDeletes = true
        current.receiveVerifiedTransactionForTesting(order(revoked: true))
        XCTAssertFalse(current.hasFullAccess)
        failWrites = false
        failDeletes = false
        current.receiveVerifiedTransactionForTesting(order("new-independent-order"))
        XCTAssertTrue(manager(try store()).hasFullAccess)
        let saved = try store().load()
        XCTAssertTrue(saved.revokedOrders.contains(.init(originalID: "paid", environment: "Production")))
    }

    func testReleaseProductionUnlockSurvivesMissingReceiptAndAccountSwitchWithoutAppTransaction() async throws {
        let missingReceipt = root.appendingPathComponent("StoreKit/receipt")
        let openReleaseStore: (String?, Bool) throws -> InstallationPurchaseStore? = { [self] scope, create in
            try InstallationPurchaseStore.openStore(
                directory: root,
                storage: secureStorage(),
                receiptURL: missingReceipt,
                environment: scope,
                createIfMissing: create,
                isDebugBuild: false
            )
        }
        let accountA = PurchaseManager(
            testing: .init(synchronize: { XCTFail("No restore requested") },
                           lifetimeSnapshot: { [self] in .init(current: [order()], latest: nil) }),
            openUnlockStore: openReleaseStore,
            hasRecoverableInstallation: { [self] in
                InstallationPurchaseStore.hasRecoverableInstallation(in: root)
            }
        )
        await accountA.refreshEntitlements()
        XCTAssertEqual(accountA.accessState, .lifetime)
        XCTAssertTrue(InstallationPurchaseStore.hasRecoverableInstallation(in: root))

        var environmentReads = 0
        let accountBClient = PurchaseStoreClient(
            synchronize: { XCTFail("Account switch must never request interactive sync") },
            lifetimeSnapshot: { .init() },
            products: { _ in [] },
            verifiedAppEnvironment: {
                environmentReads += 1
                return nil
            }
        )
        let restartedUnderAccountB = PurchaseManager(
            testing: accountBClient,
            openUnlockStore: openReleaseStore,
            hasRecoverableInstallation: { [self] in
                InstallationPurchaseStore.hasRecoverableInstallation(in: root)
            }
        )
        XCTAssertTrue(restartedUnderAccountB.hasFullAccess,
                      "Release Production unlock must recover synchronously even without an on-disk receipt")
        XCTAssertEqual(restartedUnderAccountB.accessState, .lifetime)
        XCTAssertTrue(restartedUnderAccountB.isAccessResolved)
        await restartedUnderAccountB.prepareForLaunch()
        await restartedUnderAccountB.refreshEntitlements()
        XCTAssertTrue(restartedUnderAccountB.hasFullAccess)
        XCTAssertEqual(restartedUnderAccountB.accessState, .lifetime)
        XCTAssertEqual(environmentReads, 0,
                       "Recovered Release Production cache must skip AppTransaction.shared")

        // Deleting and reinstalling removes the installation marker even if Keychain survives.
        try FileManager.default.removeItem(at: root)
        let reinstalled = PurchaseManager(
            testing: accountBClient,
            openUnlockStore: openReleaseStore,
            hasRecoverableInstallation: { [self] in
                InstallationPurchaseStore.hasRecoverableInstallation(in: root)
            }
        )
        XCTAssertFalse(reinstalled.hasFullAccess)
        await reinstalled.refreshEntitlements()
        XCTAssertEqual(reinstalled.accessState, .locked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testReleaseProductionFallbackDoesNotLeakSandboxGrantAndPreservesRefundTombstone() async throws {
        let missingProductionReceipt = root.appendingPathComponent("StoreKit/receipt")
        let openReleaseProduction: (String?, Bool) throws -> InstallationPurchaseStore? = { [self] scope, create in
            try InstallationPurchaseStore.openStore(
                directory: root,
                storage: secureStorage(),
                receiptURL: missingProductionReceipt,
                environment: scope,
                createIfMissing: create,
                isDebugBuild: false
            )
        }
        // A TestFlight Sandbox grant on the same installation must never unlock Release Production.
        manager(try store(scope: "Sandbox")).receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        XCTAssertNil(try openReleaseProduction(nil, false))
        let productionOnSandboxOnly = PurchaseManager(
            testing: .init(synchronize: { XCTFail("No restore requested") }, lifetimeSnapshot: { .init() }),
            openUnlockStore: openReleaseProduction,
            hasRecoverableInstallation: { [self] in
                InstallationPurchaseStore.hasRecoverableInstallation(in: root)
            }
        )
        XCTAssertFalse(productionOnSandboxOnly.hasFullAccess)

        // A refunded Production order must remain revoked across missing receipt and account switch.
        let prodSession = manager(try store(scope: "Production"))
        prodSession.receiveVerifiedTransactionForTesting(order(environment: "Production"))
        prodSession.receiveVerifiedTransactionForTesting(order(revoked: true, environment: "Production"))
        var environmentReads = 0
        let refundedRestart = PurchaseManager(
            testing: .init(
                synchronize: { XCTFail("No restore requested") },
                lifetimeSnapshot: { .init() },
                verifiedAppEnvironment: { environmentReads += 1; return nil }
            ),
            openUnlockStore: openReleaseProduction,
            hasRecoverableInstallation: { [self] in
                InstallationPurchaseStore.hasRecoverableInstallation(in: root)
            }
        )
        XCTAssertEqual(refundedRestart.accessState, .revoked)
        XCTAssertFalse(refundedRestart.hasFullAccess)
        await refundedRestart.refreshEntitlements()
        XCTAssertEqual(refundedRestart.accessState, .revoked)
        XCTAssertEqual(environmentReads, 0)
    }

    func testReleaseTestFlightMissingSandboxReceiptRecoversSandboxWithoutUnlockingAppStore() async throws {
        let missingSandboxReceipt = root.appendingPathComponent("StoreKit/sandboxReceipt")
        let missingProductionReceipt = root.appendingPathComponent("StoreKit/receipt")
        let openReleaseTestFlight: (String?, Bool) throws -> InstallationPurchaseStore? = { [self] scope, create in
            try InstallationPurchaseStore.openStore(
                directory: root,
                storage: secureStorage(),
                receiptURL: missingSandboxReceipt,
                environment: scope,
                createIfMissing: create,
                isDebugBuild: false
            )
        }
        manager(try store(scope: "Sandbox")).receiveVerifiedTransactionForTesting(order(environment: "Sandbox"))
        var environmentReads = 0
        let testFlightRestart = PurchaseManager(
            testing: .init(
                synchronize: { XCTFail("No restore requested") },
                lifetimeSnapshot: { .init() },
                verifiedAppEnvironment: { environmentReads += 1; return nil }
            ),
            openUnlockStore: openReleaseTestFlight,
            hasRecoverableInstallation: { [self] in
                InstallationPurchaseStore.hasRecoverableInstallation(in: root)
            }
        )
        XCTAssertTrue(testFlightRestart.hasFullAccess)
        await testFlightRestart.refreshEntitlements()
        XCTAssertTrue(testFlightRestart.hasFullAccess)
        XCTAssertEqual(environmentReads, 0)

        XCTAssertNil(try InstallationPurchaseStore.openStore(
            directory: root,
            storage: secureStorage(),
            receiptURL: missingProductionReceipt,
            environment: nil,
            createIfMissing: false,
            isDebugBuild: false
        ))
    }

    func testDeferredKeychainAvailabilityRecoversDuringRefreshWithoutAppTransaction() async throws {
        let missingReceipt = root.appendingPathComponent("StoreKit/receipt")
        let openReleaseStore: (String?, Bool) throws -> InstallationPurchaseStore? = { [self] scope, create in
            try InstallationPurchaseStore.openStore(
                directory: root,
                storage: secureStorage(),
                receiptURL: missingReceipt,
                environment: scope,
                createIfMissing: create,
                isDebugBuild: false
            )
        }
        manager(try store(scope: "Production")).receiveVerifiedTransactionForTesting(order())
        // Simulate pre-first-unlock Keychain unavailability at process launch.
        failReads = true
        var environmentReads = 0
        let relaunched = PurchaseManager(
            testing: .init(
                synchronize: { XCTFail("No restore requested") },
                lifetimeSnapshot: { .init() },
                verifiedAppEnvironment: { environmentReads += 1; return nil }
            ),
            openUnlockStore: openReleaseStore,
            hasRecoverableInstallation: { [self] in
                InstallationPurchaseStore.hasRecoverableInstallation(in: root)
            }
        )
        XCTAssertFalse(relaunched.hasFullAccess)

        // Once the device is unlocked, passive refresh recovers Keychain without AppTransaction.shared.
        failReads = false
        await relaunched.refreshEntitlements()
        XCTAssertTrue(relaunched.hasFullAccess)
        XCTAssertEqual(relaunched.accessState, .lifetime)
        XCTAssertEqual(environmentReads, 0)
    }

    func testDebugBuildStillRequiresVerifiedEnvironmentWhenReceiptIsMissing() throws {
        let missingReceipt = root.appendingPathComponent("StoreKit/receipt")
        manager(try store(scope: "Production")).receiveVerifiedTransactionForTesting(order())
        XCTAssertNil(InstallationPurchaseStore.cachedRecoveryScope(at: missingReceipt, isDebugBuild: true))
        XCTAssertNil(try InstallationPurchaseStore.openStore(
            directory: root,
            storage: secureStorage(),
            receiptURL: missingReceipt,
            environment: nil,
            createIfMissing: false,
            isDebugBuild: true
        ))
    }

    func testRealKeychainRoundTripWithoutCustomerAccount() throws {
        let service = AppIdentity.namespace + ".tests." + UUID().uuidString
        let keychain = InstallationPurchaseStore.keychain(service: service)
        let account = UUID().uuidString
        defer { try? keychain.delete(account) }
        do {
            try keychain.write(account, Data("secure-test".utf8))
        } catch InstallationPurchaseStore.StorageError.keychain(errSecMissingEntitlement)
            where !PurchaseManager.isAppStoreChannel {
            throw XCTSkip(
                "Real Data Protection Keychain requires a signed host entitlement (unavailable in unsigned open-source CI builds)."
            )
        }
        XCTAssertEqual(try keychain.read(account), Data("secure-test".utf8))
        try keychain.write(account, Data("updated-test".utf8))
        XCTAssertEqual(try keychain.read(account), Data("updated-test".utf8))
        try keychain.delete(account)
        XCTAssertNil(try keychain.read(account))
    }

    func testTransientKeychainReadFailureDoesNotOverwriteExistingOrderOrTombstone() async throws {
        let production = try store(scope: "Production")
        let initial = manager(production)
        initial.receiveVerifiedTransactionForTesting(order("order-a"))
        initial.receiveVerifiedTransactionForTesting(order("refunded-old", revoked: true))
        let persistedBeforeReadOutage = try production.load()
        XCTAssertTrue(persistedBeforeReadOutage.orders.contains(.init(originalID: "order-a", environment: "Production")))
        XCTAssertTrue(persistedBeforeReadOutage.revokedOrders.contains(.init(originalID: "refunded-old", environment: "Production")))

        // Simulate transient Keychain read failure while writes would succeed:
        // receiving verified order B must NOT overwrite Keychain with partial state.
        failReads = true
        failWrites = false
        let relaunched = manager(try store(scope: "Production"))
        relaunched.receiveVerifiedTransactionForTesting(order("order-b"))
        XCTAssertTrue(relaunched.hasFullAccess)

        failReads = false
        let afterOutage = try store(scope: "Production").load()
        XCTAssertTrue(afterOutage.orders.contains(.init(originalID: "order-a", environment: "Production")),
                      "Transient read failure must never erase existing order A from Keychain")
        XCTAssertTrue(afterOutage.revokedOrders.contains(.init(originalID: "refunded-old", environment: "Production")),
                      "Transient read failure must never erase existing revocation tombstones from Keychain")

        // Once reads recover, the next refresh merges and persists both A and B.
        await relaunched.refreshEntitlements()
        let merged = try store(scope: "Production").load()
        XCTAssertTrue(merged.orders.contains(.init(originalID: "order-a", environment: "Production")))
        XCTAssertTrue(merged.orders.contains(.init(originalID: "order-b", environment: "Production")))
        XCTAssertTrue(merged.revokedOrders.contains(.init(originalID: "refunded-old", environment: "Production")))
    }

    func testSandboxRefundWriteFailureDoesNotInvalidateProductionInstallationMarker() throws {
        let productionStore = try store(scope: "Production")
        manager(productionStore).receiveVerifiedTransactionForTesting(order("prod-order", environment: "Production"))
        let sandboxStore = try store(scope: "Sandbox")
        manager(sandboxStore).receiveVerifiedTransactionForTesting(order("sandbox-order", environment: "Sandbox"))

        let sandboxSession = PurchaseManager(
            testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }),
            unlockStore: sandboxStore,
            openUnlockStore: { [self] scope, create in
                guard let scope else { return nil }
                return try store(scope: scope, createIfMissing: create)
            }
        )
        failWrites = true
        failDeletes = true
        sandboxSession.receiveVerifiedTransactionForTesting(
            order("sandbox-order", revoked: true, environment: "Sandbox")
        )
        XCTAssertEqual(sandboxSession.accessState, .revoked)

        // Sandbox invalidation removes only the Sandbox marker; Production's
        // installation marker and offline unlock remain completely intact.
        failWrites = false
        failDeletes = false
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: InstallationPurchaseStore.markerURL(for: "Sandbox", in: root).path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: InstallationPurchaseStore.markerURL(for: "Production", in: root).path
        ))
        XCTAssertTrue(manager(try store(scope: "Production", createIfMissing: false)).hasFullAccess)
        XCTAssertThrowsError(try store(scope: "Sandbox", createIfMissing: false))
    }

    func testExternalTrialChangeBeforeStoreKitResolutionDoesNotPrematurelyDenyAccess() {
        let now = Date()
        var remoteTrialStart: Date? = nil
        var reconciledCalls: [Bool] = []

        let session = PurchaseManager(
            testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }),
            trialStartDate: nil,
            externalTrialStartDateProvider: { remoteTrialStart },
            onReconcileEntitledServices: { reconciledCalls.append($0) }
        )
        XCTAssertFalse(session.isAccessResolved)
        XCTAssertEqual(session.accessState, .locked)

        // 1. Empty KVS notification while StoreKit is unresolved must not deny access.
        session.handleExternalTrialChangeForTesting(now: now)
        XCTAssertTrue(reconciledCalls.isEmpty)
        XCTAssertFalse(session.isAccessResolved)

        // 2. Expired remote trial arriving while StoreKit is still unresolved updates
        // accessState to .trialExpired without prematurely discarding buffered
        // background location events before StoreKit checks lifetime ownership.
        remoteTrialStart = now.addingTimeInterval(-PurchaseAccessPolicy.trialDuration - 60)
        session.handleExternalTrialChangeForTesting(now: now)
        XCTAssertEqual(session.accessState, .trialExpired)
        XCTAssertTrue(reconciledCalls.isEmpty)
        XCTAssertFalse(session.isAccessResolved)

        // 3. An active remote trial arriving on a fresh install enables full access
        // immediately, and an earlier expired remote anchor subsequently suspends it.
        var activeTrialAnchor: Date? = nil
        var activeReconciledCalls: [Bool] = []
        let activeSession = PurchaseManager(
            testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }),
            trialStartDate: nil,
            externalTrialStartDateProvider: { activeTrialAnchor },
            onReconcileEntitledServices: { activeReconciledCalls.append($0) }
        )
        XCTAssertEqual(activeSession.accessState, .locked)

        activeTrialAnchor = now.addingTimeInterval(-60)
        activeSession.handleExternalTrialChangeForTesting(now: now)
        XCTAssertTrue(activeSession.hasFullAccess)
        XCTAssertEqual(activeReconciledCalls, [true])

        activeTrialAnchor = now.addingTimeInterval(-PurchaseAccessPolicy.trialDuration - 60)
        activeSession.handleExternalTrialChangeForTesting(now: now)
        XCTAssertEqual(activeSession.accessState, .trialExpired)
        XCTAssertEqual(activeReconciledCalls, [true, false])
    }

    func testStartTrialRecomputesCachedRemoteTrialBeforeGrantingNewTrial() async {
        let expiredRemoteStart = Date().addingTimeInterval(-PurchaseAccessPolicy.trialDuration - 3_600)
        var remoteTrialStart: Date? = nil
        var reconciledCalls: [Bool] = []

        let session = PurchaseManager(
            testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }),
            trialStartDate: nil,
            externalTrialStartDateProvider: { remoteTrialStart },
            onReconcileEntitledServices: { reconciledCalls.append($0) }
        )
        XCTAssertEqual(session.accessState, .locked)

        // Cached remote trial anchor arrives before user taps Start Trial.
        remoteTrialStart = expiredRemoteStart
        await session.startTrial()
        XCTAssertEqual(session.accessState, .trialExpired)
        XCTAssertFalse(session.hasFullAccess)
        XCTAssertTrue(reconciledCalls.isEmpty, "Unresolved StoreKit access must not be denied prematurely")
    }

    func testEarlierRemoteTrialAnchorIsLatchedLocallySoLaterOverwriteCannotReactivateExpiredTrial() {
        // SM-05: Local trial started yesterday; remote KVS delivers 20-day-old start -> expired.
        // Subsequent KVS overwrite with a newer date must NOT reactivate the expired trial.
        let now = Date()
        let yesterday = now.addingTimeInterval(-86_400)
        let twentyDaysAgo = now.addingTimeInterval(-20 * 86_400)
        var remoteAnchor: Date? = twentyDaysAgo

        let session = PurchaseManager(
            testing: .init(synchronize: {}, lifetimeSnapshot: { .init() }),
            trialStartDate: yesterday,
            externalTrialStartDateProvider: { remoteAnchor }
        )
        session.handleExternalTrialChangeForTesting(now: now)
        XCTAssertEqual(session.accessState, .trialExpired)
        XCTAssertFalse(session.hasFullAccess)

        // Another device overwrites KVS with a newer trial start date:
        remoteAnchor = now.addingTimeInterval(-3_600)
        session.handleExternalTrialChangeForTesting(now: now)
        XCTAssertEqual(session.accessState, .trialExpired, "Expired trial must never reactivate after later KVS overwrite")
        XCTAssertFalse(session.hasFullAccess)
    }

    func testRepeatedRefundDuringStorageWriteFailureDoesNotInvalidateOtherValidOrder() throws {
        // SM-06: Disk already holds valid Order A and revoked Order B. A repeated refund
        // notification for B during a Keychain write failure must NOT wipe Order A's unlock.
        let prod = try store(scope: "Production")
        let initial = manager(prod)
        initial.receiveVerifiedTransactionForTesting(order("order-valid-A", environment: "Production"))
        initial.receiveVerifiedTransactionForTesting(order("order-refunded-B", revoked: true, environment: "Production"))
        let saved = try prod.load()
        XCTAssertTrue(saved.orders.contains(.init(originalID: "order-valid-A", environment: "Production")))
        XCTAssertTrue(saved.revokedOrders.contains(.init(originalID: "order-refunded-B", environment: "Production")))

        // Now Keychain writes fail, and StoreKit re-delivers the already-persisted refund for B:
        failWrites = true
        let relaunched = manager(try store(scope: "Production"))
        relaunched.receiveVerifiedTransactionForTesting(order("order-refunded-B", revoked: true, environment: "Production"))
        failWrites = false

        // Installation marker and Order A in Keychain MUST remain intact!
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: InstallationPurchaseStore.markerURL(for: "Production", in: root).path
        ))
        let reloaded = try store(scope: "Production").load()
        XCTAssertTrue(reloaded.hasAccess)
        XCTAssertTrue(reloaded.orders.contains(.init(originalID: "order-valid-A", environment: "Production")))
    }
}
