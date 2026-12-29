import Foundation
import CoreFoundation

enum PurchaseAccessState: Equatable {
    case locked
    case trial(endDate: Date)
    case trialExpired
    case revoked
    case lifetime

    var hasFullAccess: Bool {
        switch self {
        case .trial(let endDate):
            Date() < endDate
        case .lifetime:
            true
        case .locked, .trialExpired, .revoked:
            false
        }
    }

    func hasFullAccess(at date: Date) -> Bool {
        switch self {
        case .trial(let endDate):
            date < endDate
        case .lifetime:
            true
        case .locked, .trialExpired, .revoked:
            false
        }
    }
}

/// Missing markers mean no known trial. A present but malformed marker must
/// remain expired; filtering it to nil would offer a new trial in production.
enum TrialStartAnchorPolicy {
    static func earliestDate(in storedValues: [Any?]) -> Date? {
        let present = storedValues.compactMap { $0 }
        guard !present.isEmpty else { return nil }
        var timestamps: [TimeInterval] = []
        for value in present {
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else {
                return Date(timeIntervalSince1970: 0)
            }
            let timestamp = number.doubleValue
            guard timestamp.isFinite, timestamp > 0 else {
                return Date(timeIntervalSince1970: 0)
            }
            timestamps.append(timestamp)
        }
        return timestamps.min().map(Date.init(timeIntervalSince1970:))
    }
}

enum PurchaseAccessPolicy {
    static let trialDuration: TimeInterval = 14 * 24 * 60 * 60

    static func state(
        hasLifetimePurchase: Bool,
        trialPurchaseDate: Date?,
        now: Date = Date(),
        hasRevokedPurchase: Bool = false
    ) -> PurchaseAccessState {
        if hasLifetimePurchase {
            return .lifetime
        }

        // A confirmed refund must not silently fall back to an unused trial.
        // An independently verified new purchase above still grants access.
        if hasRevokedPurchase { return .revoked }

        guard let trialPurchaseDate else {
            return .locked
        }

        // A malformed or future local trial marker is not purchase evidence.
        // Keep it expired (rather than locked) so Start Trial cannot reset it.
        // Verified purchases and refunds have already been resolved above.
        guard trialPurchaseDate.timeIntervalSince1970.isFinite,
              trialPurchaseDate.timeIntervalSince1970 > 0,
              trialPurchaseDate <= now else { return .trialExpired }
        let endDate = trialPurchaseDate.addingTimeInterval(trialDuration)
        return now < endDate ? .trial(endDate: endDate) : .trialExpired
    }
}

enum TrialExpirationNoticePolicy {
    static func shouldPresent(
        accessState: PurchaseAccessState,
        isAccessResolved: Bool,
        hasCompletedIntroduction: Bool,
        hasAcknowledged: Bool,
        isIntroductionPresented: Bool,
        isPurchaseOfferPresented: Bool
    ) -> Bool {
        guard isAccessResolved,
              accessState == .trialExpired,
              hasCompletedIntroduction,
              !hasAcknowledged,
              !isIntroductionPresented,
              !isPurchaseOfferPresented else { return false }
        return true
    }
}

enum LifetimeEntitlementPolicy {
    static func grantsAccess(
        productID: String,
        isVerified: Bool,
        revocationDate: Date?,
        expectedProductID: String
    ) -> Bool {
        isVerified
            && productID == expectedProductID
            && revocationDate == nil
    }
}

/// Let people explore the app immediately after onboarding instead of stacking a
/// second modal paywall on launch. Gated actions (`PurchaseManager.requireFullAccess`)
/// and Settings present the offer in context when needed.
enum InitialPurchaseOfferPolicy {
    static func shouldPresent(
        accessState: PurchaseAccessState,
        isReady: Bool,
        isAccessResolved: Bool,
        hasCompletedIntroduction: Bool,
        hasPresentedOffer: Bool,
        isAnotherPromptPresented: Bool
    ) -> Bool {
        false
    }
}
