import Foundation

enum GPXImporter {
    struct ParsedDocument {
        let points: [LocationPoint]
        let generatedArchiveName: String?

        func isGeneratedArchive(named filename: String) -> Bool {
            generatedArchiveName == filename
                || generatedArchiveName == (filename as NSString).deletingPathExtension
        }
    }

    static func points(
        from url: URL,
        coordinateSystem: CoordinateReferenceSystem = .wgs84
    ) throws -> [LocationPoint] {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ImportError.unreadableFile
        }

        return try points(from: data, coordinateSystem: coordinateSystem)
    }

    static func points(
        from data: Data,
        coordinateSystem: CoordinateReferenceSystem = .wgs84,
        preservingPointIdentifiers: Bool = false
    ) throws -> [LocationPoint] {
        try document(from: data, coordinateSystem: coordinateSystem,
                     preservingPointIdentifiers: preservingPointIdentifiers).points
    }

    static func document(
        from data: Data,
        coordinateSystem: CoordinateReferenceSystem = .wgs84,
        preservingPointIdentifiers: Bool = false
    ) throws -> ParsedDocument {
        let delegate = try parseXML(data, preservingPointIdentifiers: preservingPointIdentifiers)
        return try validatedDocument(delegate, coordinateSystem: coordinateSystem)
    }

    /// A route from another producer can be well-formed GPX without providing
    /// timestamps. It is not a cleanup candidate and need not be importable.
    static func isCleanupCandidate(from data: Data, named filename: String) throws -> Bool {
        let delegate = try parseXML(data, preservingPointIdentifiers: true)
        guard !delegate.hasExplicitForeignCreator else { return false }
        return try validatedDocument(delegate, coordinateSystem: .wgs84).isGeneratedArchive(named: filename)
    }

    private static func parseXML(_ data: Data, preservingPointIdentifiers: Bool) throws -> GPXParserDelegate {
        guard !data.isEmpty else { throw ImportError.invalidGPX }

        let parser = XMLParser(data: data)
        let delegate = GPXParserDelegate(preservingPointIdentifiers: preservingPointIdentifiers)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false

        guard parser.parse() else {
            throw parser.parserError ?? ImportError.invalidGPX
        }
        guard delegate.sawGPXRoot else {
            throw ImportError.invalidGPX
        }
        return delegate
    }

    private static func validatedDocument(
        _ delegate: GPXParserDelegate, coordinateSystem: CoordinateReferenceSystem
    ) throws -> ParsedDocument {
        guard !delegate.sawInvalidPoint,
              delegate.points.count == delegate.pointElementCount else {
            throw ImportError.invalidGPX
        }
        guard !delegate.sawInvalidCoordinateDeclaration else {
            throw ImportError.invalidCoordinateDeclaration
        }
        if delegate.declaresWGS84, coordinateSystem != .wgs84 {
            throw ImportError.coordinateSystemConflict
        }
        guard coordinateSystem != .wgs84 else {
            return ParsedDocument(points: delegate.points,
                                  generatedArchiveName: delegate.generatedArchiveName)
        }
        // Normalize only once, after validating the complete file. Nothing
        // reaches TrackStore if even one coordinate cannot be converted.
        let converted = try delegate.points.map { point in
            let coordinate = try GeographicCoordinateConverter.toWGS84(
                GeographicCoordinate(latitude: point.latitude, longitude: point.longitude),
                source: coordinateSystem
            )
            return LocationPoint(
                id: point.id, timestamp: point.timestamp,
                latitude: coordinate.latitude, longitude: coordinate.longitude,
                altitude: point.measuredAltitude, horizontalAccuracy: point.measuredHorizontalAccuracy,
                source: point.source, needsUpload: point.needsUpload
            )
        }
        return ParsedDocument(points: converted, generatedArchiveName: nil)
    }

    private enum ImportError: LocalizedError {
        case unreadableFile
        case invalidGPX
        case invalidCoordinateDeclaration
        case coordinateSystemConflict

        var errorDescription: String? {
            switch self {
            case .unreadableFile: L10n.text("无法读取这个 GPX 文件")
            case .invalidGPX: L10n.text("文件不是可识别的 GPX")
            case .invalidCoordinateDeclaration: L10n.text("GPX 的坐标系标记无效或重复，未导入任何地点。")
            case .coordinateSystemConflict: L10n.text("这个 GPX 已标记为 WGS84。请选择 GPS / 标准 GPX，避免重复转换。")
            }
        }
    }
}

private final class GPXParserDelegate: NSObject, XMLParserDelegate {
    private static let xmlWhitespace = CharacterSet(charactersIn: " \t\r\n")
    private static let standardNamespace = "http://www.topografix.com/GPX/1/1"
    private static let archiveNamespace = "https://lancet.studio/shuttermap/1"
    private static let legacyArchiveNamespace = "https://bbtech.studio/shuttermap/1"

    private struct Element {
        let name: String
        let originalName: String
        let namespace: String
        var text = ""
        var lastChildName: String?
        var hasChildElements: Bool { lastChildName != nil }
    }

    struct PendingPoint {
        let latitude: Double
        let longitude: Double
        var elevation: Double?
        var timestamp: Date?
        var accuracy: Double?
        var hasAccuracy = false
        var source: LocationPoint.Source = .importedGPX
        var hasSource = false
        var hasExplicitShutterMapSource = false
        var identifier: UUID?
    }

    private let preservingPointIdentifiers: Bool
    init(preservingPointIdentifiers: Bool) {
        self.preservingPointIdentifiers = preservingPointIdentifiers
    }

    private(set) var points: [LocationPoint] = []
    private(set) var sawGPXRoot = false
    private(set) var hasExplicitForeignCreator = false
    private(set) var sawInvalidPoint = false
    private(set) var pointElementCount = 0
    private(set) var declaresWGS84 = false
    private(set) var sawInvalidCoordinateDeclaration = false
    private var coordinateDeclarationCount = 0
    private var matchesArchiveStructure = true
    private var legacyPointNamespace: String?
    private var metadataName: String?
    private var trackName: String?
    private var sawDocumentElement = false
    private var gpxNamespace = ""
    private var elements: [Element] = []
    private var pendingPoint: PendingPoint?
    private var pendingPointDepth: Int?

    var generatedArchiveName: String? {
        guard matchesArchiveStructure, let metadataName, metadataName == trackName,
              declaresWGS84 || pointElementCount > 0 else { return nil }
        return metadataName
    }

    /// Import accepts GPX from any producer. Automatic replacement and cleanup
    /// must recognize an intact ShutterMap export: otherwise a rewrite would
    /// discard route names, descriptions, extension values, or other user data.
    private func matchesArchiveElement(
        name: String, namespace: String, attributes: [String: String]
    ) -> Bool {
        guard let parent = elements.last else {
            return name == "gpx" && namespace == Self.standardNamespace &&
                attributes.count == 2 && attributes["creator"] == "ShutterMap" && attributes["version"] == "1.1"
        }
        let previous = parent.lastChildName
        if namespace == Self.standardNamespace {
            if parent.originalName == "trkseg", name == "trkpt" {
                return attributes.count == 2 && attributes["lat"] != nil && attributes["lon"] != nil
            }
            guard attributes.isEmpty else { return false }
            switch (parent.originalName, name) {
            case ("gpx", "metadata"), ("metadata", "name"), ("trk", "name"), ("trkpt", "ele"):
                return previous == nil
            case ("gpx", "trk"): return previous == "metadata"
            case ("metadata", "time"), ("trk", "trkseg"): return previous == "name"
            case ("metadata", "extensions"), ("trkpt", "extensions"): return previous == "time"
            case ("trkpt", "time"): return previous == "ele" || (declaresWGS84 && previous == nil)
            default: return false
            }
        }
        guard parent.originalName == "extensions", attributes.isEmpty else { return false }
        if elements.dropLast().last?.originalName == "metadata" {
            return name == "coordinateSystem" && namespace == Self.archiveNamespace && previous == nil
        }
        if declaresWGS84 {
            guard namespace == Self.archiveNamespace else { return false }
        } else {
            // Both BBTech and early Lancet builds emitted the same point
            // fields, before Lancet added the WGS84 metadata declaration.
            guard namespace == Self.legacyArchiveNamespace || namespace == Self.archiveNamespace,
                  legacyPointNamespace == nil || legacyPointNamespace == namespace else { return false }
            legacyPointNamespace = namespace
        }
        switch name {
        case "source": return previous == nil
        case "accuracy": return previous == "source"
        case "id": return declaresWGS84 && (previous == "source" || previous == "accuracy")
        default: return false
        }
    }

    private func finishArchiveElement(_ element: Element) {
        let last = element.lastChildName
        switch element.originalName {
        case "gpx": matchesArchiveStructure = last == "trk"
        case "metadata": matchesArchiveStructure = last == (declaresWGS84 ? "extensions" : "time")
        case "trk": matchesArchiveStructure = last == "trkseg"
        case "trkpt": matchesArchiveStructure = last == "extensions"
        case "extensions":
            if elements.dropLast().last?.originalName == "metadata" {
                matchesArchiveStructure = last == "coordinateSystem"
            } else {
                matchesArchiveStructure = last == "accuracy" || (declaresWGS84 && (last == "source" || last == "id"))
            }
        case "name":
            guard !element.text.isEmpty else { matchesArchiveStructure = false; return }
            if elements.dropLast().last?.originalName == "metadata" {
                metadataName = element.text
            } else {
                trackName = element.text
            }
        case "time" where elements.count == 3:
            matchesArchiveStructure = parseDate(element.text) != nil
        case "source": matchesArchiveStructure = LocationPoint.Source(rawValue: element.text) != nil
        case "id": matchesArchiveStructure = UUID(uuidString: element.text) != nil
        default: break
        }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = localName(elementName)
        let namespace = namespaceURI ?? ""
        let originalName = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if matchesArchiveStructure {
            matchesArchiveStructure = matchesArchiveElement(name: originalName, namespace: namespace, attributes: attributeDict)
        }
        if !elements.isEmpty {
            elements[elements.count - 1].lastChildName = originalName
        }
        elements.append(Element(
            name: name,
            originalName: originalName,
            namespace: namespace
        ))

        if !sawDocumentElement {
            sawDocumentElement = true
            sawGPXRoot = name == "gpx" && [
                "", "http://www.topografix.com/GPX/1/0", "http://www.topografix.com/GPX/1/1"
            ].contains(namespace)
            if let creator = attributeDict["creator"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !creator.isEmpty {
                hasExplicitForeignCreator = creator != "ShutterMap"
            }
            gpxNamespace = namespace
        }

        if isCoordinateDeclarationPath {
            coordinateDeclarationCount += 1
            if coordinateDeclarationCount > 1 { sawInvalidCoordinateDeclaration = true }
        }

        guard sawGPXRoot, namespace == gpxNamespace,
              name == "trkpt" || name == "rtept" || name == "wpt" else { return }
        // A vendor extension can itself contain point-shaped elements. They
        // are not additional GPX points, even when they inherit GPX's namespace.
        // GPX 1.0 also permits vendor elements directly (without the 1.1
        // <extensions> container). Their nested waypoints are vendor data.
        let allowsDirectVendorExtensions = gpxNamespace == "http://www.topografix.com/GPX/1/0"
        guard !elements.dropLast().contains(where: {
            $0.name == "extensions"
                || (allowsDirectVendorExtensions && !$0.namespace.isEmpty && $0.namespace != gpxNamespace)
        }) else { return }
        pointElementCount += 1
        let hasPointPath = matchesGPXPath(["gpx", "trk", "trkseg", "trkpt"])
            || matchesGPXPath(["gpx", "rte", "rtept"])
            || matchesGPXPath(["gpx", "wpt"])
        guard hasPointPath, pendingPoint == nil,
              let latitudeText = attributeDict["lat"],
              let longitudeText = attributeDict["lon"],
              // XML Schema decimals allow surrounding XML whitespace. Keep
              // internal or Unicode whitespace invalid rather than repairing it.
              let latitude = Double(latitudeText.trimmingCharacters(in: Self.xmlWhitespace)),
              let longitude = Double(longitudeText.trimmingCharacters(in: Self.xmlWhitespace)),
              latitude.isFinite,
              longitude.isFinite,
              (-90...90).contains(latitude),
              (-180...180).contains(longitude) else {
            sawInvalidPoint = true
            pendingPoint = nil
            pendingPointDepth = nil
            return
        }

        pendingPoint = PendingPoint(latitude: latitude, longitude: longitude)
        pendingPointDepth = elements.count
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let element = elements.last else { return }
        if matchesArchiveStructure {
            switch element.originalName {
            case "gpx", "metadata", "trk", "trkseg", "trkpt", "extensions":
                if !string.utf8.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }) {
                    matchesArchiveStructure = false
                }
            default: break
            }
        }
        let isArchiveHeaderValue = matchesArchiveStructure && elements.count == 3 &&
            (element.originalName == "name" || element.originalName == "time")
        guard pendingPoint != nil || isCoordinateDeclarationPath || isArchiveHeaderValue else { return }
        elements[elements.count - 1].text += string
    }

    func parser(_ parser: XMLParser, foundComment comment: String) {
        matchesArchiveStructure = false
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        matchesArchiveStructure = false
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        // XMLParser reports CDATA separately from ordinary text. Accumulate it
        // in the same element buffer; namespace/path checks still decide which
        // fields are allowed to affect a point when that element closes.
        guard let string = String(data: CDATABlock, encoding: .utf8) else { return }
        self.parser(parser, foundCharacters: string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard let element = elements.last else { return }
        defer { elements.removeLast() }

        if isCoordinateDeclarationPath {
            let value = element.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if element.hasChildElements || value != "WGS84" {
                sawInvalidCoordinateDeclaration = true
            } else {
                declaresWGS84 = true
            }
        }
        if matchesArchiveStructure { finishArchiveElement(element) }

        guard let pointDepth = pendingPointDepth, pendingPoint != nil else { return }
        if elements.count == pointDepth {
            if let point = pendingPoint, let timestamp = point.timestamp {
                points.append(LocationPoint(
                    id: point.identifier ?? UUID(),
                    timestamp: timestamp,
                    latitude: point.latitude,
                    longitude: point.longitude,
                    altitude: point.elevation,
                    horizontalAccuracy: point.accuracy,
                    source: point.source
                ))
            } else {
                sawInvalidPoint = true
            }
            pendingPoint = nil
            pendingPointDepth = nil
            return
        }

        let isDirectPointChild = elements.count == pointDepth + 1
        let isStandardField = isDirectPointChild && element.namespace == gpxNamespace
        let isDirectExtensionChild = elements.count == pointDepth + 2
            && elements[pointDepth].name == "extensions"
            && elements[pointDepth].namespace == gpxNamespace
        // Keep fields from both ShutterMap namespaces and legacy unprefixed
        // files. Published GPX used bbtech.studio before the namespace moved.
        // An unrelated namespace's accuracy/source must not change the point.
        let isOwnFieldNamespace = element.namespace == Self.archiveNamespace
            || element.namespace == Self.legacyArchiveNamespace
            || element.namespace.isEmpty || element.namespace == gpxNamespace
        let isCustomField = (isDirectPointChild || isDirectExtensionChild) && isOwnFieldNamespace
        let value = element.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if preservingPointIdentifiers, isDirectExtensionChild,
           element.namespace == Self.archiveNamespace, element.name == "id" {
            // Only internal merge reads retain identity. Ordinary imports must
            // not let an external file choose an existing database row's ID.
            guard !element.hasChildElements, pendingPoint?.identifier == nil,
                  let identifier = UUID(uuidString: value) else {
                sawInvalidPoint = true
                return
            }
            pendingPoint?.identifier = identifier
        } else if isStandardField && (element.name == "ele" || element.name == "time") {
            guard !element.hasChildElements else {
                sawInvalidPoint = true
                return
            }
            switch element.name {
            case "ele":
                // Standard point fields occur at most once. Never choose a
                // later value from an ambiguous document and silently move a
                // point to another time or altitude.
                if pendingPoint?.elevation == nil,
                   let elevation = Double(value), elevation.isFinite {
                    pendingPoint?.elevation = elevation
                } else {
                    sawInvalidPoint = true
                }
            case "time":
                if pendingPoint?.timestamp == nil, let timestamp = parseDate(value) {
                    pendingPoint?.timestamp = timestamp
                } else {
                    sawInvalidPoint = true
                }
            default:
                break
            }
        } else if isCustomField && (element.name == "accuracy" || element.name == "source") {
            guard !element.hasChildElements else {
                sawInvalidPoint = true
                return
            }
            let isExplicitShutterMapNamespace = element.namespace == Self.archiveNamespace
                || element.namespace == Self.legacyArchiveNamespace
            switch element.name {
            case "accuracy":
                // Reject duplicate accuracy tags just like duplicate ele/time so
                // conflicting values cannot change filtering based on tag order.
                if pendingPoint?.hasAccuracy == false,
                   let accuracy = Double(value), accuracy.isFinite, accuracy >= 0 {
                    pendingPoint?.accuracy = accuracy
                    pendingPoint?.hasAccuracy = true
                } else {
                    sawInvalidPoint = true
                }
            case "source":
                if isExplicitShutterMapNamespace {
                    if pendingPoint?.hasExplicitShutterMapSource == true || pendingPoint?.hasSource == true {
                        sawInvalidPoint = true
                    } else {
                        pendingPoint?.hasExplicitShutterMapSource = true
                        if let source = LocationPoint.Source(rawValue: value) {
                            pendingPoint?.source = source
                            pendingPoint?.hasSource = true
                        }
                    }
                } else if let source = LocationPoint.Source(rawValue: value) {
                    if pendingPoint?.hasSource == false && pendingPoint?.hasExplicitShutterMapSource == false {
                        pendingPoint?.source = source
                        pendingPoint?.hasSource = true
                    } else {
                        sawInvalidPoint = true
                    }
                }
            default:
                break
            }
        }
    }

    private func matchesGPXPath(_ names: [String]) -> Bool {
        elements.count == names.count && zip(elements, names).allSatisfy {
            $0.0.name == $0.1 && $0.0.namespace == gpxNamespace
        }
    }

    private var isCoordinateDeclarationPath: Bool {
        guard sawGPXRoot, elements.count == 4 else { return false }
        let path = ["gpx", "metadata", "extensions"]
        return zip(elements.prefix(3), path).allSatisfy {
            $0.0.originalName == $0.1 && $0.0.namespace == gpxNamespace
        } && elements[3].originalName == "coordinateSystem"
            && elements[3].namespace == Self.archiveNamespace
    }

    private func localName(_ qualifiedName: String) -> String {
        guard let separatorIndex = qualifiedName.lastIndex(of: ":") else {
            let needsLowercasing = qualifiedName.unicodeScalars.contains {
                $0.value >= 65 && $0.value <= 90
            }
            return needsLowercasing ? qualifiedName.lowercased() : qualifiedName
        }
        return qualifiedName[qualifiedName.index(after: separatorIndex)...]
            .lowercased()
    }

    private func parseDate(_ value: String) -> Date? {
        GPXDateFormatter.parse(value)
    }
}

enum GPXDateFormatter {
    // ISO8601DateFormatter accepts truncated input and normalizes invalid days
    // or offsets. Validate the complete GPX timestamp before asking it to parse.
    private static let timestampPattern = try! NSRegularExpression(pattern:
        #"\A([0-9]{4}|[1-9][0-9]{4,})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]+))?(Z|[+-]([0-9]{2}):([0-9]{2}))\z"#)
    private static let formatterLock = NSLock()
    private nonisolated(unsafe) static let withFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private nonisolated(unsafe) static let withoutFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Decimal digits for one minus a nonzero fractional second. In the
    /// second just before Foundation's reference epoch, subtracting in Double
    /// would discard fine precision or round all the way into the next day.
    static func complement(_ fraction: String) -> String {
        var digits = Array(fraction.utf8), carry: UInt8 = 1
        for i in digits.indices.reversed() {
            let value = 57 - digits[i] + carry
            digits[i] = 48 + value % 10
            carry = value / 10
        }
        return String(decoding: digits, as: UTF8.self)
    }

    static func parse(_ value: String) -> Date? {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = timestampPattern.firstMatch(in: value, range: range),
              match.range == range, isValidTimestamp(value, match: match) else { return nil }
        formatterLock.lock()
        defer { formatterLock.unlock() }

        // ISO8601DateFormatter discards all digits after milliseconds. That
        // can pull two distinct external observations inside the 2 s duplicate
        // window. Preserve finer input while keeping existing millisecond GPX
        // exports and their round-trip behavior unchanged.
        if match.range(at: 7).length > 3,
           let digits = Range(match.range(at: 7), in: value),
           // .001000 and .001 must produce the same Date as historic imports,
           // including the representable value at the 2-second dedup boundary.
           value[digits].dropFirst(3).contains(where: { $0 != "0" }),
           let fraction = Double("0." + value[digits]) {
            var secondsText = value
            secondsText.removeSubrange(value.index(before: digits.lowerBound)..<digits.upperBound)
            guard let base = withoutFractionalSeconds.date(from: secondsText) else { return nil }
            if base.timeIntervalSinceReferenceDate == -1,
               let distanceToEpoch = Double("0." + complement(String(value[digits]))) {
                return Date(timeIntervalSinceReferenceDate: -max(distanceToEpoch, .leastNonzeroMagnitude))
            }
            let next = base.timeIntervalSinceReferenceDate + 1
            guard next > base.timeIntervalSinceReferenceDate else { return base }
            // A long string of nines must not round into the next second/day.
            return Date(timeIntervalSinceReferenceDate:
                min(base.timeIntervalSinceReferenceDate + fraction, next.nextDown))
        }
        if let date = withFractionalSeconds.date(from: value) {
            return date
        }
        return withoutFractionalSeconds.date(from: value)
    }

    private static func isValidTimestamp(_ value: String, match: NSTextCheckingResult) -> Bool {
        func field(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: value) else { return nil }
            return String(value[range])
        }
        guard let year = field(1).flatMap(Int.init), year > 0,
              let month = field(2).flatMap(Int.init), (1...12).contains(month),
              let day = field(3).flatMap(Int.init), day > 0,
              let hour = field(4).flatMap(Int.init), (0...24).contains(hour),
              let minute = field(5).flatMap(Int.init), minute < 60,
              let second = field(6).flatMap(Int.init), second < 60 else { return false }

        let leapYear = year.isMultiple(of: 4)
            && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let daysInMonth = [31, leapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day <= daysInMonth[month - 1] else { return false }
        // XML dateTime permits midnight as 24:00:00, including zero fractions.
        if hour == 24 {
            guard minute == 0, second == 0,
                  field(7)?.allSatisfy({ $0 == "0" }) ?? true else { return false }
        }
        if field(8) != "Z" {
            guard let offsetHour = field(9).flatMap(Int.init), offsetHour <= 14,
                  let offsetMinute = field(10).flatMap(Int.init), offsetMinute < 60,
                  offsetHour < 14 || offsetMinute == 0 else { return false }
        }
        return true
    }
}
