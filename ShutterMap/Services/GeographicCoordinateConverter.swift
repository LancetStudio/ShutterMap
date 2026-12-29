import Foundation

// Approximate GCJ-02 and BD-09 formulae adapted from wandergis/coordtransform,
// commit 606c6f3b57b6f1d60458793fea39928d2b11b637 (MIT).
// Copyright (c) 2015 记忆的残骸
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

enum CoordinateReferenceSystem: String, CaseIterable, Identifiable, Sendable {
    case wgs84
    case gcj02
    case bd09

    var id: String { rawValue }
}

struct GeographicCoordinate: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
}

enum CoordinateConversionError: LocalizedError, Equatable {
    case invalidCoordinate
    case unsupportedModelRange
    case didNotConverge

    var errorDescription: String? {
        switch self {
        case .invalidCoordinate:
            L10n.text("坐标无效，无法转换。")
        case .unsupportedModelRange:
            L10n.text("坐标超出此转换模型的支持范围。请确认原坐标系。")
        case .didNotConverge:
            L10n.text("坐标转换未能收敛，请检查原始坐标。")
        }
    }
}

enum GeographicCoordinateConverter {
    // These are numerical limits inherited from the reference implementation,
    // NOT country boundaries or a way to infer a coordinate's reference system.
    // They apply only after a caller explicitly requests GCJ-02 / BD-09.
    private static let modelLatitude = 3.86...53.55
    private static let modelLongitude = 73.66...135.05
    private static let inverseEnvelope = 0.04
    static let maximumInverseIterations = 12
    private static let inverseResidualDegrees = 1e-10
    private static let inverseRoundingULPs = 16.0
    // The sqrt(abs(longitude - 105)) cusp has nearly indistinguishable roots
    // a few hundred computational ULPs apart. This remains below 1.5e-11° in
    // the model range; it is not an enlargement of the geographic input range.
    private static let boundaryRoundingULPs = 512.0
    private static let semiMajorAxis = 6_378_245.0
    private static let eccentricitySquared = 0.00669342162296594323
    private static let bdAngularScale = Double.pi * 3_000 / 180

    static func toWGS84(
        _ coordinate: GeographicCoordinate,
        source: CoordinateReferenceSystem
    ) throws -> GeographicCoordinate {
        try validate(coordinate)
        // Preserve every valid WGS84 value, including signed zero and ±180°.
        guard source != .wgs84 else { return coordinate }
        guard isInsideInverseEnvelope(coordinate) else {
            throw CoordinateConversionError.unsupportedModelRange
        }
        let resolvesBoundary = isNearModelBoundary(coordinate)

        let gcj: GeographicCoordinate
        if source == .bd09 {
            gcj = try solveInverse(
                target: coordinate,
                initial: approximateBDInverse(coordinate),
                resolveFloatingPointRounding: resolvesBoundary,
                forward: gcjToBDModel
            )
        } else {
            gcj = coordinate
        }
        let result = try solveInverse(
            target: gcj, initial: gcj,
            resolveFloatingPointRounding: resolvesBoundary,
            forward: wgsToGCJModel
        )
        let resolved = try resolveModelBoundaryRounding(result)
        let projectedGCJ = wgsToGCJModel(resolved)
        let projected = source == .bd09 ? gcjToBDModel(projectedGCJ) : projectedGCJ
        // Recheck the complete path, including any boundary rounding decision.
        let matchesInput = resolvesBoundary
            ? matchesWithinULPs(projected, coordinate, ulps: boundaryRoundingULPs)
            : max(abs(projected.latitude - coordinate.latitude), abs(projected.longitude - coordinate.longitude))
                <= 4 * inverseResidualDegrees
        guard matchesInput else {
            throw CoordinateConversionError.didNotConverge
        }
        return resolved
    }

    static func fromWGS84(
        _ coordinate: GeographicCoordinate,
        target: CoordinateReferenceSystem
    ) throws -> GeographicCoordinate {
        try validate(coordinate)
        guard target != .wgs84 else { return coordinate }
        guard isInsideModelRange(coordinate) else {
            throw CoordinateConversionError.unsupportedModelRange
        }
        let gcj = wgsToGCJModel(coordinate)
        let result = target == .bd09 ? gcjToBDModel(gcj) : gcj
        try validate(result)
        return result
    }

    private static func validate(_ coordinate: GeographicCoordinate) throws {
        guard coordinate.latitude.isFinite, coordinate.longitude.isFinite,
              (-90...90).contains(coordinate.latitude),
              (-180...180).contains(coordinate.longitude) else {
            throw CoordinateConversionError.invalidCoordinate
        }
    }

    private static func isInsideModelRange(_ coordinate: GeographicCoordinate) -> Bool {
        coordinate.latitude > modelLatitude.lowerBound
            && coordinate.latitude < modelLatitude.upperBound
            && coordinate.longitude > modelLongitude.lowerBound
            && coordinate.longitude < modelLongitude.upperBound
    }

    private static func isInsideInverseEnvelope(_ coordinate: GeographicCoordinate) -> Bool {
        coordinate.latitude >= modelLatitude.lowerBound - inverseEnvelope
            && coordinate.latitude <= modelLatitude.upperBound + inverseEnvelope
            && coordinate.longitude >= modelLongitude.lowerBound - inverseEnvelope
            && coordinate.longitude <= modelLongitude.upperBound + inverseEnvelope
    }

    private static func isNearModelBoundary(_ coordinate: GeographicCoordinate) -> Bool {
        // Cover the transformed edges, including BD's additional offset, while
        // leaving ordinary interior points at the original numerical tolerance.
        abs(coordinate.latitude - modelLatitude.lowerBound) <= inverseEnvelope
            || abs(coordinate.latitude - modelLatitude.upperBound) <= inverseEnvelope
            || abs(coordinate.longitude - modelLongitude.lowerBound) <= inverseEnvelope
            || abs(coordinate.longitude - modelLongitude.upperBound) <= inverseEnvelope
    }

    private static func resolveModelBoundaryRounding(
        _ coordinate: GeographicCoordinate
    ) throws -> GeographicCoordinate {
        // At the nearest representable interior point, rounded forward values
        // cannot always distinguish it from the endpoint itself. Resolve only
        // that local floating-point ambiguity to the nearest interior value.
        // This is not a wider model range: forward inputs remain strictly inside
        // the original bounds, and the complete forward residual is rechecked.
        // Longitude and latitude are coupled by the model, so rounding in the
        // larger component can also affect the smaller component's last bits.
        let roundingTolerance = boundaryRoundingULPs * max(coordinate.latitude.ulp, coordinate.longitude.ulp)
        func interiorValue(_ value: Double, in range: ClosedRange<Double>) throws -> Double {
            if value > range.lowerBound && value < range.upperBound { return value }
            if abs(value - range.lowerBound) <= roundingTolerance {
                return range.lowerBound.nextUp
            }
            if abs(value - range.upperBound) <= roundingTolerance {
                return range.upperBound.nextDown
            }
            throw CoordinateConversionError.unsupportedModelRange
        }
        return try GeographicCoordinate(
            latitude: interiorValue(coordinate.latitude, in: modelLatitude),
            longitude: interiorValue(coordinate.longitude, in: modelLongitude)
        )
    }

    private static func matchesWithinULPs(
        _ first: GeographicCoordinate, _ second: GeographicCoordinate, ulps: Double
    ) -> Bool {
        let tolerance = ulps * max(
            max(first.latitude.ulp, first.longitude.ulp),
            max(second.latitude.ulp, second.longitude.ulp)
        )
        return first.latitude.isFinite && first.longitude.isFinite
            && second.latitude.isFinite && second.longitude.isFinite
            && abs(first.latitude - second.latitude) <= tolerance
            && abs(first.longitude - second.longitude) <= tolerance
    }

    // This solves the public approximate model, not the undisclosed official
    // service. A small numerical residual does not imply real-world accuracy.
    // Internal visibility lets regression tests exercise failed convergence.
    static func solveInverse(
        target: GeographicCoordinate,
        initial: GeographicCoordinate,
        resolveFloatingPointRounding: Bool = false,
        forward: (GeographicCoordinate) -> GeographicCoordinate
    ) throws -> GeographicCoordinate {
        try validate(target)
        var candidate = initial
        for _ in 0..<maximumInverseIterations {
            try validate(candidate)
            let projected = forward(candidate)
            try validate(projected)
            let latitudeResidual = projected.latitude - target.latitude
            let longitudeResidual = projected.longitude - target.longitude
            guard latitudeResidual.isFinite, longitudeResidual.isFinite else {
                throw CoordinateConversionError.didNotConverge
            }
            let converged = resolveFloatingPointRounding
                ? matchesWithinULPs(projected, target, ulps: inverseRoundingULPs)
                : max(abs(latitudeResidual), abs(longitudeResidual)) <= inverseResidualDegrees
            if converged {
                return candidate
            }
            candidate = GeographicCoordinate(
                latitude: candidate.latitude - latitudeResidual,
                longitude: candidate.longitude - longitudeResidual
            )
        }
        // Never return the last iterate as if conversion had succeeded.
        throw CoordinateConversionError.didNotConverge
    }

    private static func wgsToGCJModel(_ coordinate: GeographicCoordinate) -> GeographicCoordinate {
        let x = coordinate.longitude - 105
        let y = coordinate.latitude - 35
        let radians = coordinate.latitude * .pi / 180
        let sine = sin(radians)
        let magic = 1 - eccentricitySquared * sine * sine
        let rootMagic = sqrt(magic)
        let latitudeDelta = latitudeOffset(x, y) * 180
            / ((semiMajorAxis * (1 - eccentricitySquared)) / (magic * rootMagic) * .pi)
        let longitudeDelta = longitudeOffset(x, y) * 180
            / (semiMajorAxis / rootMagic * cos(radians) * .pi)
        return GeographicCoordinate(
            latitude: coordinate.latitude + latitudeDelta,
            longitude: coordinate.longitude + longitudeDelta
        )
    }

    private static func latitudeOffset(_ x: Double, _ y: Double) -> Double {
        var value = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        value += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
        value += (20 * sin(y * .pi) + 40 * sin(y / 3 * .pi)) * 2 / 3
        value += (160 * sin(y / 12 * .pi) + 320 * sin(y * .pi / 30)) * 2 / 3
        return value
    }

    private static func longitudeOffset(_ x: Double, _ y: Double) -> Double {
        var value = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        value += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
        value += (20 * sin(x * .pi) + 40 * sin(x / 3 * .pi)) * 2 / 3
        value += (150 * sin(x / 12 * .pi) + 300 * sin(x / 30 * .pi)) * 2 / 3
        return value
    }

    private static func gcjToBDModel(_ coordinate: GeographicCoordinate) -> GeographicCoordinate {
        let x = coordinate.longitude
        let y = coordinate.latitude
        let radius = hypot(x, y) + 0.00002 * sin(y * bdAngularScale)
        let angle = atan2(y, x) + 0.000003 * cos(x * bdAngularScale)
        return GeographicCoordinate(
            latitude: radius * sin(angle) + 0.006,
            longitude: radius * cos(angle) + 0.0065
        )
    }

    private static func approximateBDInverse(_ coordinate: GeographicCoordinate) -> GeographicCoordinate {
        let x = coordinate.longitude - 0.0065
        let y = coordinate.latitude - 0.006
        let radius = hypot(x, y) - 0.00002 * sin(y * bdAngularScale)
        let angle = atan2(y, x) - 0.000003 * cos(x * bdAngularScale)
        return GeographicCoordinate(latitude: radius * sin(angle), longitude: radius * cos(angle))
    }
}
