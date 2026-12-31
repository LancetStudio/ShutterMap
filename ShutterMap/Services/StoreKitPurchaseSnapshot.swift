import Foundation
#if SHUTTERMAP_APPSTORE
import OSLog
import StoreKit
#endif

/// This boundary is populated only after StoreKit has verified the transaction.
/// An empty account snapshot is deliberately not a refund observation.
struct LifetimePurchaseObservation: Sendable {
    let transactionID: String
    let originalTransactionID: String
    let environment: String
    let isRevoked: Bool

    var key: String { environment + ":" + transactionID }

    init(transactionID: String, originalTransactionID: String,
         environment: String, isRevoked: Bool) {
        self.transactionID = transactionID
        self.originalTransactionID = originalTransactionID
        self.environment = environment
        self.isRevoked = isRevoked
    }

    #if SHUTTERMAP_APPSTORE
    @MainActor
    init?(verified transaction: Transaction) {
        guard transaction.appBundleID == PurchaseManager.expectedBundleID,
              transaction.productID == PurchaseManager.lifetimeProductID,
              transaction.productType == .nonConsumable else { return nil }
        self.init(transactionID: String(transaction.id),
                  originalTransactionID: String(transaction.originalID),
                  environment: transaction.environment.rawValue,
                  isRevoked: transaction.revocationDate != nil)
    }
    #endif
}

struct LifetimePurchaseSnapshot: Sendable {
    var purchases: [LifetimePurchaseObservation] = []
    var revocations: [LifetimePurchaseObservation] = []
    // Restore feedback only. Unverified transactions never enter the ownership record.
    var hasUnverifiedLifetimeTransaction = false

    /// Both StoreKit APIs supply independently verified, current-account evidence.
    /// The latest non-consumable can restore ownership when currentEntitlements
    /// temporarily omits it. Never infer a purchase from an empty response.
    init(current: [LifetimePurchaseObservation], latest: LifetimePurchaseObservation?) {
        let observations = current + (latest.map { [$0] } ?? [])
        revocations = observations.filter(\.isRevoked)
        var seen = Set<String>()
        purchases = observations.filter { observation in
            guard !observation.isRevoked,
                  !revocations.contains(where: {
                      $0.environment == observation.environment
                          && ($0.transactionID == observation.transactionID
                              || $0.originalTransactionID == observation.originalTransactionID)
                  }) else { return false }
            return seen.insert(observation.key).inserted
        }
    }

    init(purchases: [LifetimePurchaseObservation] = [],
         revocations: [LifetimePurchaseObservation] = []) {
        self.purchases = purchases
        self.revocations = revocations
    }

    @MainActor
    static func current() async -> Self {
        #if SHUTTERMAP_APPSTORE
        var current: [LifetimePurchaseObservation] = []
        var hasUnverifiedLifetimeTransaction = false
        for await result in Transaction.currentEntitlements {
            if case .unverified(let transaction, let error) = result {
                if transaction.productID == PurchaseManager.lifetimeProductID {
                    hasUnverifiedLifetimeTransaction = true
                }
                logUnverifiedPurchase(error)
            }
            guard case .verified(let transaction) = result,
                  let observation = LifetimePurchaseObservation(
                    verified: transaction
                  ) else { continue }
            current.append(observation)
        }
        var latest: LifetimePurchaseObservation?
        if let result = await Transaction.latest(for: PurchaseManager.lifetimeProductID) {
            switch result {
            case .verified(let transaction):
                latest = LifetimePurchaseObservation(
                    verified: transaction
                )
            case .unverified(_, let error):
                hasUnverifiedLifetimeTransaction = true
                logUnverifiedPurchase(error)
            }
        }
        var snapshot = Self(current: current, latest: latest)
        snapshot.hasUnverifiedLifetimeTransaction = hasUnverifiedLifetimeTransaction
        return snapshot
        #else
        return Self()
        #endif
    }

    #if SHUTTERMAP_APPSTORE
    private static func logUnverifiedPurchase(_ error: VerificationResult<Transaction>.VerificationError) {
        let category: String
        switch error {
        case .revokedCertificate: category = "revoked_certificate"
        case .invalidDeviceVerification: category = "device_verification"
        case .invalidSignature: category = "signature_verification"
        case .invalidCertificateChain: category = "certificate_chain"
        case .invalidEncoding: category = "encoding"
        case .missingRequiredProperties: category = "missing_properties"
        @unknown default: category = "other_verification"
        }
        // Never log the unverified payload, receipt, order ID or account data.
        Logger(subsystem: AppIdentity.namespace, category: "Purchases")
            .notice("Purchase transaction unverified: \(category, privacy: .public)")
    }
    #endif
}

