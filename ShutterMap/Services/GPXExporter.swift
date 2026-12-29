import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let gpx = UTType(importedAs: "com.topografix.gpx", conformingTo: .xml)
}

struct GPXDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.gpx] }

    var data: Data

    init(points: [LocationPoint], name: String) {
        data = Data(GPXExporter.string(points: points, name: name).utf8)
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

enum GPXExporter {
    private static let gpxDateFormatterLock = NSLock()
    private nonisolated(unsafe) static let gpxDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func dateString(_ date: Date, millisecondPrecision: Bool = false) -> String {
        gpxDateFormatterLock.lock()
        defer { gpxDateFormatterLock.unlock() }
        let reference = date.timeIntervalSinceReferenceDate
        let second = floor(reference)
        let bounded = min(reference, second + 0.999)
        let legacy = gpxDateFormatter.string(from: Date(timeIntervalSinceReferenceDate: bounded))
        guard !millisecondPrecision, reference != second,
              gpxDateFormatter.date(from: legacy) != date,
              let separator = legacy.lastIndex(of: ".") else { return legacy }

        // Use conventional microseconds or nanoseconds when they round-trip to
        // this exact Date. Closer to the reference epoch Date can distinguish
        // finer fractions as well. Never round over the second/day boundary.
        let beforeEpoch = reference > -1 && reference < 0
        let magnitude = beforeEpoch ? -reference : reference - second
        func fractionDigits() -> String {
            for scale in [1_000_000, 1_000_000_000] {
                let units = Int((magnitude * Double(scale)).rounded())
                let candidate = Double(units) / Double(scale)
                if units < scale, !units.isMultiple(of: scale / 1_000),
                   (beforeEpoch ? -candidate : second + candidate) == reference {
                    return String(String(scale + units).dropFirst())
                }
            }
            // Print enough significant digits even for instants immediately
            // adjacent to the reference epoch, without using exponent syntax.
            let places = max(24, 22 - Int(floor(log10(magnitude))))
            return String(String(format: "%.*f", places, magnitude).dropFirst(2))
        }
        var fraction = fractionDigits()
        while fraction.count > 3, fraction.last == "0" { fraction.removeLast() }
        if beforeEpoch { fraction = GPXDateFormatter.complement(fraction) }
        return String(legacy[..<separator]) + "." + fraction + "Z"
    }

    /// A journal entry records the former Date as well as its serialized
    /// payload. An older build may have stored the millisecond spelling.
    static func journalPayloads(_ payload: String, at date: Date) -> (exact: String, legacy: String?) {
        let exact = "<time>" + dateString(date) + "</time>"
        let legacy = "<time>" + dateString(date, millisecondPrecision: true) + "</time>"
        if exact != legacy {
            if payload.contains(exact) {
                return (payload, payload.replacingOccurrences(of: exact, with: legacy))
            }
            if payload.contains(legacy) {
                return (payload.replacingOccurrences(of: legacy, with: exact), payload)
            }
        }
        return (payload, nil)
    }

    /// Stable exported fields only: imported UUIDs, upload flags, the document
    /// name and its generated metadata timestamp do not describe track changes.
    static func semanticPointPayloads(_ points: [LocationPoint]) -> [String] {
        points.filter(\.canBeWrittenToGPX).map { pointPayload($0) }.sorted()
    }

    static func pointPayload(_ point: LocationPoint, preservingPointIdentifiers: Bool = false,
                             millisecondPrecision: Bool = false) -> String {
        let identity = preservingPointIdentifiers ? "\n          <shuttermap:id>\(point.id.uuidString)</shuttermap:id>" : ""
        let elevation = point.measuredAltitude.map { "\n        <ele>\(decimal($0))</ele>" } ?? ""
        let accuracy = point.measuredHorizontalAccuracy.map {
            "\n          <shuttermap:accuracy>\(decimal(max($0, 0)))</shuttermap:accuracy>"
        } ?? ""
        return """
              <trkpt lat="\(decimal(point.latitude))" lon="\(longitudeDecimal(point.longitude))">\(elevation)
                <time>\(dateString(point.timestamp, millisecondPrecision: millisecondPrecision))</time>
                <extensions>
                  <shuttermap:source>\(escape(point.source.rawValue))</shuttermap:source>\(accuracy)\(identity)
                </extensions>
              </trkpt>
        """
    }

    static func string(points: [LocationPoint], name: String, preservingPointIdentifiers: Bool = false) -> String {
        // This is the final defense for every export entry point, including
        // the share sheet. Bounded approximations retain their reported error;
        // fixes beyond the travel fallback limit never become track points.
        let sorted = points
            .filter(\.canBeWrittenToGPX)
            .sorted { $0.timestamp < $1.timestamp }
        let now = dateString(Date(), millisecondPrecision: true)

        let trackPoints = sorted.map { pointPayload($0, preservingPointIdentifiers: preservingPointIdentifiers) }.joined(separator: "\n")

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="ShutterMap" xmlns="http://www.topografix.com/GPX/1/1" xmlns:shuttermap="https://lancet.studio/shuttermap/1">
          <metadata>
            <name>\(escape(name))</name>
            <time>\(now)</time>
            <extensions>
              <shuttermap:coordinateSystem>WGS84</shuttermap:coordinateSystem>
            </extensions>
          </metadata>
          <trk>
            <name>\(escape(name))</name>
            <trkseg>
        \(trackPoints)
            </trkseg>
          </trk>
        </gpx>
        """
    }

    struct SerializedComparisonKey: Equatable, Sendable {
        let latitude: String
        let longitude: String
        let altitude: String?
        let accuracy: String?
    }

    static func serializedComparisonKey(for point: LocationPoint) -> SerializedComparisonKey {
        SerializedComparisonKey(
            latitude: decimal(point.latitude),
            longitude: longitudeDecimal(point.longitude),
            altitude: point.measuredAltitude.map(decimal),
            accuracy: point.measuredHorizontalAccuracy.map { decimal(max($0, 0)) }
        )
    }

    private static func longitudeDecimal(_ value: Double) -> String {
        let formatted = decimal(value)
        // GPX 1.1 longitude is [-180, 180). Normalize after rounding so an
        // in-range value near +180 cannot serialize outside that range.
        return formatted == "180.00000000" ? "-180.00000000" : formatted
    }

    private static func decimal(_ value: Double) -> String {
        String(format: "%.8f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
