import XCTest
import Foundation
import ImageIO
@testable import ShutterMap

final class TIFFMetadataSafetyRegressionTests: XCTestCase {
    private let pixels = Data([19, 41, 63, 87, 108, 131, 174, 221])

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TIFFSafety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func little(_ value: Int, _ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    /// A small valid TIFF with a known encoded strip, plus controllable metadata
    /// pointers for preservation and malformed-allocation tests.
    private func fixture(packet: Data? = nil, aliasedArtist: Bool = false, iim: Data? = nil) -> (Data, Range<Int>) {
        var tags: [(Int, Int, Int, Int)] = [
            (256,4,1,8), (257,4,1,1), (258,3,1,8), (259,3,1,1),
            (262,3,1,1), (273,4,1,0), (277,3,1,1), (278,4,1,1), (279,4,1,8)
        ]
        if packet != nil { tags.append((700,1,packet!.count,0)) }
        if aliasedArtist { tags.append((315,2,8,0)) }
        if let iim { tags.append((33723,7,iim.count,0)) }
        tags.sort { $0.0 < $1.0 }
        let start = 8 + 2 + tags.count * 12 + 4
        var data = Data([0x49,0x49]) + little(42,2) + little(8,4) + little(tags.count,2)
        for (tag,type,count,originalValue) in tags {
            let value = [273,315].contains(tag) ? start : tag == 700 ? start + 8
                : tag == 33723 ? start + 8 + (packet?.count ?? 0) : originalValue
            data += little(tag,2) + little(type,2) + little(count,4)
            data += type == 3 ? little(value,2) + Data(count:2) : little(value,4)
        }
        data += Data(count:4) + pixels
        if let packet { data += packet }
        if let iim { data += iim }
        return (data, start..<start+8)
    }

    private func packet(contact: String) -> Data {
        Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
            xmlns:custom="urn:shuttermap:unmanaged" xmlns:exif="http://ns.adobe.com/exif/1.0/">
        <exif:ColorSpace>4294967295</exif:ColorSpace>
        \(contact)
        <Iptc4xmpCore:Contact>KEEP_READABLE_PHONE · ORIGINAL_CONTACT@example.invalid</Iptc4xmpCore:Contact>
        <custom:Keep>KEEP_UNRELATED_TAG</custom:Keep>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
    }

    private func metadata(marker: String?) throws -> CGImageMetadata {
        guard let marker else { return CGImageMetadataCreateMutable() }
        let data = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/" xmlns:xmpRights="http://ns.adobe.com/xap/1.0/rights/">
        <dc:creator><rdf:Seq><rdf:li>\(marker)</rdf:li></rdf:Seq></dc:creator>
        <dc:rights><rdf:Alt><rdf:li xml:lang="x-default">Copyright \(marker)</rdf:li></rdf:Alt></dc:rights>
        <Iptc4xmpCore:CreatorContactInfo><rdf:Description
            Iptc4xmpCore:CiEmailWork="\(marker)@example.invalid"
            Iptc4xmpCore:CiUrlWork="https://example.invalid/\(marker)"/></Iptc4xmpCore:CreatorContactInfo>
        <xmpRights:WebStatement>https://example.invalid/\(marker)</xmpRights:WebStatement>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        return try XCTUnwrap(CGImageMetadataCreateFromXMPData(data as CFData))
    }

    private func edit(marker: String?) throws -> TIFFMetadataDirectoryWriter.Edit {
        let profile = marker.map {
            MetadataProfile(author: $0, email: "\($0)@example.invalid", website: "https://example.invalid/\($0)",
                copyrightOverride: "Copyright \($0)", cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        }
        let point = marker.map { _ in
            LocationPoint(timestamp: Date(timeIntervalSince1970: 1_800_000_000), latitude: 45.68922,
                longitude: 126.58770, altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        }
        return TIFFMetadataDirectoryWriter.Edit(metadata: try metadata(marker: marker), point: point,
            clearScope: marker == nil ? .all : nil, profile: profile, copyright: marker.map { "Copyright \($0)" })
    }

    func testRepeatedWritesAndClearKeepOpaqueContactFieldsAndEraseAllOldValues() throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let structures = [
            """
            <Iptc4xmpCore:CreatorContactInfo rdf:parseType="Resource"
                Iptc4xmpCore:CiTelWork="KEEP_PHONE" Iptc4xmpCore:CiAdrCity="KEEP_CITY"
                Iptc4xmpCore:CiEmailWork="ORIGINAL_EMAIL@example.invalid">
                <custom:Routing><rdf:Description custom:Door="KEEP_CUSTOM_DOOR"/></custom:Routing>
            </Iptc4xmpCore:CreatorContactInfo>
            """,
            """
            <Iptc4xmpCore:CreatorContactInfo><rdf:Description
                Iptc4xmpCore:CiTelWork="KEEP_PHONE" Iptc4xmpCore:CiAdrCity="KEEP_CITY"
                Iptc4xmpCore:CiEmailWork="ORIGINAL_EMAIL@example.invalid" custom:Door="KEEP_CUSTOM_DOOR"/>
            </Iptc4xmpCore:CreatorContactInfo>
            """,
            """
            <Iptc4xmpCore:CreatorContactInfo rdf:parseType="Resource">
                <Iptc4xmpCore:CiTelWork>KEEP_PHONE</Iptc4xmpCore:CiTelWork>
                <Iptc4xmpCore:CiAdrCity>KEEP_CITY</Iptc4xmpCore:CiAdrCity>
                <Iptc4xmpCore:CiEmailWork>ORIGINAL_EMAIL@example.invalid</Iptc4xmpCore:CiEmailWork>
                <custom:Door>KEEP_CUSTOM_DOOR</custom:Door>
            </Iptc4xmpCore:CreatorContactInfo>
            """
        ]
        for (index, contact) in structures.enumerated() {
            let (original, strip) = fixture(packet: packet(contact: contact))
            let source = directory.appendingPathComponent("source-\(index).tiff")
            try original.write(to: source)
            var previous = source
            for (step, marker) in ["FIRST_UNIQUE_AUTHOR", "SECOND_UNIQUE_AUTHOR", nil].enumerated() {
                let output = directory.appendingPathComponent("\(index)-\(step).tiff")
                try TIFFMetadataDirectoryWriter.write(sourceURL: previous, outputURL: output, edits: [try edit(marker: marker)])
                let data = try Data(contentsOf: output), text = String(decoding: data, as: UTF8.self)
                XCTAssertEqual(data.subdata(in: strip), pixels)
                for preserved in ["KEEP_PHONE", "KEEP_CITY", "KEEP_CUSTOM_DOOR", "KEEP_READABLE_PHONE", "KEEP_UNRELATED_TAG"] {
                    XCTAssertTrue(text.contains(preserved), "Dropped \(preserved), structure \(index), step \(step)")
                }
                XCTAssertFalse(text.contains("ORIGINAL_EMAIL@example.invalid"))
                XCTAssertFalse(text.contains("ORIGINAL_CONTACT@example.invalid"))
                if marker == nil {
                    XCTAssertFalse(text.contains("FIRST_UNIQUE_AUTHOR"))
                    XCTAssertFalse(text.contains("SECOND_UNIQUE_AUTHOR"))
                    let image = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
                    let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
                    XCTAssertNil(properties[kCGImagePropertyGPSDictionary as String])
                }
                XCTAssertEqual(try Data(contentsOf: source), original)
                previous = output
            }
        }
    }

    func testAuthorOnlyPreservesXMPOnlyCopyrightAfterLegacyIPTCBylineRemoval() throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let oldAuthor = "OLD_LEGACY_BYLINE", newAuthor = "NEW_AUTHOR_ONLY"
        let rights = "© 2025 KEEP_DISABLED_RIGHTS"
        let xmp = Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/" dc:rights="\(rights)">
        <dc:creator><rdf:Seq><rdf:li>\(oldAuthor)</rdf:li></rdf:Seq></dc:creator>
        <Iptc4xmpCore:CreatorContactInfo><rdf:Description
            Iptc4xmpCore:CiEmailWork="keep@example.invalid" Iptc4xmpCore:CiUrlWork="https://example.invalid/keep"
            Iptc4xmpCore:CiTelWork="KEEP_UNMANAGED_PHONE"/></Iptc4xmpCore:CreatorContactInfo>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
        // UTF-8 marker and IIM version remain after the only Byline is removed.
        let iim = Data([0x1c,1,90,0,3,0x1b,0x25,0x47,0x1c,2,0,0,2,0,4,
            0x1c,2,80,0,UInt8(oldAuthor.utf8.count)]) + Data(oldAuthor.utf8)
        let (original, strip) = fixture(packet: xmp, iim: iim)
        let source = directory.appendingPathComponent("legacy.tiff"), output = directory.appendingPathComponent("author-only.tiff")
        try original.write(to: source)
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(image, 0, nil))
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(metadata, nil, "dc:rights[x-default]" as CFString) as String?, rights)
        let desired = try XCTUnwrap(CGImageMetadataCreateMutableCopy(metadata))
        CGImageMetadataRemoveTagWithPath(desired, nil, "tiff:Artist" as CFString)
        CGImageMetadataRemoveTagWithPath(desired, nil, "dc:creator" as CFString)
        let creator = try XCTUnwrap(CGImageMetadataTagCreate(kCGImageMetadataNamespaceDublinCore,
            kCGImageMetadataPrefixDublinCore, "creator" as CFString, .arrayOrdered, [newAuthor] as NSArray))
        XCTAssertTrue(CGImageMetadataSetTagWithPath(desired, nil, "dc:creator" as CFString, creator))
        let profile = MetadataProfile(author: newAuthor, email: "", website: "", copyrightOverride: "",
            isCopyrightEnabled: false, cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        try TIFFMetadataDirectoryWriter.write(sourceURL: source, outputURL: output,
            edits: [.init(metadata: desired, point: nil, clearScope: nil, profile: profile, copyright: nil)])
        let updated = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let actual = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(updated, 0, nil))
        XCTAssertTrue(PhotoMetadataOutputValidation.preservesRequestedMetadata(desired, in: actual))
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(actual, nil, "dc:rights[x-default]" as CFString) as String?, rights)
        XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(actual, nil, "dc:creator[0]" as CFString) as String?, newAuthor)
        let written = try Data(contentsOf: output)
        XCTAssertEqual(written.subdata(in: strip), pixels)
        XCTAssertNil(written.range(of: Data(oldAuthor.utf8)))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testRejectsMetadataAliasingPixelsWithoutPublishingOutput() throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("alias.tiff"), output = directory.appendingPathComponent("output.tiff")
        let original = fixture(aliasedArtist: true).0
        try original.write(to: source)
        XCTAssertThrowsError(try TIFFMetadataDirectoryWriter.write(sourceURL: source, outputURL: output, edits: [try edit(marker: nil)]))
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testRejectsCyclicDirectoriesAndExcessiveXMPNestingWithoutPublishingOutput() throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        var cycle = fixture().0
        cycle.replaceSubrange(118..<122, with: little(8, 4))
        let deep = Data(("<r>" + String(repeating: "<a>", count: 130) + "x"
            + String(repeating: "</a>", count: 130) + "</r>").utf8)
        let oversized = Data(repeating: 0x20, count: 16 * 1024 * 1024 + 1)
        for (name, data) in [("cycle", cycle), ("deep", fixture(packet: deep).0), ("large", fixture(packet: oversized).0)] {
            let source = directory.appendingPathComponent("\(name).tiff"), output = directory.appendingPathComponent("\(name)-out.tiff")
            try data.write(to: source)
            XCTAssertThrowsError(try TIFFMetadataDirectoryWriter.write(sourceURL: source, outputURL: output, edits: [try edit(marker: nil)]))
            XCTAssertEqual(try Data(contentsOf: source), data)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }
}

extension TIFFMetadataSafetyRegressionTests {
    private func undoChange(original: String, current: String, version: TimeInterval)
        -> PhotoLibraryAssetReplacement.Change {
        let originalState = PhotoLibraryAssetReplacement.State(identifier: original,
            modificationDate: Date(timeIntervalSince1970: version - 1))
        let currentState = PhotoLibraryAssetReplacement.State(identifier: current,
            modificationDate: Date(timeIntervalSince1970: version))
        // No resource or PhotoKit request participates in these state tests.
        let unusedDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnusedUndoState-\(UUID().uuidString)")
        let backup = PhotoLibraryAssetReplacement.Backup(original: originalState,
            resources: [], directory: unusedDirectory)
        return PhotoLibraryAssetReplacement.Change(backup: backup, current: currentState,
            appliedResources: [])
    }

    func testBatchUndoRejectsOverlappingAssetDependenciesAndKeepsBothBackups() async {
        let batch = PhotoEditUndoBatch()
        let first = undoChange(original: "original-A", current: "edited-A", version: 10)
        let second = undoChange(original: "edited-A", current: "newer-A", version: 20)
        batch.recordRecreatedLibraryAsset(first)
        batch.recordRecreatedLibraryAsset(second)
        let report = await batch.undo()
        XCTAssertEqual(report.restoredCount, 0)
        XCTAssertEqual(report.remainingCount, 2)
        XCTAssertEqual(report.errors, [PhotoEditUndoBatch.UndoError.overlappingLibraryItems.localizedDescription])
        XCTAssertTrue(report.libraryIdentifierChanges.isEmpty)
        XCTAssertEqual(first.current.identifier, "edited-A")
        XCTAssertEqual(second.current.identifier, "newer-A")
        XCTAssertEqual(batch.changeCount, 2)
        XCTAssertEqual(PhotoEditUndoBatch.overlappingLibraryEntries([
            ["same-current"], ["same-current"], ["unrelated-original", "unrelated-current"], []
        ]), [0, 1])
    }

    func testCancelledBatchUndoKeepsUncommittedEntriesWithoutPhotosRequests() async {
        let batch = PhotoEditUndoBatch()
        let first = undoChange(original: "original-A", current: "edited-A", version: 10)
        let second = undoChange(original: "original-B", current: "edited-B", version: 20)
        batch.recordRecreatedLibraryAsset(first)
        batch.recordRecreatedLibraryAsset(second)
        let report = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await batch.undo()
        }.value
        XCTAssertEqual(report.restoredCount, 0)
        XCTAssertEqual(report.remainingCount, 2)
        XCTAssertTrue(report.errors.isEmpty)
        XCTAssertTrue(report.libraryIdentifierChanges.isEmpty)
        XCTAssertEqual(first.current.identifier, "edited-A")
        XCTAssertEqual(second.current.identifier, "edited-B")
        XCTAssertTrue(batch.hasChanges)
    }

    func testRecreatedBatchUndoRecordsEveryCommittedIDBeforeReadback() {
        let batch = PhotoEditUndoBatch()
        let first = undoChange(original: "original-A", current: "edited-A", version: 10)
        let second = undoChange(original: "original-B", current: "edited-B", version: 20)
        let firstBackup = first.backup, secondBackup = second.backup
        batch.recordRecreatedLibraryAsset(first)
        batch.recordRecreatedLibraryAsset(second)
        first.recordCommittedUndo(.init(identifier: "restored-A", modificationDate: nil))
        second.recordCommittedUndo(.init(identifier: "restored-B", modificationDate: nil))
        XCTAssertEqual(batch.replacementIdentifiers, ["original-A": "restored-A", "original-B": "restored-B"])
        XCTAssertEqual(first.committedUndoIdentifierChanges,
            ["original-A": "restored-A", "edited-A": "restored-A"])
        XCTAssertEqual(second.committedUndoIdentifierChanges,
            ["original-B": "restored-B", "edited-B": "restored-B"])
        XCTAssertNil(first.current.modificationDate)
        XCTAssertNil(second.current.modificationDate)
        XCTAssertTrue(first.backup === firstBackup)
        XCTAssertTrue(second.backup === secondBackup)
        XCTAssertEqual(batch.changeCount, 2, "An unverified commit keeps both recovery entries")

        first.recordCommittedUndo(.init(identifier: "retry-A", modificationDate: nil))
        XCTAssertEqual(first.committedUndoIdentifierChanges,
            ["original-A": "retry-A", "edited-A": "retry-A", "restored-A": "retry-A"])
        XCTAssertEqual(second.current.identifier, "restored-B")
    }

    @MainActor
    func testPartialBatchUndoHistoryRemapsAllCommittedIDsButRebasesOnlyVerifiedMembers() {
        let earlier = PhotoEditUndoBatch(), pending = PhotoEditUndoBatch()
        let earlierA = undoChange(original: "original-A", current: "edited-A", version: 10)
        let earlierB = undoChange(original: "original-B", current: "edited-B", version: 20)
        earlier.recordRecreatedLibraryAsset(earlierA)
        earlier.recordRecreatedLibraryAsset(earlierB)
        let verified = undoChange(original: "edited-A", current: "newer-A", version: 30)
        let unverified = undoChange(original: "edited-B", current: "newer-B", version: 40)
        let verifiedDate = Date(timeIntervalSince1970: 50)
        verified.recordCommittedUndo(.init(identifier: "restored-A", modificationDate: verifiedDate))
        unverified.recordCommittedUndo(.init(identifier: "restored-B", modificationDate: nil))
        // The verified member was consumed by undo; the failed member remains
        // on top with its backup and unknown readback version.
        pending.recordRecreatedLibraryAsset(unverified)
        let history = PhotoEditUndoHistory()
        history.register(earlier); history.register(pending)
        var changes = verified.committedUndoIdentifierChanges
        changes.merge(unverified.committedUndoIdentifierChanges) { _, new in new }
        let report = PhotoEditUndoBatch.Report(restoredCount: 1, remainingCount: 1,
            errors: ["readback unavailable"],
            restoredLibraryVersions: ["restored-A": .init(modificationDate: verifiedDate, location: nil)],
            libraryIdentifierChanges: changes)
        history.applyUndoReport(report, from: pending)
        XCTAssertEqual(earlierA.current.identifier, "restored-A")
        XCTAssertEqual(earlierB.current.identifier, "restored-B")
        XCTAssertEqual(earlierA.current.modificationDate, verifiedDate)
        XCTAssertEqual(earlierB.current.modificationDate, Date(timeIntervalSince1970: 20),
            "An unverified committed ID must not grant an earlier entry a fresh version token")
        XCTAssertNil(unverified.current.modificationDate)
        XCTAssertTrue(history.currentBatch === pending)
        XCTAssertEqual(history.operationCount, 2)
    }
}

extension TIFFMetadataSafetyRegressionTests {
    func testMatchedJPEGWithLegacyGPSVersionAndSecondEmptyEXIFPreservesBothBlocks() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("legacy-gps-two-exif.jpg")
        let image = try XCTUnwrap(CGImageSourceCreateWithData(fixture().0 as CFData, nil))
        let buffer = try XCTUnwrap(CFDataCreateMutable(nil, 0))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            buffer, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(destination, image, 0, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var base = buffer as Data
        // ImageIO may emit an empty EXIF root for the synthetic base. Remove it
        // so this fixture has exactly the two independent camera blocks below.
        for range in try ExifNumericPreservation.exifRanges(base).reversed() {
            base.removeSubrange((range.lowerBound - 10)..<range.upperBound)
        }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) -> Data {
            var data = little(tag, 2)
            data.append(little(type, 2)); data.append(little(count, 4)); data.append(little(value, 4))
            return data
        }
        var legacy = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
        legacy.append(little(1, 2)); legacy.append(entry(0x8825, 4, 1, 26)); legacy.append(little(0, 4))
        legacy.append(little(5, 2))
        legacy.append(entry(0, 1, 4, 0x0202)) // BYTE[4] GPSVersionID 2.2.0.0.
        legacy.append(entry(1, 2, 2, 78)); legacy.append(entry(2, 5, 3, 92))
        legacy.append(entry(3, 2, 2, 69)); legacy.append(entry(4, 5, 3, 116))
        legacy.append(little(0, 4))
        for value in [31, 1, 12, 1, 0, 1, 121, 1, 24, 1, 0, 1] { legacy.append(little(value, 4)) }
        let empty = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0]) + Data(count: 6)
        var original = Data([0xff, 0xd8])
        for block in [legacy, empty] {
            let length = block.count + 8
            original.append(Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 255)]))
            original.append(Data("Exif\0\0".utf8)); original.append(block)
        }
        original.append(base.dropFirst(2)); try original.write(to: source)
        XCTAssertEqual(try ExifNumericPreservation.exifRanges(original).count, 2)
        let fingerprint = try PhotoSourceFingerprint.capture(at: source)
        defer { XCTAssertEqual(try? PhotoSourceFingerprint.capture(at: source), fingerprint) }

        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let point = LocationPoint(timestamp: date, latitude: 45.68922, longitude: 126.58770,
            altitude: 125, horizontalAccuracy: 8, source: .importedGPX)
        let profile = MetadataProfile(author: "", email: "", website: "", copyrightOverride: "",
            isAuthorEnabled: false, isEmailEnabled: false, isWebsiteEnabled: false, isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "UTC", cameraClockOffsetSeconds: 0, maxMatchInterval: 1)
        let results = await PhotoMetadataService.shared.process(urls: [source], points: [point], profile: profile,
            fallbackCaptureDates: [source: date], preferFallbackCaptureDates: [source], outputDirectory: directory)
        guard case .success(let output?, _, _, _, true, .photo) = try XCTUnwrap(results.first).outcome else {
            return XCTFail("Legacy-version multi-EXIF JPEG match failed: \(results)")
        }
        let written = try Data(contentsOf: output)
        let blocks = try ExifNumericPreservation.exifRanges(written).map { written.subdata(in: $0) }
        XCTAssertEqual(blocks.count, 2)
        // Read native fields directly: ImageIO's merged XMP tree would hide a
        // stale coordinate or a changed version in the second independent root.
        func nativeGPS(_ block: Data) throws -> (version: Data?, latitude: Double, longitude: Double) {
            let isLittle = block[0] == 0x49
            func word(_ offset: Int, _ count: Int) throws -> Int {
                guard offset >= 0, offset <= block.count - count else { throw CocoaError(.fileReadCorruptFile) }
                return (0..<count).reduce(0) { result, index in
                    (result << 8) | Int(block[offset + (isLittle ? count - index - 1 : index)])
                }
            }
            let root = try word(4, 4)
            var gps: Int?
            for index in 0..<(try word(root, 2)) {
                let offset = root + 2 + index * 12
                if try word(offset, 2) == 0x8825 { gps = try word(offset + 8, 4) }
            }
            let gpsOffset = try XCTUnwrap(gps)
            var version: Data?, latitude: Double?, longitude: Double?
            for index in 0..<(try word(gpsOffset, 2)) {
                let offset = gpsOffset + 2 + index * 12
                let tag = try word(offset, 2), type = try word(offset + 2, 2), count = try word(offset + 4, 4)
                if tag == 0 {
                    XCTAssertEqual(type, 1); XCTAssertEqual(count, 4)
                    version = block.subdata(in: (offset + 8)..<(offset + 12))
                } else if tag == 2 || tag == 4 {
                    XCTAssertEqual(type, 5); XCTAssertEqual(count, 3)
                    let start = try word(offset + 8, 4)
                    var value = 0.0
                    for component in 0..<3 {
                        let numerator = try word(start + component * 8, 4)
                        let denominator = try word(start + component * 8 + 4, 4)
                        guard denominator > 0 else { throw CocoaError(.fileReadCorruptFile) }
                        value += Double(numerator) / Double(denominator) / [1.0, 60.0, 3600.0][component]
                    }
                    if tag == 2 { latitude = value } else { longitude = value }
                }
            }
            return (version, try XCTUnwrap(latitude), try XCTUnwrap(longitude))
        }
        for (index, block) in blocks.enumerated() {
            let gps = try nativeGPS(block)
            XCTAssertEqual(gps.latitude, point.latitude, accuracy: 0.000001)
            XCTAssertEqual(gps.longitude, point.longitude, accuracy: 0.000001)
            if index == 0 { XCTAssertEqual(gps.version, Data([2, 2, 0, 0])) }
        }
        try PhotoLibraryImagePreservation.verify(sourceURL: source, outputURL: output)
    }
}
