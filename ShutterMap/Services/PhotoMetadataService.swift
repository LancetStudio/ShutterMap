import AVFoundation
import CoreGraphics
import CoreLocation
import CoreMedia
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Observation
import Photos
import UniformTypeIdentifiers
import zlib

/// Transplants the edited EXIF/XMP into the original HEIF container. Image item
/// IDs, encoded bytes, properties, references, auxiliary images and private boxes
/// stay original. A new meta box and metadata mdat are appended, so absolute
/// image allocations do not move; idat-relative allocations remain relative.
enum HEIFOriginalContainerPreservation {
    private typealias Failure = EXIFOriginalDirectoryPreservation.Failure
    private struct Box {
        let start: Int
        let body: Range<Int>
        let type: String
        let open: Bool
        var range: Range<Int> { start..<body.upperBound }
    }
    private struct Entry {
        let id: Int
        let type: String
        let xmp: Bool
        let box: Box
    }
    private struct Extent {
        let method: Int
        let range: Range<Int>
    }
    private struct Item {
        let id: Int
        let extents: [Extent]
    }
    private struct Container {
        let data: Data
        let top: [Box]
        let meta: Box
        let children: [Box]
        let info: Box
        let location: Box
        let entries: [Entry]
        let items: [Item]
        let primaryID: Int
        let descriptionTargets: [Int:Set<Int>]
        let idat: Box?
        // HDR gain maps have their own XMP. Only metadata describing the
        // primary image (or a sole legacy unassociated item) is editable.
        private func describesPrimary(_ entry: Entry) -> Bool {
            let targets = descriptionTargets[entry.id] ?? []
            return targets.isEmpty || targets.contains(primaryID)
        }
        var exif: [Entry] { entries.filter { $0.type == "Exif" && describesPrimary($0) } }
        var xmp: [Entry] { entries.filter { $0.xmp && describesPrimary($0) } }
        func payload(_ entry: Entry) throws -> Data {
            guard let item = items.first(where: { $0.id == entry.id }) else { throw Failure.invalid }
            var result = Data()
            for extent in item.extents {
                guard extent.range.count <= 16 * 1024 * 1024 - result.count else { throw Failure.unsupported }
                result.append(data.subdata(in: extent.range))
            }
            return result
        }
    }
    private static func read(_ data: Data, _ offset: Int, _ size: Int) throws -> Int {
        guard (0...8).contains(size), offset >= 0, size <= data.count, offset <= data.count-size else { throw Failure.invalid }
        let value = data[offset..<offset+size].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard value <= UInt64(Int.max) else { throw Failure.invalid }
        return Int(value)
    }
    private static func bytes(_ value: Int, _ size: Int) throws -> Data {
        guard value >= 0, (0...8).contains(size), size == 8 || UInt64(value) < (UInt64(1) << (size * 8)) else { throw Failure.invalid }
        return Data((0..<size).map { UInt8(truncatingIfNeeded: value >> ((size-1-$0)*8)) })
    }
    private static func box(_ type: String, _ payload: Data) throws -> Data {
        guard type.utf8.count == 4, payload.count <= Int(UInt32.max)-8 else { throw Failure.unsupported }
        return try bytes(payload.count+8, 4) + Data(type.utf8) + payload
    }
    private static func boxes(_ data: Data, _ range: Range<Int>) throws -> [Box] {
        guard range.lowerBound >= 0, range.upperBound <= data.count else { throw Failure.invalid }
        var cursor = range.lowerBound
        var result: [Box] = []
        while cursor < range.upperBound {
            guard result.count < 100_000, range.upperBound-cursor >= 8 else { throw Failure.invalid }
            let short = try read(data,cursor,4), header = short == 1 ? 16 : 8
            guard header <= range.upperBound-cursor else { throw Failure.invalid }
            let size = try short == 0 ? range.upperBound-cursor : short == 1 ? read(data,cursor+8,8) : short
            guard size >= header, size <= range.upperBound-cursor else { throw Failure.invalid }
            result.append(Box(start: cursor, body: cursor+header..<cursor+size,
                type: String(decoding:data[cursor+4..<cursor+8],as:UTF8.self), open:short == 0))
            cursor += size
        }
        return result
    }
    private static func sealedBox(_ data: Data, _ value: Box) throws -> Data {
        var result = data.subdata(in:value.range)
        if value.open { result.replaceSubrange(0..<4,with:try bytes(result.count,4)) }
        return result
    }
    private static func one(_ type: String, in boxes: [Box]) throws -> Box {
        let found = boxes.filter { $0.type == type }
        guard found.count == 1 else { throw Failure.invalid }
        return found[0]
    }
    private static func parse(_ data: Data) throws -> Container {
        let top = try boxes(data,0..<data.count)
        guard top.first?.type == "ftyp" else { throw Failure.invalid }
        let meta = try one("meta",in:top)
        guard meta.body.count >= 4, try read(data,meta.body.lowerBound,4) == 0 else { throw Failure.unsupported }
        let children = try boxes(data,meta.body.lowerBound+4..<meta.body.upperBound)
        let info = try one("iinf",in:children), location = try one("iloc",in:children)
        let primary = try one("pitm",in:children)
        guard primary.body.count >= 6 else { throw Failure.invalid }
        let primaryVersion = try read(data,primary.body.lowerBound,1)
        guard primaryVersion <= 1, primary.body.count == (primaryVersion == 0 ? 6 : 8) else { throw Failure.unsupported }
        let primaryID = try read(data,primary.body.lowerBound+4,primaryVersion == 0 ? 2 : 4)
        guard info.body.count >= 6 else { throw Failure.invalid }
        let infoVersion = try read(data,info.body.lowerBound,1)
        guard infoVersion <= 1 else { throw Failure.unsupported }
        let infoCountWidth = infoVersion == 0 ? 2 : 4
        guard info.body.count >= 4+infoCountWidth else { throw Failure.invalid }
        let infoCount = try read(data,info.body.lowerBound+4,infoCountWidth)
        let infoBoxes = try boxes(data,info.body.lowerBound+4+infoCountWidth..<info.body.upperBound)
        guard infoCount <= 100_000, infoBoxes.count == infoCount else { throw Failure.invalid }
        var entries: [Entry] = [], usedIDs = Set<Int>()
        for entry in infoBoxes {
            guard entry.type == "infe", entry.body.count >= 12 else { throw Failure.unsupported }
            let version = try read(data,entry.body.lowerBound,1)
            guard version == 2 || version == 3 else { throw Failure.unsupported }
            let width = version == 2 ? 2 : 4
            let id = try read(data,entry.body.lowerBound+4,width)
            guard usedIDs.insert(id).inserted else { throw Failure.invalid }
            let typePosition = entry.body.lowerBound+4+width+2
            guard typePosition+4 < entry.body.upperBound else { throw Failure.invalid }
            let type = String(decoding:data[typePosition..<typePosition+4],as:UTF8.self)
            var xmp = false
            if type == "mime" {
                let nameStart = typePosition+4
                guard let nameEnd = data[nameStart..<entry.body.upperBound].firstIndex(of:0) else { throw Failure.invalid }
                let mimeStart = nameEnd+1
                guard mimeStart < entry.body.upperBound,
                      let mimeEnd = data[mimeStart..<entry.body.upperBound].firstIndex(of:0) else { throw Failure.invalid }
                xmp = String(decoding:data[mimeStart..<mimeEnd],as:UTF8.self).lowercased() == "application/rdf+xml"
            }
            if type == "Exif" || xmp {
                guard try read(data,entry.body.lowerBound+4+width,2) == 0 else { throw Failure.unsupported }
            }
            entries.append(Entry(id:id,type:type,xmp:xmp,box:entry))
        }
        guard usedIDs.contains(primaryID) else { throw Failure.invalid }
        let idats = children.filter { $0.type == "idat" }
        guard idats.count <= 1 else { throw Failure.unsupported }
        let idat = idats.first
        var cursor = location.body.lowerBound
        func take(_ size: Int) throws -> Int {
            guard cursor <= location.body.upperBound-size else { throw Failure.invalid }
            let result = try read(data,cursor,size); cursor += size; return result
        }
        let version = try take(1); _ = try take(3)
        guard version <= 2 else { throw Failure.unsupported }
        let sizes = try take(1), more = try take(1)
        let os = sizes>>4, ls = sizes&15, bs = more>>4, ix = version == 0 ? 0 : more&15
        guard [os,ls,bs,ix].allSatisfy({ (0...8).contains($0) }) else { throw Failure.unsupported }
        let count = try take(version == 2 ? 4 : 2)
        guard count <= 100_000 else { throw Failure.invalid }
        var items: [Item] = [], locatedIDs = Set<Int>(), total = 0
        for _ in 0..<count {
            let id = try take(version == 2 ? 4 : 2)
            guard usedIDs.contains(id), locatedIDs.insert(id).inserted else { throw Failure.invalid }
            let methodBits = version == 0 ? 0 : try take(2)
            guard methodBits <= 1 else { throw Failure.unsupported }
            let method = methodBits
            let reference = try take(2), base = try take(bs), extentCount = try take(2)
            guard reference == 0, extentCount <= 100_000-total else { throw Failure.unsupported }
            total += extentCount
            var extents: [Extent] = []
            for _ in 0..<extentCount {
                if version != 0 && ix != 0 {
                    guard try take(ix) == 0 else { throw Failure.unsupported }
                }
                let offset = try take(os), length = try take(ls)
                let origin: Int
                if method == 0 { origin = 0 }
                else { guard let idat else { throw Failure.invalid }; origin = idat.body.lowerBound }
                guard base <= data.count-origin, offset <= data.count-origin-base else { throw Failure.invalid }
                let start = origin+base+offset
                // Zero-length/to-end item allocations are deliberately rejected.
                guard length > 0, length <= data.count-start else { throw Failure.unsupported }
                let range = start..<start+length
                if method == 1 {
                    guard let idat, range.upperBound <= idat.body.upperBound else { throw Failure.invalid }
                }
                extents.append(Extent(method:method,range:range))
            }
            items.append(Item(id:id,extents:extents))
        }
        guard cursor == location.body.upperBound else { throw Failure.invalid }
        var descriptionTargets: [Int:Set<Int>] = [:]
        let referenceContainers = children.filter { $0.type == "iref" }
        guard referenceContainers.count <= 1 else { throw Failure.unsupported }
        if let references = referenceContainers.first {
            guard references.body.count >= 4 else { throw Failure.invalid }
            let referenceVersion = try read(data,references.body.lowerBound,1)
            guard referenceVersion <= 1 else { throw Failure.unsupported }
            let width = referenceVersion == 0 ? 2 : 4
            var totalReferences = 0
            for reference in try boxes(data,references.body.lowerBound+4..<references.body.upperBound) {
                guard reference.body.count >= width+2 else { throw Failure.invalid }
                let from = try read(data,reference.body.lowerBound,width)
                let count = try read(data,reference.body.lowerBound+width,2)
                guard count <= 100_000-totalReferences, reference.body.count == width+2+count*width,
                      usedIDs.contains(from) else { throw Failure.invalid }
                totalReferences += count
                for index in 0..<count {
                    let target = try read(data,reference.body.lowerBound+width+2+index*width,width)
                    guard usedIDs.contains(target) else { throw Failure.invalid }
                    if reference.type == "cdsc" { descriptionTargets[from,default:[]].insert(target) }
                }
            }
        }
        let result = Container(data:data,top:top,meta:meta,children:children,info:info,location:location,
            entries:entries,items:items,primaryID:primaryID,descriptionTargets:descriptionTargets,idat:idat)
        guard result.exif.count <= 1, result.xmp.count <= 1 else { throw Failure.unsupported }
        return result
    }
    private static func newInfo(id: Int, exif: Bool) throws -> Data {
        var payload = Data([3,0,0,0])
        payload.append(try bytes(id,4)); payload.append(Data(count:2))
        payload.append(Data((exif ? "Exif" : "mime").utf8)); payload.append(0)
        if !exif { payload.append(Data("application/rdf+xml".utf8)); payload.append(0); payload.append(0) }
        return try box("infe",payload)
    }
    private static func rebuiltReferences(_ source: Container, removed: Set<Int>, added: [Int]) throws -> Data? {
        let containers = source.children.filter { $0.type == "iref" }
        guard containers.count <= 1 else { throw Failure.unsupported }
        var result = Data([1,0,0,0])
        if let refs = containers.first {
            guard refs.body.count >= 4 else { throw Failure.invalid }
            let version = try read(source.data,refs.body.lowerBound,1)
            guard version <= 1 else { throw Failure.unsupported }
            let width = version == 0 ? 2 : 4
            for ref in try boxes(source.data,refs.body.lowerBound+4..<refs.body.upperBound) {
                guard ref.body.count >= width+2 else { throw Failure.invalid }
                let from = try read(source.data,ref.body.lowerBound,width)
                let count = try read(source.data,ref.body.lowerBound+width,2)
                guard count <= 100_000, ref.body.count == width+2+count*width else { throw Failure.invalid }
                var targets: [Int] = []
                for index in 0..<count {
                    let target = try read(source.data,ref.body.lowerBound+width+2+index*width,width)
                    if !removed.contains(target) { targets.append(target) }
                }
                if removed.contains(from) || targets.isEmpty { continue }
                var payload = try bytes(from,4)+bytes(targets.count,2)
                for target in targets { payload.append(try bytes(target,4)) }
                result.append(try box(ref.type,payload))
            }
        }
        for id in added {
            let payload = try bytes(id,4)+bytes(1,2)+bytes(source.primaryID,4)
            result.append(try box("cdsc",payload))
        }
        return result.count == 4 ? nil : try box("iref",result)
    }
    private static func rebuiltProperties(_ source: Container, _ property: Box, removing removed: Set<Int>) throws -> Data {
        var payload = Data()
        for child in try boxes(source.data,property.body) {
            guard child.type == "ipma", !removed.isEmpty else {
                payload.append(try sealedBox(source.data,child)); continue
            }
            guard child.body.count >= 8 else { throw Failure.invalid }
            let version = try read(source.data,child.body.lowerBound,1)
            let flags = try read(source.data,child.body.lowerBound+1,3)
            guard version <= 1, flags <= 1 else { throw Failure.unsupported }
            let width = version == 0 ? 2 : 4, associationWidth = flags == 0 ? 1 : 2
            let count = try read(source.data,child.body.lowerBound+4,4)
            guard count <= 100_000 else { throw Failure.invalid }
            var cursor = child.body.lowerBound+8, kept = Data(), keptCount = 0
            for _ in 0..<count {
                let start = cursor
                guard cursor <= child.body.upperBound-width-1 else { throw Failure.invalid }
                let id = try read(source.data,cursor,width), associations = try read(source.data,cursor+width,1)
                cursor += width+1
                guard associations*associationWidth <= child.body.upperBound-cursor else { throw Failure.invalid }
                cursor += associations*associationWidth
                if !removed.contains(id) { kept.append(source.data.subdata(in:start..<cursor)); keptCount += 1 }
            }
            guard cursor == child.body.upperBound else { throw Failure.invalid }
            var content = source.data.subdata(in:child.body.lowerBound..<child.body.lowerBound+4)
            content.append(try bytes(keptCount,4)); content.append(kept)
            payload.append(try box("ipma",content))
        }
        return try box("iprp",payload)
    }
    static func primaryEXIFTIFF(in data: Data) throws -> Data? {
        let container = try parse(data)
        guard let entry = container.exif.first else { return nil }
        let payload = try container.payload(entry)
        guard payload.count >= 12 else { throw Failure.invalid }
        let offset = try read(payload, 0, 4)
        guard offset <= payload.count - 12 else { throw Failure.invalid }
        return payload.subdata(in: offset + 4..<payload.count)
    }
    static func primaryXMPPackets(in data: Data) throws -> [Data] {
        let container = try parse(data)
        return try container.xmp.map { try container.payload($0) }
    }
    static func transplant(source: Data, donor: Data, mergedTIFF: Data?, primaryXMP: Data? = nil) throws -> Data {
        let original = try parse(source), edited = try parse(donor)
        var exifPayload = try edited.exif.first.map { try edited.payload($0) }
        if let mergedTIFF {
            guard !mergedTIFF.isEmpty, mergedTIFF.count <= 16*1024*1024 else { throw Failure.invalid }
            exifPayload = Data(count:4)+mergedTIFF
        }
        if let primaryXMP {
            guard !primaryXMP.isEmpty, primaryXMP.count <= 16*1024*1024,
                  CGImageMetadataCreateFromXMPData(primaryXMP as CFData) != nil else { throw Failure.invalid }
        }
        let xmpPayload = try primaryXMP ?? edited.xmp.first.map { try edited.payload($0) }
        if let exifPayload {
            guard exifPayload.count >= 12 else { throw Failure.invalid }
            let offset = try read(exifPayload,0,4)
            guard offset <= exifPayload.count-12 else { throw Failure.invalid }
            let header = exifPayload.subdata(in:offset+4..<offset+8)
            guard header == Data([0x49,0x49,42,0]) || header == Data([0x4d,0x4d,0,42]) else { throw Failure.invalid }
        }
        let oldManaged = original.exif+original.xmp
        let managedIDs = Set(oldManaged.map(\.id))
        let protected = original.items.filter { !managedIDs.contains($0.id) }.flatMap(\.extents).map(\.range)
        let retired = original.items.filter { managedIDs.contains($0.id) }.flatMap(\.extents).map(\.range)
        guard !retired.contains(where: { r in protected.contains(where: { $0.overlaps(r) }) }) else { throw Failure.invalid }
        // Metadata may occupy only an mdat payload or the meta's idat payload.
        // Never zero an allocation overlapping any container header/table.
        for r in retired {
            guard original.top.contains(where: { $0.type == "mdat" && $0.body.lowerBound <= r.lowerBound && r.upperBound <= $0.body.upperBound }) ||
                  original.idat.map({ $0.body.lowerBound <= r.lowerBound && r.upperBound <= $0.body.upperBound }) == true else { throw Failure.unsupported }
        }
        var nextID = original.entries.map(\.id).max() ?? 0
        func allocate() throws -> Int {
            guard nextID < Int(UInt32.max) else { throw Failure.unsupported }
            nextID += 1; return nextID
        }
        var replacements: [(id:Int, payload:Data, exif:Bool, added:Bool)] = []
        if let exifPayload {
            let previous = original.exif.first
            replacements.append((try previous?.id ?? allocate(), exifPayload, true, previous == nil))
        }
        if let xmpPayload {
            let previous = original.xmp.first
            replacements.append((try previous?.id ?? allocate(), xmpPayload, false, previous == nil))
        }
        let replacementIDs = Set(replacements.map(\.id))
        let removed = managedIDs.subtracting(replacementIDs)
        let added = replacements.filter(\.added).map(\.id)
        var output = source
        if let last = original.top.last, last.open {
            output.replaceSubrange(last.start..<last.start+4,with:try bytes(last.range.count,4))
        }
        // Retire the old index without moving any item allocations. Its idat
        // image data stays present; the new index also copies idat verbatim.
        output.replaceSubrange(original.meta.start+4..<original.meta.start+8,with:Data("free".utf8))
        for r in retired { output.replaceSubrange(r,with:Data(count:r.count)) }
        var metadata = Data(), allocations: [Int:Range<Int>] = [:]
        for item in replacements {
            let start = source.count+8+metadata.count
            allocations[item.id] = start..<start+item.payload.count
            metadata.append(item.payload)
        }
        output.append(try box("mdat",metadata))
        var infoPayload = Data([1,0,0,0])
        let retainedEntries = original.entries.filter { !removed.contains($0.id) }
        infoPayload.append(try bytes(retainedEntries.count+added.count,4))
        for entry in retainedEntries { infoPayload.append(try sealedBox(source,entry.box)) }
        for item in replacements where item.added { infoPayload.append(try newInfo(id:item.id,exif:item.exif)) }
        let info = try box("iinf",infoPayload)
        var locationPayload = Data([2,0,0,0,0x88,0])
        let retainedItems = original.items.filter { !managedIDs.contains($0.id) }
        locationPayload.append(try bytes(retainedItems.count+replacements.count,4))
        for item in retainedItems {
            let methods = Set(item.extents.map(\.method))
            guard methods.count <= 1 else { throw Failure.unsupported }
            let method = methods.first ?? 0
            locationPayload.append(try bytes(item.id,4)); locationPayload.append(try bytes(method,2))
            locationPayload.append(Data(count:2)); locationPayload.append(try bytes(item.extents.count,2))
            for extent in item.extents {
                let offset = method == 0 ? extent.range.lowerBound : extent.range.lowerBound-(original.idat?.body.lowerBound ?? 0)
                locationPayload.append(try bytes(offset,8)); locationPayload.append(try bytes(extent.range.count,8))
            }
        }
        for item in replacements {
            guard let range = allocations[item.id] else { throw Failure.invalid }
            locationPayload.append(try bytes(item.id,4)); locationPayload.append(Data(count:4))
            locationPayload.append(try bytes(1,2)); locationPayload.append(try bytes(range.lowerBound,8)); locationPayload.append(try bytes(range.count,8))
        }
        let location = try box("iloc",locationPayload)
        let references = try rebuiltReferences(original,removed:removed,added:added)
        var metaPayload = source.subdata(in:original.meta.body.lowerBound..<original.meta.body.lowerBound+4)
        var hadReferences = false
        for child in original.children {
            switch child.type {
            case "iinf": metaPayload.append(info)
            case "iloc": metaPayload.append(location)
            case "iref":
                if let references { metaPayload.append(references) }; hadReferences = true
            case "iprp": metaPayload.append(try rebuiltProperties(original,child,removing:removed))
            case "idat":
                // Any erased metadata that shared idat is erased in this copy,
                // while all overlapping image allocations were rejected above.
                metaPayload.append(try sealedBox(output,child))
            default: metaPayload.append(try sealedBox(source,child))
            }
        }
        if !hadReferences, let references { metaPayload.append(references) }
        output.append(try box("meta",metaPayload))
        let verified = try parse(output)
        guard verified.primaryID == original.primaryID else { throw Failure.invalid }
        for item in retainedItems {
            guard let after = verified.items.first(where: { $0.id == item.id }), after.extents.count == item.extents.count else { throw Failure.invalid }
            for (before,after) in zip(item.extents,after.extents) {
                guard source.subdata(in:before.range) == output.subdata(in:after.range) else { throw Failure.invalid }
            }
        }
        for item in replacements {
            guard let entry = verified.entries.first(where: { $0.id == item.id }), try verified.payload(entry) == item.payload else { throw Failure.invalid }
        }
        return output
    }
}

/// Merge the camera's original EXIF and keep its HEIF image container intact.
/// ImageIO supplies the edited metadata, but must not replace image resources.
enum HEIFNativeEXIFPreservation {
    static func preserve(sourceURL: URL, outputURL: URL, editedMetadata: CGImageMetadata? = nil) throws {
        let source = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        guard source.count >= 12, source[4..<8].elementsEqual(Data("ftyp".utf8)) else { return }
        let donor = try Data(contentsOf: outputURL)
        let originals = try ExifNumericPreservation.exifRanges(source)
        let donors = try ExifNumericPreservation.exifRanges(donor)
        guard originals.count <= 1, donors.count <= 1 else {
            throw EXIFOriginalDirectoryPreservation.Failure.unsupported
        }
        let emptyTIFF = Data([0x49,0x49,42,0,8,0,0,0,0,0,0,0,0,0])
        let merged: Data?
        if let original = originals.first {
            // When the edited EXIF is empty, retain the original camera fields
            // and remove only the managed fields from its original directories.
            merged = try EXIFOriginalDirectoryPreservation.mergeTIFF(source: source.subdata(in: original),
                donor: donors.first.map { donor.subdata(in: $0) } ?? emptyTIFF)
        } else if editedMetadata != nil, let generated = donors.first {
            // A camera may store all capture fields in XMP. Add only the
            // requested native GPS/author/copyright fields, rather than creating
            // new EXIF aliases that change how the existing XMP is read back.
            merged = try EXIFOriginalDirectoryPreservation.mergeTIFF(source: emptyTIFF,
                donor: donor.subdata(in: generated))
        } else { merged = nil }
        // ImageIO's HEIF writer can omit valid camera XMP fields or move their
        // aliases. Keep the complete edited semantic tree instead of its lossy
        // donor packet; the original encoded image items still stay untouched.
        var primaryXMP: Data?
        if let editedMetadata {
            if let packet = CGImageMetadataCreateXMPData(editedMetadata, nil) {
                primaryXMP = packet as Data
            } else if (CGImageMetadataCopyTags(editedMetadata) as? [CGImageMetadataTag])?.isEmpty == false {
                throw EXIFOriginalDirectoryPreservation.Failure.invalid
            }
        }
        let output = try HEIFOriginalContainerPreservation.transplant(source: source, donor: donor,
            mergedTIFF: merged, primaryXMP: primaryXMP)
        if let merged {
            let ranges = try ExifNumericPreservation.exifRanges(output)
            guard ranges.count == 1, output.subdata(in: ranges[0]) == merged else {
                throw EXIFOriginalDirectoryPreservation.Failure.invalid
            }
        }
        if output != donor { try output.write(to: outputURL, options: .atomic) }
    }
}

/// Update classic TIFF directories without asking ImageIO to render/re-encode
/// strips, tiles, palette images or additional pages. Native camera fields and
/// image allocations keep their original bytes and absolute offsets.
enum TIFFMetadataDirectoryWriter {
    enum Failure: LocalizedError {
        case invalid, unsupported
        var errorDescription: String? { L10n.text("无法安全更新 TIFF 信息，原文件未修改。") }
    }
    struct Edit {
        let metadata: CGImageMetadata
        let point: LocationPoint?
        let clearScope: PhotoMetadataClearScope?
        let profile: MetadataProfile?
        let copyright: String?
    }
    private struct Entry { let tag: Int; let type: Int; let count: Int; let bytes: Data; let value: Data; let external: Range<Int>? }
    private struct Directory { let entries: [Entry]; let next: Int; let range: Range<Int> }
    private struct TIFF {
        let data: Data
        let little: Bool
        init(_ data: Data) throws {
            guard data.count >= 8, data.prefix(2) == Data([0x49,0x49]) || data.prefix(2) == Data([0x4d,0x4d]) else { throw Failure.invalid }
            self.data = data; little = data[0] == 0x49
            guard try read(2,2) == 42 else { throw Failure.unsupported }
        }
        func read(_ offset: Int, _ size: Int) throws -> Int {
            guard offset >= 0, size > 0, size <= 4, offset <= data.count-size else { throw Failure.invalid }
            return (0..<size).reduce(0) { $0 | (Int(data[offset+$1]) << ((little ? $1 : size-1-$1)*8)) }
        }
        func directory(_ offset: Int) throws -> Directory {
            guard offset >= 8 else { throw Failure.invalid }
            let count = try read(offset,2)
            guard count <= 4096, count*12+6 <= data.count-offset else { throw Failure.invalid }
            var entries: [Entry] = []; var tags = Set<Int>()
            for index in 0..<count {
                let start = offset+2+index*12
                let tag = try read(start,2), type = try read(start+2,2), count = try read(start+4,4)
                let unit: Int
                switch type { case 1,2,6,7: unit=1; case 3,8: unit=2; case 4,9,11,13: unit=4; case 5,10,12: unit=8; default: throw Failure.unsupported }
                guard tags.insert(tag).inserted, count <= data.count/unit else { throw Failure.invalid }
                let length = count*unit, position = length <= 4 ? start+8 : try read(start+8,4)
                guard position >= 0, position <= data.count-length, length <= 4 || position >= 8 else { throw Failure.invalid }
                entries.append(Entry(tag: tag, type: type, count: count, bytes: data.subdata(in: start..<start+12),
                    value: data.subdata(in: position..<position+length), external: length > 4 ? position..<position+length : nil))
            }
            return Directory(entries: entries, next: try read(offset+2+count*12,4), range: offset..<offset+count*12+6)
        }
        func integer(_ entry: Entry, _ index: Int = 0) throws -> Int {
            guard [3,4,13].contains(entry.type), index >= 0, index < entry.count else { throw Failure.invalid }
            let size = entry.type == 3 ? 2 : 4
            return (0..<size).reduce(0) { $0 | (Int(entry.value[index*size+$1]) << ((little ? $1 : size-1-$1)*8)) }
        }
        func pages() throws -> [Directory] {
            var result: [Directory] = [], visited = Set<Int>(), offset = try read(4,4)
            while offset != 0 {
                guard result.count < 4096, visited.insert(offset).inserted else { throw Failure.invalid }
                let page = try directory(offset); result.append(page); offset = page.next
            }
            guard !result.isEmpty else { throw Failure.invalid }; return result
        }
    }
    private static func encoded(_ value: Int, _ size: Int, little: Bool) -> Data {
        Data((0..<size).map { UInt8(truncatingIfNeeded: value >> ((little ? $0 : size-1-$0)*8)) })
    }
    private static func managed(_ tag: CGImageMetadataTag) -> Bool {
        let ns = CGImageMetadataTagCopyNamespace(tag) as String? ?? "", name = CGImageMetadataTagCopyName(tag) as String? ?? ""
        if ns == kCGImageMetadataNamespaceExif as String || ns == "http://cipa.jp/exif/1.0/" { return name.hasPrefix("GPS") }
        if ns == kCGImageMetadataNamespaceTIFF as String { return ["Artist","Copyright"].contains(name) }
        if ns == kCGImageMetadataNamespaceDublinCore as String { return ["creator","rights"].contains(name) }
        if ns == kCGImageMetadataNamespaceIPTCCore as String { return ["CreatorContactInfo","CiEmailWork","CiUrlWork","Contact"].contains(name) }
        return ns == kCGImageMetadataNamespaceXMPRights as String && name == "WebStatement"
    }
    static func xmp(original: Data?, desired: CGImageMetadata,
                    mergeIntoPrimaryDescription: Bool = false) throws -> Data? {
        let result = CGImageMetadataCreateMutable()
        var paths: [CFString] = []
        CGImageMetadataEnumerateTagsUsingBlock(result, nil, nil) { path, tag in
            if managed(tag) { paths.append(path) }; return true
        }
        for path in paths { CGImageMetadataRemoveTagWithPath(result, nil, path) }
        var failed = false
        CGImageMetadataEnumerateTagsUsingBlock(desired, nil, nil) { path, tag in
            if managed(tag), !CGImageMetadataSetTagWithPath(result, nil, path, tag) { failed = true }; return true
        }
        guard !failed else { throw Failure.unsupported }
        if (CGImageMetadataCopyTags(result) as? [CGImageMetadataTag] ?? []).isEmpty {
            return try original.map { try mergedXML(original:$0,managedPacket:nil, mergeIntoPrimaryDescription: mergeIntoPrimaryDescription) }
        }
        guard let packet = CGImageMetadataCreateXMPData(result, nil) as Data? else { throw Failure.unsupported }
        return try original.map { try mergedXML(original:$0,managedPacket:packet, mergeIntoPrimaryDescription: mergeIntoPrimaryDescription) } ?? packet
    }
    private final class XMLNode {
        let name: String
        let namespace: String
        var attributes: [String:String]
        var namespaces: [String:String]
        var children: [XMLNode] = []
        var text: String? = nil
        init(name:String,namespace:String,attributes:[String:String],namespaces:[String:String]) {
            self.name=name;self.namespace=namespace;self.attributes=attributes;self.namespaces=namespaces
        }
        var localName:String { String(name.split(separator:":").last ?? "") }
        func serialized() -> String {
            func escape(_ s:String)->String{s.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;").replacingOccurrences(of:">",with:"&gt;").replacingOccurrences(of:"\"",with:"&quot;")}
            func escapeAttr(_ s:String)->String{escape(s).replacingOccurrences(of:"\r",with:"&#xD;").replacingOccurrences(of:"\n",with:"&#xA;").replacingOccurrences(of:"\t",with:"&#x9;")}
            if let text {return escape(text)}
            let attrs=attributes.keys.sorted().map{" \($0)=\"\(escapeAttr(attributes[$0]!))\""}.joined()
            return "<\(name)\(attrs)>"+children.map{$0.serialized()}.joined()+"</\(name)>"
        }
    }
    private final class PacketParser: NSObject, XMLParserDelegate {
        var root:XMLNode?;var stack:[XMLNode]=[];var pending:[String:String]=[:];var invalid=false
        var nodeCount=0;var textBytes=0
        private static let maximumPacketBytes=16*1024*1024
        func parser(_ parser:XMLParser,didStartMappingPrefix prefix:String,toURI namespaceURI:String){pending[prefix]=namespaceURI}
        func parser(_ parser:XMLParser,didStartElement elementName:String,namespaceURI:String?,qualifiedName qName:String?,attributes attributeDict:[String:String]) {
            guard stack.count<128,nodeCount<100_000,attributeDict.count<=1024,pending.count<=1024 else {invalid=true;parser.abortParsing();return}
            nodeCount+=1
            var attrs=attributeDict,ns=stack.last?.namespaces ?? [:]
            for (prefix,uri) in pending{ns[prefix]=uri;attrs[prefix.isEmpty ? "xmlns" : "xmlns:\(prefix)"]=uri};pending=[:]
            let node=XMLNode(name:qName ?? elementName,namespace:namespaceURI ?? "",attributes:attrs,namespaces:ns)
            if let parent=stack.last{parent.children.append(node)}else if root==nil{root=node}else{invalid=true;parser.abortParsing()}
            stack.append(node)
        }
        func parser(_ parser:XMLParser,didEndElement elementName:String,namespaceURI:String?,qualifiedName qName:String?){_ = stack.popLast()}
        func parser(_ parser:XMLParser,foundCharacters string:String){
            textBytes += string.utf8.count
            guard nodeCount<100_000,textBytes<=Self.maximumPacketBytes else{invalid=true;parser.abortParsing();return}
            nodeCount+=1
            let node=XMLNode(name:"",namespace:"",attributes:[:],namespaces:[:]);node.text=string;stack.last?.children.append(node)}
        func parser(_ parser:XMLParser,foundCDATA CDATABlock:Data){guard let s=String(data:CDATABlock,encoding:.utf8)else{invalid=true;parser.abortParsing();return};self.parser(parser,foundCharacters:s)}
        func parser(_ parser:XMLParser,foundExternalEntityDeclarationWithName name:String,publicID:String?,systemID:String?){invalid=true;parser.abortParsing()}
        func parser(_ parser:XMLParser,foundInternalEntityDeclarationWithName name:String,value:String?){invalid=true;parser.abortParsing()}
        static func parse(_ data:Data)throws->XMLNode{
            guard !data.isEmpty,data.count<=maximumPacketBytes else{throw Failure.unsupported}
            let parser=XMLParser(data:data),delegate=PacketParser();parser.delegate=delegate
            parser.shouldProcessNamespaces=true;parser.shouldReportNamespacePrefixes=true;parser.shouldResolveExternalEntities=false
            guard parser.parse(),!delegate.invalid,let root=delegate.root,delegate.stack.isEmpty else{throw Failure.unsupported};return root
        }
    }
    private static func managed(namespace:String,name:String)->Bool {
        if namespace == kCGImageMetadataNamespaceExif as String || namespace == "http://cipa.jp/exif/1.0/" {return name.hasPrefix("GPS")}
        if namespace == kCGImageMetadataNamespaceTIFF as String {return ["Artist","Copyright"].contains(name)}
        if namespace == kCGImageMetadataNamespaceDublinCore as String {return ["creator","rights"].contains(name)}
        if namespace == kCGImageMetadataNamespaceIPTCCore as String {return ["CreatorContactInfo","CiEmailWork","CiUrlWork","Contact"].contains(name)}
        return namespace == kCGImageMetadataNamespaceXMPRights as String && name == "WebStatement"
    }
    private static func mergeCreatorContact(_ original:XMLNode, desired:XMLNode?) throws -> Bool {
        let iptc=kCGImageMetadataNamespaceIPTCCore as String
        func isField(_ namespace:String,_ name:String)->Bool{namespace==iptc && ["CiEmailWork","CiUrlWork"].contains(name)}
        func removeManaged(_ node:XMLNode){
            node.children.removeAll{isField($0.namespace,$0.localName)}
            for key in Array(node.attributes.keys){
                let parts=key.split(separator:":",maxSplits:1).map(String.init)
                if parts.count==2,isField(node.namespaces[parts[0]] ?? "",parts[1]){node.attributes.removeValue(forKey:key)}
            }
            node.children.forEach{removeManaged($0)}
        }
        func fields(_ node:XMLNode)throws->[XMLNode]{
            var result:[XMLNode]=[]
            for child in node.children {
                if isField(child.namespace,child.localName){
                    for (prefix,uri) in child.namespaces{child.attributes[prefix.isEmpty ? "xmlns" : "xmlns:\(prefix)"]=uri}
                    result.append(child)
                }else{result += try fields(child)}
            }
            for (key,value) in node.attributes {
                let parts=key.split(separator:":",maxSplits:1).map(String.init)
                if parts.count==2,isField(node.namespaces[parts[0]] ?? "",parts[1]){
                    let field=XMLNode(name:key,namespace:iptc,attributes:["xmlns:\(parts[0])":iptc],namespaces:node.namespaces)
                    let text=XMLNode(name:"",namespace:"",attributes:[:],namespaces:[:]);text.text=value;field.children=[text];result.append(field)
                }
            }
            return result
        }
        let editedFields=try desired.map{try fields($0)} ?? []
        guard Set(editedFields.map(\.localName)).count==editedFields.count else{throw Failure.unsupported}
        removeManaged(original)
        if !editedFields.isEmpty {
            let rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
            let containers=original.children.filter{$0.namespace==rdf && $0.localName=="Description"}
            guard containers.count<=1 else{throw Failure.unsupported}
            let target=containers.first ?? original
            if containers.isEmpty,original.attributes.first(where:{$0.key.hasSuffix(":parseType")})?.value != "Resource" {
                // A struct with only shorthand property attributes can safely
                // become an explicit Resource; scalar/unknown structures cannot.
                guard original.children.allSatisfy({$0.text?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty == true}) else{throw Failure.unsupported}
                original.attributes["xmlns:rdf"]=rdf;original.attributes["rdf:parseType"]="Resource"
            }
            target.children += editedFields
        }
        func hasFields(_ node:XMLNode)->Bool {
            for key in node.attributes.keys {
                if key=="xmlns" || key.hasPrefix("xmlns:"){continue}
                let parts=key.split(separator:":",maxSplits:1).map(String.init)
                if parts.count != 2 || node.namespaces[parts[0]] != "http://www.w3.org/1999/02/22-rdf-syntax-ns#" {return true}
            }
            return node.children.contains{child in
                if let text=child.text{return !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}
                if child.namespace=="http://www.w3.org/1999/02/22-rdf-syntax-ns#",child.localName=="Description"{return hasFields(child)}
                return true
            }
        }
        return hasFields(original)
    }
    private static func mergeReadableContact(_ original:XMLNode, desired:XMLNode?) throws -> Bool {
        func value(_ node:XMLNode)throws->String {
            guard node.children.allSatisfy({$0.text != nil})else{throw Failure.unsupported}
            return node.children.compactMap(\.text).joined()
        }
        func notes(_ value:String)->String {
            let parts=value.components(separatedBy:CharacterSet(charactersIn:"·;|\n\r"))
                .map{$0.trimmingCharacters(in:.whitespacesAndNewlines)}
            let retained=parts.filter { part in
                let email=part.range(of:#"^[^\s@]+@[^\s@]+$"#,options:.regularExpression) != nil
                let lower=part.lowercased(),spaces=part.rangeOfCharacter(from:.whitespacesAndNewlines) != nil
                let website = !spaces && (lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("www."))
                    && URLComponents(string:lower.hasPrefix("www.") ? "https://"+part : part)?.host?.isEmpty == false
                return !email && !website
            }
            return retained.count==parts.count ? value : retained.filter{!$0.isEmpty}.joined(separator:" · ")
        }
        let originalNotes=notes(try value(original)),replacement=try desired.map{try value($0)} ?? ""
        let text=originalNotes.isEmpty || notes(replacement)==originalNotes ? replacement
            : [replacement,originalNotes].filter{!$0.isEmpty}.joined(separator:" · ")
        guard !text.isEmpty else{return false}
        let content=XMLNode(name:"",namespace:"",attributes:[:],namespaces:[:]);content.text=text
        original.children=[content];return true
    }
    private static func mergedXML(original:Data,managedPacket:Data?,
                                  mergeIntoPrimaryDescription:Bool)throws->Data {
        let tree=try PacketParser.parse(original),rdfNamespace="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        func findRDF(_ node:XMLNode)->XMLNode?{if node.namespace==rdfNamespace,node.localName=="RDF"{return node};return node.children.compactMap{findRDF($0)}.first}
        guard let rdf=findRDF(tree)else{throw Failure.unsupported}
        let donorTree = try managedPacket.map { try PacketParser.parse($0) }
        let donorRDF = donorTree.flatMap { findRDF($0) }
        let originals=rdf.children.filter{$0.namespace==rdfNamespace && $0.localName=="Description"}
        let donors=donorRDF?.children.filter{$0.namespace==rdfNamespace && $0.localName=="Description"} ?? []
        if mergeIntoPrimaryDescription {
            guard originals.count == 1, donors.count <= 1, let target = originals.first,
                  !target.attributes.contains(where: { key, value in
                      let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
                      guard parts.count == 2, target.namespaces[parts[0]] == rdfNamespace else { return false }
                      return parts[1] != "about" || !value.isEmpty
                  }) else { throw Failure.unsupported }
        }
        let iptc=kCGImageMetadataNamespaceIPTCCore as String
        // Older XMP may encode Contact as a Description attribute.
        for desc in originals + donors {
            for (key,value) in desc.attributes {
                let parts=key.split(separator:":",maxSplits:1).map(String.init)
                if parts.count==2,desc.namespaces[parts[0]]==iptc,parts[1]=="Contact" {
                    let node=XMLNode(name:key,namespace:iptc,attributes:[:],namespaces:desc.namespaces)
                    let text=XMLNode(name:"",namespace:"",attributes:[:],namespaces:[:]);text.text=value;node.children=[text]
                    desc.children.append(node);desc.attributes.removeValue(forKey:key)
                }
            }
        }
        let originalReadable=originals.flatMap{$0.children}.filter{$0.namespace==iptc && $0.localName=="Contact"}
        let donorReadable=donors.flatMap{$0.children}.filter{$0.namespace==iptc && $0.localName=="Contact"}
        guard originalReadable.count<=1,donorReadable.count<=1 else{throw Failure.unsupported}
        var retainedReadable:XMLNode?
        if let original=originalReadable.first,try mergeReadableContact(original,desired:donorReadable.first){retainedReadable=original}
        let originalContacts=originals.flatMap{$0.children}.filter{$0.namespace==iptc && $0.localName=="CreatorContactInfo"}
        let donorContacts=donors.flatMap{$0.children}.filter{$0.namespace==iptc && $0.localName=="CreatorContactInfo"}
        guard originalContacts.count<=1,donorContacts.count<=1 else{throw Failure.unsupported}
        var retainedContact:XMLNode?
        if let originalContact=originalContacts.first,
           try mergeCreatorContact(originalContact,desired:donorContacts.first){retainedContact=originalContact}
        for desc in originals {
            desc.children.removeAll{node in
                if node === retainedContact || node === retainedReadable{return false}
                return managed(namespace:node.namespace,name:node.localName)
            }
            for key in Array(desc.attributes.keys) {
                let parts=key.split(separator:":",maxSplits:1).map(String.init)
                if parts.count==2,managed(namespace:desc.namespaces[parts[0]] ?? "",name:parts[1]){
                    // CreatorContactInfo is structured, never a scalar attribute.
                    guard parts[1] != "CreatorContactInfo" else{throw Failure.unsupported}
                    desc.attributes.removeValue(forKey:key)
                }
            }
        }
        for desc in donors {
            if originalContacts.first != nil{desc.children.removeAll{$0.namespace==iptc && $0.localName=="CreatorContactInfo"}}
            if originalReadable.first != nil{desc.children.removeAll{$0.namespace==iptc && $0.localName=="Contact"}}
            // Keep donor namespaces self-contained when moving the description.
            for (prefix,uri) in desc.namespaces{desc.attributes[prefix.isEmpty ? "xmlns" : "xmlns:\(prefix)"]=uri}
            if let about=originals.first?.attributes.first(where:{$0.key.hasSuffix(":about")})?.value{desc.attributes["rdf:about"]=about}
            if mergeIntoPrimaryDescription {
                // JPEG may be tagged or cleared repeatedly. Add managed fields
                // to the same primary subject, keeping all of its original
                // declarations and private fields. Never combine ambiguously
                // scoped subjects or rebind a prefix used by camera metadata.
                guard let target = originals.first, desc.namespaces.allSatisfy({ prefix, uri in
                          target.namespaces[prefix].map { $0 == uri } ?? true
                      }) else { throw Failure.unsupported }
                for (key, value) in desc.attributes {
                    guard target.attributes[key].map({ $0 == value }) ?? true else { throw Failure.unsupported }
                    target.attributes[key] = value
                }
                // The SDK indents RDF properties with whitespace-only text
                // nodes. Reappending that layout would grow the packet per edit.
                target.children.append(contentsOf: desc.children.filter { $0.text == nil })
            } else {
                rdf.children.append(desc)
            }
        }
        return Data(tree.serialized().utf8)
    }
    /// Preserve opaque IIM datasets byte-for-byte; edited fields are represented
    /// in the new XMP packet. Contact notes remain in the edited Contact tag.
    private static func filteredIIM(_ data: Data, removing: Set<Int>) throws -> Data {
        var output = Data(), offset = 0
        while offset < data.count {
            if data[offset...].allSatisfy({ $0 == 0 }) { break }
            guard offset+5 <= data.count, data[offset] == 0x1c else { throw Failure.unsupported }
            let start = offset, record = Int(data[offset+1]), dataset = Int(data[offset+2])
            var length = Int(data[offset+3])*256+Int(data[offset+4]); offset += 5
            if length & 0x8000 != 0 {
                let size = length & 0x7fff
                guard (1...4).contains(size), offset+size <= data.count else { throw Failure.invalid }
                length = data[offset..<offset+size].reduce(0) { ($0 << 8) | Int($1) }; offset += size
            }
            guard length <= data.count-offset else { throw Failure.invalid }; offset += length
            if record != 2 || !removing.contains(dataset) { output.append(data[start..<offset]) }
        }
        return output
    }
    static func write(sourceURL: URL, outputURL: URL, edits: [Edit]) throws {
        let tiff = try TIFF(Data(contentsOf: sourceURL)), pages = try tiff.pages()
        guard edits.count == pages.count else { throw Failure.invalid }
        var output = tiff.data, erased: [Range<Int>] = [], protected: [Range<Int>] = [0..<8]
        var visited = Set<Int>()
        var directoryRanges: [Range<Int>] = []
        func protect(_ directory: Directory, depth: Int) throws {
            guard depth < 32, visited.count < 16384, visited.insert(directory.range.lowerBound).inserted else { throw Failure.invalid }
            guard !directoryRanges.contains(where: { $0.overlaps(directory.range) }) else { throw Failure.invalid }
            directoryRanges.append(directory.range)
            // The editable page tables are relocated. All other tables stay.
            if !pages.contains(where: { $0.range == directory.range }) { protected.append(directory.range) }
            for entry in directory.entries {
                if let range = entry.external { protected.append(range) }
                if [0x8769,0x8825,0xa005,0x014a].contains(entry.tag) {
                    guard entry.count <= 4096 else { throw Failure.invalid }
                    for i in 0..<entry.count { try protect(tiff.directory(tiff.integer(entry,i)), depth: depth+1) }
                }
            }
            if directory.next != 0, !pages.contains(where: { $0.range == directory.range }) {
                try protect(tiff.directory(directory.next), depth: depth+1)
            }
            for (offsetTag,lengthTag) in [(0x0111,0x0117),(0x0144,0x0145),(0x0201,0x0202)] {
                if let offsets = directory.entries.first(where: { $0.tag == offsetTag }),
                   let lengths = directory.entries.first(where: { $0.tag == lengthTag }) {
                    guard offsets.count == lengths.count, offsets.count <= 1_000_000 else { throw Failure.invalid }
                    for index in 0..<offsets.count {
                        let offset = try tiff.integer(offsets,index), length = try tiff.integer(lengths,index)
                        guard offset >= 8, length >= 0, offset <= tiff.data.count-length else { throw Failure.invalid }
                        protected.append(offset..<offset+length)
                    }
                }
            }
        }
        for page in pages { try protect(page, depth: 0) }
        func append(_ data: Data) throws -> Int {
            guard output.count <= Int(UInt32.max)-data.count-1 else { throw Failure.unsupported }
            if output.count % 2 != 0 { output.append(0) }
            let offset = output.count; output.append(data); return offset
        }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Data) throws -> Data {
            let slot = value.count <= 4 ? value+Data(count: 4-value.count) : encoded(try append(value),4,little:tiff.little)
            return encoded(tag,2,little:tiff.little)+encoded(type,2,little:tiff.little)+encoded(count,4,little:tiff.little)+slot
        }
        func table(_ entries: [(Int,Data)], next: Int) throws -> Int {
            guard entries.count <= 4096 else { throw Failure.unsupported }
            var data = encoded(entries.count,2,little:tiff.little)
            entries.sorted { $0.0 < $1.0 }.forEach { data.append($0.1) }
            data.append(encoded(next,4,little:tiff.little)); return try append(data)
        }
        func erase(_ original: Entry) {
            if let range = original.external {
                if let index = protected.firstIndex(of: range) { protected.remove(at: index) }
                erased.append(range)
            }
        }
        var next = 0
        for index in pages.indices.reversed() {
            let page = pages[index], edit = edits[index]
            let clearsWritten = edit.clearScope?.removesWrittenInformation == true
            let authorChanged = clearsWritten || edit.profile?.isAuthorEnabled == true
            let copyrightChanged = clearsWritten || edit.profile?.isCopyrightEnabled == true
            let contactChanged = clearsWritten || edit.profile?.isEmailEnabled == true || edit.profile?.isWebsiteEnabled == true
            let gpsChanged = edit.point != nil || edit.clearScope?.removesLocation == true
            var changedTags: Set<Int> = [0x02bc]
            if authorChanged { changedTags.insert(0x013b) }
            if copyrightChanged { changedTags.insert(0x8298) }
            if contactChanged || authorChanged || copyrightChanged { changedTags.insert(0x83bb) }
            if gpsChanged { changedTags.insert(0x8825) }
            var entries = page.entries.filter { !changedTags.contains($0.tag) }.map { ($0.tag,$0.bytes) }
            for original in page.entries where changedTags.contains(original.tag) { erase(original) }
            let packet = try xmp(original: page.entries.first(where: { $0.tag == 0x02bc })?.value, desired: edit.metadata)
            if let packet { entries.append((0x02bc,try entry(0x02bc,1,packet.count,packet))) }
            if authorChanged, let author = edit.profile?.author, !author.isEmpty {
                let data = Data(author.utf8)+Data([0]); entries.append((0x013b,try entry(0x013b,2,data.count,data)))
            }
            if copyrightChanged, let copyright = edit.copyright, !copyright.isEmpty {
                let data = Data(copyright.utf8)+Data([0]); entries.append((0x8298,try entry(0x8298,2,data.count,data)))
            }
            if !copyrightChanged, changedTags.contains(0x83bb),
               page.entries.contains(where: { $0.tag == 0x83bb }),
               !page.entries.contains(where: { $0.tag == 0x8298 }),
               let copyright = CGImageMetadataCopyStringValueWithPath(
                edit.metadata, nil, "dc:rights[x-default]" as CFString
               ) as String?, !copyright.isEmpty {
                // After a legacy IIM field is removed, ImageIO can reconcile
                // an absent IIM copyright over an existing XMP-only copyright.
                // Keep the disabled value readable through its native TIFF
                // alias as well; the complete XMP rights value stays intact.
                let data = Data(copyright.utf8)+Data([0]); entries.append((0x8298,try entry(0x8298,2,data.count,data)))
            }
            if changedTags.contains(0x83bb), let iim = page.entries.first(where: { $0.tag == 0x83bb }) {
                // TIFF/EP permits byte and LONG storage. IIM is an opaque byte
                // stream; keep its bytes rather than endian-swapping datasets.
                guard [1,4,7].contains(iim.type) else { throw Failure.unsupported }
                var datasets = Set<Int>(); if authorChanged { datasets.insert(80) }; if copyrightChanged { datasets.insert(116) }; if contactChanged { datasets.insert(118) }
                let remaining = try filteredIIM(iim.value, removing: datasets)
                if !remaining.isEmpty { entries.append((0x83bb,try entry(0x83bb,7,remaining.count,remaining))) }
            }
            if gpsChanged {
                var gpsEntries: [(Int,Data)] = []
                if let pointer = page.entries.first(where: { $0.tag == 0x8825 }) {
                    guard pointer.count == 1 else { throw Failure.invalid }
                    let gps = try tiff.directory(tiff.integer(pointer))
                    guard gps.next == 0 else { throw Failure.unsupported }
                    if let at = protected.firstIndex(of: gps.range) { protected.remove(at: at) }
                    erased.append(gps.range)
                    for item in gps.entries {
                        if edit.point != nil && ![1,2,3,4,5,6,18,31].contains(item.tag) {
                            gpsEntries.append((item.tag,item.bytes))
                        } else { erase(item) }
                    }
                }
                if let point = edit.point {
                    func put(_ tag: Int, _ type: Int, _ count: Int, _ value: Data) throws { gpsEntries.append((tag,try entry(tag,type,count,value))) }
                    func rational(_ value: Double) throws -> Data {
                        guard value.isFinite, value >= 0, value <= Double(UInt32.max) else { throw Failure.invalid }
                        let denominator = value <= Double(UInt32.max)/1_000_000 ? 1_000_000 : 1
                        return encoded(Int((value*Double(denominator)).rounded()),4,little:tiff.little)+encoded(denominator,4,little:tiff.little)
                    }
                    func coordinate(_ value: Double) throws -> Data {
                        guard value.isFinite else { throw Failure.invalid }
                        let totalMicroSeconds = min(max(Int64((abs(value) * 3_600_000_000).rounded()), 0), 180 * 3_600_000_000)
                        let degrees = Double(totalMicroSeconds / 3_600_000_000)
                        let rem = totalMicroSeconds % 3_600_000_000
                        let minutes = Double(rem / 60_000_000)
                        let seconds = Double(rem % 60_000_000) / 1_000_000
                        return try rational(degrees)+rational(minutes)+rational(seconds)
                    }
                    try put(1,2,2,Data((point.latitude >= 0 ? "N\0" : "S\0").utf8)); try put(2,5,3,coordinate(point.latitude))
                    try put(3,2,2,Data((point.longitude >= 0 ? "E\0" : "W\0").utf8)); try put(4,5,3,coordinate(point.longitude))
                    if let altitude = point.measuredAltitude {
                        try put(5, 1, 1, Data([altitude < 0 ? 1 : 0]))
                        try put(6, 5, 1, rational(abs(altitude)))
                    }
                    try put(18, 2, 7, Data("WGS-84\0".utf8))
                    if let accuracy = point.measuredHorizontalAccuracy {
                        try put(31, 5, 1, rational(max(accuracy, 0)))
                    }
                    let gpsOffset = try table(gpsEntries,next:0)
                    entries.append((0x8825,try entry(0x8825,4,1,encoded(gpsOffset,4,little:tiff.little))))
                }
            }
            erased.append(page.range); next = try table(entries,next:next)
        }
        guard !erased.contains(where: { range in protected.contains(where: { $0.overlaps(range) }) }) else { throw Failure.invalid }
        for range in erased { output.replaceSubrange(range,with:Data(count:range.count)) }
        output.replaceSubrange(4..<8,with:encoded(next,4,little:tiff.little))
        // Every retained entry, encoded strip/tile and color table is checked
        // against its original allocation before the staged file is published.
        for range in protected where range.lowerBound >= 8 {
            guard output.subdata(in:range) == tiff.data.subdata(in:range) else { throw Failure.invalid }
        }
        _ = try TIFF(output).pages()
        try output.write(to:outputURL,options:.atomic)
    }
}

/// Guard original packets before ImageIO parses them: its packet and image
/// readers can agree on the same corrupted numeric-reference value.
enum XMPPacketReadWriteSafety {
    enum Failure: LocalizedError {
        case unsupported
        var errorDescription: String? { L10n.text("无法保留其他信息，原文件未修改。") }
    }

    private final class WhitespaceReferenceXMLValidator: NSObject, XMLParserDelegate {
        var depth = 0
        var elements = 0
        var rejected = false
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            depth += 1; elements += 1
            if depth > 64 || elements > 100_000 || attributes.count > 128 {
                rejected = true; parser.abortParsing()
            }
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            depth -= 1
        }
    }

    static func validateOriginalImage(at url: URL, type: UTType) throws {
        guard type.conforms(to: .jpeg) || type.conforms(to: .heic) || type.conforms(to: .heif) else { return }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let packets = try type.conforms(to: .jpeg)
            ? JPEGCopiedXMPPreservation.sourceXMPPackets(in: data)
            : HEIFOriginalContainerPreservation.primaryXMPPackets(in: data)
        for packet in packets { try validate(packet) }
    }

    static func validate(_ packet: Data) throws {
        guard packet.count <= 16 * 1024 * 1024, String(data: packet, encoding: .utf8) != nil else {
            throw Failure.unsupported
        }
        let bytes = Array(packet)
        var cursor = 0
        var containsWhitespaceReference = false
        func has(_ token: String) -> Bool {
            let token = Array(token.utf8)
            return cursor + token.count <= bytes.count
                && bytes[cursor..<cursor + token.count].elementsEqual(token)
        }
        func skipThrough(_ end: String) throws {
            let token = Array(end.utf8)
            while cursor + token.count <= bytes.count {
                if bytes[cursor..<cursor + token.count].elementsEqual(token) { cursor += token.count; return }
                cursor += 1
            }
            throw Failure.unsupported
        }
        while cursor < bytes.count {
            if has("<!--") { try skipThrough("-->"); continue }
            if has("<![CDATA[") {
                let start = cursor + 9
                try skipThrough("]]>")
                let payload = bytes[start..<(cursor - 3)]
                // This is literal text, but ImageIO misinterprets it and
                // silently drops its value. Ordinary CDATA remains allowed.
                if zip(payload, payload.dropFirst()).contains(where: { $0.0 == 38 && $0.1 == 35 }) {
                    throw Failure.unsupported
                }
                continue
            }
            if has("<?") { try skipThrough("?>"); continue }
            if has("<!") { throw Failure.unsupported }
            if has("&#") {
                // ImageIO writes LF, HT, and CR as these exact hex references
                // and reads them losslessly in both text and quoted attribute
                // values. Other numeric references can silently corrupt their
                // value.
                guard has("&#xA;") || has("&#x9;") || has("&#xD;") else {
                    throw Failure.unsupported
                }
                containsWhitespaceReference = true
                cursor += 5
                continue
            }
            cursor += 1
        }
        if containsWhitespaceReference {
            // Only well-formed XML can establish an active text/attribute
            // context. ImageIO's JPEG APP1 terminal NUL remains container
            // padding; the original packet above was checked in full.
            var xml = packet
            while xml.last == 0 { xml.removeLast() }
            let validator = WhitespaceReferenceXMLValidator(), parser = XMLParser(data: xml)
            parser.shouldProcessNamespaces = true; parser.shouldResolveExternalEntities = false
            parser.delegate = validator
            guard parser.parse(), !validator.rejected else { throw Failure.unsupported }
        }
    }
}

enum PNGEmbeddedXMPPolicy {
    enum DetectionError: LocalizedError {
        case malformedPNG
        case unsupportedPNG

        var errorDescription: String? {
            L10n.text("无法保留其他信息，原文件未修改。")
        }
    }

    private enum Inspection {
        case none
        case canonicalPacket(Data)
        case unsupportedRepresentation
    }

    private static let signature: [UInt8] = [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A
    ]
    private static let xmpKeyword = Array("XML:com.adobe.xmp".utf8)

    private struct Chunk {
        let type: String
        let payload: Data
        let bytes: Data
        var keyword: String? {
            guard ["iTXt", "tEXt", "zTXt"].contains(type),
                  let end = payload.firstIndex(of: 0) else { return nil }
            return String(data: payload.prefix(upTo: end), encoding: .isoLatin1)
        }
        var isXMP: Bool { keyword == String(decoding: xmpKeyword, as: UTF8.self) }
        var rawProfileKind: String? {
            let prefix = "raw profile type "
            guard let key = keyword?.lowercased(), key.hasPrefix(prefix) else { return nil }
            return String(key.dropFirst(prefix.count))
        }
    }

    // Older PNG writers store a second EXIF or XMP directory as a hex text
    // profile. ImageIO does not expose every APP1 profile, especially when a
    // current eXIf or XMP chunk is also present. Inspect each carrier on its own.
    private struct LegacyProfile {
        enum Contents {
            case exif(Data)
            case xmp(CGImageMetadata)
        }
        let keyword: String
        let label: Data
        let prefix: Data
        let contents: Contents
        static let maximumBinarySize = 4 * 1024 * 1024
        static let xmpHeader = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        static let exifHeader = Data("Exif\0\0".utf8)

        init?(_ value: Chunk) throws {
            guard let kind = value.rawProfileKind, let key = value.keyword else { return nil }
            switch kind {
            case "app1", "exif", "xmp": break
            case "iptc", "8bim": throw DetectionError.unsupportedPNG
            default: return nil
            }
            guard let end = value.payload.firstIndex(of: 0) else { throw DetectionError.malformedPNG }
            let text: Data
            switch value.type {
            case "tEXt": text = value.payload.subdata(in: end+1..<value.payload.count)
            case "zTXt":
                guard end + 2 < value.payload.count, value.payload[end + 1] == 0 else {
                    throw DetectionError.malformedPNG
                }
                text = try Self.inflate(value.payload.subdata(in: end+2..<value.payload.count))
            default: throw DetectionError.unsupportedPNG
            }

            let textLimit = Self.maximumBinarySize * 3
            guard text.count <= textLimit, text.first == 10,
                  let labelEnd = text.dropFirst().firstIndex(of: 10), labelEnd <= 128,
                  let sizeEnd = text[(labelEnd+1)...].firstIndex(of: 10), sizeEnd - labelEnd <= 24,
                  let sizeText = String(data: text[labelEnd+1..<sizeEnd], encoding: .ascii),
                  let size = Int(sizeText.trimmingCharacters(in: .whitespaces)),
                  size > 0, size <= Self.maximumBinarySize else { throw DetectionError.malformedPNG }
            var binary = Data()
            binary.reserveCapacity(size)
            var high: UInt8?
            for byte in text[(sizeEnd+1)...] {
                let nibble: UInt8
                switch byte {
                case 9, 10, 13, 32: continue
                case 48...57: nibble = byte - 48
                case 65...70: nibble = byte - 55
                case 97...102: nibble = byte - 87
                default: throw DetectionError.malformedPNG
                }
                if let first = high {
                    guard binary.count < size else { throw DetectionError.malformedPNG }
                    binary.append(first << 4 | nibble)
                    high = nil
                } else { high = nibble }
            }
            guard high == nil, binary.count == size else { throw DetectionError.malformedPNG }
            keyword = key
            label = text.subdata(in: 1..<labelEnd)
            if kind != "xmp", binary.starts(with: Self.exifHeader) || binary.starts(with: [0x49,0x49,42,0])
                || binary.starts(with: [0x4d,0x4d,0,42]) {
                prefix = binary.starts(with: Self.exifHeader) ? Self.exifHeader : Data()
                contents = .exif(Data(binary.dropFirst(prefix.count)))
            } else {
                guard kind != "exif" else { throw DetectionError.unsupportedPNG }
                prefix = binary.starts(with: Self.xmpHeader) ? Self.xmpHeader : Data()
                let metadata = try sourcePacketMetadata(Data(binary.dropFirst(prefix.count)))
                guard !containsUnsafeAlternateContainer(in: metadata) else { throw DetectionError.unsupportedPNG }
                contents = .xmp(metadata)
            }
        }

        func fields() throws -> (hasLocation: Bool, hasWrittenInformation: Bool) {
            switch contents {
            case .exif(let tiff):
                return try EXIFOriginalDirectoryPreservation.managedFields(inTIFF: tiff, rejectingNestedProfiles: true)
            case .xmp(let metadata):
                return (PhotoLocationMetadataRemoval.hasGPS(metadata),
                        try PhotoLocationMetadataRemoval.hasWrittenInformation(properties: [:], metadata: metadata))
            }
        }

        func clearing(_ scope: PhotoMetadataClearScope, original: Chunk) throws -> Data {
            let fields = try fields()
            guard (scope.removesLocation && fields.hasLocation)
                    || (scope.removesWrittenInformation && fields.hasWrittenInformation) else { return original.bytes }
            let packet: Data
            switch contents {
            case .exif(let tiff):
                let emptyTIFF = Data([0x49,0x49,42,0,8,0,0,0,0,0,0,0,0,0])
                packet = try EXIFOriginalDirectoryPreservation.mergeTIFF(source: tiff, donor: emptyTIFF,
                    managedRootTags: scope.removesWrittenInformation ? [0x013b, 0x8298] : [],
                    gpsChanges: scope.removesLocation ? .all : ExifNumericPreservation.GPSChanges.none)
            case .xmp(let metadata):
                let filtered = try PhotoLocationMetadataRemoval.removing(scope, from: metadata)
                guard let encoded = CGImageMetadataCreateXMPData(filtered, nil) as Data? else {
                    guard topLevelTags(in: filtered).isEmpty else { throw DetectionError.unsupportedPNG }
                    return Data()
                }
                let parsed = try sourcePacketMetadata(encoded)
                guard PhotoLibraryRenderedPhotoWriter.preservesMetadata(filtered, in: parsed),
                      PhotoLibraryRenderedPhotoWriter.preservesMetadata(parsed, in: filtered) else {
                    throw DetectionError.unsupportedPNG
                }
                packet = encoded
            }

            let binary = prefix + packet
            guard binary.count <= Self.maximumBinarySize else { throw DetectionError.unsupportedPNG }
            var text = Data([10]) + label + Data("\n\(binary.count)\n".utf8)
            let digits = Array("0123456789abcdef".utf8)
            for (index, byte) in binary.enumerated() {
                if index > 0, index.isMultiple(of: 36) { text.append(10) }
                text.append(digits[Int(byte >> 4)])
                text.append(digits[Int(byte & 15)])
            }
            text.append(10)
            var payload = Data(keyword.utf8) + Data([0])
            if original.type == "zTXt" {
                var compressed = [UInt8](repeating: 0, count: Int(compressBound(UInt(text.count))))
                var length = UInt(compressed.count)
                let status = text.withUnsafeBytes { bytes in
                    compress(&compressed, &length, bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count))
                }
                guard status == Z_OK else { throw DetectionError.unsupportedPNG }
                payload.append(0)
                payload.append(contentsOf: compressed.prefix(Int(length)))
            } else { payload.append(text) }
            return try chunk(type: original.type, payload: payload)
        }

        private static func inflate(_ compressed: Data) throws -> Data {
            let limit = maximumBinarySize * 3
            guard !compressed.isEmpty, compressed.count <= limit else { throw DetectionError.unsupportedPNG }
            var size = min(limit, max(4096, compressed.count * 2))
            while true {
                var output = [UInt8](repeating: 0, count: size)
                var written = UInt(size), consumed = UInt(compressed.count)
                let status = compressed.withUnsafeBytes { bytes in
                    uncompress2(&output, &written, bytes.bindMemory(to: UInt8.self).baseAddress, &consumed)
                }
                if status == Z_OK, consumed == compressed.count { return Data(output.prefix(Int(written))) }
                guard status == Z_BUF_ERROR, size < limit else { throw DetectionError.unsupportedPNG }
                size = min(limit, size * 2)
            }
        }
    }

    static func managedFields(in data: Data) throws -> (hasLocation: Bool, hasWrittenInformation: Bool, hasLegacyPNGProfiles: Bool) {
        var location = false, written = false, profileCount = 0
        for value in try preservationChunks(data) {
            let fields: (hasLocation: Bool, hasWrittenInformation: Bool)
            if value.type == "eXIf" {
                fields = try EXIFOriginalDirectoryPreservation.managedFields(inTIFF: value.payload)
            } else if let legacy = try LegacyProfile(value) {
                profileCount += 1
                guard profileCount <= 32 else { throw DetectionError.unsupportedPNG }
                fields = try legacy.fields()
            } else { continue }
            location = location || fields.hasLocation
            written = written || fields.hasWrittenInformation
        }
        return (location, written, profileCount > 0)
    }

    /// Prepare only the legacy carriers for the normal PNG clear. Standard
    /// metadata is still edited and verified by the existing PNG writer.
    static func clearingLegacyProfiles(at url: URL, scope: PhotoMetadataClearScope) throws -> Data? {
        let source = try Data(contentsOf: url, options: .mappedIfSafe)
        let chunks = try preservationChunks(source)
        var result: Data?
        var offset = signature.count
        for value in chunks {
            if let profile = try LegacyProfile(value) {
                let updated = try profile.clearing(scope, original: value)
                if updated != value.bytes {
                    if result == nil { result = Data(source.prefix(offset)) }
                    result?.append(updated)
                    offset += value.bytes.count
                    continue
                }
            }
            result?.append(value.bytes)
            offset += value.bytes.count
        }
        return result
    }

    /// PNG's property encoder can discard opaque chunks and private EXIF.
    /// Keep the original compressed image, colour configuration and every
    /// unedited ancillary chunk, and adopt only the donor's edited metadata.
    static func preserve(sourceURL: URL, outputURL: URL,
                         gpsChanges: ExifNumericPreservation.GPSChanges,
                         managedRootTags: Set<Int>, clearing: Bool = false) throws {
        let original = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        guard original.starts(with: signature) else { return }
        let generated = try Data(contentsOf: outputURL)
        let sourceChunks = try preservationChunks(original)
        for value in sourceChunks where value.type == "eXIf" {
            try EXIFOriginalDirectoryPreservation.validateTIFF(value.payload)
        }
        if original == generated { return }
        let donorChunks = try preservationChunks(generated)
        let originalEXIF = sourceChunks.first { $0.type == "eXIf" }
        let donorEXIF = donorChunks.first { $0.type == "eXIf" }
        // On clear, ImageIO may manufacture an XMP packet or native EXIF from
        // aliases of existing fields. An indexed PNG needs no new metadata
        // container to remove information from the containers it already has.
        let keepOriginalContainers = clearing && sourceChunks.contains {
            $0.type == "iDOT" || ($0.rawProfileKind.map { ["app1", "xmp", "exif"].contains($0) } ?? false)
        }
        var edited: [Data] = []
        if let originalEXIF {
            var tiff = donorEXIF?.payload ?? Data([0x49,0x49,42,0,8,0,0,0,0,0,0,0,0,0])
            if case .matchedLocation = gpsChanges {
                try ExifNumericPreservation.restoreTIFFGPS(source: originalEXIF.payload,
                    output: &tiff, gpsChanges: gpsChanges)
                try EXIFOriginalDirectoryPreservation.validateRetainedGPS(
                    source: originalEXIF.payload, donor: tiff, changes: gpsChanges)
            }
            let merged = try EXIFOriginalDirectoryPreservation.mergeTIFF(
                source: originalEXIF.payload, donor: tiff, managedRootTags: managedRootTags,
                gpsChanges: gpsChanges)
            edited.append(try chunk(type: "eXIf", payload: merged))
        } else if let donorEXIF, !keepOriginalContainers { edited.append(donorEXIF.bytes) }
        if !keepOriginalContainers || sourceChunks.contains(where: \.isXMP) {
            edited.append(contentsOf: donorChunks.filter(\.isXMP).map(\.bytes))
        }
        func isEditedText(_ value: Chunk) -> Bool {
            value.keyword == "Author" && managedRootTags.contains(0x013b)
                || value.keyword == "Copyright" && managedRootTags.contains(0x8298)
        }
        edited.append(contentsOf: donorChunks.filter(isEditedText).map(\.bytes))
        let result = try replacingMetadata(in: sourceChunks, with: edited) {
            $0.type == "eXIf" || $0.isXMP || isEditedText($0)
        }
        guard try protectedImageData(in: result) == protectedImageData(in: original) else {
            throw DetectionError.malformedPNG
        }
        try result.write(to: outputURL, options: .atomic)
    }

    static func protectedImageData(at url: URL) throws -> Data {
        try protectedImageData(in: Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// Read native directories through the same complete PNG validation used
    /// by the writer; ImageIO can omit fields inside an otherwise valid eXIf.
    static func nativeEXIF(in data: Data) throws -> [Data] {
        try preservationChunks(data).filter { $0.type == "eXIf" }.map(\.payload)
    }

    private static func protectedImageData(in data: Data) throws -> Data {
        var result = Data(signature)
        for value in try preservationChunks(data)
            where value.type != "eXIf" && !value.isXMP
                && value.keyword != "Author" && value.keyword != "Copyright" {
            result.append(value.bytes)
        }
        return result
    }

    private static func number(in data: Data, at offset: Int) -> Int {
        data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
    }

    private static func chunk(type: String, payload: Data) throws -> Data {
        guard type.utf8.count == 4, payload.count <= Int(UInt32.max) else {
            throw DetectionError.malformedPNG
        }
        func numberBytes(_ value: UInt32) -> Data {
            Data([UInt8(value >> 24), UInt8((value >> 16) & 255),
                  UInt8((value >> 8) & 255), UInt8(value & 255)])
        }
        let content = Data(type.utf8) + payload
        return numberBytes(UInt32(payload.count)) + content + numberBytes(crc(content))
    }

    // iDOT records a start row, row count and byte offset from the table's
    // chunk header to the first IDAT of each independently encoded stripe.
    private static func validateImageOffsetTable(at index: Int, in chunks: [Chunk]) throws {
        let table = chunks[index].payload
        guard table.count >= 16, (table.count - 4).isMultiple(of: 12),
              number(in: table, at: 0) == (table.count - 4) / 12,
              chunks[0].payload[12] == 0,
              !chunks.contains(where: { ["acTL", "fcTL", "fdAT"].contains($0.type) }) else {
            throw DetectionError.unsupportedPNG
        }
        let height = number(in: chunks[0].payload, at: 4)
        // ImageIO requires the first IDAT immediately after iDOT, even when
        // a table accounts for the length of an intervening ancillary chunk.
        guard chunks[index + 1].type == "IDAT",
              number(in: table, at: 12) == chunks[index].bytes.count else {
            throw DetectionError.malformedPNG
        }
        var offset = chunks[index].bytes.count
        var imageOffsets = Set<Int>()
        for value in chunks[(index + 1)...] {
            guard value.type == "IDAT" else { break }
            if !value.payload.isEmpty { imageOffsets.insert(offset) }
            offset += value.bytes.count
        }
        var nextRow = 0, previousOffset = 0
        for entry in stride(from: 4, to: table.count, by: 12) {
            let row = number(in: table, at: entry)
            let count = number(in: table, at: entry + 4)
            let imageOffset = number(in: table, at: entry + 8)
            guard row == nextRow, count > 0, count <= height - row,
                  imageOffset > previousOffset, imageOffsets.contains(imageOffset) else {
                throw DetectionError.malformedPNG
            }
            nextRow += count
            previousOffset = imageOffset
        }
        guard nextRow == height else { throw DetectionError.malformedPNG }
    }

    private static func replacingMetadata(in chunks: [Chunk], with edited: [Data],
                                          removing: (Chunk) -> Bool) throws -> Data {
        // Insert at the start of the image stream, including its optional
        // stripe index. The iDOT and every IDAT then retain their exact bytes
        // and positions relative to one another.
        var result = Data(signature), inserted = false
        for value in chunks {
            if !inserted, value.type == "iDOT" || value.type == "IDAT" {
                edited.forEach { result.append($0) }
                inserted = true
            }
            if !removing(value) { result.append(value.bytes) }
        }
        guard inserted else { throw DetectionError.malformedPNG }
        return result
    }

    private static let crcTable: [UInt32] = (0..<256).map { byte in
        var value = UInt32(byte)
        for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0xedb8_8320 : value >> 1 }
        return value
    }

    private static func crc(_ data: Data) -> UInt32 {
        var value: UInt32 = 0xffff_ffff
        for byte in data {
            value = (value >> 8) ^ crcTable[Int((value ^ UInt32(byte)) & 255)]
        }
        return value ^ 0xffff_ffff
    }

    private static func preservationChunks(_ data: Data) throws -> [Chunk] {
        guard data.count >= 20, data.starts(with: signature) else { throw DetectionError.malformedPNG }
        let critical: Set<String> = ["IHDR", "PLTE", "IDAT", "IEND"]
        // Known ancillary chunks remain attached to the original image stream.
        // Apple's iDOT index also gets its row ranges and IDAT offsets checked.
        let ancillary: Set<String> = ["cHRM", "cICP", "gAMA", "iCCP", "sBIT", "sRGB",
            "bKGD", "hIST", "tRNS", "pHYs", "sPLT", "tIME", "iTXt", "tEXt", "zTXt",
            "eXIf", "cLLI", "mDCV", "oFFs", "pCAL", "sCAL", "sTER", "gIFg", "gIFx", "gIFt",
            "acTL", "fcTL", "fdAT", "iDOT"]
        var result: [Chunk] = [], offset = signature.count, seenImage = false, imageEnded = false
        var exifCount = 0, xmpCount = 0, paletteCount = 0
        var imageOffsetTableIndex: Int?
        while offset <= data.count - 12 {
            guard result.count < 100_000 else { throw DetectionError.unsupportedPNG }
            let length = number(in: data, at: offset), start = offset + 8
            guard length <= data.count - start - 4 else { throw DetectionError.malformedPNG }
            let end = start + length, typeBytes = data[offset+4..<start]
            guard typeBytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
                  typeBytes[typeBytes.startIndex + 2] & 32 == 0,
                  Int(crc(data.subdata(in: offset+4..<end))) == number(in: data, at: end) else {
                throw DetectionError.malformedPNG
            }
            let type = String(decoding: typeBytes, as: UTF8.self)
            if !critical.contains(type), !ancillary.contains(type) {
                // Critical or unsafe-to-copy unknown data needs its own writer.
                guard typeBytes[typeBytes.startIndex] & 32 != 0,
                      typeBytes[typeBytes.startIndex + 3] & 32 != 0 else {
                    throw DetectionError.unsupportedPNG
                }
            }
            let value = Chunk(type: type, payload: data.subdata(in: start..<end),
                              bytes: data.subdata(in: offset..<end+4))
            if result.isEmpty { guard type == "IHDR", length == 13 else { throw DetectionError.malformedPNG } }
            else if type == "IHDR" { throw DetectionError.malformedPNG }
            if type == "PLTE" {
                paletteCount += 1
                guard !seenImage, paletteCount == 1 else { throw DetectionError.malformedPNG }
            }
            if type == "IDAT" {
                guard !imageEnded else { throw DetectionError.malformedPNG }; seenImage = true
            } else if seenImage { imageEnded = true }
            if type == "iDOT" {
                guard !seenImage, imageOffsetTableIndex == nil else { throw DetectionError.malformedPNG }
                imageOffsetTableIndex = result.count
            }
            if type == "eXIf" {
                exifCount += 1
                // ImageIO can hide a post-IDAT EXIF block; its managed fields
                // cannot safely participate in the requested edit or no-op.
                guard !seenImage, exifCount == 1 else { throw DetectionError.unsupportedPNG }
            }
            if value.isXMP { xmpCount += 1; guard xmpCount == 1 else { throw DetectionError.unsupportedPNG } }
            result.append(value); offset = end + 4
            if type == "IEND" {
                guard length == 0, seenImage, offset == data.count else { throw DetectionError.malformedPNG }
                if let imageOffsetTableIndex {
                    try validateImageOffsetTable(at: imageOffsetTableIndex, in: result)
                }
                return result
            }
        }
        throw DetectionError.malformedPNG
    }

    /// The property pass already wrote EXIF without changing decoded pixels.
    /// Replace only its XMP packet: a second ImageIO metadata copy can truncate
    /// EXIF UserComment in PNGs. Retain IDAT, colour and EXIF bytes, and keep
    /// an Apple stripe index pointing to the same compressed image data.
    @discardableResult
    static func writeMetadataPacket(
        _ metadata: CGImageMetadata, from sourceURL: URL, to outputURL: URL
    ) throws -> CGImageMetadata {
        let data = try Data(contentsOf: sourceURL, options: .mappedIfSafe)
        let sourceChunks = try preservationChunks(data)
        let canonicalMetadata: CGImageMetadata
        let replacementChunk: Data?
        if let packet = CGImageMetadataCreateXMPData(metadata, nil) as Data? {
            guard let parsed = CGImageMetadataCreateFromXMPData(packet as CFData) else {
                throw DetectionError.malformedPNG
            }
            canonicalMetadata = parsed
            replacementChunk = try chunk(type: "iTXt",
                payload: Data(xmpKeyword + [0, 0, 0, 0, 0]) + packet)
        } else {
            guard CGImageMetadataCopyTags(metadata).map({ CFArrayGetCount($0) == 0 }) ?? true else {
                throw DetectionError.malformedPNG
            }
            // ImageIO returns nil XMP data for an empty semantic tree. A clear
            // can legitimately remove its last tags while native private EXIF
            // remains, so omit XMP rather than treating that result as damage.
            canonicalMetadata = CGImageMetadataCreateMutable()
            replacementChunk = nil
        }

        let output = try replacingMetadata(in: sourceChunks, with: replacementChunk.map { [$0] } ?? []) { $0.isXMP }
        try output.write(to: outputURL, options: .atomic)
        return canonicalMetadata
    }

    static func containsXMP(at url: URL) throws -> Bool {
        try containsXMP(in: Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func containsXMP(in data: Data) throws -> Bool {
        switch try inspect(data) {
        case .none:
            return false
        case .canonicalPacket, .unsupportedRepresentation:
            return true
        }
    }

    static func requiresFailClosed(
        at url: URL,
        sourceMetadata: CGImageMetadata?,
        removingAllGPS: Bool = false
    ) throws -> Bool {
        try inspectForEditing(at: url, sourceMetadata: sourceMetadata,
                              removingAllGPS: removingAllGPS).requiresFailClosed
    }

    static func inspectForEditing(
        at url: URL, sourceMetadata: CGImageMetadata?, removingAllGPS: Bool
    ) throws -> (requiresFailClosed: Bool, hasImageOffsetTable: Bool) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let chunks: [Chunk]
        do {
            chunks = try preservationChunks(data)
            for value in chunks where value.type == "eXIf" {
                try EXIFOriginalDirectoryPreservation.validateTIFF(value.payload)
            }
        }
        catch DetectionError.unsupportedPNG { return (true, false) }
        let requiresFailClosed = try requiresFailClosed(
            in: data,
            sourceMetadata: sourceMetadata,
            removingAllGPS: removingAllGPS
        )
        return (requiresFailClosed, chunks.contains { $0.type == "iDOT" })
    }

    static func requiresFailClosed(
        in data: Data,
        sourceMetadata: CGImageMetadata?,
        removingAllGPS: Bool = false
    ) throws -> Bool {
        switch try inspect(data) {
        case .none:
            return false
        case .unsupportedRepresentation:
            return true
        case .canonicalPacket(let packet):
            // Validate references before even a successful SDK parse: some
            // numeric references are silently changed by both SDK readers.
            guard let packetMetadata = try? sourcePacketMetadata(packet),
                  let sourceMetadata else {
                return true
            }
            guard !containsUnsafeAlternateContainer(in: packetMetadata) else {
                return true
            }
            return !semanticallyContains(
                sourceMetadata,
                everyTagIn: packetMetadata,
                removingAllGPS: removingAllGPS
            )
        }
    }

    private final class SourceXMPValidator: NSObject, XMLParserDelegate {
        var depth = 0
        var elements = 0
        var rejected = false
        func reject(_ parser: XMLParser) { rejected = true; parser.abortParsing() }
        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            depth += 1; elements += 1
            if depth > 64 || elements > 100_000 || attributeDict.count > 128 { reject(parser) }
        }
        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) { depth -= 1 }
        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            reject(parser)
        }
        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String,
                    publicID: String?, systemID: String?) { reject(parser) }
        func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
            reject(parser); return nil
        }
    }

    /// The SDK rejects the single-quoted root namespace used by ExifTool, but
    /// accepts the identical XML when just those two delimiters use quotes.
    /// No property value or other packet byte may change in this fallback.
    private static func sourcePacketMetadata(_ packet: Data) throws -> CGImageMetadata {
        guard packet.count <= 4 * 1024 * 1024, String(data: packet, encoding: .utf8) != nil else {
            throw DetectionError.unsupportedPNG
        }
        try XMPPacketReadWriteSafety.validate(packet)
        let bytes = Array(packet)
        var cursor = 0
        func has(_ token: String) -> Bool {
            let token = Array(token.utf8)
            return cursor + token.count <= bytes.count && bytes[cursor..<cursor + token.count].elementsEqual(token)
        }
        func skipThrough(_ end: String) throws {
            let token = Array(end.utf8)
            while cursor + token.count <= bytes.count {
                if bytes[cursor..<cursor + token.count].elementsEqual(token) { cursor += token.count; return }
                cursor += 1
            }
            throw DetectionError.malformedPNG
        }
        let validator = SourceXMPValidator(), parser = XMLParser(data: packet)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = validator
        guard parser.parse(), !validator.rejected else { throw DetectionError.malformedPNG }
        if let direct = CGImageMetadataCreateFromXMPData(packet as CFData) { return direct }

        cursor = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        let whitespace: Set<UInt8> = [9, 10, 13, 32]
        while cursor < bytes.count {
            if whitespace.contains(bytes[cursor]) { cursor += 1; continue }
            if has("<?") { try skipThrough("?>"); continue }
            if has("<!--") { try skipThrough("-->"); continue }
            break
        }
        guard has("<x:xmpmeta"), cursor + 10 < bytes.count,
              whitespace.contains(bytes[cursor + 10]) else { throw DetectionError.unsupportedPNG }
        cursor += 10
        var delimiters: (Int, Int)?
        while cursor < bytes.count {
            while cursor < bytes.count, whitespace.contains(bytes[cursor]) { cursor += 1 }
            guard cursor < bytes.count else { throw DetectionError.malformedPNG }
            if bytes[cursor] == 62 || bytes[cursor] == 47 { break }
            let start = cursor
            while cursor < bytes.count, !whitespace.contains(bytes[cursor]), bytes[cursor] != 61 { cursor += 1 }
            let name = String(decoding: bytes[start..<cursor], as: UTF8.self)
            while cursor < bytes.count, whitespace.contains(bytes[cursor]) { cursor += 1 }
            guard cursor < bytes.count, bytes[cursor] == 61 else { throw DetectionError.malformedPNG }
            cursor += 1
            while cursor < bytes.count, whitespace.contains(bytes[cursor]) { cursor += 1 }
            guard cursor < bytes.count, bytes[cursor] == 34 || bytes[cursor] == 39 else { throw DetectionError.malformedPNG }
            let open = cursor, quote = bytes[cursor]
            cursor += 1
            let valueStart = cursor
            while cursor < bytes.count, bytes[cursor] != quote { cursor += 1 }
            guard cursor < bytes.count else { throw DetectionError.malformedPNG }
            if name == "xmlns:x" {
                guard delimiters == nil, quote == 39,
                      bytes[valueStart..<cursor].elementsEqual(Array("adobe:ns:meta/".utf8)) else {
                    throw DetectionError.unsupportedPNG
                }
                delimiters = (open, cursor)
            }
            cursor += 1
        }
        guard let (open, close) = delimiters else { throw DetectionError.unsupportedPNG }
        var normalized = packet
        normalized[open] = 34; normalized[close] = 34
        guard let metadata = CGImageMetadataCreateFromXMPData(normalized as CFData) else {
            throw DetectionError.unsupportedPNG
        }
        return metadata
    }

    private static func inspect(_ data: Data) throws -> Inspection {
        guard data.count >= signature.count + 12,
              data.prefix(signature.count).elementsEqual(signature) else {
            throw DetectionError.malformedPNG
        }

        var offset = signature.count
        var canonicalPacket: Data?
        while offset <= data.count - 12 {
            let length = Int(
                UInt32(data[offset]) << 24
                    | UInt32(data[offset + 1]) << 16
                    | UInt32(data[offset + 2]) << 8
                    | UInt32(data[offset + 3])
            )
            let typeStart = offset + 4
            let payloadStart = offset + 8
            guard length <= data.count - payloadStart - 4 else {
                throw DetectionError.malformedPNG
            }
            let payloadEnd = payloadStart + length
            let chunkType = String(
                decoding: data[typeStart..<(typeStart + 4)],
                as: UTF8.self
            )

            if chunkType == "iTXt" || chunkType == "zTXt" || chunkType == "tEXt" {
                let payload = data[payloadStart..<payloadEnd]
                if let separator = payload.firstIndex(of: 0),
                   data[payloadStart..<separator].elementsEqual(xmpKeyword) {
                    guard canonicalPacket == nil,
                          chunkType == "iTXt",
                          let packet = uncompressedITXtPacket(
                            in: data,
                            keywordSeparator: separator,
                            payloadEnd: payloadEnd
                          ) else {
                        return .unsupportedRepresentation
                    }
                    canonicalPacket = packet
                }
            }
            if chunkType == "IEND" {
                guard length == 0 else { throw DetectionError.malformedPNG }
                if let canonicalPacket {
                    return .canonicalPacket(canonicalPacket)
                }
                return .none
            }
            offset = payloadEnd + 4
        }
        throw DetectionError.malformedPNG
    }

    private static func uncompressedITXtPacket(
        in data: Data,
        keywordSeparator: Data.Index,
        payloadEnd: Data.Index
    ) -> Data? {
        var cursor = data.index(after: keywordSeparator)
        guard cursor < payloadEnd else { return nil }
        let compressionFlag = data[cursor]
        cursor = data.index(after: cursor)
        guard cursor < payloadEnd else { return nil }
        let compressionMethod = data[cursor]
        cursor = data.index(after: cursor)
        guard compressionFlag == 0, compressionMethod == 0,
              let languageEnd = data[cursor..<payloadEnd].firstIndex(of: 0) else {
            return nil
        }
        cursor = data.index(after: languageEnd)
        guard cursor <= payloadEnd,
              let translatedKeywordEnd = data[cursor..<payloadEnd].firstIndex(of: 0) else {
            return nil
        }
        let packetStart = data.index(after: translatedKeywordEnd)
        guard packetStart <= payloadEnd else { return nil }
        return Data(data[packetStart..<payloadEnd])
    }

    private static func containsUnsafeAlternateContainer(
        in metadata: CGImageMetadata
    ) -> Bool {
        topLevelTags(in: metadata).contains(where: containsUnsafeAlternateContainer)
    }

    private static func containsUnsafeAlternateContainer(
        in tag: CGImageMetadataTag
    ) -> Bool {
        guard let value = CGImageMetadataTagCopyValue(tag) else { return true }
        switch CGImageMetadataTagGetType(tag) {
        case .alternateArray, .alternateText:
            guard let array = value as? NSArray, array.count <= 1 else {
                return true
            }
            for child in array {
                guard let childTag = metadataTag(from: child) else { return true }
                let qualifiers = (CGImageMetadataTagCopyQualifiers(childTag)
                    as? [CGImageMetadataTag]) ?? []
                for qualifier in qualifiers {
                    let namespace = CGImageMetadataTagCopyNamespace(qualifier) as String? ?? ""
                    let name = CGImageMetadataTagCopyName(qualifier) as String? ?? ""
                    if namespace == "http://www.w3.org/XML/1998/namespace",
                       name == "lang" {
                        guard let languageValue = CGImageMetadataTagCopyValue(qualifier) as? String,
                              languageValue.caseInsensitiveCompare("x-default") == .orderedSame else {
                            return true
                        }
                    }
                }
                if containsUnsafeAlternateContainer(in: childTag) { return true }
            }
            return false
        case .structure, .arrayOrdered, .arrayUnordered:
            let children: [Any]
            if let array = value as? NSArray {
                children = array.map { $0 }
            } else if let dictionary = value as? NSDictionary {
                children = dictionary.allValues
            } else {
                return true
            }
            for child in children {
                guard let childTag = metadataTag(from: child) else { return true }
                if containsUnsafeAlternateContainer(in: childTag) { return true }
            }
            return false
        case .string, .default:
            return false
        case .invalid:
            return true
        @unknown default:
            return true
        }
    }

    private static func semanticallyContains(
        _ sourceMetadata: CGImageMetadata,
        everyTagIn packetMetadata: CGImageMetadata,
        removingAllGPS: Bool
    ) -> Bool {
        let packetTags = topLevelTags(in: packetMetadata).filter {
            !isSyntheticImageIOHasXMPTag($0)
                && !isReplacedGPSMetadataTag($0, removingAllGPS: removingAllGPS)
        }
        let sourceTags = topLevelTags(in: sourceMetadata)
        for packetTag in packetTags {
            let packetIdentifier = semanticIdentifier(of: packetTag)
            let matches = sourceTags.filter {
                semanticIdentifier(of: $0) == packetIdentifier
            }
            guard matches.count == 1,
                  let packetSignature = semanticSignature(of: packetTag),
                  let sourceSignature = semanticSignature(of: matches[0]),
                  packetSignature == sourceSignature else {
                return false
            }
        }
        return true
    }

    private static func topLevelTags(
        in metadata: CGImageMetadata
    ) -> [CGImageMetadataTag] {
        (CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag]) ?? []
    }

    private static func semanticIdentifier(
        of tag: CGImageMetadataTag
    ) -> String {
        let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
        let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
        return encoded(namespace) + encoded(name)
    }

    private static func isSyntheticImageIOHasXMPTag(
        _ tag: CGImageMetadataTag
    ) -> Bool {
        let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
        let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
        return namespace == "http://ns.apple.com/ImageIO/1.0/" && name == "hasXMP"
    }

    private static func isReplacedGPSMetadataTag(
        _ tag: CGImageMetadataTag, removingAllGPS: Bool
    ) -> Bool {
        let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
        let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
        if removingAllGPS {
            // Clearing removes this complete group. ImageIO may normalize GPS
            // destinations or times while reading; their old representation
            // need not survive. Every non-GPS tag still requires exact coverage.
            return name.hasPrefix("GPS") && (
                namespace == kCGImageMetadataNamespaceExif as String
                    || namespace == "http://cipa.jp/exif/1.0/"
            )
        }
        guard PhotoLocationMetadataRemoval.isGPSTag(tag) else { return false }
        // These are replaced on every write and the installed image is then
        // verified against the requested point. Ignore only these managed GPS
        // tags so harmless decimal-to-DMS ImageIO normalization cannot reject
        // a repeat write; every other XMP tag still requires exact coverage.
        return alwaysReplacedGPSMetadataNames.contains(name)
    }

    static let alwaysReplacedGPSMetadataNames: Set<String> = [
        "GPSLatitude",
        "GPSLatitudeRef",
        "GPSLongitude",
        "GPSLongitudeRef",
        "GPSAltitude",
        "GPSAltitudeRef",
        "GPSHPositioningError",
        "GPSMapDatum"
    ]

    // Also used to verify a rendered Photos version without flattening XMP
    // structures, array ordering, or qualifiers into property strings.
    static func semanticSignature(
        of tag: CGImageMetadataTag,
        ignoringArrayElementName: Bool = false
    ) -> String? {
        guard let namespace = CGImageMetadataTagCopyNamespace(tag) as String?,
              let name = CGImageMetadataTagCopyName(tag) as String?,
              let value = CGImageMetadataTagCopyValue(tag) else {
            return nil
        }
        // ImageIO reads a PNG's EXIF UserComment as a string, but parsing its
        // XMP packet exposes the same text as one x-default language entry.
        // Normalize only that lossless mapping; retain all other language
        // entries, qualifiers, structures and namespaces in the comparison.
        let defaultComment = defaultLanguageUserComment(in: tag)
        let type = defaultComment == nil ? CGImageMetadataTagGetType(tag) : .string
        guard let valueSignature = semanticValueSignature(
                defaultComment.map { $0 as CFString } ?? value,
                metadataType: type,
                namespace: namespace,
                name: name
              ) else {
            return nil
        }
        let qualifierTags = (CGImageMetadataTagCopyQualifiers(tag)
            as? [CGImageMetadataTag]) ?? []
        var qualifierSignatures: [String] = []
        qualifierSignatures.reserveCapacity(qualifierTags.count)
        for qualifier in qualifierTags {
            guard let qualifierSignature = semanticSignature(of: qualifier) else {
                return nil
            }
            qualifierSignatures.append(qualifierSignature)
        }
        qualifierSignatures.sort()
        return encoded("tag")
            + encoded(namespace)
            + encoded(ignoringArrayElementName ? "[]" : name)
            + encoded(String(type.rawValue))
            + encoded(valueSignature)
            + encoded(qualifierSignatures.joined())
    }

    private static func defaultLanguageUserComment(in tag: CGImageMetadataTag) -> String? {
        guard CGImageMetadataTagCopyNamespace(tag) as String? == kCGImageMetadataNamespaceExif as String,
              CGImageMetadataTagCopyName(tag) as String? == "UserComment",
              CGImageMetadataTagGetType(tag) == .alternateText,
              let values = CGImageMetadataTagCopyValue(tag) as? NSArray,
              values.count == 1,
              let child = metadataTag(from: values[0]),
              CGImageMetadataTagCopyNamespace(child) as String? == kCGImageMetadataNamespaceExif as String,
              CGImageMetadataTagGetType(child) == .string,
              let text = CGImageMetadataTagCopyValue(child) as? String,
              let qualifiers = CGImageMetadataTagCopyQualifiers(child) as? [CGImageMetadataTag],
              qualifiers.count == 1,
              CGImageMetadataTagCopyNamespace(qualifiers[0]) as String? == "http://www.w3.org/XML/1998/namespace",
              CGImageMetadataTagCopyName(qualifiers[0]) as String? == "lang",
              (CGImageMetadataTagCopyValue(qualifiers[0]) as? String)?.lowercased() == "x-default" else {
            return nil
        }
        return text
    }

    private static func semanticValueSignature(
        _ value: CFTypeRef,
        metadataType: CGImageMetadataType,
        namespace: String,
        name: String
    ) -> String? {
        switch metadataType {
        case .structure:
            guard let dictionary = value as? NSDictionary else { return nil }
            var children: [String] = []
            children.reserveCapacity(dictionary.count)
            for (_, child) in dictionary {
                guard let childTag = metadataTag(from: child),
                      let childSignature = semanticSignature(of: childTag) else {
                    return nil
                }
                children.append(childSignature)
            }
            children.sort()
            return encoded("structure") + encoded(children.joined())
        case .arrayOrdered, .alternateArray:
            guard let array = value as? NSArray else { return nil }
            var children: [String] = []
            children.reserveCapacity(array.count)
            for child in array {
                guard let childSignature = semanticArrayElementSignature(
                    child, namespace: namespace, name: name
                ) else { return nil }
                children.append(childSignature)
            }
            return encoded("ordered") + encoded(children.joined())
        case .arrayUnordered, .alternateText:
            guard let array = value as? NSArray else { return nil }
            var children: [String] = []
            children.reserveCapacity(array.count)
            for child in array {
                guard let childSignature = semanticArrayElementSignature(
                    child, namespace: namespace, name: name
                ) else { return nil }
                children.append(childSignature)
            }
            children.sort()
            return encoded("unordered") + encoded(children.joined())
        case .string, .default:
            return scalarSignature(
                value,
                namespace: namespace,
                name: name
            )
        case .invalid:
            return nil
        @unknown default:
            return nil
        }
    }

    private static func semanticArrayElementSignature(
        _ value: Any, namespace: String, name: String
    ) -> String? {
        if let tag = metadataTag(from: value) {
            return semanticSignature(of: tag, ignoringArrayElementName: true)
        }
        let object = value as AnyObject
        let typeID = CFGetTypeID(object)
        let expected: String
        if typeID == CFStringGetTypeID() {
            expected = object as! String
        } else if typeID == CFNumberGetTypeID() {
            let number = unsafeBitCast(object, to: CFNumber.self)
            guard !CFNumberIsFloatType(number), let value = object as? NSNumber,
                  !(value is NSDecimalNumber) else { return nil }
            expected = value.stringValue
        } else {
            // Native booleans, floating-point values and untyped containers
            // cannot be flattened without risking a change in ImageIO's XMP.
            return nil
        }
        // Native EXIF arrays such as ISOSpeedRatings may expose exact integers,
        // while reading the same XMP returns string-valued metadata tags.
        guard let tag = CGImageMetadataTagCreate(
            namespace as CFString, "array" as CFString, name as CFString,
            .string, object
        ), CGImageMetadataTagCopyValue(tag) as? String == expected else { return nil }
        return semanticSignature(of: tag, ignoringArrayElementName: true)
    }

    private static func metadataTag(from value: Any) -> CGImageMetadataTag? {
        let object = value as AnyObject
        guard CFGetTypeID(object) == CGImageMetadataTagGetTypeID() else {
            return nil
        }
        return unsafeBitCast(object, to: CGImageMetadataTag.self)
    }

    private static func scalarSignature(
        _ value: CFTypeRef,
        namespace: String,
        name: String
    ) -> String? {
        let typeID = CFGetTypeID(value)
        if typeID == CFStringGetTypeID() {
            let string = value as! String
            if namespace == kCGImageMetadataNamespaceExif as String, name == "UserComment" {
                let text = String(string.reversed().drop(while: { $0 == "\0" }).reversed())
                return encoded("string") + encoded(text)
            }
            if namespace == kCGImageMetadataNamespaceExif as String,
               name == "GPSDestLatitude" || name == "GPSDestLongitude",
               let coordinate = normalizedGPSDestinationCoordinate(string, name: name) {
                return encoded("exif-gps-destination") + encoded(coordinate)
            }
            if namespace == kCGImageMetadataNamespaceExif as String,
               exifGPSRationalNames.contains(name),
               let rational = normalizedRational(string) {
                return encoded("exif-gps-rational") + encoded(rational)
            }
            if namespace == kCGImageMetadataNamespaceExif as String,
               name == "GPSTimeStamp" {
                return encoded("exif-gps-time") + encoded(normalizedUTCTimestamp(string))
            }
            return encoded("string") + encoded(string)
        }
        if typeID == CFBooleanGetTypeID() {
            let boolean = unsafeBitCast(value, to: CFBoolean.self)
            return encoded("boolean") + encoded(CFBooleanGetValue(boolean) ? "true" : "false")
        }
        if typeID == CFNumberGetTypeID() {
            let string = String(describing: value)
            if namespace == kCGImageMetadataNamespaceExif as String,
               exifGPSRationalNames.contains(name),
               let rational = normalizedRational(string) {
                return encoded("exif-gps-rational") + encoded(rational)
            }
            return encoded("number") + encoded(string)
        }
        if typeID == CFDateGetTypeID() {
            return encoded("date") + encoded(String(describing: value))
        }
        return nil
    }

    private static let exifGPSRationalNames: Set<String> = [
        "GPSAltitude",
        "GPSDOP",
        "GPSSpeed",
        "GPSTrack",
        "GPSImgDirection",
        "GPSDestBearing",
        "GPSDestDistance",
        "GPSHPositioningError"
    ]

    private static func normalizedGPSDestinationCoordinate(
        _ value: String, name: String
    ) -> String? {
        // ImageIO can expose an unchanged destination as "34,0" after writing
        // "34" into the PNG packet. Compare those exact degree/minute values,
        // retaining any hemisphere suffix. Do not omit these preserved fields
        // or accept rounding differences, unknown syntax, or other namespaces.
        guard !value.isEmpty, value.utf8.count <= 64 else { return nil }
        var magnitude = value
        var hemisphere = ""
        let directions = name == "GPSDestLatitude" ? "NS" : "EW"
        if let last = magnitude.last, directions.contains(last) {
            hemisphere = String(last)
            magnitude.removeLast()
            guard !magnitude.hasPrefix("-") else { return nil }
        }
        let components = magnitude.split(separator: ",", omittingEmptySubsequences: false)
        guard components.count == 1 || components.count == 2 else { return nil }
        let degreeText = String(components[0])
        let degreePattern = components.count == 2
            ? "^[+-]?[0-9]+$"
            : "^[+-]?(?:[0-9]+(?:\\.[0-9]*)?|\\.[0-9]+)$"
        guard degreeText.utf8.count <= 30,
              degreeText.range(of: degreePattern, options: .regularExpression)
                == degreeText.startIndex..<degreeText.endIndex,
              let degrees = Decimal(string: degreeText, locale: Locale(identifier: "en_US_POSIX")) else {
            return nil
        }
        var coordinate = degrees
        if components.count == 2 {
            let minuteText = String(components[1])
            guard minuteText.utf8.count <= 30,
            minuteText.range(
                of: "^(?:[0-9]+(?:\\.[0-9]*)?|\\.[0-9]+)$",
                options: .regularExpression
            ) == minuteText.startIndex..<minuteText.endIndex,
            let minutes = Decimal(string: minuteText, locale: Locale(identifier: "en_US_POSIX")),
            minutes >= 0, minutes < 60 else { return nil }
            coordinate += degreeText.hasPrefix("-") ? -(minutes / 60) : minutes / 60
        }
        let limit: Decimal = name == "GPSDestLatitude" ? 90 : 180
        guard coordinate >= -limit, coordinate <= limit else { return nil }
        return NSDecimalNumber(decimal: coordinate).stringValue + hemisphere
    }

    private static func normalizedRational(_ value: String) -> String? {
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 1 || components.count == 2,
              let numerator = Decimal(
                string: String(components[0]),
                locale: Locale(identifier: "en_US_POSIX")
              ) else {
            return nil
        }
        let denominator: Decimal
        if components.count == 2 {
            guard let parsedDenominator = Decimal(
                string: String(components[1]),
                locale: Locale(identifier: "en_US_POSIX")
            ), parsedDenominator != 0 else {
                return nil
            }
            denominator = parsedDenominator
        } else {
            denominator = 1
        }
        return NSDecimalNumber(decimal: numerator / denominator).stringValue
    }

    private static func normalizedUTCTimestamp(_ value: String) -> String {
        if value.hasSuffix("+00:00") {
            return String(value.dropLast(6))
        }
        if value.hasSuffix("+0000") {
            return String(value.dropLast(5))
        }
        if value.hasSuffix("Z") {
            return String(value.dropLast())
        }
        return value
    }

    private static func encoded(_ value: String) -> String {
        "\(value.utf8.count):\(value)"
    }
}

private enum PhotoMetadataDateFormatter {
    private static let exifCaptureDatePattern = try! NSRegularExpression(pattern:
        #"^([0-9]{1,4}):([0-9]{1,2}):([0-9]{1,2}) ([0-9]{1,2}):([0-9]{1,2}):([0-9]{1,2})(?:\.([0-9]+))?$"#)
    private static let isoCaptureDatePattern = try! NSRegularExpression(pattern:
        #"^([0-9]{1,4})-([0-9]{1,2})-([0-9]{1,2})T([0-9]{1,2}):([0-9]{1,2}):([0-9]{1,2})(?:\.([0-9]+))?(Z|[+-][0-9]{2}(?::?[0-9]{2}){0,2})?$"#)

    static func exifTimeZone(_ value: Any?) -> TimeZone? {
        guard let text = value as? String else { return nil }
        let bytes = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard bytes.count == 6, bytes[0] == 43 || bytes[0] == 45, bytes[3] == 58,
              [1, 2, 4, 5].allSatisfy({ (48...57).contains(bytes[$0]) }) else { return nil }
        let hours = Int(bytes[1] - 48) * 10 + Int(bytes[2] - 48)
        let minutes = Int(bytes[4] - 48) * 10 + Int(bytes[5] - 48)
        guard hours <= 23, minutes < 60 else { return nil }
        return TimeZone(secondsFromGMT: (hours * 3600 + minutes * 60) * (bytes[0] == 45 ? -1 : 1))
    }

    private static let captureDateFormatterLock = NSLock()
    private static let captureDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        return formatter
    }()

    private static let videoDateFormatterLock = NSLock()
    private nonisolated(unsafe) static let videoDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        return formatter
    }()

    private static let outputStemDateFormatterLock = NSLock()
    private static let outputStemDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter
    }()

    static func parseCaptureDate(
        _ value: String,
        format: String,
        timezone: TimeZone
    ) -> Date? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let isISO = format.contains("'T'")
        let pattern = isISO ? isoCaptureDatePattern : exifCaptureDatePattern
        let fullRange = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = pattern.firstMatch(in: value, range: fullRange), match.range == fullRange else { return nil }
        func text(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: value) else { return nil }
            return String(value[range])
        }
        guard let year = text(1).flatMap(Int.init), let month = text(2).flatMap(Int.init),
              let day = text(3).flatMap(Int.init), let hour = text(4).flatMap(Int.init),
              let minute = text(5).flatMap(Int.init), let second = text(6).flatMap(Int.init),
              year > 0, (1...12).contains(month), (0...23).contains(hour),
              (0...59).contains(minute), (0...59).contains(second) else { return nil }
        // DateFormatter normalizes invalid month-end days even when leniency
        // is disabled. Check the Gregorian fields before accepting its result.
        let leapYear = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let monthDays = [31, leapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...monthDays[month - 1]).contains(day) else { return nil }
        let fraction = text(7), zone = isISO ? text(8) : nil
        guard format.contains(".SSS") == (fraction != nil),
              format.hasSuffix("XXXXX") == (zone != nil) else { return nil }
        var wholeValue = value
        if let fractionRange = Range(match.range(at: 7), in: value) {
            wholeValue.removeSubrange(value.index(before: fractionRange.lowerBound)..<fractionRange.upperBound)
        }
        captureDateFormatterLock.lock()
        defer { captureDateFormatterLock.unlock() }
        captureDateFormatter.timeZone = timezone
        captureDateFormatter.dateFormat = format.replacingOccurrences(of: ".SSS", with: "")
        guard let wholeDate = captureDateFormatter.date(from: wholeValue) else { return nil }
        if zone == nil {
            // A camera wall time inside a daylight-saving gap does not exist.
            // DateFormatter can silently move it forward despite strict
            // parsing, which would match a different point on the track.
            // Explicit ISO offsets already identify an absolute instant;
            // separate EXIF offsets arrive as a fixed-offset timezone here.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timezone
            let fields = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                                 from: wholeDate)
            guard fields.year == year, fields.month == month, fields.day == day,
                  fields.hour == hour, fields.minute == minute, fields.second == second else { return nil }
        }
        // Parse whole seconds first: DateFormatter silently truncates embedded
        // fractions to milliseconds regardless of their original precision.
        return addingSubsecond(fraction, to: wholeDate)
    }

    static func addingSubsecond(_ value: Any?, to wholeSecond: Date) -> Date {
        let fraction = exifSubsecond(value)
        guard fraction > 0 else { return wholeSecond }
        // Date can round late nanoseconds into the following second. Keep the
        // encoded capture day (and the copyright year at New Year) intact.
        let seconds = wholeSecond.timeIntervalSinceReferenceDate
        return Date(timeIntervalSinceReferenceDate: min(seconds + fraction, (seconds + 1).nextDown))
    }

    static func exifSubsecond(_ value: Any?) -> TimeInterval {
        guard let value = value as? String else { return 0 }
        let digits = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return 0 }
        // EXIF stores digits after the decimal point in a separate ASCII tag.
        // Bound precision to nanoseconds without treating long digit strings
        // as integers, or rounding an all-nines fraction to the next second.
        return Double("0." + digits.prefix(9)) ?? 0
    }

    static func parseVideoDate(_ value: String) -> Date? {
        videoDateFormatterLock.lock()
        defer { videoDateFormatterLock.unlock() }
        return videoDateFormatter.date(from: value)
    }

    static func outputStemSuffix(from date: Date) -> String {
        outputStemDateFormatterLock.lock()
        defer { outputStemDateFormatterLock.unlock() }
        return outputStemDateFormatter.string(from: date)
    }
}

struct MetadataProfile: Sendable {
    let author: String
    let email: String
    let website: String
    let copyrightOverride: String
    let isAuthorEnabled: Bool
    let isEmailEnabled: Bool
    let isWebsiteEnabled: Bool
    let isCopyrightEnabled: Bool
    let cameraTimeZoneIdentifier: String
    let cameraClockOffsetSeconds: Int
    let maxMatchInterval: TimeInterval

    var hasEnabledWrittenInformation: Bool {
        isAuthorEnabled || isEmailEnabled || isWebsiteEnabled || isCopyrightEnabled
    }

    @MainActor
    init(settings: AppSettings) {
        author = settings.isAuthorMetadataEnabled ? settings.effectiveAuthor : ""
        email = settings.isEmailMetadataEnabled ? settings.effectiveEmail : ""
        website = settings.isWebsiteMetadataEnabled ? settings.effectiveWebsite : ""
        copyrightOverride = CopyrightNotice.prefixed(settings.copyright)
        isAuthorEnabled = settings.isAuthorMetadataEnabled
        isEmailEnabled = settings.isEmailMetadataEnabled
        isWebsiteEnabled = settings.isWebsiteMetadataEnabled
        isCopyrightEnabled = settings.isCopyrightMetadataEnabled
        cameraTimeZoneIdentifier = settings.cameraTimeZoneIdentifier
        cameraClockOffsetSeconds = min(max(settings.cameraClockOffsetSeconds, -43_200), 43_200)
        maxMatchInterval = min(max(settings.maxMatchHours, 0.5), 12) * 3_600
    }

    init(
        author: String,
        email: String,
        website: String,
        copyrightOverride: String,
        isAuthorEnabled: Bool? = nil,
        isEmailEnabled: Bool? = nil,
        isWebsiteEnabled: Bool? = nil,
        isCopyrightEnabled: Bool = true,
        cameraTimeZoneIdentifier: String,
        cameraClockOffsetSeconds: Int,
        maxMatchInterval: TimeInterval
    ) {
        self.author = author
        self.email = email
        self.website = website
        self.copyrightOverride = copyrightOverride
        self.isAuthorEnabled = isAuthorEnabled ?? !author.isEmpty
        self.isEmailEnabled = isEmailEnabled ?? !email.isEmpty
        self.isWebsiteEnabled = isWebsiteEnabled ?? !website.isEmpty
        self.isCopyrightEnabled = isCopyrightEnabled
        self.cameraTimeZoneIdentifier = cameraTimeZoneIdentifier
        self.cameraClockOffsetSeconds = cameraClockOffsetSeconds
        self.maxMatchInterval = maxMatchInterval
    }

    func copyrightNotice(for captureDate: Date) -> String {
        guard isCopyrightEnabled else { return "" }
        if !copyrightOverride.isEmpty { return copyrightOverride }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: cameraTimeZoneIdentifier) ?? .autoupdatingCurrent
        return CopyrightNotice.standard(
            year: calendar.component(.year, from: captureDate),
            author: author
        )
    }
}

enum TaggedMediaKind: String, Hashable, Sendable {
    case photo
    case rawPhoto
    case video

    static let supportedPhotoFilenameExtensions: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "hif", "png", "tif", "tiff"
    ]
    static let supportedRAWFilenameExtensions: Set<String> = [
        "3fr", "arw", "axr", "cr2", "cr3", "crw", "dcr", "dng", "dxo",
        "erf", "fff", "iiq", "mos", "mrw", "nef", "nefx", "nrw", "orf",
        "pef", "raf", "raw", "rw2", "rwl", "sr2", "srf", "srw"
    ]
    static let supportedVideoFilenameExtensions: Set<String> = [
        "mov", "mp4", "m4v"
    ]

    static var supportedFileContentTypes: [UTType] {
        var types: [UTType] = [
            .jpeg,
            .heic,
            .heif,
            .png,
            .tiff,
            .quickTimeMovie,
            .mpeg4Movie
        ]
        if !types.contains(.rawImage) {
            types.append(.rawImage)
        }
        for ext in supportedRAWFilenameExtensions.sorted() {
            guard let rawType = UTType(filenameExtension: ext),
                  !types.contains(rawType) else { continue }
            types.append(rawType)
        }
        if let m4v = UTType(filenameExtension: "m4v"), !types.contains(m4v) {
            types.append(m4v)
        }
        return types
    }

    static func infer(from url: URL) -> TaggedMediaKind? {
        let ext = url.pathExtension.lowercased()
        if supportedPhotoFilenameExtensions.contains(ext) { return .photo }
        if supportedRAWFilenameExtensions.contains(ext) { return .rawPhoto }
        if let type = UTType(filenameExtension: ext), type.conforms(to: .rawImage) {
            return .rawPhoto
        }
        if supportedVideoFilenameExtensions.contains(ext) { return .video }
        return nil
    }

    static func inferFromImageContent(at url: URL) -> TaggedMediaKind? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil else {
            return nil
        }

        // A successfully parsed CGImageSource is already authoritative image
        // evidence. On some macOS versions Launch Services reports concrete
        // image types such as public.jpeg as not conforming to public.image;
        // treating that registry result as a readability check rejects valid
        // camera files. Use the concrete RAW signal only to distinguish RAW
        // from other images, not to decide whether the image is readable.
        if infer(from: url) == .rawPhoto {
            return .rawPhoto
        }
        if let typeIdentifier = CGImageSourceGetType(source),
           let type = UTType(typeIdentifier as String),
           type.conforms(to: .rawImage) {
            return .rawPhoto
        }
        return .photo
    }
}

enum VideoMetadataRetentionPolicy {
    // AVAssetExportSession writes .quickTimeUserDataLocationISO6709 to MP4
    // and M4V as the ISO user-data `loci` item. AVFoundation exposes the
    // normalized readback identifier but does not provide a named constant.
    static let isoUserDataLocation = AVMetadataIdentifier(rawValue: "uiso/loci")

    static let locationIdentifiers: Set<AVMetadataIdentifier> = [
        .quickTimeMetadataLocationISO6709,
        .quickTimeUserDataLocationISO6709,
        .commonIdentifierLocation,
        .identifier3GPUserDataLocation,
        isoUserDataLocation,
        AVMetadataIdentifier(rawValue: "udta/loci"),
        .quickTimeMetadataLocationName,
        .quickTimeMetadataLocationBody,
        .quickTimeMetadataLocationNote,
        .quickTimeMetadataLocationRole,
        .quickTimeMetadataLocationDate,
        .quickTimeMetadataLocationHorizontalAccuracyInMeters,
        AVMetadataIdentifier(rawValue: "mdta/com.apple.quicktime.location.facingDirection")
    ]

    static func isLocationIdentifier(_ identifier: AVMetadataIdentifier?) -> Bool {
        guard let identifier else { return false }
        return locationIdentifiers.contains(identifier)
    }

    static func shouldRetain(_ item: AVMetadataItem) -> Bool {
        !isLocationIdentifier(item.identifier)
    }
}

enum VideoWrittenMetadata {
    enum Field: CaseIterable { case author, email, website, copyright }
    static let email = AVMetadataIdentifier(rawValue: "mdta/\(AppIdentity.videoMetadataPrefix)email")
    static let website = AVMetadataIdentifier(rawValue: "mdta/\(AppIdentity.videoMetadataPrefix)website")

    /// Recognizes ShutterMap email/website QuickTime `mdta` keys across both the
    /// open-source (`org.shuttermap.*`) and vendor/App Store (`*.shuttermap.*`) channels
    /// so clearing written info in either channel never leaves personal contact metadata behind.
    private static func isShutterMapMDTAIdentifier(_ raw: String, suffix: String) -> Bool {
        guard raw.hasPrefix("mdta/") else { return false }
        let key = raw.dropFirst("mdta/".count).lowercased()
        return key == "org.shuttermap.\(suffix)" || key.hasSuffix(".shuttermap.\(suffix)")
    }

    static func field(for id: AVMetadataIdentifier?) -> Field? {
        guard let id else { return nil }
        switch id {
        case .quickTimeMetadataAuthor, .quickTimeUserDataAuthor, .commonIdentifierAuthor, .iTunesMetadataAuthor, AVMetadataIdentifier(rawValue: "uiso/auth"): return .author
        case email: return .email
        case website: return .website
        case .quickTimeMetadataCopyright, .quickTimeUserDataCopyright, .commonIdentifierCopyrights, .iTunesMetadataCopyright, .isoUserDataCopyright: return .copyright
        default:
            if isShutterMapMDTAIdentifier(id.rawValue, suffix: "email") { return .email }
            if isShutterMapMDTAIdentifier(id.rawValue, suffix: "website") { return .website }
            return nil
        }
    }

    static func values(profile: MetadataProfile, captureDate: Date) -> [Field: String] {
        var values: [Field: String] = [:]
        if profile.isAuthorEnabled { values[.author] = profile.author }
        if profile.isEmailEnabled { values[.email] = profile.email }
        if profile.isWebsiteEnabled { values[.website] = profile.website }
        if profile.isCopyrightEnabled { values[.copyright] = profile.copyrightNotice(for: captureDate) }
        return values
    }

    static func item(field: Field, value: String, fileType: AVFileType) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = switch field {
        case .author: fileType == .mov ? .quickTimeMetadataAuthor : .quickTimeUserDataAuthor
        case .email: email
        case .website: website
        case .copyright: fileType == .mov ? .quickTimeMetadataCopyright : .quickTimeUserDataCopyright
        }
        item.value = value as NSString
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        return item
    }
}

/// Changes movie and track metadata without asking an exporter to rewrite sample
/// tables, edit lists or compressed media. Existing chunk/fragment offsets keep
/// pointing at the same bytes; only a growing movie header moves to the end.
enum ISOVideoMetadataEditor {
    enum Failure: Error { case invalidContainer, invalidValue }
    struct NestedXMPInspection {
        let hasNestedXMP: Bool
        let hasLocation: Bool
        let hasWrittenInformation: Bool
        let packetCanonicalDigests: [String]
        let survivingScrubbedDigests: [String]
        let nestedUUIDPackets: Set<Data>
    }
    struct FreeSpaceInspection {
        let hasLocation: Bool
        let hasWrittenInformation: Bool
    }
    static let adobeXMPUUID = Data([0xbe,0x7a,0xcf,0xcb,0x97,0xa9,0x42,0xe8,
                                    0x9c,0x71,0x99,0x94,0x91,0xe3,0xaf,0xac])
    private static let xmpBoxKind = Data("XMP_".utf8)
    private struct Box {
        let start: Int, end: Int, header: Int, kind: Data
        var payload: Int { start + header }
    }
    private static func isNestedAdobeXMP(_ entry: Box, in data: Data) -> Bool {
        if entry.kind == xmpBoxKind { return true }
        return entry.kind == Data("uuid".utf8)
            && entry.end - entry.payload >= adobeXMPUUID.count
            && data[entry.payload..<(entry.payload + adobeXMPUUID.count)] == adobeXMPUUID
    }
    private static func nestedXMPPacket(from entry: Box, in data: Data) -> Data {
        if entry.kind == xmpBoxKind {
            return Data(data[entry.payload..<entry.end])
        }
        return Data(data[(entry.payload + adobeXMPUUID.count)..<entry.end])
    }
    private static func trimmedNestedXMPData(_ packet: Data) -> Data {
        var xml = packet
        while xml.last == 0 { xml.removeLast() }
        return xml
    }
    private static func parsedNestedXMP(from packet: Data) throws -> CGImageMetadata {
        guard !packet.isEmpty, packet.count <= 32 * 1024 * 1024 else {
            throw VideoXMPBox.Error.invalid
        }
        do {
            try XMPPacketReadWriteSafety.validate(packet)
        } catch {
            throw VideoXMPBox.Error.invalid
        }
        let xml = trimmedNestedXMPData(packet)
        guard !xml.isEmpty,
              let parsed = CGImageMetadataCreateFromXMPData(xml as CFData) else {
            throw VideoXMPBox.Error.invalid
        }
        return parsed
    }
    private static func scrubNestedXMP(
        _ packet: Data,
        clearScope: PhotoMetadataClearScope
    ) throws -> Data? {
        let original = try parsedNestedXMP(from: packet)
        let cleaned = try PhotoLocationMetadataRemoval.removing(clearScope, from: original)
        var bookkeepingPaths: [CFString] = []
        CGImageMetadataEnumerateTagsUsingBlock(cleaned, nil, nil) { path, tag in
            if CGImageMetadataTagCopyNamespace(tag) as String? == "http://ns.apple.com/ImageIO/1.0/",
               ["hasXMP", "hasIIM"].contains(CGImageMetadataTagCopyName(tag) as String? ?? "") {
                bookkeepingPaths.append(path)
            }
            return true
        }
        bookkeepingPaths.forEach { CGImageMetadataRemoveTagWithPath(cleaned, nil, $0) }
        if (CGImageMetadataCopyTags(cleaned) as? [CGImageMetadataTag])?.isEmpty != false {
            return nil
        }
        guard let output = CGImageMetadataCreateXMPData(cleaned, nil) as Data?,
              let readback = CGImageMetadataCreateFromXMPData(output as CFData) else {
            throw VideoXMPBox.Error.invalid
        }
        if clearScope.removesLocation, PhotoLocationMetadataRemoval.hasGPS(readback) {
            throw VideoXMPBox.Error.invalid
        }
        if clearScope.removesWrittenInformation,
           try PhotoLocationMetadataRemoval.hasWrittenInformation(properties: [:], metadata: readback) {
            throw VideoXMPBox.Error.invalid
        }
        guard PhotoLibraryRenderedPhotoWriter.preservesMetadata(cleaned, in: readback) else {
            throw VideoXMPBox.Error.invalid
        }
        return output
    }
    private static func canonicalXMPDigest(for metadata: CGImageMetadata) -> String {
        var entries: [String] = []
        CGImageMetadataEnumerateTagsUsingBlock(
            metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
        ) { path, tag in
            let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
            let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
            if namespace == "http://ns.apple.com/ImageIO/1.0/",
               ["hasXMP", "hasIIM"].contains(name) {
                return true
            }
            let typeRaw = CGImageMetadataTagGetType(tag).rawValue
            let value = CGImageMetadataTagCopyValue(tag)
            let serializedValue: String
            switch CGImageMetadataTagGetType(tag) {
            case .arrayUnordered, .arrayOrdered, .alternateArray, .alternateText, .structure:
                // Leaf children are enumerated recursively; record container kind only.
                serializedValue = "container"
            default:
                serializedValue = value.map { String(describing: $0) } ?? ""
            }
            entries.append("\(path as String)|\(namespace)|\(name)|\(typeRaw)|\(serializedValue)")
            return true
        }
        entries.sort()
        let digest = SHA256.hash(data: Data(entries.joined(separator: "\n").utf8))
        return Data(digest).base64EncodedString()
    }
    static func inspectNestedXMP(
        at url: URL,
        clearScope: PhotoMetadataClearScope? = nil,
        tolerateMalformedNonGPS: Bool = false
    ) throws -> NestedXMPInspection {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        let layoutInfo = try layout(file)
        let movieData = layoutInfo.movieData
        let movies = try children(movieData, from: 0, to: movieData.count)
        guard movies.count == 1, movies[0].kind == Data("moov".utf8) else {
            throw Failure.invalidContainer
        }
        var hasNestedXMP = false
        var hasLocation = false
        var hasWrittenInformation = false
        var packetCanonicalDigests: [String] = []
        var survivingScrubbedDigests: [String] = []
        var nestedUUIDPackets: Set<Data> = []
        func inspectXMPBox(_ entry: Box) throws {
            hasNestedXMP = true
            let packet = nestedXMPPacket(from: entry, in: movieData)
            if entry.kind == Data("uuid".utf8) {
                nestedUUIDPackets.insert(packet)
            }
            if tolerateMalformedNonGPS {
                let trimmed = trimmedNestedXMPData(packet)
                guard !trimmed.isEmpty,
                      let parsed = CGImageMetadataCreateFromXMPData(trimmed as CFData) else {
                    return
                }
                let packetHasGPS = PhotoLocationMetadataRemoval.hasGPS(parsed)
                if packetHasGPS { hasLocation = true }
                if let metadata = try? parsedNestedXMP(from: packet) {
                    packetCanonicalDigests.append(canonicalXMPDigest(for: metadata))
                    if try PhotoLocationMetadataRemoval.hasWrittenInformation(properties: [:], metadata: metadata) {
                        hasWrittenInformation = true
                    }
                    if !packetHasGPS {
                        survivingScrubbedDigests.append(canonicalXMPDigest(for: metadata))
                    }
                }
                if packetHasGPS, let clearScope,
                   let scrubbedData = try scrubNestedXMP(packet, clearScope: clearScope) {
                    let scrubbedMeta = try parsedNestedXMP(from: scrubbedData)
                    survivingScrubbedDigests.append(canonicalXMPDigest(for: scrubbedMeta))
                }
                return
            }
            let metadata = try parsedNestedXMP(from: packet)
            packetCanonicalDigests.append(canonicalXMPDigest(for: metadata))
            if PhotoLocationMetadataRemoval.hasGPS(metadata) { hasLocation = true }
            if try PhotoLocationMetadataRemoval.hasWrittenInformation(properties: [:], metadata: metadata) {
                hasWrittenInformation = true
            }
            if let clearScope,
               let scrubbedData = try scrubNestedXMP(packet, clearScope: clearScope) {
                let scrubbedMeta = try parsedNestedXMP(from: scrubbedData)
                survivingScrubbedDigests.append(canonicalXMPDigest(for: scrubbedMeta))
            }
        }
        func scanMeta(_ container: Box) throws {
            let prefix = try (container.end - container.payload >= 4
                && number(movieData, container.payload, 4) == 0) ? 4 : 0
            for entry in try children(movieData, from: container.payload + prefix, to: container.end) {
                if isNestedAdobeXMP(entry, in: movieData) {
                    try inspectXMPBox(entry)
                }
            }
        }
        func scanUserData(_ container: Box) throws {
            for entry in try children(
                movieData,
                from: container.payload,
                to: container.end,
                allowsTrailingZeroTerminator: true
            ) {
                if isNestedAdobeXMP(entry, in: movieData) {
                    try inspectXMPBox(entry)
                } else if entry.kind == Data("meta".utf8) {
                    try scanMeta(entry)
                }
            }
        }
        for entry in try children(movieData, from: movies[0].payload, to: movies[0].end) {
            if isNestedAdobeXMP(entry, in: movieData) {
                try inspectXMPBox(entry)
            } else if entry.kind == Data("udta".utf8) {
                try scanUserData(entry)
            } else if entry.kind == Data("meta".utf8) {
                try scanMeta(entry)
            } else if entry.kind == Data("trak".utf8) {
                for trackChild in try children(movieData, from: entry.payload, to: entry.end) {
                    if isNestedAdobeXMP(trackChild, in: movieData) {
                        try inspectXMPBox(trackChild)
                    } else if trackChild.kind == Data("udta".utf8) {
                        try scanUserData(trackChild)
                    } else if trackChild.kind == Data("meta".utf8) {
                        try scanMeta(trackChild)
                    }
                }
            }
        }
        return NestedXMPInspection(
            hasNestedXMP: hasNestedXMP,
            hasLocation: hasLocation,
            hasWrittenInformation: hasWrittenInformation,
            packetCanonicalDigests: packetCanonicalDigests.sorted(),
            survivingScrubbedDigests: survivingScrubbedDigests.sorted(),
            nestedUUIDPackets: nestedUUIDPackets
        )
    }

    private static let freeSpaceLocationMarkers: [Data] = [
        Data("loci".utf8),
        Data([0xa9, 0x78, 0x79, 0x7a]), // QuickTime ©xyz ISO 6709 user data
        Data("location.ISO6709".utf8),
        Data("GPSLatitude".utf8),
        Data("GPSLongitude".utf8),
        Data("gpslatitude".utf8),
        Data("gpslongitude".utf8),
        Data("exif:GPS".utf8)
    ]

    private static let freeSpaceISO6709Regex = try! NSRegularExpression(
        pattern: #"[+-]\d{2}(?:\.\d+)?[+-]\d{3}(?:\.\d+)?(?:[+-]\d+(?:\.\d+)?)?/"#
    )

    private static let freeSpaceWrittenInfoMarkers: [Data] = [
        Data(AppIdentity.videoMetadataPrefix.utf8),
        Data("org.shuttermap.".utf8),
        Data(".shuttermap.email".utf8),
        Data(".shuttermap.website".utf8),
        Data("com.apple.quicktime.author".utf8),
        Data("com.apple.quicktime.copyright".utf8),
        Data("dc:creator".utf8),
        Data("dc:rights".utf8),
        Data("tiff:Artist".utf8),
        Data("tiff:Copyright".utf8),
        Data("CiEmailWork".utf8),
        Data("CiUrlWork".utf8),
        Data("CreatorContactInfo".utf8),
        Data("Iptc4xmpCore:Contact".utf8),
        Data("WebStatement".utf8),
        Data("cprt".utf8),
        Data("auth".utf8),
        Data([0xa9, 0x41, 0x52, 0x54]), // ©ART
        Data([0xa9, 0x63, 0x70, 0x79]), // ©cpy
        Data([0xa9, 0x61, 0x75, 0x74]), // ©aut
        Data([0xa9, 0x77, 0x72, 0x74])  // ©wrt
    ]

    /// Inspects non-zero `free`/`skip` boxes (both top-level and inside `moov`)
    /// for residual location or written-information metadata left behind by a
    /// prior header relocation or third-party editor. All-zero padding boxes
    /// always return `(false, false)`.
    static func inspectFreeSpaceMetadata(at url: URL) throws -> FreeSpaceInspection {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        let container = try layout(file)
        var hasLocation = false
        var hasWrittenInformation = false

        func scanBytes(_ data: Data) {
            guard data.contains(where: { $0 != 0 }) else { return }
            if !hasLocation {
                if freeSpaceLocationMarkers.contains(where: { data.range(of: $0) != nil }) {
                    hasLocation = true
                } else if data.contains(0x2f), (data.contains(0x2b) || data.contains(0x2d)) {
                    // Catch bare ISO 6709 coordinate payloads (e.g. "+31.23000+121.47000/")
                    // even when an outer ©xyz box header was overwritten to `free`.
                    let ascii = String(decoding: data, as: UTF8.self)
                    let range = NSRange(ascii.startIndex..<ascii.endIndex, in: ascii)
                    if freeSpaceISO6709Regex.firstMatch(in: ascii, range: range) != nil {
                        hasLocation = true
                    }
                }
            }
            if !hasWrittenInformation,
               freeSpaceWrittenInfoMarkers.contains(where: { data.range(of: $0) != nil }) {
                hasWrittenInformation = true
            }
        }

        // 1. Stream-scan top-level `free`/`skip` payloads with overlap so
        // markers straddling chunk boundaries cannot escape detection.
        let chunkLimit = 64 * 1024
        let overlap = 64
        for freeBox in container.freePayloads where !hasLocation || !hasWrittenInformation {
            var cursor = freeBox.offset
            var remaining = freeBox.length
            var tail = Data()
            while remaining > 0, !hasLocation || !hasWrittenInformation {
                let count = Int(min(UInt64(chunkLimit), remaining))
                try file.seek(toOffset: cursor)
                guard let chunk = try file.read(upToCount: count), chunk.count == count else {
                    throw Failure.invalidContainer
                }
                if !tail.isEmpty || chunk.contains(where: { $0 != 0 }) {
                    let window = tail.isEmpty ? chunk : (tail + chunk)
                    scanBytes(window)
                    tail = Data(window.suffix(overlap))
                }
                cursor += UInt64(count)
                remaining -= UInt64(count)
            }
        }

        // 2. Check any non-zero `free`/`skip` child boxes inside `moov`
        // (including standard pure container boxes inside `trak`, such as `mdia`/`minf`/`stbl`/`edts`/`dinf`/`tref`).
        let trackSubcontainers: Set<Data> = [
            Data("trak".utf8), Data("mdia".utf8), Data("minf".utf8),
            Data("stbl".utf8), Data("edts".utf8), Data("dinf".utf8), Data("tref".utf8)
        ]
        func scanMovieContainer(from start: Int, to end: Int, allowsTrailingZero: Bool = false) throws {
            for entry in try children(container.movieData, from: start, to: end, allowsTrailingZeroTerminator: allowsTrailingZero) {
                guard !hasLocation || !hasWrittenInformation else { return }
                if entry.kind == Data("free".utf8) || entry.kind == Data("skip".utf8) {
                    scanBytes(Data(container.movieData[entry.payload..<entry.end]))
                } else if entry.kind == Data("udta".utf8) {
                    try scanMovieContainer(from: entry.payload, to: entry.end, allowsTrailingZero: true)
                } else if entry.kind == Data("meta".utf8) {
                    let prefix = try (entry.end - entry.payload >= 4
                        && number(container.movieData, entry.payload, 4) == 0) ? 4 : 0
                    try scanMovieContainer(from: entry.payload + prefix, to: entry.end)
                } else if trackSubcontainers.contains(entry.kind) {
                    try scanMovieContainer(from: entry.payload, to: entry.end)
                }
            }
        }
        if !hasLocation || !hasWrittenInformation {
            let movies = try children(container.movieData, from: 0, to: container.movieData.count)
            if let movie = movies.first, movie.kind == Data("moov".utf8) {
                try scanMovieContainer(from: movie.payload, to: movie.end)
            }
        }
        return FreeSpaceInspection(hasLocation: hasLocation, hasWrittenInformation: hasWrittenInformation)
    }
    private static func number(_ data: Data, _ start: Int, _ count: Int) throws -> UInt64 {
        guard start >= 0, count >= 0, count <= 8, start <= data.count,
              count <= data.count - start else { throw Failure.invalidContainer }
        return data[start..<(start + count)].reduce(0) { ($0 << 8) | UInt64($1) }
    }
    private static func word(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8((value >> 16) & 255), UInt8((value >> 8) & 255), UInt8(value & 255)])
    }
    private static func box(_ kind: Data, _ payload: Data) throws -> Data {
        guard kind.count == 4, payload.count <= Int(UInt32.max) - 8 else { throw Failure.invalidContainer }
        return word(UInt32(payload.count + 8)) + kind + payload
    }
    private static func children(
        _ data: Data,
        from start: Int,
        to end: Int,
        allowsTrailingZeroTerminator: Bool = false
    ) throws -> [Box] {
        guard start >= 0, end <= data.count, start <= end else { throw Failure.invalidContainer }
        var offset = start, result: [Box] = []
        while offset < end {
            if allowsTrailingZeroTerminator, end - offset == 4,
               data[offset..<end].allSatisfy({ $0 == 0 }) {
                break
            }
            guard end - offset >= 8, result.count < 100_000 else { throw Failure.invalidContainer }
            let short = try number(data, offset, 4)
            let header = short == 1 ? 16 : 8
            let size = short == 0 ? UInt64(end - offset)
                : (short == 1 ? try number(data, offset + 8, 8) : short)
            guard size >= header, size <= end - offset else { throw Failure.invalidContainer }
            result.append(Box(start: offset, end: offset + Int(size), header: header,
                kind: Data(data[(offset + 4)..<(offset + 8)])))
            offset += Int(size)
        }
        return result
    }
    private static func nativeIdentifier(_ kind: Data, prefix: String) -> AVMetadataIdentifier {
        let key = kind.map { byte -> String in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a)
                || (byte >= 0x61 && byte <= 0x7a) ? String(UnicodeScalar(byte))
                : String(format: "%%%02X", byte)
        }.joined()
        return AVMetadataIdentifier(rawValue: prefix + "/" + key)
    }
    private static func targeted(_ id: AVMetadataIdentifier, fields: Set<VideoWrittenMetadata.Field>,
                                 location: Bool) -> Bool {
        if location && VideoMetadataRetentionPolicy.isLocationIdentifier(id) { return true }
        if let field = VideoWrittenMetadata.field(for: id), fields.contains(field) { return true }
        return false
    }
    private enum NestedXMPMode {
        case preserve
        case scrubStaleLocation
        case clear(PhotoMetadataClearScope)
        case redactOnly

        var stripsFreeBoxes: Bool {
            if case .clear = self { return true }
            return false
        }
    }
    private static func edit(_ data: Data, fields: Set<VideoWrittenMetadata.Field>, location: Bool,
                             additions: Data, twoDimensionalLocation: String? = nil,
                             trackMetadataOnly: Bool = false,
                             nestedXMPMode: NestedXMPMode = .preserve) throws -> (Data, [Range<Int>]) {
        let movie = try children(data, from: 0, to: data.count)
        guard movie.count == 1, movie[0].kind == Data("moov".utf8) else { throw Failure.invalidContainer }
        var redactions: [Range<Int>] = []
        // A 3GPP loci atom always contains an altitude. With a 2D observation use
        // the QuickTime UTF-8 ISO 6709 key, which represents coordinates alone.
        let locationKey = "com.apple.quicktime.location.ISO6709"
        var pendingLocation = twoDimensionalLocation
        func locationItem(index: UInt32, text: String) throws -> Data {
            try box(word(index), box(Data("data".utf8), word(1) + word(0) + Data(text.utf8)))
        }
        func rewrittenNestedXMP(_ entry: Box) throws -> Data? {
            switch nestedXMPMode {
            case .redactOnly:
                redactions.append(entry.start..<entry.end)
                return nil
            case .clear(let clearScope):
                redactions.append(entry.start..<entry.end)
                guard let scrubbed = try scrubNestedXMP(
                    nestedXMPPacket(from: entry, in: data),
                    clearScope: clearScope
                ) else { return nil }
                if entry.kind == xmpBoxKind {
                    return try box(xmpBoxKind, scrubbed)
                }
                return try box(Data("uuid".utf8), adobeXMPUUID + scrubbed)
            case .scrubStaleLocation:
                // During normal location re-tagging (`location == true, clearScope == nil`),
                // scrub stale GPS from valid nested moov/udta/XMP_ packets (including
                // NUL-padded XML) so old and new coordinates never coexist, while
                // tolerating unrelated malformed camera XMP and failing closed if
                // scrubbing a GPS-bearing packet cannot preserve non-GPS metadata.
                let packet = nestedXMPPacket(from: entry, in: data)
                let trimmed = trimmedNestedXMPData(packet)
                guard !trimmed.isEmpty,
                      let parsed = CGImageMetadataCreateFromXMPData(trimmed as CFData),
                      PhotoLocationMetadataRemoval.hasGPS(parsed) else {
                    return Data(data[entry.start..<entry.end])
                }
                redactions.append(entry.start..<entry.end)
                guard let scrubbed = try scrubNestedXMP(packet, clearScope: .location) else {
                    return nil
                }
                if entry.kind == xmpBoxKind {
                    return try box(xmpBoxKind, scrubbed)
                }
                return try box(Data("uuid".utf8), adobeXMPUUID + scrubbed)
            case .preserve:
                return Data(data[entry.start..<entry.end])
            }
        }
        func metadata(_ container: Box, movieLevel: Bool = false) throws -> Data {
            let prefix = try number(data, container.payload, 4) == 0 ? 4 : 0
            let entries = try children(data, from: container.payload + prefix, to: container.end)
            var keys: [UInt32: String] = [:]
            var sawKeys = false
            var keyCount: UInt32 = 0
            for entry in entries where entry.kind == Data("keys".utf8) {
                guard !sawKeys, entry.end - entry.payload >= 8 else { throw Failure.invalidContainer }
                sawKeys = true
                let count = try number(data, entry.payload + 4, 4)
                guard count < 100_000 else { throw Failure.invalidContainer }
                keyCount = UInt32(count)
                let records = try children(data, from: entry.payload + 8, to: entry.end)
                guard records.count == count else { throw Failure.invalidContainer }
                for (index, record) in records.enumerated() where record.kind == Data("mdta".utf8) {
                    guard let key = String(data: data[record.payload..<record.end], encoding: .utf8) else {
                        throw Failure.invalidContainer
                    }
                    keys[UInt32(index + 1)] = key
                }
            }
            var insertLocation: String?
            if movieLevel, prefix == 0, sawKeys, let text = pendingLocation,
               entries.contains(where: { $0.kind == Data("hdlr".utf8) && $0.end - $0.payload >= 12
                   && data[($0.payload + 8)..<($0.payload + 12)] == Data("mdta".utf8) }) {
                insertLocation = text
                pendingLocation = nil
            }
            let addsLocationKey = insertLocation != nil
            let oldLocationIndex = keys.first { $0.value == locationKey }?.key
            let locationIndex = oldLocationIndex ?? (keyCount + 1)
            var body = Data(data[container.payload..<(container.payload + prefix)])
            for entry in entries {
                if isNestedAdobeXMP(entry, in: data) {
                    if let updated = try rewrittenNestedXMP(entry) { body.append(updated) }
                    continue
                }
                if nestedXMPMode.stripsFreeBoxes,
                   entry.kind == Data("free".utf8) || entry.kind == Data("skip".utf8) {
                    continue
                }
                if entry.kind == Data("keys".utf8), addsLocationKey, oldLocationIndex == nil {
                    let key = try box(Data("mdta".utf8), Data(locationKey.utf8))
                    body.append(try box(entry.kind, data[entry.payload..<(entry.payload + 4)]
                        + word(locationIndex) + data[(entry.payload + 8)..<entry.end] + key))
                    continue
                }
                guard entry.kind == Data("ilst".utf8) else {
                    body.append(data[entry.start..<entry.end]); continue
                }
                var values = Data()
                for value in try children(data, from: entry.payload, to: entry.end) {
                    let index = UInt32(try number(data, value.start + 4, 4))
                    let id = keys[index].map { AVMetadataIdentifier(rawValue: "mdta/" + $0) }
                        ?? nativeIdentifier(value.kind, prefix: "itsk")
                    if targeted(id, fields: fields, location: location) {
                        redactions.append(value.start..<value.end)
                    } else { values.append(data[value.start..<value.end]) }
                }
                if let text = insertLocation {
                    values.append(try locationItem(index: locationIndex, text: text))
                    insertLocation = nil
                }
                body.append(try box(entry.kind, values))
            }
            if let text = insertLocation {
                body.append(try box(Data("ilst".utf8), locationItem(index: locationIndex, text: text)))
            }
            return try box(container.kind, body)
        }
        func userData(_ container: Box, adding additions: Data) throws -> Data {
            var body = Data()
            for entry in try children(
                data,
                from: container.payload,
                to: container.end,
                allowsTrailingZeroTerminator: true
            ) {
                if isNestedAdobeXMP(entry, in: data) {
                    if let updated = try rewrittenNestedXMP(entry) { body.append(updated) }
                    continue
                }
                if nestedXMPMode.stripsFreeBoxes,
                   entry.kind == Data("free".utf8) || entry.kind == Data("skip".utf8) {
                    continue
                }
                let id: AVMetadataIdentifier = switch entry.kind {
                case Data("auth".utf8): AVMetadataIdentifier(rawValue: "uiso/auth")
                case Data("cprt".utf8): .isoUserDataCopyright
                case Data("loci".utf8): VideoMetadataRetentionPolicy.isoUserDataLocation
                default: nativeIdentifier(entry.kind, prefix: "udta")
                }
                if targeted(id, fields: fields, location: location) {
                    redactions.append(entry.start..<entry.end)
                } else if entry.kind == Data("meta".utf8) {
                    body.append(try metadata(entry))
                } else { body.append(data[entry.start..<entry.end]) }
            }
            body.append(additions)
            return try box(container.kind, body)
        }
        let pureTrackSubcontainers: Set<Data> = [
            Data("mdia".utf8), Data("minf".utf8), Data("stbl".utf8),
            Data("edts".utf8), Data("dinf".utf8), Data("tref".utf8)
        ]
        func stripFreeFromPureContainer(_ container: Box) throws -> Data {
            var changed = false
            var body = Data()
            for entry in try children(data, from: container.payload, to: container.end) {
                if entry.kind == Data("free".utf8) || entry.kind == Data("skip".utf8) {
                    changed = true
                    continue
                } else if pureTrackSubcontainers.contains(entry.kind) {
                    let rewritten = try stripFreeFromPureContainer(entry)
                    if rewritten.count != entry.end - entry.start {
                        changed = true
                    }
                    body.append(rewritten)
                } else {
                    body.append(data[entry.start..<entry.end])
                }
            }
            guard changed else { return Data(data[container.start..<container.end]) }
            return try box(container.kind, body)
        }
        func track(_ container: Box) throws -> Data {
            var body = Data()
            for entry in try children(data, from: container.payload, to: container.end) {
                if isNestedAdobeXMP(entry, in: data) {
                    if let updated = try rewrittenNestedXMP(entry) { body.append(updated) }
                } else if nestedXMPMode.stripsFreeBoxes,
                          entry.kind == Data("free".utf8) || entry.kind == Data("skip".utf8) {
                    continue
                } else if entry.kind == Data("udta".utf8) { body.append(try userData(entry, adding: Data())) }
                else if entry.kind == Data("meta".utf8) { body.append(try metadata(entry)) }
                else if nestedXMPMode.stripsFreeBoxes, pureTrackSubcontainers.contains(entry.kind) {
                    body.append(try stripFreeFromPureContainer(entry))
                } else { body.append(data[entry.start..<entry.end]) }
            }
            return try box(container.kind, body)
        }
        var body = Data()
        var addedUserData = false
        let movieChildren = try children(data, from: movie[0].payload, to: movie[0].end)
        for entry in movieChildren {
            if !trackMetadataOnly, isNestedAdobeXMP(entry, in: data) {
                if let updated = try rewrittenNestedXMP(entry) { body.append(updated) }
            } else if !trackMetadataOnly, entry.kind == Data("udta".utf8) {
                body.append(try userData(entry, adding: addedUserData ? Data() : additions))
                addedUserData = true
            }
            else if !trackMetadataOnly, entry.kind == Data("meta".utf8) { body.append(try metadata(entry, movieLevel: true)) }
            else if entry.kind == Data("trak".utf8) { body.append(try track(entry)) }
            else if entry.kind == Data("free".utf8) || entry.kind == Data("skip".utf8),
                    nestedXMPMode.stripsFreeBoxes || data[entry.payload..<entry.end].allSatisfy({ $0 == 0 }) {
                // Reuse padding left by this editor on subsequent writes, and
                // drop any free/skip space inside moov during privacy clears.
                continue
            } else { body.append(data[entry.start..<entry.end]) }
        }
        if let text = pendingLocation {
            // Readers may expose only the last movie-level meta box. Avoid
            // shadowing an existing box with an unsupported metadata layout.
            guard !movieChildren.contains(where: { $0.kind == Data("meta".utf8) })
            else { throw Failure.invalidContainer }
            let handler = try box(Data("hdlr".utf8), Data(count: 8) + Data("mdta".utf8) + Data(count: 13))
            let keys = try box(Data("keys".utf8), word(0) + word(1) + box(Data("mdta".utf8), Data(locationKey.utf8)))
            let values = try box(Data("ilst".utf8), locationItem(index: 1, text: text))
            body.append(try box(Data("meta".utf8), handler + keys + values))
        }
        if !addedUserData && !additions.isEmpty { body.append(try box(Data("udta".utf8), additions)) }
        return (try box(Data("moov".utf8), body), redactions)
    }
    private struct ContainerLayout {
        let movieOffset: UInt64
        let movieHeaderSize: UInt64
        let movieData: Data
        let openEnded: [(UInt64, UInt64)]
        let fragmented: Bool
        let freePayloads: [(offset: UInt64, length: UInt64)]
    }
    private static func layout(_ file: FileHandle) throws -> ContainerLayout {
        let length = try file.seekToEnd()
        var offset: UInt64 = 0
        var movie: (offset: UInt64, headerSize: UInt64, data: Data)?
        var openEnded: [(UInt64, UInt64)] = []
        var freePayloads: [(offset: UInt64, length: UInt64)] = []
        var count = 0, fragmented = false
        while offset < length {
            count += 1
            guard count < 100_000, length - offset >= 8 else { throw Failure.invalidContainer }
            try file.seek(toOffset: offset)
            guard let header = try file.read(upToCount: 16), header.count >= 8 else { throw Failure.invalidContainer }
            let short = try number(header, 0, 4)
            let headerSize: UInt64 = short == 1 ? 16 : 8
            let size = short == 0 ? length - offset : (short == 1 ? try number(header, 8, 8) : short)
            guard size >= headerSize, size <= length - offset else { throw Failure.invalidContainer }
            let kind = Data(header[4..<8])
            if short == 0 { openEnded.append((offset, size)) }
            if kind == Data("moof".utf8) { fragmented = true }
            if (kind == Data("free".utf8) || kind == Data("skip".utf8)), size > headerSize {
                freePayloads.append((offset: offset + headerSize, length: size - headerSize))
            }
            if kind == Data("moov".utf8) {
                guard movie == nil, size <= 128 * 1024 * 1024 else { throw Failure.invalidContainer }
                try file.seek(toOffset: offset)
                guard let data = try file.read(upToCount: Int(size)), data.count == Int(size) else { throw Failure.invalidContainer }
                movie = (offset, headerSize, data)
            }
            offset += size
        }
        guard let movie else { throw Failure.invalidContainer }
        return ContainerLayout(
            movieOffset: movie.offset,
            movieHeaderSize: movie.headerSize,
            movieData: movie.data,
            openEnded: openEnded,
            fragmented: fragmented,
            freePayloads: freePayloads
        )
    }
    private static func zeroFileRange(in file: FileHandle, offset: UInt64, length: UInt64) throws {
        guard length > 0 else { return }
        let chunkLimit = 64 * 1024
        var zeros: Data?
        var remaining = length
        var cursor = offset
        while remaining > 0 {
            let chunkCount = Int(min(UInt64(chunkLimit), remaining))
            try file.seek(toOffset: cursor)
            guard let existing = try file.read(upToCount: chunkCount), existing.count == chunkCount else {
                throw Failure.invalidContainer
            }
            if existing.contains(where: { $0 != 0 }) {
                if zeros == nil || zeros?.count != chunkCount {
                    zeros = Data(count: chunkCount)
                }
                try file.seek(toOffset: cursor)
                try file.write(contentsOf: zeros!)
            }
            cursor += UInt64(chunkCount)
            remaining -= UInt64(chunkCount)
        }
    }
    static func needsPassthrough(at url: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        return try layout(file).fragmented
    }
    /// Passthrough rewrites mvhd creation time to the export time, even when
    /// common metadata has no date. Preserve only the source creation field;
    /// zero remains unknown, and target track/timing/modification fields stay intact.
    static func preserveMovieCreationDate(from sourceURL: URL, at targetURL: URL) throws {
        let source = try FileHandle(forReadingFrom: sourceURL)
        defer { try? source.close() }
        let target = try FileHandle(forUpdating: targetURL)
        defer { try? target.close() }
        let sourceMovie = try layout(source).movieData
        let targetLayout = try layout(target)
        let targetMovieOffset = targetLayout.movieOffset
        let targetMovie = targetLayout.movieData
        func creationField(_ data: Data) throws -> (start: Int, width: Int) {
            let movies = try children(data, from: 0, to: data.count)
            guard movies.count == 1, movies[0].kind == Data("moov".utf8) else {
                throw Failure.invalidContainer
            }
            let headers = try children(data, from: movies[0].payload, to: movies[0].end)
                .filter { $0.kind == Data("mvhd".utf8) }
            guard headers.count == 1 else { throw Failure.invalidContainer }
            let header = headers[0]
            let version = try number(data, header.payload, 1)
            guard version == 0 || version == 1,
                  header.end - header.payload >= (version == 0 ? 100 : 112) else {
                throw Failure.invalidContainer
            }
            return (header.payload + 4, version == 0 ? 4 : 8)
        }
        let input = try creationField(sourceMovie)
        let output = try creationField(targetMovie)
        let creation = try number(sourceMovie, input.start, input.width)
        guard output.width == 8 || creation <= UInt32.max else { throw Failure.invalidValue }
        let bytes = Data((0..<output.width).map {
            UInt8(truncatingIfNeeded: creation >> ((output.width - 1 - $0) * 8))
        })
        try target.seek(toOffset: targetMovieOffset + UInt64(output.start))
        try target.write(contentsOf: bytes)
        try target.synchronize()
    }
    private static func restoringMetadata(_ target: Data, from source: Data) throws -> Data {
        guard let targetMovie = try children(target, from: 0, to: target.count).first,
              let sourceMovie = try children(source, from: 0, to: source.count).first else {
            throw Failure.invalidContainer
        }
        let kinds = [Data("udta".utf8), Data("meta".utf8)]
        var payload = Data()
        for entry in try children(target, from: targetMovie.payload, to: targetMovie.end)
            where !kinds.contains(entry.kind) && !isNestedAdobeXMP(entry, in: target) {
            payload.append(target[entry.start..<entry.end])
        }
        for entry in try children(source, from: sourceMovie.payload, to: sourceMovie.end)
            where kinds.contains(entry.kind) || isNestedAdobeXMP(entry, in: source) {
            payload.append(source[entry.start..<entry.end])
        }
        return try box(Data("moov".utf8), payload)
    }
    private static func restoringMovieNestedXMP(_ target: Data, from source: Data) throws -> Data {
        let targetMovies = try children(target, from: 0, to: target.count)
        let sourceMovies = try children(source, from: 0, to: source.count)
        guard targetMovies.count == 1, targetMovies[0].kind == Data("moov".utf8),
              sourceMovies.count == 1, sourceMovies[0].kind == Data("moov".utf8) else {
            throw Failure.invalidContainer
        }
        var directNestedXMP: [Data] = []
        var udtaNestedXMP: [Data] = []
        func collectFromMeta(_ container: Box, in data: Data) throws {
            let prefix = try (container.end - container.payload >= 4
                && number(data, container.payload, 4) == 0) ? 4 : 0
            for entry in try children(data, from: container.payload + prefix, to: container.end)
            where isNestedAdobeXMP(entry, in: data) {
                udtaNestedXMP.append(Data(data[entry.start..<entry.end]))
            }
        }
        for entry in try children(source, from: sourceMovies[0].payload, to: sourceMovies[0].end) {
            if isNestedAdobeXMP(entry, in: source) {
                directNestedXMP.append(Data(source[entry.start..<entry.end]))
            } else if entry.kind == Data("udta".utf8) {
                for child in try children(
                    source,
                    from: entry.payload,
                    to: entry.end,
                    allowsTrailingZeroTerminator: true
                ) {
                    if isNestedAdobeXMP(child, in: source) {
                        udtaNestedXMP.append(Data(source[child.start..<child.end]))
                    } else if child.kind == Data("meta".utf8) {
                        try collectFromMeta(child, in: source)
                    }
                }
            } else if entry.kind == Data("meta".utf8) {
                try collectFromMeta(entry, in: source)
            }
        }
        func stripNestedXMPFromMeta(_ container: Box) throws -> Data {
            let prefix = try (container.end - container.payload >= 4
                && number(target, container.payload, 4) == 0) ? 4 : 0
            var body = Data(target[container.payload..<(container.payload + prefix)])
            for entry in try children(target, from: container.payload + prefix, to: container.end)
            where !isNestedAdobeXMP(entry, in: target) {
                body.append(target[entry.start..<entry.end])
            }
            return try box(container.kind, body)
        }
        func stripNestedXMPFromUDTA(_ container: Box, appending extra: Data) throws -> Data {
            var body = Data()
            for entry in try children(
                target,
                from: container.payload,
                to: container.end,
                allowsTrailingZeroTerminator: true
            ) {
                if isNestedAdobeXMP(entry, in: target) { continue }
                if entry.kind == Data("meta".utf8) {
                    body.append(try stripNestedXMPFromMeta(entry))
                } else {
                    body.append(target[entry.start..<entry.end])
                }
            }
            body.append(extra)
            return try box(container.kind, body)
        }
        let udtaPayload = udtaNestedXMP.reduce(into: Data()) { $0.append($1) }
        var body = Data()
        var appendedUDTA = false
        for entry in try children(target, from: targetMovies[0].payload, to: targetMovies[0].end) {
            if isNestedAdobeXMP(entry, in: target) {
                continue
            } else if entry.kind == Data("udta".utf8) {
                body.append(try stripNestedXMPFromUDTA(
                    entry,
                    appending: appendedUDTA ? Data() : udtaPayload
                ))
                appendedUDTA = true
            } else if entry.kind == Data("meta".utf8) {
                body.append(try stripNestedXMPFromMeta(entry))
            } else {
                body.append(target[entry.start..<entry.end])
            }
        }
        if !appendedUDTA, !udtaPayload.isEmpty {
            body.append(try box(Data("udta".utf8), udtaPayload))
        }
        for direct in directNestedXMP {
            body.append(direct)
        }
        return try box(Data("moov".utf8), body)
    }
    static func rewrite(at url: URL, point: LocationPoint?, values: [VideoWrittenMetadata.Field: String],
                        clearScope: PhotoMetadataClearScope?, restoringMetadataFrom sourceURL: URL? = nil,
                        trackMetadataOnly: Bool = false) throws {
        let fields = clearScope?.removesWrittenInformation == true
            ? Set(VideoWrittenMetadata.Field.allCases) : Set(values.keys)
        let removesLocation = point != nil || clearScope?.removesLocation == true
        var additions = Data()
        for (field, kind) in [(VideoWrittenMetadata.Field.author, "auth"), (.copyright, "cprt")] {
            guard !trackMetadataOnly, let value = values[field], !value.isEmpty else { continue }
            guard !value.utf8.contains(0) else { throw Failure.invalidValue }
            additions.append(try box(Data(kind.utf8), Data([0, 0, 0, 0, 0x55, 0xc4]) + Data(value.utf8) + Data([0])))
        }
        var twoDimensionalLocation: String?
        if !trackMetadataOnly, let point, let altitude = point.measuredAltitude {
            func fixed(_ value: Double) throws -> Data {
                let scaled = (value * 65_536).rounded(.towardZero)
                guard scaled.isFinite, scaled >= Double(Int32.min), scaled <= Double(Int32.max) else {
                    throw Failure.invalidValue
                }
                return word(UInt32(bitPattern: Int32(scaled)))
            }
            additions.append(try box(Data("loci".utf8), Data([0, 0, 0, 0, 0x55, 0xc4, 0, 0])
                + fixed(point.longitude) + fixed(point.latitude) + fixed(altitude)
                + Data("earth".utf8) + Data([0, 0])))
        } else if !trackMetadataOnly, let point {
            twoDimensionalLocation = MetadataLocationWritePolicy.iso6709Location(point)
        }
        let file = try FileHandle(forUpdating: url); defer { try? file.close() }
        let container = try layout(file)
        let movieOffset = container.movieOffset
        let original = container.movieData
        var editable = original
        if let sourceURL {
            let source = try FileHandle(forReadingFrom: sourceURL); defer { try? source.close() }
            editable = try restoringMetadata(original, from: layout(source).movieData)
        }
        let nestedXMPMode: NestedXMPMode = if let clearScope {
            .clear(clearScope)
        } else if removesLocation {
            .scrubStaleLocation
        } else {
            .preserve
        }
        let (updated, _) = try edit(editable, fields: fields, location: removesLocation, additions: additions,
            twoDimensionalLocation: twoDimensionalLocation, trackMetadataOnly: trackMetadataOnly,
            nestedXMPMode: nestedXMPMode)
        // Values that remain enabled already exist in the new header. Erase
        // every managed field from an inactive header, including values that
        // this particular operation did not change.
        let (_, redactions) = try edit(original, fields: Set(VideoWrittenMetadata.Field.allCases),
            location: true, additions: Data(), nestedXMPMode: .redactOnly)
        if clearScope != nil {
            // Scrub any pre-existing top-level free/skip padding (for example
            // an inactive moov left behind by a prior relocation or third-party
            // editor) without changing box sizes or chunk offsets.
            for freeBox in container.freePayloads {
                try zeroFileRange(in: file, offset: freeBox.offset, length: freeBox.length)
            }
        }
        for (position, size) in container.openEnded {
            guard size <= UInt32.max else { throw Failure.invalidContainer }
            try file.seek(toOffset: position); try file.write(contentsOf: word(UInt32(size)))
        }
        if updated.count <= original.count, original.count - updated.count == 0 || original.count - updated.count >= 8 {
            var replacement = updated
            if replacement.count < original.count {
                replacement.append(try box(Data("free".utf8), Data(count: original.count - updated.count - 8)))
                replacement.replaceSubrange(0..<4, with: word(UInt32(original.count)))
            }
            try file.seek(toOffset: movieOffset); try file.write(contentsOf: replacement)
        } else {
            // Keep all previous offsets valid. Erase removed values from the
            // inactive header as well, so clearing leaves no stale GPS/profile.
            try file.seek(toOffset: movieOffset + 4); try file.write(contentsOf: Data("free".utf8))
            if clearScope != nil {
                try zeroFileRange(
                    in: file,
                    offset: movieOffset + container.movieHeaderSize,
                    length: UInt64(original.count) - container.movieHeaderSize
                )
            } else {
                for range in redactions {
                    try file.seek(toOffset: movieOffset + UInt64(range.lowerBound))
                    try file.write(contentsOf: Data(count: range.count))
                }
            }
            try file.seekToEnd(); try file.write(contentsOf: updated)
        }
        try file.synchronize()
    }

    static func rewriteNestedXMPOnly(
        at url: URL,
        clearScope: PhotoMetadataClearScope,
        restoringMovieNestedXMPFrom sourceURL: URL? = nil,
        scrubStaleLocationOnly: Bool = false
    ) throws {
        let file = try FileHandle(forUpdating: url); defer { try? file.close() }
        let container = try layout(file)
        let movieOffset = container.movieOffset
        let original = container.movieData
        var editable = original
        if let sourceURL {
            let source = try FileHandle(forReadingFrom: sourceURL); defer { try? source.close() }
            editable = try restoringMovieNestedXMP(original, from: layout(source).movieData)
        }
        let nestedXMPMode: NestedXMPMode = scrubStaleLocationOnly
            ? .scrubStaleLocation
            : .clear(clearScope)
        let (updated, _) = try edit(
            editable, fields: [], location: false, additions: Data(),
            nestedXMPMode: nestedXMPMode
        )
        if !scrubStaleLocationOnly {
            for freeBox in container.freePayloads {
                try zeroFileRange(in: file, offset: freeBox.offset, length: freeBox.length)
            }
        }
        guard updated != original else {
            try file.synchronize()
            return
        }
        for (position, size) in container.openEnded {
            guard size <= UInt32.max else { throw Failure.invalidContainer }
            try file.seek(toOffset: position); try file.write(contentsOf: word(UInt32(size)))
        }
        if updated.count <= original.count, original.count - updated.count == 0 || original.count - updated.count >= 8 {
            var replacement = updated
            if replacement.count < original.count {
                replacement.append(try box(Data("free".utf8), Data(count: original.count - updated.count - 8)))
                replacement.replaceSubrange(0..<4, with: word(UInt32(original.count)))
            }
            try file.seek(toOffset: movieOffset); try file.write(contentsOf: replacement)
        } else {
            try file.seek(toOffset: movieOffset + 4); try file.write(contentsOf: Data("free".utf8))
            try zeroFileRange(
                in: file,
                offset: movieOffset + container.movieHeaderSize,
                length: UInt64(original.count) - container.movieHeaderSize
            )
            try file.seekToEnd(); try file.write(contentsOf: updated)
        }
        try file.synchronize()
    }
}

enum MetadataLocationWritePolicy {
    static func iso6709Location(_ point: LocationPoint) -> String {
        func component(_ value: Double, integerDigits: Int, fractionDigits: Int) -> String {
            // Foundation's locale-aware formatter can turn a zero-padded
            // field into spaces. Format the magnitude first, then add ASCII
            // zeros after rounding so values near 10/100/90/180 stay valid.
            let magnitude = String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"),
                fractionDigits, abs(value))
            let digits = magnitude.prefix(while: { $0 != "." }).count
            let padding = String(repeating: "0", count: max(0, integerDigits - digits))
            return (value.sign == .minus ? "-" : "+") + padding + magnitude
        }
        return component(point.latitude, integerDigits: 2, fractionDigits: 5)
            + component(point.longitude, integerDigits: 3, fractionDigits: 5)
            + (point.measuredAltitude.map { component($0, integerDigits: 1, fractionDigits: 3) } ?? "") + "/"
    }

    static func canWrite(_ point: LocationPoint) -> Bool {
        point.hasValidCoordinate
            && point.timestamp.timeIntervalSinceReferenceDate.isFinite
            && point.altitude.isFinite
            && point.horizontalAccuracy.isFinite
    }

    static func hasWGS84MapDatum(in source: CGImageSource) -> Bool {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any]
        let gps = properties?[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        let xmpDatum = metadata.flatMap {
            CGImageMetadataCopyStringValueWithPath(
                $0, nil, "exif:GPSMapDatum" as CFString
            ) as String?
        }
        let datums = [gps?[kCGImagePropertyGPSMapDatum] as? String, xmpDatum]
            .compactMap { $0 }
        // A numeric match alone is insufficient when the original file names
        // another datum. Check every representation exposed by ImageIO.
        return !datums.isEmpty && datums.allSatisfy { $0 == "WGS-84" }
    }
}

private enum TaggedMediaContentTypeResolver {
    static func imageType(at url: URL) -> UTType? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let typeIdentifier = CGImageSourceGetType(source) else {
            return nil
        }
        return UTType(typeIdentifier as String)
    }

    static func imageFrameCount(at url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return CGImageSourceGetCount(source)
    }

    static func imageFilenameExtension(
        for contentType: UTType,
        preferredName: String,
        sourceURL: URL
    ) -> String {
        let preferredExtension = URL(fileURLWithPath: preferredName).pathExtension
        if imageExtension(preferredExtension, matches: contentType) {
            return preferredExtension
        }
        let sourceExtension = sourceURL.pathExtension
        if imageExtension(sourceExtension, matches: contentType) {
            return sourceExtension
        }
        if contentType.conforms(to: .jpeg) { return "jpg" }
        if contentType.conforms(to: .heic) { return "heic" }
        if contentType.conforms(to: .heif) { return "heif" }
        if contentType.conforms(to: .png) { return "png" }
        if contentType.conforms(to: .tiff) { return "tiff" }
        return contentType.preferredFilenameExtension ?? "jpg"
    }

    private static func imageExtension(
        _ filenameExtension: String,
        matches contentType: UTType
    ) -> Bool {
        switch filenameExtension.lowercased() {
        case "jpg", "jpeg":
            return contentType.conforms(to: .jpeg)
        case "heic", "heif", "hif":
            return contentType.conforms(to: .heic) || contentType.conforms(to: .heif)
        case "png":
            return contentType.conforms(to: .png)
        case "tif", "tiff":
            return contentType.conforms(to: .tiff)
        default:
            return false
        }
    }
}

enum PhotoFileReplacementError: LocalizedError, Equatable {
    case sourceChanged
    case missingSourceFingerprint
    case invalidFiles

    var errorDescription: String? {
        switch self {
        case .sourceChanged:
            L10n.text("原文件已被修改，未覆盖。请重新选择文件后重试。")
        case .missingSourceFingerprint:
            L10n.text("无法确认原文件版本，未覆盖。请重新选择文件后重试。")
        case .invalidFiles:
            L10n.text("无法安全替换此文件，原文件未修改。")
        }
    }
}

/// A content version captured before reading media for an in-place update.
/// File attributes alone cannot detect same-size edits with restored timestamps.
struct PhotoSourceFingerprint: Equatable, Sendable {
    private let digest: Data
    private let byteCount: Int64

    private struct FileState: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ value: stat) throws {
            guard (value.st_mode & S_IFMT) == S_IFREG, value.st_size >= 0 else {
                throw PhotoFileReplacementError.invalidFiles
            }
            device = value.st_dev
            inode = value.st_ino
            size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }

        static func path(_ url: URL) throws -> Self {
            guard url.isFileURL else { throw PhotoFileReplacementError.invalidFiles }
            var value = stat()
            let result = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return lstat(path, &value)
            }
            guard result == 0 else { throw PhotoFileReplacementError.invalidFiles }
            // lstat rejects a symlink at the file itself, while parent aliases
            // (including /var and /private/var) remain supported.
            return try Self(value)
        }

        static func descriptor(_ handle: FileHandle) throws -> Self {
            var value = stat()
            guard fstat(handle.fileDescriptor, &value) == 0 else {
                throw PhotoFileReplacementError.invalidFiles
            }
            return try Self(value)
        }
    }

    static func capture(at url: URL, checksCancellation: Bool = true) throws -> Self {
        if checksCancellation { try Task.checkCancellation() }
        let before = try FileState.path(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try FileState.descriptor(handle) == before else {
            throw PhotoFileReplacementError.sourceChanged
        }
        var hasher = SHA256()
        var count: Int64 = 0
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            if checksCancellation { try Task.checkCancellation() }
            hasher.update(data: chunk)
            count += Int64(chunk.count)
            guard count <= before.size else { throw PhotoFileReplacementError.sourceChanged }
        }
        guard count == before.size,
              try FileState.descriptor(handle) == before,
              try FileState.path(url) == before else {
            throw PhotoFileReplacementError.sourceChanged
        }
        return Self(digest: Data(hasher.finalize()), byteCount: count)
    }

    /// Streaming verification also works when an export had add-only Photos
    /// access and no readable PHAsset version could be captured at creation.
    static func capture(resource: PHAssetResource) async throws -> Self {
        let digest = ResourceDigest()
        let manager = PHAssetResourceManager.default()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        return try await PhotoLibraryBoundedRequest.value(
            timeoutNanoseconds: 120_000_000_000,
            timeoutError: PhotoEditUndoBatch.UndoError.unavailable
        ) { completion in
            let request = manager.requestData(for: resource, options: options) { data in
                digest.append(data)
            } completionHandler: { error in
                if let error { completion(.failure(error)) }
                else { completion(.success(digest.fingerprint())) }
            }
            return { manager.cancelDataRequest(request) }
        }
    }

    private final class ResourceDigest: @unchecked Sendable {
        private let lock = NSLock()
        private var hasher = SHA256()
        private var count: Int64 = 0
        func append(_ data: Data) {
            lock.withLock { hasher.update(data: data); count += Int64(data.count) }
        }
        func fingerprint() -> PhotoSourceFingerprint {
            lock.withLock { PhotoSourceFingerprint(digest: Data(hasher.finalize()), byteCount: count) }
        }
    }

    static func validateDistinctFiles(source: URL, output: URL) throws {
        let sourceState = try FileState.path(source)
        let outputState = try FileState.path(output)
        guard sourceState.device != outputState.device || sourceState.inode != outputState.inode else {
            // Includes identical paths, parent-directory aliases and hard links.
            // Consuming a self-replacement output could otherwise delete the source.
            throw PhotoFileReplacementError.invalidFiles
        }
    }
}

struct TaggedPhotoResult: Identifiable, Sendable {
    enum Outcome: Sendable {
        case success(
            outputURL: URL?,
            point: LocationPoint,
            captureDate: Date,
            timeDifference: TimeInterval,
            embeddedGPS: Bool,
            mediaKind: TaggedMediaKind
        )
        case matchedOnly(
            point: LocationPoint,
            captureDate: Date,
            timeDifference: TimeInterval,
            mediaKind: TaggedMediaKind,
            outputMessage: String
        )
        case failure(message: String)
    }

    let id = UUID()
    let sourceURL: URL
    let sourceName: String
    let outcome: Outcome
    let sourceFingerprint: PhotoSourceFingerprint?
    let pairedVideoURL: URL?
    let wasUnprocessedWhenCancelled: Bool

    init(
        sourceURL: URL, sourceName: String, outcome: Outcome,
        sourceFingerprint: PhotoSourceFingerprint? = nil, pairedVideoURL: URL? = nil,
        wasUnprocessedWhenCancelled: Bool = false
    ) {
        self.pairedVideoURL = pairedVideoURL
        self.sourceURL = sourceURL
        self.sourceName = sourceName
        self.outcome = outcome
        self.sourceFingerprint = sourceFingerprint
        self.wasUnprocessedWhenCancelled = wasUnprocessedWhenCancelled
    }
}

struct PhotoLibraryCopySource: Sendable {
    let identifier: String
    let modificationDate: Date?
}

enum PhotoLibraryReplacementProgress: Equatable, Sendable {
    case preparing(completed: Int, total: Int)
    case committing(total: Int)
}

enum PhotoLibraryReplacementBatchPolicy {
    enum ValidationError: LocalizedError {
        case overlappingItems
        var errorDescription: String? {
            L10n.text("本批次重复选择了同一照片，请重新选择。")
        }
    }

    static func validate(_ replacements: [PhotoLibraryReplacement]) throws {
        guard Set(replacements.map(\.assetIdentifier)).count == replacements.count,
              Set(replacements.map(\.resultID)).count == replacements.count else {
            throw ValidationError.overlappingItems
        }
    }
}

struct PhotoLibraryReplacement: Sendable {
    let resultID: UUID
    let assetIdentifier: String
    let taggedURL: URL?
    let point: LocationPoint
    let mediaKind: TaggedMediaKind
    let expectedModificationDate: Date?
    let metadataProfile: MetadataProfile?

    init(
        resultID: UUID,
        assetIdentifier: String,
        taggedURL: URL?,
        point: LocationPoint,
        mediaKind: TaggedMediaKind,
        expectedModificationDate: Date? = nil,
        metadataProfile: MetadataProfile? = nil
    ) {
        self.metadataProfile = metadataProfile
        self.resultID = resultID
        self.assetIdentifier = assetIdentifier
        self.taggedURL = taggedURL
        self.point = point
        self.mediaKind = mediaKind
        self.expectedModificationDate = expectedModificationDate
    }
}

enum PhotoLibraryContentVersionPolicy {
    enum ValidationError: LocalizedError, Equatable {
        case changed
        case unavailable

        var errorDescription: String? {
            switch self {
            case .changed:
                L10n.text("所选照片已发生更改，请重新选择后再更新")
            case .unavailable:
                L10n.text("无法确认所选照片的版本，请导出副本或重新选择")
            }
        }
    }

    static func withUnchangedVersion<Value>(
        expectedModificationDate: Date?,
        currentModificationDate: Date?,
        operation: () throws -> Value
    ) throws -> Value {
        guard let expectedModificationDate,
              let currentModificationDate,
              expectedModificationDate.timeIntervalSinceReferenceDate.isFinite,
              currentModificationDate.timeIntervalSinceReferenceDate.isFinite else {
            throw ValidationError.unavailable
        }
        guard expectedModificationDate == currentModificationDate else {
            throw ValidationError.changed
        }
        return try operation()
    }
}

enum PhotoMetadataClearScope: String, CaseIterable, Sendable {
    case location, writtenInformation, all

    var removesLocation: Bool { self != .writtenInformation }
    var removesWrittenInformation: Bool { self != .location }

    var outputFilenameSuffix: String {
        switch self {
        case .location:
            L10n.text("已清除位置")
        case .writtenInformation:
            L10n.text("已清除写入信息")
        case .all:
            L10n.text("已清除信息")
        }
    }
}

struct PhotoMetadataClearSummary: Sendable, Equatable {
    let scope: PhotoMetadataClearScope
    let hadLocation: Bool
    let hadWrittenInformation: Bool
    var writtenInformationNotice: String? = nil
    var hasLegacyPNGProfiles = false

    var effectiveScope: PhotoMetadataClearScope? {
        if scope.removesWrittenInformation && hadWrittenInformation { return scope }
        return scope.removesLocation && hadLocation ? .location : nil
    }

    var message: String {
        var parts: [String] = []
        if scope.removesLocation {
            parts.append(hadLocation ? L10n.text("已清除位置信息") : L10n.text("没有位置信息，无需清除"))
        }
        if scope.removesWrittenInformation {
            parts.append(writtenInformationNotice ?? (hadWrittenInformation
                ? L10n.text("已清除写入信息（作者、邮箱、网址、版权）")
                : L10n.text("没有作者、邮箱、网址或版权信息，无需清除")))
        }
        return parts.joined(separator: L10n.text("；"))
    }

    static func inspect(at url: URL, scope: PhotoMetadataClearScope,
                        libraryHasLocation: Bool? = nil) throws -> Self {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0 else {
            throw PhotoLocationClearError.unsupportedImage
        }
        var hasLocation = false
        var hasWrittenInformation = false
        for index in 0..<CGImageSourceGetCount(source) {
            try Task.checkCancellation()
            guard CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] else {
                throw PhotoLocationClearError.unsupportedImage
            }
            let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil)
            hasLocation = hasLocation
                || ((properties[kCGImagePropertyGPSDictionary as String] as? NSDictionary)?.count ?? 0) > 0
                || PhotoLocationMetadataRemoval.hasGPS(metadata)
            // Use the removal rules themselves, including XMP aliases and
            // supported contact fields, so an absent author is never an error.
            if scope.removesWrittenInformation {
                hasWrittenInformation = try hasWrittenInformation
                    || PhotoLocationMetadataRemoval.hasWrittenInformation(properties: properties, metadata: metadata)
            }
        }
        // ImageIO may expose only the first EXIF block. A hidden camera block
        // still requires a real clear rather than a byte-preserving no-op.
        let native = try EXIFOriginalDirectoryPreservation.managedFields(at: url)
        hasLocation = hasLocation || native.hasLocation
        hasWrittenInformation = hasWrittenInformation || native.hasWrittenInformation
        return Self(scope: scope, hadLocation: (libraryHasLocation == true) || hasLocation,
                    hadWrittenInformation: hasWrittenInformation, hasLegacyPNGProfiles: native.hasLegacyPNGProfiles)
    }
}

struct ClearedPhotoLocationResult: Identifiable, Sendable {
    enum Outcome: Sendable {
        case success(outputURL: URL, mediaKind: TaggedMediaKind)
        case failure(message: String)
    }

    let id = UUID()
    let sourceURL: URL
    let sourceName: String
    let outcome: Outcome
    let sourceFingerprint: PhotoSourceFingerprint?
    let clearSummary: PhotoMetadataClearSummary?
}

enum PhotoLocationClearOutcome: Sendable {
    case success(PhotoMetadataClearSummary)
    case failure(String)
}

private enum PhotoLocationClearError: LocalizedError {
    case rawUnsupported
    case unsupportedImage
    case verificationFailed
    case metadataPreservationFailed
    case libraryVerificationFailed
    case libraryAccessDenied

    var errorDescription: String? {
        switch self {
        case .rawUnsupported:
            L10n.text("RAW 原文件不支持清除内嵌信息，原文件未修改。")
        case .unsupportedImage:
            L10n.text("无法安全清除这张照片的信息，原文件未修改。")
        case .verificationFailed:
            L10n.text("信息清除后校验失败，原文件未修改。")
        case .metadataPreservationFailed:
            L10n.text("无法保留其他信息，原文件未修改。")
        case .libraryVerificationFailed:
            L10n.text("无法确认照片图库位置已清除，请刷新后重试。")
        case .libraryAccessDenied:
            L10n.text("没有修改照片图库的权限，请在系统设置中允许访问。")
        }
    }
}

/// Written information is limited to author, email, website and copyright,
/// including their standard format aliases. Other fields must be preserved.
/// Removes the selected standard GPS or written fields. Apple's exclusion flag
/// does not remove proprietary MakerNote/custom XMP location fields; preserve
/// those other fields rather than promising complete anonymization.
private enum PhotoLocationMetadataRemoval {
    static func hasWrittenInformation(properties original: [String: Any], metadata: CGImageMetadata?) throws -> Bool {
        let cleaned = try removing(.writtenInformation, from: metadata)
        return !containsProperties(properties(original, removing: .writtenInformation), expected: original)
            || !PhotoLibraryRenderedPhotoWriter.preservesMetadata(metadata, in: cleaned)
    }

    static func removing(
        _ scope: PhotoMetadataClearScope, from original: CGImageMetadata?
    ) throws -> CGMutableImageMetadata {
        guard let original else { return CGImageMetadataCreateMutable() }
        guard let metadata = CGImageMetadataCreateMutableCopy(original) else {
            throw PhotoLocationClearError.metadataPreservationFailed
        }
        var knownContactValues = Set<String>()
        if scope.removesWrittenInformation {
            CGImageMetadataEnumerateTagsUsingBlock(
                original, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
            ) { _, tag in
                if isManagedContactTag(tag), let value = CGImageMetadataTagCopyValue(tag) as? String {
                    knownContactValues.insert(value.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return true
            }
        }
        if scope.removesWrittenInformation {
            // ImageIO's recursive paths for structure children cannot safely be
            // passed to RemoveTagWithPath. Replace this structure at its root,
            // preserving phone/address and any other contact fields.
            let path = "Iptc4xmpCore:CreatorContactInfo" as CFString
            if let tag = CGImageMetadataCopyTagWithPath(metadata, nil, path),
               let originalContact = CGImageMetadataTagCopyValue(tag) as? [String: Any] {
                let contact = originalContact.filter { key, value in
                    let object = value as AnyObject
                    if CFGetTypeID(object) == CGImageMetadataTagGetTypeID() {
                        return !isManagedContactTag(unsafeBitCast(object, to: CGImageMetadataTag.self))
                    }
                    return !["CiEmailWork", "CiUrlWork", "Iptc4xmpCore:CiEmailWork", "Iptc4xmpCore:CiUrlWork"].contains(key)
                }
                if contact.count != originalContact.count {
                    guard CGImageMetadataRemoveTagWithPath(metadata, nil, path) else {
                        throw PhotoLocationClearError.verificationFailed
                    }
                    if !contact.isEmpty {
                        guard let replacement = CGImageMetadataTagCreate(
                            kCGImageMetadataNamespaceIPTCCore, kCGImageMetadataPrefixIPTCCore,
                            "CreatorContactInfo" as CFString, .structure, contact as CFDictionary
                        ), CGImageMetadataSetTagWithPath(metadata, nil, path, replacement) else {
                            throw PhotoLocationClearError.verificationFailed
                        }
                    }
                }
            }
        }
        var paths: [CFString] = []
        CGImageMetadataEnumerateTagsUsingBlock(
            metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
        ) { path, tag in
            if (scope.removesLocation && isGPSTag(tag))
                || (scope.removesWrittenInformation && isWrittenInformationTag(tag)
                    && !(path as String).contains(".")) {
                paths.append(path)
            }
            return true
        }
        for path in paths.reversed() {
            // TIFF/IPTC and Dublin Core names can alias the same field.
            // Removing one alias may already remove another enumerated path.
            guard CGImageMetadataCopyTagWithPath(metadata, nil, path) != nil else { continue }
            guard CGImageMetadataRemoveTagWithPath(metadata, nil, path) else {
                throw PhotoLocationClearError.verificationFailed
            }
        }
        if scope.removesWrittenInformation,
           let contact = CGImageMetadataCopyStringValueWithPath(
            metadata, nil, "Iptc4xmpCore:Contact" as CFString
           ) as String? {
            let remaining = contactWithoutEmailAndWebsite(contact, knownValues: knownContactValues)
            if remaining.isEmpty {
                CGImageMetadataRemoveTagWithPath(metadata, nil, "Iptc4xmpCore:Contact" as CFString)
            } else if remaining != contact {
                guard CGImageMetadataSetValueWithPath(metadata, nil,
                    "Iptc4xmpCore:Contact" as CFString, remaining as CFString) else {
                    throw PhotoLocationClearError.verificationFailed
                }
            }
        }
        return metadata
    }

    private static func isWrittenInformationTag(_ tag: CGImageMetadataTag) -> Bool {
        let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
        let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
        if namespace == kCGImageMetadataNamespaceTIFF as String {
            return ["Artist", "Copyright"].contains(name)
        } else if namespace == kCGImageMetadataNamespaceDublinCore as String {
            return ["creator", "rights"].contains(name)
        } else if namespace == kCGImageMetadataNamespaceIPTCCore as String {
            return ["CiEmailWork", "CiUrlWork"].contains(name)
        } else if namespace == kCGImageMetadataNamespaceXMPRights as String {
            return name == "WebStatement"
        }
        return false
    }

    private static func isManagedContactTag(_ tag: CGImageMetadataTag) -> Bool {
        let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
        let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
        return (namespace == kCGImageMetadataNamespaceIPTCCore as String
                && ["CiEmailWork", "CiUrlWork"].contains(name))
            || (namespace == kCGImageMetadataNamespaceXMPRights as String && name == "WebStatement")
    }

    private static func contactWithoutEmailAndWebsite(_ value: String, knownValues: Set<String> = []) -> String {
        let parts = value.components(separatedBy: CharacterSet(charactersIn: "·;|\n\r"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let remaining = parts.filter { part in
            guard !part.isEmpty else { return true }
            if knownValues.contains(part) { return false }
            // Only whole email/website values are managed fields. A note that
            // happens to contain @ or a URL is not an email or website field.
            let email = part.range(of: #"^[^\s@]+@[^\s@]+$"#, options: .regularExpression) != nil
            let lower = part.lowercased()
            let hasWhitespace = part.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
            let website = !hasWhitespace
                && (lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("www."))
                && URLComponents(string: lower.hasPrefix("www.") ? "https://" + part : part)?.host?.isEmpty == false
            return !email && !website
        }
        guard remaining.count != parts.count else { return value }
        return remaining.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func properties(
        _ original: [String: Any], removing scope: PhotoMetadataClearScope,
        forWriting: Bool = false
    ) -> [String: Any] {
        var result = original
        func remove(_ key: String, from values: inout [String: Any]) {
            guard values[key] != nil else { return }
            if forWriting { values[key] = kCFNull }
            else { values.removeValue(forKey: key) }
        }
        if scope.removesLocation { remove(kCGImagePropertyGPSDictionary as String, from: &result) }
        if scope.removesWrittenInformation {
            if var png = result[kCGImagePropertyPNGDictionary as String] as? [String: Any] {
                remove(kCGImagePropertyPNGAuthor as String, from: &png)
                remove(kCGImagePropertyPNGCopyright as String, from: &png)
                result[kCGImagePropertyPNGDictionary as String] = png.isEmpty ? nil : png
            }
            if var tiff = result[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
                remove(kCGImagePropertyTIFFArtist as String, from: &tiff)
                remove(kCGImagePropertyTIFFCopyright as String, from: &tiff)
                result[kCGImagePropertyTIFFDictionary as String] = tiff.isEmpty ? nil : tiff
            }
            if var iptc = result[kCGImagePropertyIPTCDictionary as String] as? [String: Any] {
                remove(kCGImagePropertyIPTCByline as String, from: &iptc)
                remove(kCGImagePropertyIPTCCopyrightNotice as String, from: &iptc)
                if let contact = iptc[kCGImagePropertyIPTCContact as String] as? String {
                    let fields = iptc[kCGImagePropertyIPTCCreatorContactInfo as String] as? [String: Any] ?? [:]
                    let known = Set([kCGImagePropertyIPTCContactInfoEmails, kCGImagePropertyIPTCContactInfoWebURLs]
                        .compactMap { fields[$0 as String] as? String }
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                    let remaining = contactWithoutEmailAndWebsite(contact, knownValues: known)
                    if remaining.isEmpty { remove(kCGImagePropertyIPTCContact as String, from: &iptc) }
                    else { iptc[kCGImagePropertyIPTCContact as String] = remaining }
                }
                if var contact = iptc[kCGImagePropertyIPTCCreatorContactInfo as String] as? [String: Any] {
                    remove(kCGImagePropertyIPTCContactInfoEmails as String, from: &contact)
                    remove(kCGImagePropertyIPTCContactInfoWebURLs as String, from: &contact)
                    iptc[kCGImagePropertyIPTCCreatorContactInfo as String] = contact.isEmpty ? nil : contact
                }
                result[kCGImagePropertyIPTCDictionary as String] = iptc.isEmpty ? nil : iptc
            }
        }
        return result
    }

    static func isGPSTag(_ tag: CGImageMetadataTag) -> Bool {
        let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
        let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
        return name.hasPrefix("GPS") && (
            namespace == kCGImageMetadataNamespaceExif as String
                || namespace == "http://cipa.jp/exif/1.0/"
        )
    }

    static func hasGPS(_ metadata: CGImageMetadata?) -> Bool {
        guard let metadata else { return false }
        var found = false
        CGImageMetadataEnumerateTagsUsingBlock(
            metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
        ) { _, tag in
            if isGPSTag(tag) { found = true; return false }
            return true
        }
        return found
    }

    static func verify(source: CGImageSource, outputURL: URL,
                       scope: PhotoMetadataClearScope = .location) throws {
        guard let output = CGImageSourceCreateWithURL(outputURL as CFURL, nil),
              CGImageSourceGetStatus(output) == .statusComplete,
              CGImageSourceGetCount(output) == CGImageSourceGetCount(source),
              CGImageSourceGetCount(output) > 0 else {
            throw PhotoLocationClearError.verificationFailed
        }
        for index in 0..<CGImageSourceGetCount(source) {
            try Task.checkCancellation()
            guard CGImageSourceGetStatusAtIndex(output, index) == .statusComplete,
                  let before = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
                  let after = CGImageSourceCopyPropertiesAtIndex(output, index, nil) as? [String: Any] else {
                throw PhotoLocationClearError.verificationFailed
            }
            let gps = after[kCGImagePropertyGPSDictionary as String] as? NSDictionary
            let actualMetadata = CGImageSourceCopyMetadataAtIndex(output, index, nil)
            guard !scope.removesLocation || ((gps == nil || gps?.count == 0) && !hasGPS(actualMetadata)) else {
                throw PhotoLocationClearError.verificationFailed
            }
            if scope.removesWrittenInformation {
                let cleaned = try removing(.writtenInformation, from: actualMetadata)
                guard PhotoLibraryRenderedPhotoWriter.preservesMetadata(actualMetadata, in: cleaned),
                      containsProperties(properties(after, removing: .writtenInformation), expected: after) else {
                    throw PhotoLocationClearError.verificationFailed
                }
            }
            var expectedProperties = properties(before, removing: scope)
            // ImageIO may omit the derived primary-image flag after rebuilding
            // an MPF JPEG. Verify its actual frame index instead of requiring
            // the redundant property to be serialized back into metadata.
            if (expectedProperties[kCGImagePropertyPrimaryImage as String] as? NSNumber)?.boolValue == true,
               after[kCGImagePropertyPrimaryImage as String] == nil,
               CGImageSourceGetPrimaryImageIndex(source) == index,
               CGImageSourceGetPrimaryImageIndex(output) == index {
                expectedProperties.removeValue(forKey: kCGImagePropertyPrimaryImage as String)
            }
            if PhotoLibraryImagePreservation.isHEIF(source),
               var tiff = expectedProperties[kCGImagePropertyTIFFDictionary as String] as? [String: Any],
               (after[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?["_YCbCrPositioning"] == nil {
                tiff.removeValue(forKey: "_YCbCrPositioning")
                expectedProperties[kCGImagePropertyTIFFDictionary as String] = tiff
            }
            // ImageIO may replace PNG's sRGB chunk with the equivalent ICC
            // profile. Accept only that representation change, and only when
            // both the complete profile and rendering intent are unchanged.
            if var png = expectedProperties[kCGImagePropertyPNGDictionary as String] as? [String: Any],
               png[kCGImagePropertyPNGsRGBIntent as String] != nil,
               let actualPNG = after[kCGImagePropertyPNGDictionary as String] as? [String: Any],
               actualPNG[kCGImagePropertyPNGsRGBIntent as String] == nil,
               sameColorInterpretation(source, output, index: index) {
                png.removeValue(forKey: kCGImagePropertyPNGsRGBIntent as String)
                expectedProperties[kCGImagePropertyPNGDictionary as String] = png
            }
            guard containsProperties(after, expected: expectedProperties),
                  PhotoLibraryRenderedPhotoWriter.preservesMetadata(
                    try removing(scope, from: CGImageSourceCopyMetadataAtIndex(source, index, nil)),
                    in: actualMetadata,
                    allowHEIFEncodingNormalization: PhotoLibraryImagePreservation.isHEIF(source)
                  ) else {
                throw PhotoLocationClearError.metadataPreservationFailed
            }
        }
    }

    private static func sameColorInterpretation(
        _ source: CGImageSource, _ output: CGImageSource, index: Int
    ) -> Bool {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let before = CGImageSourceCreateImageAtIndex(source, index, options),
              let after = CGImageSourceCreateImageAtIndex(output, index, options),
              before.renderingIntent == after.renderingIntent,
              let beforeProfile = before.colorSpace?.copyICCData(),
              let afterProfile = after.colorSpace?.copyICCData() else { return false }
        return beforeProfile as Data == afterProfile as Data
    }

    private static func containsProperties(_ actual: [String: Any], expected: [String: Any]) -> Bool {
        for (key, value) in expected {
            // ImageIO may retain or omit an empty metadata container. Neither
            // representation contains information that needs to be preserved.
            if let dictionary = value as? [String: Any], dictionary.isEmpty { continue }
            guard let actualValue = actual[key] else {
                return false
            }
            if let dictionary = value as? [String: Any] {
                guard let actualDictionary = actualValue as? [String: Any],
                      containsProperties(actualDictionary, expected: dictionary) else { return false }
            } else {
                guard let value = value as? NSObject, value.isEqual(actualValue) else {
                    return false
                }
            }
        }
        return true
    }
}

enum PhotoReplacementOutcome: Sendable {
    case success(String)
    case locationOnly(String)
    case failure(String)
}

enum PhotoLibraryContentUpdateStrategy: Equatable, Sendable {
    case rendered(UTType)
    case recreate
    case locationOnly

    static func resolve(sourceType: UTType?, supportedRenderedContentTypes: [UTType]) -> Self {
        guard let sourceType else { return .locationOnly }
        if supportedRenderedContentTypes.contains(sourceType) { return .rendered(sourceType) }
        // Preserve PNG/TIFF bytes as the replacement asset's original resource.
        // Never route an export-copy request through asset replacement.
        if sourceType.conforms(to: .png) || sourceType.conforms(to: .tiff) || sourceType == .heif {
            return .recreate
        }
        return .locationOnly
    }
}

enum PhotoLibraryPhotoUpdatePolicy {
    static func usesLocationOnly(
        hasTaggedFile: Bool,
        isLivePhoto: Bool,
        canEditContent: Bool
    ) -> Bool {
        !hasTaggedFile || isLivePhoto || !canEditContent
    }
}

enum PhotoLibraryRenderedFramePolicy {
    static func usesLocationOnly(frameCount: Int?) -> Bool {
        guard let frameCount else { return false }
        return frameCount != 1
    }
}

enum PhotoLibraryAuxiliaryDataPolicy {
    static func usesLocationOnly(
        forAssetMediaSubtypes mediaSubtypes: PHAssetMediaSubtype
    ) -> Bool {
        mediaSubtypes.contains(.photoDepthEffect)
            || mediaSubtypes.contains(.photoHDR)
            || mediaSubtypes.contains(.spatialMedia)
    }

    static func usesLocationOnly(forImageAt url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete else {
            // If ImageIO cannot inspect the selected representation, do not
            // risk flattening depth, HDR, spatial, or other auxiliary data.
            return true
        }
        let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
        guard primaryIndex < CGImageSourceGetCount(source),
              CGImageSourceGetStatusAtIndex(source, primaryIndex) == .statusComplete,
              CGImageSourceCopyPropertiesAtIndex(source, primaryIndex, nil) != nil else {
            return true
        }
        return containsProtectedAuxiliaryData { auxiliaryType in
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(
                source,
                primaryIndex,
                auxiliaryType
            ) != nil
        }
    }

    static func containsProtectedAuxiliaryData(
        lookup: (CFString) -> Bool
    ) -> Bool {
        protectedAuxiliaryDataTypes.contains(where: lookup)
    }

    static var protectedAuxiliaryDataTypes: [CFString] {
        [
            kCGImageAuxiliaryDataTypeDepth,
            kCGImageAuxiliaryDataTypeDisparity,
            kCGImageAuxiliaryDataTypePortraitEffectsMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte,
            kCGImageAuxiliaryDataTypeHDRGainMap,
            kCGImageAuxiliaryDataTypeISOGainMap
        ]
    }
}

enum PhotoLibraryOriginalImageSafetyPolicy {
    static func usesLocationOnly(forOriginalImageAt url: URL?) -> Bool {
        // PhotoKit does not promise that every still-image editing input has a
        // file URL. Without one we cannot inspect frame count, depth, spatial,
        // matte, or gain-map payloads, so rendering must fail closed.
        guard let url else { return true }
        if PhotoLibraryRenderedFramePolicy.usesLocationOnly(
            frameCount: TaggedMediaContentTypeResolver.imageFrameCount(at: url)
        ) {
            return true
        }
        return PhotoLibraryAuxiliaryDataPolicy.usesLocationOnly(forImageAt: url)
    }
}

enum PhotoLibraryRenderedPhotoWriter {
    /// Photos validates a content-editing output as a rendered image, not as a
    /// byte-for-byte copy of the original resource. In particular, the pixel
    /// data must already include the EXIF orientation and the output metadata
    /// must declare the image as upright. Copying a camera JPEG directly can
    /// therefore fail with PHPhotosErrorInvalidResource (3302).
    static func write(
        sourceURL: URL,
        destinationURL: URL,
        outputType: UTType,
        preserveUprightEncoding: Bool = false
    ) throws {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            throw RenderError.unreadableSource
        }
        guard CGImageSourceGetCount(source) == 1 else {
            throw RenderError.unsupportedFrameCount
        }
        guard let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any] else {
            throw RenderError.unreadableSource
        }

        let width = (sourceProperties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (sourceProperties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard width > 0, height > 0 else {
            throw RenderError.unreadableSource
        }

        if preserveUprightEncoding,
           CGImageSourceGetType(source) as String? == outputType.identifier,
           outputType.conforms(to: .jpeg) || outputType.conforms(to: .heic),
           ((sourceProperties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1,
           CGImageSourceGetStatus(source) == .statusComplete,
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
           image.width == width, image.height == height {
            // The caller has already verified the metadata edit. An upright
            // JPEG/HEIC is a valid rendered version; retain its exact encoded
            // pixels and metadata instead of running the encoder a second time.
            try Data(contentsOf: sourceURL).write(to: destinationURL, options: .atomic)
            return
        }

        if preserveUprightEncoding {
            // PhotoKit can reject an oriented encoded resource as a rendered
            // edit. Recreate its original resource instead of rotating/recompressing it.
            throw RenderError.metadataPreservationFailed
        }

        if let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String) {
            do { try XMPPacketReadWriteSafety.validateOriginalImage(at: sourceURL, type: type) }
            catch { throw RenderError.metadataPreservationFailed }
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let renderedImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions as CFDictionary
        ) else {
            throw RenderError.cannotRender
        }

        let preservesAlpha = (sourceProperties[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue == true
        if preservesAlpha, outputType.conforms(to: .jpeg) {
            throw RenderError.transparencyNotSupported
        }
        var outputProperties = sourceProperties
        outputProperties[kCGImagePropertyOrientation] = 1
        outputProperties[kCGImagePropertyPixelWidth] = renderedImage.width
        outputProperties[kCGImagePropertyPixelHeight] = renderedImage.height
        var tiff = (outputProperties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFOrientation] = 1
        // These observed TIFF property keys describe the old encoded layout,
        // not camera metadata. Let the new encoder determine its own tiles.
        tiff.removeValue(forKey: "TileWidth" as CFString)
        tiff.removeValue(forKey: "TileLength" as CFString)
        outputProperties[kCGImagePropertyTIFFDictionary] = tiff
        var exif = (outputProperties[kCGImagePropertyExifDictionary] as? [CFString: Any]) ?? [:]
        exif[kCGImagePropertyExifPixelXDimension] = renderedImage.width
        exif[kCGImagePropertyExifPixelYDimension] = renderedImage.height
        outputProperties[kCGImagePropertyExifDictionary] = exif
        let sourceMetadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        let metadata: CGMutableImageMetadata
        if let sourceMetadata {
            guard let copy = CGImageMetadataCreateMutableCopy(sourceMetadata) else {
                throw RenderError.metadataPreservationFailed
            }
            metadata = copy
        } else {
            metadata = CGImageMetadataCreateMutable()
        }
        // The source is already geotagged and contains the user's selected
        // metadata edits. Change only geometry after baking orientation.
        for (namespace, prefix, name, value) in [
            (kCGImageMetadataNamespaceTIFF, kCGImageMetadataPrefixTIFF, "Orientation", 1),
            (kCGImageMetadataNamespaceTIFF, kCGImageMetadataPrefixTIFF, "ImageWidth", renderedImage.width),
            (kCGImageMetadataNamespaceTIFF, kCGImageMetadataPrefixTIFF, "ImageLength", renderedImage.height),
            (kCGImageMetadataNamespaceExif, kCGImageMetadataPrefixExif, "PixelXDimension", renderedImage.width),
            (kCGImageMetadataNamespaceExif, kCGImageMetadataPrefixExif, "PixelYDimension", renderedImage.height)
        ] {
            guard let tag = CGImageMetadataTagCreate(namespace, prefix, name as CFString,
                                                     .string, String(value) as CFString),
                  CGImageMetadataSetTagWithPath(metadata, nil, "\(prefix):\(name)" as CFString, tag) else {
                throw RenderError.metadataPreservationFailed
            }
        }
        // Do not seed the new encoder with stale source tile tags. In
        // particular, a JPEG must not inherit a former HEIC tile layout.
        for name in ["TileWidth", "TileLength"] {
            let path = "tiff:\(name)" as CFString
            if CGImageMetadataCopyTagWithPath(metadata, nil, path) != nil,
               !CGImageMetadataRemoveTagWithPath(metadata, nil, path) {
                throw RenderError.metadataPreservationFailed
            }
        }
        if outputType.conforms(to: .jpeg) || outputType.conforms(to: .heic) {
            outputProperties[kCGImageDestinationLossyCompressionQuality] = 1.0
        }

        let stagedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-Photos-render-\(UUID().uuidString)")
            .appendingPathExtension(outputType.preferredFilenameExtension ?? "jpg")
        defer { try? FileManager.default.removeItem(at: stagedURL) }

        guard let destination = CGImageDestinationCreateWithURL(
            stagedURL as CFURL,
            outputType.identifier as CFString,
            1,
            nil
        ) else {
            throw RenderError.cannotCreateDestination
        }
        CGImageDestinationAddImageAndMetadata(
            destination,
            renderedImage,
            metadata,
            outputProperties as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw RenderError.cannotFinalize
        }

        // Restore the complete, geometry-adjusted metadata after the rendered
        // image encoder normalizes away standalone GPS references or custom
        // fields. Copying the encoded image does not render its pixels again.
        let metadataURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-Photos-metadata-\(UUID().uuidString)")
            .appendingPathExtension(outputType.preferredFilenameExtension ?? "jpg")
        defer { try? FileManager.default.removeItem(at: metadataURL) }
        guard let renderedSource = CGImageSourceCreateWithURL(stagedURL as CFURL, nil),
              let metadataDestination = CGImageDestinationCreateWithURL(
                metadataURL as CFURL, outputType.identifier as CFString, 1, nil
              ) else { throw RenderError.cannotCreateDestination }
        // HEIC may expose its encoded tile layout as TIFF metadata. Rotation
        // can change that layout, so retain the new encoder's actual values
        // instead of restoring the source layout or guessing from image size.
        let renderedTags = CGImageSourceCopyMetadataAtIndex(renderedSource, 0, nil)
            .flatMap { CGImageMetadataCopyTags($0) as? [CGImageMetadataTag] } ?? []
        for name in ["TileWidth", "TileLength"] {
            let path = "tiff:\(name)" as CFString
            if CGImageMetadataCopyTagWithPath(metadata, nil, path) != nil,
               !CGImageMetadataRemoveTagWithPath(metadata, nil, path) {
                throw RenderError.metadataPreservationFailed
            }
            if let tag = renderedTags.first(where: {
                CGImageMetadataTagCopyNamespace($0) as String? == kCGImageMetadataNamespaceTIFF as String
                    && CGImageMetadataTagCopyName($0) as String? == name
            }), !CGImageMetadataSetTagWithPath(metadata, nil, path, tag) {
                throw RenderError.metadataPreservationFailed
            }
        }
        let copyOptions: [CFString: Any] = [
            kCGImageDestinationMetadata: metadata,
            kCGImageDestinationMergeMetadata: false,
            kCGImageMetadataShouldExcludeGPS: false
        ]
        var copyError: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(
            metadataDestination, renderedSource, copyOptions as CFDictionary, &copyError
        ) else {
            // An encoder without lossless metadata support cannot preserve the
            // requested edit. Keep the existing Photos location-only fallback.
            _ = copyError?.takeRetainedValue()
            throw RenderError.metadataPreservationFailed
        }

        guard let verificationSource = CGImageSourceCreateWithURL(metadataURL as CFURL, nil),
              CGImageSourceGetCount(verificationSource) > 0,
              let verificationProperties = CGImageSourceCopyPropertiesAtIndex(
                verificationSource,
                0,
                nil
              ) as? [CFString: Any],
              ((verificationProperties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1,
              (verificationProperties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == renderedImage.width,
              (verificationProperties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == renderedImage.height,
              CGImageSourceCreateImageAtIndex(verificationSource, 0, nil) != nil else {
            throw RenderError.outputValidationFailed
        }
        guard preservesRenderedMetadata(metadata, sourceProperties: sourceProperties,
                                         in: verificationSource) else {
            throw RenderError.metadataPreservationFailed
        }
        // Validate before touching Photos' destination. A failed preservation
        // check must leave any existing editing output intact.
        try Data(contentsOf: metadataURL).write(to: destinationURL, options: .atomic)
    }

    static func preservesRenderedMetadata(
        _ expected: CGImageMetadata,
        sourceProperties: [CFString: Any],
        in actualSource: CGImageSource
    ) -> Bool {
        guard let packet = CGImageMetadataCreateXMPData(expected, nil),
              let canonical = CGImageMetadataCreateFromXMPData(packet),
              let preserved = CGImageMetadataCreateMutableCopy(canonical),
              let actualProperties = CGImageSourceCopyPropertiesAtIndex(actualSource, 0, nil)
                as? [CFString: Any] else { return false }
        // These TIFF fields describe the source encoding, not photo information.
        // A HEIC/JPEG edit must use the new encoder's layout and compression.
        for name in ["Compression", "BitsPerSample", "PhotometricInterpretation",
                     "SamplesPerPixel", "PlanarConfiguration"] {
            CGImageMetadataRemoveTagWithPath(preserved, nil, "tiff:\(name)" as CFString)
        }
        // ImageIO folds N/S and E/W references into XMP coordinates. Verify the
        // decoded GPS properties numerically, including reference and altitude,
        // before excluding those equivalent serialization details from XMP.
        let beforeGPS = sourceProperties[kCGImagePropertyGPSDictionary] as? [String: Any] ?? [:]
        let afterGPS = actualProperties[kCGImagePropertyGPSDictionary] as? [String: Any] ?? [:]
        for name in PNGEmbeddedXMPPolicy.alwaysReplacedGPSMetadataNames {
            let key = String(name.dropFirst(3))
            if CGImageMetadataCopyTagWithPath(preserved, nil, "exif:\(name)" as CFString) != nil,
               beforeGPS[key] == nil { return false }
            switch (beforeGPS[key], afterGPS[key]) {
            case (nil, nil): break
            case let (before as NSNumber, after as NSNumber):
                guard before.doubleValue.isFinite, after.doubleValue.isFinite,
                      abs(before.doubleValue - after.doubleValue) < 0.000_001 else { return false }
            case let (before as String, after as String):
                guard before == after else { return false }
            default: return false
            }
            CGImageMetadataRemoveTagWithPath(preserved, nil, "exif:\(name)" as CFString)
        }
        return PhotoMetadataOutputValidation.preservesRequestedMetadata(preserved,
            in: CGImageSourceCopyMetadataAtIndex(actualSource, 0, nil))
    }

    static func requiresLocationOnlyFallback(after error: Error) -> Bool {
        guard let error = error as? RenderError else { return false }
        if case .metadataPreservationFailed = error { return true }
        return false
    }

    static func preservesMetadata(_ expected: CGImageMetadata?, in actual: CGImageMetadata?,
                                  allowHEIFEncodingNormalization: Bool = false) -> Bool {
        guard let expected else { return true }
        let expectedTags = (CGImageMetadataCopyTags(expected) as? [CGImageMetadataTag]) ?? []
        let actualTags = actual.flatMap { CGImageMetadataCopyTags($0) as? [CGImageMetadataTag] } ?? []
        for tag in expectedTags {
            let namespace = CGImageMetadataTagCopyNamespace(tag) as String? ?? ""
            let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
            // These flags describe the encoded container, not user metadata.
            // Clearing the final IPTC field can remove the IIM container.
            if namespace == "http://ns.apple.com/ImageIO/1.0/", ["hasXMP", "hasIIM"].contains(name) { continue }
            if namespace == kCGImageMetadataNamespaceTIFF as String,
               ["Orientation", "ImageWidth", "ImageLength"].contains(name) { continue }
            if namespace == kCGImageMetadataNamespaceExif as String,
               ["PixelXDimension", "PixelYDimension"].contains(name) { continue }
            let matches = actualTags.filter {
                CGImageMetadataTagCopyNamespace($0) as String? == namespace
                    && CGImageMetadataTagCopyName($0) as String? == name
            }
            // iOS omits this legacy TIFF/JPEG chroma-layout hint from HEIF
            // outputs. It does not control HEVC chroma layout. Only permit its
            // absence on the lossless HEIF path, whose encoded image items are
            // compared byte-for-byte separately. Never skip a changed value.
            if allowHEIFEncodingNormalization, matches.isEmpty,
               namespace == kCGImageMetadataNamespaceTIFF as String,
               name == "_YCbCrPositioning" { continue }
            guard matches.count == 1,
                  let before = PNGEmbeddedXMPPolicy.semanticSignature(of: tag),
                  let after = PNGEmbeddedXMPPolicy.semanticSignature(of: matches[0]),
                  before == after else {
                return false
            }
        }
        return true
    }

    private enum RenderError: LocalizedError {
        case unreadableSource
        case unsupportedFrameCount
        case transparencyNotSupported
        case cannotRender
        case cannotCreateDestination
        case cannotFinalize
        case outputValidationFailed
        case metadataPreservationFailed

        var errorDescription: String? {
            switch self {
            case .unreadableSource: L10n.text("无法读取媒体")
            case .unsupportedFrameCount:
                L10n.text("多帧或多页图片只更新图库位置，原内容未重编码")
            case .transparencyNotSupported:
                L10n.text("无法保留透明背景，照片未更新。")
            case .cannotRender, .cannotCreateDestination, .cannotFinalize:
                L10n.text("无法创建照片图库编辑版本")
            case .outputValidationFailed, .metadataPreservationFailed:
                L10n.text("照片图库编辑版本校验失败")
            }
        }
    }
}

enum PhotoMetadataOutputValidation {
    static func preservesRequestedMetadata(
        _ expected: CGImageMetadata, in actual: CGImageMetadata?,
        allowHEIFEncodingNormalization: Bool = false
    ) -> Bool {
        // Serializing resolves standard TIFF/IPTC aliases to their canonical
        // XMP fields before comparison. GPS values written by this app have a
        // separate numeric readback check, so equivalent decimal/DMS encoding
        // must not reject an otherwise complete metadata write.
        guard let packet = CGImageMetadataCreateXMPData(expected, nil),
              let canonical = CGImageMetadataCreateFromXMPData(packet),
              let preserved = CGImageMetadataCreateMutableCopy(canonical) else { return false }
        // A removed field must also be absent from the output. Containment
        // alone would accept old contact values accidentally merged back in.
        if let actual {
            for path in ["dc:creator[0]", "dc:rights[x-default]",
                         "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork",
                         "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork",
                         "xmpRights:WebStatement"] {
                if CGImageMetadataCopyTagWithPath(preserved, nil, path as CFString) == nil,
                   let value = CGImageMetadataCopyStringValueWithPath(actual, nil, path as CFString) as String?,
                   !value.isEmpty { return false }
            }
        }
        for name in PNGEmbeddedXMPPolicy.alwaysReplacedGPSMetadataNames {
            CGImageMetadataRemoveTagWithPath(preserved, nil, "exif:\(name)" as CFString)
        }
        return PhotoLibraryRenderedPhotoWriter.preservesMetadata(preserved, in: actual,
            allowHEIFEncodingNormalization: allowHEIFEncodingNormalization)
    }
}

enum PhotoLibraryUpdateRecoveryPolicy {
    static func fallsBackToLocationOnly(after error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == PHPhotosErrorDomain else { return false }
        return nsError.code == PHPhotosError.invalidResource.rawValue
            || nsError.code == PHPhotosError.changeNotSupported.rawValue
            || nsError.code == PHPhotosError.requestNotSupportedForAsset.rawValue
    }
}

enum RAWXMPInstallPolicy {
    static func usesExclusiveCreateFallback(forRenameError errorCode: Int32) -> Bool {
        errorCode == ENOTSUP || errorCode == ENOSYS || errorCode == EINVAL
    }
}

enum RAWXMPExclusiveLinkInstaller {
    typealias LinkOperation = (URL, URL) -> Int32

    static func install(
        stagedURL: URL,
        to destinationURL: URL,
        linkOperation: LinkOperation? = nil
    ) throws {
        let errorCode = linkOperation?(stagedURL, destinationURL)
            ?? exclusiveLink(stagedURL, destinationURL)
        guard errorCode == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errorCode))
        }
    }

    private static func exclusiveLink(
        _ stagedURL: URL,
        _ destinationURL: URL
    ) -> Int32 {
        let linkResult: Int32 = stagedURL.withUnsafeFileSystemRepresentation { stagedPath in
            destinationURL.withUnsafeFileSystemRepresentation { destinationPath in
                guard let stagedPath, let destinationPath else {
                    errno = EINVAL
                    return Int32(-1)
                }
                return Darwin.link(stagedPath, destinationPath)
            }
        }
        return linkResult == 0 ? 0 : errno
    }
}

enum ExclusiveOutputInstaller {
    typealias ExclusiveRenameOperation = (URL, URL) -> Int32
    typealias ExclusiveLinkOperation = (URL, URL) -> Int32

    static func install(
        stagedURL: URL,
        to destinationURL: URL,
        exclusiveRenameOperation: ExclusiveRenameOperation? = nil,
        exclusiveLinkOperation: ExclusiveLinkOperation? = nil
    ) throws {
        let renameErrorCode = exclusiveRenameOperation?(
            stagedURL,
            destinationURL
        ) ?? exclusiveRename(stagedURL, destinationURL)
        if renameErrorCode == EEXIST {
            throw InstallError.outputAlreadyExists
        }
        if RAWXMPInstallPolicy.usesExclusiveCreateFallback(
            forRenameError: renameErrorCode
        ) {
            do {
                try RAWXMPExclusiveLinkInstaller.install(
                    stagedURL: stagedURL,
                    to: destinationURL,
                    linkOperation: exclusiveLinkOperation
                )
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSPOSIXErrorDomain,
                   nsError.code == Int(EEXIST) {
                    throw InstallError.outputAlreadyExists
                }
                if nsError.domain == NSPOSIXErrorDomain,
                   (nsError.code == Int(ENOTSUP)
                    || nsError.code == Int(ENOSYS)) {
                    throw InstallError.safeInstallUnsupported
                }
                throw error
            }
        } else if renameErrorCode != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(renameErrorCode))
        }
    }

    private static func exclusiveRename(
        _ sourceURL: URL,
        _ destinationURL: URL
    ) -> Int32 {
        let renameResult: Int32 = sourceURL.withUnsafeFileSystemRepresentation { stagedPath in
            destinationURL.withUnsafeFileSystemRepresentation { destinationPath in
                guard let stagedPath, let destinationPath else {
                    errno = EINVAL
                    return Int32(-1)
                }
                return renamex_np(
                    stagedPath,
                    destinationPath,
                    UInt32(RENAME_EXCL)
                )
            }
        }
        return renameResult == 0 ? 0 : errno
    }

    private enum InstallError: LocalizedError {
        case outputAlreadyExists
        case safeInstallUnsupported

        var errorDescription: String? {
            switch self {
            case .outputAlreadyExists:
                L10n.text("同名导出文件已存在，未覆盖")
            case .safeInstallUnsupported:
                L10n.text("此位置不支持安全创建导出文件，请选择其他导出文件夹")
            }
        }
    }
}

enum MediaOutputFileNaming {
    /// Generated copies must fit byte-limited filesystems as well as APFS.
    /// Keep the extension and generated suffix intact, shortening only the
    /// original stem at a complete Character boundary. RAW sidecar names do
    /// not use this policy because their stem must still match the source.
    static func unusedURL(
        in directory: URL,
        stem: String,
        suffix: String,
        pathExtension: String
    ) -> URL {
        var copyNumber = 1
        while true {
            let collisionSuffix = copyNumber == 1 ? "" : "-\(copyNumber)"
            let ending = "\(suffix)\(collisionSuffix).\(pathExtension)"
            let byteBudget = max(0, 255 - ending.utf8.count)
            var shortenedStem = ""
            var usedBytes = 0
            for character in stem {
                let byteCount = String(character).utf8.count
                guard usedBytes + byteCount <= byteBudget else { break }
                shortenedStem.append(character)
                usedBytes += byteCount
            }
            let candidate = directory.appendingPathComponent(shortenedStem + ending)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            copyNumber += 1
        }
    }

    static func stagedURL(
        for destinationURL: URL,
        pathExtension: String = ""
    ) -> URL {
        // Repeating the destination stem here can exceed the component limit
        // even when the final filename itself fits. Only the temporary file
        // gets a UUID; the verified final filename is unchanged.
        let stagedURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".ShutterMap-\(UUID().uuidString).tmp")
        let trimmedExtension = pathExtension.trimmingCharacters(
            in: CharacterSet(charactersIn: ".")
        )
        return trimmedExtension.isEmpty
            ? stagedURL
            : stagedURL.appendingPathExtension(trimmedExtension)
    }
}

enum ImageOutputStager {
    typealias WriteOperation = (URL) throws -> Void
    typealias VerificationOperation = (URL) throws -> Void

    @discardableResult
    static func writeAndInstall(
        to destinationURL: URL,
        stagingPathExtension: String,
        creationDate: Date? = nil,
        write: WriteOperation,
        verify: VerificationOperation
    ) throws -> PhotoSourceFingerprint {
        let stagedURL = MediaOutputFileNaming.stagedURL(
            for: destinationURL,
            pathExtension: stagingPathExtension
        )
        defer { try? FileManager.default.removeItem(at: stagedURL) }

        try write(stagedURL)
        try verify(stagedURL)
        if let creationDate {
            try? FileManager.default.setAttributes([.creationDate: creationDate], ofItemAtPath: stagedURL.path)
        }
        let stagedFingerprint = try PhotoSourceFingerprint.capture(at: stagedURL, checksCancellation: false)

        let renameErrorCode = exclusiveRename(stagedURL, destinationURL)
        if renameErrorCode == EEXIST {
            throw InstallError.outputAlreadyExists
        }
        if RAWXMPInstallPolicy.usesExclusiveCreateFallback(
            forRenameError: renameErrorCode
        ) {
            do {
                try RAWXMPExclusiveLinkInstaller.install(
                    stagedURL: stagedURL,
                    to: destinationURL
                )
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSPOSIXErrorDomain,
                   nsError.code == Int(EEXIST) {
                    throw InstallError.outputAlreadyExists
                }
                if nsError.domain == NSPOSIXErrorDomain,
                   (nsError.code == Int(ENOTSUP)
                    || nsError.code == Int(ENOSYS)) {
                    throw InstallError.safeInstallUnsupported
                }
                throw error
            }
        } else if renameErrorCode != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(renameErrorCode))
        }
        return stagedFingerprint
    }

    private static func exclusiveRename(
        _ sourceURL: URL,
        _ destinationURL: URL
    ) -> Int32 {
        let renameResult: Int32 = sourceURL.withUnsafeFileSystemRepresentation { stagedPath in
            destinationURL.withUnsafeFileSystemRepresentation { destinationPath in
                guard let stagedPath, let destinationPath else {
                    errno = EINVAL
                    return Int32(-1)
                }
                return renamex_np(
                    stagedPath,
                    destinationPath,
                    UInt32(RENAME_EXCL)
                )
            }
        }
        return renameResult == 0 ? 0 : errno
    }

    private enum InstallError: LocalizedError {
        case outputAlreadyExists
        case safeInstallUnsupported

        var errorDescription: String? {
            switch self {
            case .outputAlreadyExists:
                L10n.text("同名导出文件已存在，未覆盖")
            case .safeInstallUnsupported:
                L10n.text("此位置不支持安全创建导出文件，请选择其他导出文件夹")
            }
        }
    }
}

enum VideoOutputStager {
    typealias WriteOperation = (URL) async throws -> Void
    typealias VerificationOperation = (URL) async throws -> Void

    @discardableResult
    static func writeAndInstall(
        to destinationURL: URL,
        stagingPathExtension: String,
        creationDate: Date? = nil,
        write: WriteOperation,
        verify: VerificationOperation
    ) async throws -> PhotoSourceFingerprint {
        let stagedURL = MediaOutputFileNaming.stagedURL(
            for: destinationURL,
            pathExtension: stagingPathExtension
        )
        defer { try? FileManager.default.removeItem(at: stagedURL) }

        try Task.checkCancellation()
        try await write(stagedURL)
        try Task.checkCancellation()
        try await verify(stagedURL)
        try Task.checkCancellation()
        if let creationDate {
            try? FileManager.default.setAttributes([.creationDate: creationDate], ofItemAtPath: stagedURL.path)
        }
        let stagedFingerprint = try PhotoSourceFingerprint.capture(at: stagedURL, checksCancellation: false)
        try ExclusiveOutputInstaller.install(
            stagedURL: stagedURL,
            to: destinationURL
        )
        return stagedFingerprint
    }
}

enum RAWXMPWriter {
    typealias ExclusiveRenameOperation = (URL, URL) -> Int32
    typealias ExclusiveLinkOperation = (URL, URL) -> Int32

    @discardableResult
    static func write(
        to destinationURL: URL,
        point: LocationPoint,
        captureDate: Date,
        profile: MetadataProfile,
        exclusiveRenameOperation: ExclusiveRenameOperation? = nil,
        exclusiveLinkOperation: ExclusiveLinkOperation? = nil
    ) throws -> PhotoSourceFingerprint {
        guard point.hasValidCoordinate,
              point.altitude.isFinite,
              point.horizontalAccuracy.isFinite else {
            throw WriterError.invalidLocation
        }
        let latitude = coordinateString(point.latitude, positive: "N", negative: "S")
        let longitude = coordinateString(point.longitude, positive: "E", negative: "W")
        var attributes = [
            "exif:GPSLatitude=\"\(xmlEscaped(latitude))\"",
            "exif:GPSLongitude=\"\(xmlEscaped(longitude))\"",
            "exif:GPSMapDatum=\"WGS-84\"",
            "exif:GPSVersionID=\"2.3.0.0\""
        ]
        if let altitude = point.measuredAltitude {
            let millimetres = try checkedMillimetres(abs(altitude))
            attributes.append("exif:GPSAltitude=\"\(millimetres)/1000\"")
            attributes.append("exif:GPSAltitudeRef=\"\(altitude < 0 ? 1 : 0)\"")
        }
        if let accuracy = point.measuredHorizontalAccuracy {
            let millimetres = try checkedMillimetres(max(accuracy, 0))
            attributes.append("exifEX:GPSHPositioningError=\"\(millimetres)/1000\"")
        }
        if !profile.website.isEmpty {
            attributes.append(
                "xmpRights:WebStatement=\"\(xmlEscaped(profile.website))\""
            )
        }

        var children: [String] = []
        if !profile.author.isEmpty {
            children.append(
                """
                <dc:creator><rdf:Seq><rdf:li>\(xmlEscaped(profile.author))</rdf:li></rdf:Seq></dc:creator>
                """
            )
        }
        let copyrightNotice = profile.copyrightNotice(for: captureDate)
        if !copyrightNotice.isEmpty {
            children.append(
                """
                <dc:rights><rdf:Alt><rdf:li xml:lang="x-default">\(xmlEscaped(copyrightNotice))</rdf:li></rdf:Alt></dc:rights>
                """
            )
        }
        if !profile.email.isEmpty || !profile.website.isEmpty {
            var contactAttributes: [String] = []
            if !profile.email.isEmpty {
                contactAttributes.append(
                    "Iptc4xmpCore:CiEmailWork=\"\(xmlEscaped(profile.email))\""
                )
            }
            if !profile.website.isEmpty {
                contactAttributes.append(
                    "Iptc4xmpCore:CiUrlWork=\"\(xmlEscaped(profile.website))\""
                )
            }
            // Contact fields are properties of the nested RDF resource.
            // Attributes on a parseType="Resource" property are discarded by
            // ImageIO's XMP parser, even though an XML parser can read them.
            children.append(
                "<Iptc4xmpCore:CreatorContactInfo><rdf:Description \(contactAttributes.joined(separator: " "))/></Iptc4xmpCore:CreatorContactInfo>"
            )
        }

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""
              xmlns:dc="http://purl.org/dc/elements/1.1/"
              xmlns:exif="http://ns.adobe.com/exif/1.0/"
              xmlns:exifEX="http://cipa.jp/exif/1.0/"
              xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
              xmlns:xmpRights="http://ns.adobe.com/xap/1.0/rights/"
              \(attributes.joined(separator: "\n      "))>
              \(children.joined(separator: "\n      "))
            </rdf:Description>
          </rdf:RDF>
        </x:xmpmeta>
        """
        guard let data = xml.data(using: .utf8) else {
            throw WriterError.cannotEncode
        }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(),
              let readback = CGImageMetadataCreateFromXMPData(data as CFData) else {
            throw parser.parserError ?? WriterError.invalidXML
        }
        let expectedFields: [(String, String)] = [
            ("dc:creator[0]", profile.author),
            ("dc:rights[x-default]", copyrightNotice),
            ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
            ("Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website),
            ("xmpRights:WebStatement", profile.website)
        ]
        for (path, expected) in expectedFields where !expected.isEmpty {
            let actual = CGImageMetadataCopyStringValueWithPath(
                readback,
                nil,
                path as CFString
            ) as String?
            guard actual == expected else {
                throw WriterError.verificationFailed
            }
        }

        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let stagedURL = MediaOutputFileNaming.stagedURL(for: destinationURL)
        defer { try? FileManager.default.removeItem(at: stagedURL) }
        try data.write(to: stagedURL, options: .withoutOverwriting)
        guard try Data(contentsOf: stagedURL) == data else {
            throw WriterError.verificationFailed
        }
        let stagedFingerprint = try PhotoSourceFingerprint.capture(at: stagedURL, checksCancellation: false)

        // Prefer an atomic, non-replacing rename. Filesystems without
        // RENAME_EXCL support atomically link the already complete staged XMP
        // into place. link(2) never replaces an existing destination and never
        // exposes a partially written final file.
        let renameErrorCode: Int32
        if let exclusiveRenameOperation {
            renameErrorCode = exclusiveRenameOperation(stagedURL, destinationURL)
        } else {
            renameErrorCode = exclusiveRename(stagedURL, destinationURL)
        }
        if renameErrorCode == EEXIST {
            throw WriterError.sidecarAlreadyExists
        }
        if RAWXMPInstallPolicy.usesExclusiveCreateFallback(
            forRenameError: renameErrorCode
        ) {
            do {
                try RAWXMPExclusiveLinkInstaller.install(
                    stagedURL: stagedURL,
                    to: destinationURL,
                    linkOperation: exclusiveLinkOperation
                )
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSPOSIXErrorDomain,
                   nsError.code == Int(EEXIST) {
                    throw WriterError.sidecarAlreadyExists
                }
                if nsError.domain == NSPOSIXErrorDomain,
                   (nsError.code == Int(ENOTSUP)
                    || nsError.code == Int(ENOSYS)) {
                    throw WriterError.safeInstallUnsupported
                }
                throw error
            }
        } else if renameErrorCode != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(renameErrorCode))
        }
        guard try Data(contentsOf: destinationURL) == data else {
            throw WriterError.verificationFailed
        }
        return stagedFingerprint
    }

    private static func exclusiveRename(_ sourceURL: URL, _ destinationURL: URL) -> Int32 {
        let renameResult: Int32 = sourceURL.withUnsafeFileSystemRepresentation { stagedPath in
            destinationURL.withUnsafeFileSystemRepresentation { destinationPath in
                guard let stagedPath, let destinationPath else {
                    errno = EINVAL
                    return Int32(-1)
                }
                return renamex_np(
                    stagedPath,
                    destinationPath,
                    UInt32(RENAME_EXCL)
                )
            }
        }
        return renameResult == 0 ? 0 : errno
    }

    private static func coordinateString(
        _ coordinate: Double,
        positive: String,
        negative: String
    ) -> String {
        let unitsPerMinute: Int64 = 100_000_000
        let unitsPerDegree = 60 * unitsPerMinute
        // Round once at the written precision before splitting degrees and
        // minutes, so 59.999999999 minutes carries instead of writing 60.
        let totalUnits = Int64((abs(coordinate) * 60 * Double(unitsPerMinute)).rounded())
        let degrees = totalUnits / unitsPerDegree
        let minuteUnits = totalUnits % unitsPerDegree
        return String(
            format: "%lld,%lld.%08lld%@",
            locale: Locale(identifier: "en_US_POSIX"),
            degrees,
            minuteUnits / unitsPerMinute,
            minuteUnits % unitsPerMinute,
            coordinate >= 0 ? positive : negative
        )
    }

    private static func checkedMillimetres(_ metres: Double) throws -> Int64 {
        let rounded = (metres * 1_000).rounded()
        // Double(Int64.max) rounds to 2^63, so equality is already outside the
        // representable Int64 range and must be rejected before conversion.
        guard rounded.isFinite,
              rounded >= 0,
              rounded < Double(Int64.max) else {
            throw WriterError.invalidLocation
        }
        return Int64(rounded)
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: "\r", with: "&#xD;")
            .replacingOccurrences(of: "\n", with: "&#xA;")
            .replacingOccurrences(of: "\t", with: "&#x9;")
    }

    private enum WriterError: LocalizedError {
        case cannotEncode
        case invalidXML
        case invalidLocation
        case sidecarAlreadyExists
        case safeInstallUnsupported
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .cannotEncode, .invalidXML:
                L10n.text("无法创建 RAW 的 XMP 旁车文件")
            case .invalidLocation:
                L10n.text("地点数据超出 XMP 可写范围，RAW 原文件未修改")
            case .sidecarAlreadyExists:
                L10n.text("同名 XMP 已存在，未覆盖")
            case .safeInstallUnsupported:
                L10n.text("此位置不支持安全创建 XMP，请选择其他导出文件夹")
            case .verificationFailed:
                L10n.text("XMP 旁车文件校验失败，RAW 原文件未修改")
            }
        }
    }
}

actor PhotoMetadataService {
    static let shared = PhotoMetadataService()

    private init() {}

    /// Makes verified copies only. Callers may install a copy using
    /// replaceOriginalFile and this result's fingerprint under the selected
    /// replacement policy.
    /// Cancellation stops unstarted items while retaining completed results.
    func clearLocations(
        urls: [URL],
        scope: PhotoMetadataClearScope = .location,
        sourceNames: [URL: String] = [:],
        outputNames: [URL: String] = [:],
        knownMediaKinds: [URL: TaggedMediaKind] = [:],
        fileReplacementURLs: Set<URL> = [],
        outputDirectory: URL? = nil,
        outputDirectoriesByURL: [URL: URL] = [:],
        exportedCopySourceURLs: Set<URL> = [],
        undoBatch: PhotoEditUndoBatch? = nil
    ) async -> [ClearedPhotoLocationResult] {
        var results: [ClearedPhotoLocationResult] = []
        for sourceURL in urls {
            guard !Task.isCancelled else { break }
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
            let directory = outputDirectoriesByURL[sourceURL] ?? outputDirectory
            let outputAccessed = directory?.startAccessingSecurityScopedResource() ?? false
            defer { if outputAccessed { directory?.stopAccessingSecurityScopedResource() } }
            let sourceName = sourceNames[sourceURL] ?? sourceURL.lastPathComponent
            do {
                try Task.checkCancellation()
                // Hints cannot override the file's RAW identity. Never create a
                // sidecar and report that the RAW original has lost its GPS.
                let hint = knownMediaKinds[sourceURL]
                let extensionKind = TaggedMediaKind.infer(from: sourceURL)
                if hint == .rawPhoto || extensionKind == .rawPhoto {
                    throw PhotoLocationClearError.rawUnsupported
                }
                if hint == .video || extensionKind == .video {
                    let fingerprint = try PhotoSourceFingerprint.capture(at: sourceURL)
                    let (outputURL, summary, outputFingerprint) = try await clearVideoInformationWithFingerprint(
                        sourceURL: sourceURL,
                        outputName: outputNames[sourceURL] ?? sourceURL.lastPathComponent,
                        scope: scope,
                        outputDirectory: directory ?? FileManager.default.temporaryDirectory)
                    if exportedCopySourceURLs.contains(sourceURL) {
                        undoBatch?.recordExportedFile(
                            at: outputURL,
                            accessURL: directory,
                            trustedFingerprint: outputFingerprint
                        )
                    }
                    results.append(ClearedPhotoLocationResult(sourceURL: sourceURL, sourceName: sourceName,
                        outcome: .success(outputURL: outputURL, mediaKind: .video),
                        sourceFingerprint: fileReplacementURLs.contains(sourceURL) ? fingerprint : nil,
                        clearSummary: summary))
                    continue
                }
                guard let kind = TaggedMediaKind.inferFromImageContent(at: sourceURL) else {
                    throw PhotoLocationClearError.unsupportedImage
                }
                guard kind != .rawPhoto else { throw PhotoLocationClearError.rawUnsupported }
                let fingerprint = try PhotoSourceFingerprint.capture(at: sourceURL)
                let clearSummary = try PhotoMetadataClearSummary.inspect(at: sourceURL, scope: scope)
                let (outputURL, outputFingerprint) = try writeLocationClearedCopy(
                    sourceURL: sourceURL,
                    outputName: outputNames[sourceURL] ?? sourceURL.lastPathComponent,
                    outputDirectory: directory,
                    sourceFingerprint: fingerprint, clearSummary: clearSummary
                )
                if exportedCopySourceURLs.contains(sourceURL) {
                    undoBatch?.recordExportedFile(
                        at: outputURL,
                        accessURL: directory,
                        trustedFingerprint: outputFingerprint
                    )
                }
                // Do not discard a successfully installed copy if cancellation
                // arrives immediately after its atomic install.
                results.append(ClearedPhotoLocationResult(
                    sourceURL: sourceURL, sourceName: sourceName,
                    outcome: .success(outputURL: outputURL, mediaKind: .photo),
                    sourceFingerprint: fileReplacementURLs.contains(sourceURL) ? fingerprint : nil,
                    clearSummary: clearSummary
                ))
            } catch is CancellationError {
                break
            } catch {
                results.append(ClearedPhotoLocationResult(
                    sourceURL: sourceURL, sourceName: sourceName,
                    outcome: .failure(message: error.localizedDescription), sourceFingerprint: nil,
                    clearSummary: nil
                ))
            }
        }
        return results
    }

    private func writeLocationClearedCopy(
        sourceURL: URL, outputName: String, outputDirectory: URL?,
        sourceFingerprint: PhotoSourceFingerprint, clearSummary: PhotoMetadataClearSummary
    ) throws -> (url: URL, fingerprint: PhotoSourceFingerprint) {
        let fileDates = try sourceURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let fileCaptureDate = fileDates.creationDate ?? fileDates.contentModificationDate
        var effectiveScope = clearSummary.effectiveScope
        let scope = effectiveScope ?? clearSummary.scope
        var imageURL = sourceURL
        defer { if imageURL != sourceURL { try? FileManager.default.removeItem(at: imageURL) } }
        var clearedLegacyProfiles = false
        if effectiveScope != nil, clearSummary.hasLegacyPNGProfiles,
           let prepared = try PNGEmbeddedXMPPolicy.clearingLegacyProfiles(at: sourceURL, scope: scope) {
            // Use the scrubbed carriers as the reference for ImageIO. It may
            // synthesize standard aliases from legacy fields that are still present.
            imageURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-\(UUID().uuidString).png")
            try prepared.write(to: imageURL, options: .atomic)
            effectiveScope = try PhotoMetadataClearSummary.inspect(at: imageURL, scope: scope).effectiveScope
            clearedLegacyProfiles = true
        } else if ["heif", "hif"].contains(sourceURL.pathExtension.lowercased()) {
            imageURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-\(UUID().uuidString).heic")
            try FileManager.default.copyItem(at: sourceURL, to: imageURL)
        }
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String),
              !type.conforms(to: .rawImage),
              type.conforms(to: .jpeg) || type.conforms(to: .heic)
                || type.conforms(to: .heif) || type.conforms(to: .png)
                || type.conforms(to: .tiff) else {
            throw PhotoLocationClearError.unsupportedImage
        }
        try XMPPacketReadWriteSafety.validateOriginalImage(at: imageURL, type: type)
        var hasImageOffsetTable = false
        if type.conforms(to: .png) {
            let inspection = try PNGEmbeddedXMPPolicy.inspectForEditing(at: imageURL,
                sourceMetadata: CGImageSourceCopyMetadataAtIndex(source, 0, nil),
                removingAllGPS: scope.removesLocation)
            guard !inspection.requiresFailClosed else { throw PhotoLocationClearError.metadataPreservationFailed }
            hasImageOffsetTable = inspection.hasImageOffsetTable
        }
        let directory = outputDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-ClearedLocation", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sourceExtension = sourceURL.pathExtension.lowercased()
        let ext = ["heif", "hif"].contains(sourceExtension) && type.conforms(to: .heic)
            ? sourceExtension : type.preferredFilenameExtension ?? sourceExtension
        let name = URL(fileURLWithPath: outputName).deletingPathExtension().lastPathComponent
        let outputURL = MediaOutputFileNaming.unusedURL(
            in: directory, stem: name,
            suffix: "-\(scope.outputFilenameSuffix)-\(PhotoMetadataDateFormatter.outputStemSuffix(from: Date()))",
            pathExtension: ext
        )
        let stagingExtension = ["heif", "hif"].contains(ext) ? "heic" : ext
        let count = CGImageSourceGetCount(source)
        // A successful lossless JPEG branch has already rebuilt every native
        // EXIF block. The outer verification must not treat those blocks as a
        // fresh single-tree encoder donor and merge them a second time.
        var nativeJPEGMetadataPreserved = false
        let outputFingerprint = try ImageOutputStager.writeAndInstall(
            to: outputURL, stagingPathExtension: stagingExtension, creationDate: fileCaptureDate
        ) { stagedURL in
            try Task.checkCancellation()
            if effectiveScope == nil {
                // Clearing absent written fields is a byte-preserving no-op.
                try FileManager.default.copyItem(at: imageURL, to: stagedURL)
                return
            }
            if type.conforms(to: .tiff) {
                let edits = try (0..<count).map { index in
                    TIFFMetadataDirectoryWriter.Edit(
                        metadata: try PhotoLocationMetadataRemoval.removing(scope, from:
                            CGImageSourceCopyMetadataAtIndex(source, index, nil)),
                        point: nil, clearScope: scope, profile: nil, copyright: nil)
                }
                try TIFFMetadataDirectoryWriter.write(sourceURL: imageURL, outputURL: stagedURL, edits: edits)
                return
            }
            if type.conforms(to: .jpeg) {
                let metadata = try PhotoLocationMetadataRemoval.removing(scope, from:
                    CGImageSourceCopyMetadataAtIndex(source, 0, nil))
                removeImageIOBookkeeping(metadata)
                let copyMetadata = try normalizedImageMetadata(metadata,
                    preservingSource: CGImageSourceCopyMetadataAtIndex(source, 0, nil))
                if try JPEGMultiPicturePreservation.writeMetadataIfMultiPicture(
                    sourceURL: imageURL, outputURL: stagedURL, metadata: copyMetadata,
                    excludingGPS: scope.removesLocation) { return }
            }
            if count == 1, scope.removesWrittenInformation,
               type.conforms(to: .jpeg) || type.conforms(to: .heic) || type.conforms(to: .heif),
               let losslessDestination = CGImageDestinationCreateWithURL(
                    stagedURL as CFURL, identifier, 1, nil) {
                // Some iOS HEIC encoders reject an otherwise valid edited
                // image on a property/re-encode pass. First replace its complete
                // metadata without re-encoding pixels. Accept only after proving
                // the requested fields are absent and every other field remains.
                let metadata = try PhotoLocationMetadataRemoval.removing(scope, from:
                    CGImageSourceCopyMetadataAtIndex(source, 0, nil))
                removeImageIOBookkeeping(metadata)
                let copyMetadata = try normalizedImageMetadata(metadata,
                    preservingSource: CGImageSourceCopyMetadataAtIndex(source, 0, nil))
                let options: [CFString: Any] = [
                    kCGImageDestinationMetadata: copyMetadata,
                    kCGImageDestinationMergeMetadata: false,
                    kCGImageMetadataShouldExcludeGPS: scope.removesLocation
                ]
                var error: Unmanaged<CFError>?
                let copied = CGImageDestinationCopyImageSource(losslessDestination, source,
                    options as CFDictionary, &error)
                _ = error?.takeRetainedValue()
                if copied {
                    do {
                        try JPEGCopiedXMPPreservation.removeStalePackets(sourceURL: imageURL, outputURL: stagedURL)
                        if !type.conforms(to: .jpeg) {
                            try ExifNumericPreservation.restore(sourceURL: imageURL, outputURL: stagedURL,
                                gpsChanges: scope.removesLocation ? .all : .none, nativeJPEGFieldsWillBePreserved: true)
                        }
                        try EXIFOriginalDirectoryPreservation.preserve(sourceURL: imageURL, outputURL: stagedURL,
                            gpsChanges: scope.removesLocation ? .all : ExifNumericPreservation.GPSChanges.none,
                            managedRootTags: scope.removesWrittenInformation ? [0x013b, 0x8298] : [],
                            clearingScope: scope)
                        try HEIFNativeEXIFPreservation.preserve(sourceURL: imageURL, outputURL: stagedURL,
                            editedMetadata: metadata)
                        try PhotoLocationMetadataRemoval.verify(source: source,
                            outputURL: stagedURL, scope: scope)
                        nativeJPEGMetadataPreserved = type.conforms(to: .jpeg)
                        return
                    } catch is CancellationError { throw CancellationError() }
                    catch { /* Retained property aliases need the explicit pass below. */ }
                }
                try Task.checkCancellation()
            }
            // Never fall back to re-encoding HEIF image or auxiliary planes.
            // A rejected lossless update leaves the original untouched.
            if scope.removesWrittenInformation,
               type.conforms(to: .heic) || type.conforms(to: .heif) {
                throw PhotoLocationClearError.metadataPreservationFailed
            }
            let needsPropertyPass = type.conforms(to: .png) || type.conforms(to: .tiff)
                || scope.removesWrittenInformation
            let propertyPassURL = needsPropertyPass && count == 1
                ? stagedURL.deletingLastPathComponent()
                    .appendingPathComponent(".ShutterMap-Clear-\(UUID().uuidString).\(stagingExtension)")
                : nil
            defer {
                if let propertyPassURL { try? FileManager.default.removeItem(at: propertyPassURL) }
            }
            guard let destination = CGImageDestinationCreateWithURL(
                (propertyPassURL ?? stagedURL) as CFURL, identifier, count, nil
            ) else { throw PhotoLocationClearError.unsupportedImage }
            if needsPropertyPass {
                // Embedded EXIF/IPTC fields can survive a metadata-only copy
                // when their XMP aliases are removed. Clear properties explicitly on
                // every frame and supply that frame's preserved XMP tree.
                for index in 0..<count {
                    try Task.checkCancellation()
                    guard let originalProperties = CGImageSourceCopyPropertiesAtIndex(
                        source, index, nil
                    ) as? [String: Any] else { throw PhotoLocationClearError.unsupportedImage }
                    var properties = Dictionary(uniqueKeysWithValues: PhotoLocationMetadataRemoval.properties(
                        originalProperties, removing: scope, forWriting: true
                    ).map { ($0.key as CFString, $0.value) })
                    if type.conforms(to: .png), index == 0 {
                        try preservePNGSourceCaptureDates(in: &properties, sourceURL: imageURL,
                            metadata: CGImageSourceCopyMetadataAtIndex(source, index, nil))
                    }
                    properties[kCGImageDestinationMetadata] = try PhotoLocationMetadataRemoval.removing(scope, from:
                        CGImageSourceCopyMetadataAtIndex(source, index, nil)
                    )
                    properties[kCGImageDestinationMergeMetadata] = false
                    properties[kCGImageMetadataShouldExcludeGPS] = scope.removesLocation
                    CGImageDestinationAddImageFromSource(destination, source, index, properties as CFDictionary)
                }
                guard CGImageDestinationFinalize(destination) else {
                    throw PhotoLocationClearError.unsupportedImage
                }
                if let propertyPassURL {
                    // The property pass clears EXIF fields but can omit XMP
                    // fields without a property equivalent (such as the
                    // website). Restore the complete filtered semantic tree
                    // through a lossless metadata pass, then verify it below.
                    try Task.checkCancellation()
                    guard let propertySource = CGImageSourceCreateWithURL(propertyPassURL as CFURL, nil),
                          CGImageSourceGetCount(propertySource) == count else {
                        throw PhotoLocationClearError.unsupportedImage
                    }
                    let metadata = try PhotoLocationMetadataRemoval.removing(scope, from:
                        CGImageSourceCopyMetadataAtIndex(source, 0, nil)
                    )
                    if type.conforms(to: .png) {
                        try PNGEmbeddedXMPPolicy.writeMetadataPacket(metadata, from: propertyPassURL, to: stagedURL)
                        // The temporary encoder can round pHYs. For an indexed
                        // PNG, verify the finished file after its original
                        // rendering chunks and compressed stripes are restored.
                        if !hasImageOffsetTable && !clearedLegacyProfiles {
                            try PhotoLocationMetadataRemoval.verify(source: source, outputURL: stagedURL, scope: scope)
                        }
                        return
                    }
                    guard let finalDestination = CGImageDestinationCreateWithURL(
                        stagedURL as CFURL, identifier, count, nil
                    ) else { throw PhotoLocationClearError.unsupportedImage }
                    let options: [CFString: Any] = [
                        kCGImageDestinationMetadata: metadata,
                        kCGImageDestinationMergeMetadata: false,
                        kCGImageMetadataShouldExcludeGPS: scope.removesLocation
                    ]
                    var error: Unmanaged<CFError>?
                    guard CGImageDestinationCopyImageSource(
                        finalDestination, propertySource, options as CFDictionary, &error
                    ) else {
                        if let error = error?.takeRetainedValue() { throw error as Error }
                        throw PhotoLocationClearError.unsupportedImage
                    }
                }
            } else {
                let metadata = try PhotoLocationMetadataRemoval.removing(scope, from:
                    CGImageSourceCopyMetadataAtIndex(source, 0, nil)
                )
                let options: [CFString: Any] = [
                    kCGImageDestinationMetadata: metadata,
                    kCGImageDestinationMergeMetadata: false,
                    kCGImageMetadataShouldExcludeGPS: scope.removesLocation
                ]
                var error: Unmanaged<CFError>?
                guard CGImageDestinationCopyImageSource(
                    destination, source, options as CFDictionary, &error
                ) else {
                    if let error = error?.takeRetainedValue() { throw error as Error }
                    throw PhotoLocationClearError.unsupportedImage
                }
            }
        } verify: { stagedURL in
            try JPEGCopiedXMPPreservation.removeStalePackets(sourceURL: imageURL, outputURL: stagedURL)
            if !nativeJPEGMetadataPreserved {
                if !type.conforms(to: .jpeg) {
                    try ExifNumericPreservation.restore(sourceURL: imageURL, outputURL: stagedURL,
                        gpsChanges: scope.removesLocation ? .all : .none, nativeJPEGFieldsWillBePreserved: true)
                }
                if effectiveScope != nil {
                    try EXIFOriginalDirectoryPreservation.preserve(sourceURL: imageURL, outputURL: stagedURL,
                        gpsChanges: scope.removesLocation ? .all : ExifNumericPreservation.GPSChanges.none,
                        managedRootTags: scope.removesWrittenInformation ? [0x013b, 0x8298] : [],
                        clearingScope: scope)
                    let heifMetadata = type.conforms(to: .heic) || type.conforms(to: .heif)
                        ? try PhotoLocationMetadataRemoval.removing(scope, from:
                            CGImageSourceCopyMetadataAtIndex(source, 0, nil)) : nil
                    if let heifMetadata { removeImageIOBookkeeping(heifMetadata) }
                    try HEIFNativeEXIFPreservation.preserve(sourceURL: imageURL, outputURL: stagedURL,
                        editedMetadata: heifMetadata)
                }
            }
            if effectiveScope != nil, type.conforms(to: .jpeg),
               try PhotoLibraryImagePreservation.jpegImageData(at: imageURL)
                    != PhotoLibraryImagePreservation.jpegImageData(at: stagedURL) {
                try PhotoLibraryImagePreservation.restoreJPEGImageData(sourceURL: imageURL, metadataURL: stagedURL)
            }
            try JPEGMultiPicturePreservation.preserve(sourceURL: imageURL, outputURL: stagedURL)
            try PNGEmbeddedXMPPolicy.preserve(sourceURL: imageURL, outputURL: stagedURL,
                gpsChanges: scope.removesLocation ? .all : .none,
                managedRootTags: scope.removesWrittenInformation ? [0x013b, 0x8298] : [], clearing: true)
            try PhotoLibraryImagePreservation.verify(sourceURL: imageURL, outputURL: stagedURL)
            try PhotoLocationMetadataRemoval.verify(source: source, outputURL: stagedURL, scope: scope)
            let native = try EXIFOriginalDirectoryPreservation.managedFields(at: stagedURL)
            guard !(scope.removesLocation && native.hasLocation),
                  !(scope.removesWrittenInformation && native.hasWrittenInformation) else {
                throw PhotoLocationClearError.verificationFailed
            }
            guard try PhotoSourceFingerprint.capture(at: sourceURL) == sourceFingerprint else {
                throw PhotoFileReplacementError.sourceChanged
            }
            try Task.checkCancellation()
        }
        return (outputURL, outputFingerprint)
    }

    func process(
        urls: [URL],
        points: [LocationPoint],
        profile: MetadataProfile,
        sourceNames: [URL: String] = [:],
        outputNames: [URL: String] = [:],
        fallbackCaptureDates: [URL: Date] = [:],
        knownMediaKinds: [URL: TaggedMediaKind] = [:],
        preferFallbackCaptureDates: Set<URL> = [],
        locationOnlyMediaURLs: Set<URL> = [],
        fileReplacementURLs: Set<URL> = [],
        outputDirectory: URL? = nil,
        outputDirectoriesByURL: [URL: URL] = [:],
        exportedCopySourceURLs: Set<URL> = [],
        libraryCopySources: [URL: PhotoLibraryCopySource] = [:],
        undoBatch: PhotoEditUndoBatch? = nil,
        prepareSource: (@Sendable (URL) async throws -> Void)? = nil
    ) async -> [TaggedPhotoResult] {
        var results: [TaggedPhotoResult] = []
        results.reserveCapacity(urls.count)
        var firstUnprocessedIndex: Int?

        for (index, sourceURL) in urls.enumerated() {
            guard !Task.isCancelled else {
                firstUnprocessedIndex = index
                break
            }
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
            let sourceName = sourceNames[sourceURL] ?? sourceURL.lastPathComponent
            let outputName = outputNames[sourceURL] ?? sourceURL.lastPathComponent
            let effectiveOutputDirectory = outputDirectoriesByURL[sourceURL] ?? outputDirectory
            let outputAccessed = effectiveOutputDirectory?.startAccessingSecurityScopedResource()
                ?? false
            defer {
                if outputAccessed {
                    effectiveOutputDirectory?.stopAccessingSecurityScopedResource()
                }
            }

            do {
                try Task.checkCancellation()
                guard let mediaKind = knownMediaKinds[sourceURL]
                    ?? TaggedMediaKind.infer(from: sourceURL) else {
                    throw MetadataError.unsupportedFormat
                }
                let sourceFingerprint = fileReplacementURLs.contains(sourceURL)
                    && mediaKind != .rawPhoto && !locationOnlyMediaURLs.contains(sourceURL)
                    ? try PhotoSourceFingerprint.capture(at: sourceURL) : nil
                let sourceCaptureDate = try await readCaptureDate(
                    from: sourceURL,
                    mediaKind: mediaKind,
                    profile: profile,
                    fallbackDate: fallbackCaptureDates[sourceURL],
                    preferFallbackDate: preferFallbackCaptureDates.contains(sourceURL)
                )
                // Clock correction belongs to matching. Keep the source time
                // separately so an exported file without an embedded date does
                // not apply the same correction again when selected later.
                let captureDate = sourceCaptureDate.addingTimeInterval(
                    TimeInterval(profile.cameraClockOffsetSeconds)
                )
                try Task.checkCancellation()
                guard let point = LocationPoint.nearest(
                    to: captureDate,
                    in: points,
                    maximumInterval: profile.maxMatchInterval
                ) else {
                    results.append(TaggedPhotoResult(
                        sourceURL: sourceURL,
                        sourceName: sourceName,
                        outcome: .failure(
                            message: L10n.text("拍摄时间附近没有可用地点")
                        )
                    ))
                    continue
                }
                guard MetadataLocationWritePolicy.canWrite(point) else {
                    results.append(TaggedPhotoResult(
                        sourceURL: sourceURL,
                        sourceName: sourceName,
                        outcome: .failure(
                            message: L10n.text("地点记录包含无效的时间、坐标或精度")
                        )
                    ))
                    continue
                }
                let write: (url: URL?, embeddedGPS: Bool)
                var pairedVideoURL: URL?
                if locationOnlyMediaURLs.contains(sourceURL) {
                    write = (nil, false)
                } else {
                    do {
                        try Task.checkCancellation()
                        // Fetch deferred Photos video bytes only after a match,
                        // and only for an output that actually needs the file.
                        if libraryCopySources[sourceURL] == nil { try await prepareSource?(sourceURL) }
                        try Task.checkCancellation()
                        let taggedCopy: (url: URL, embeddedGPS: Bool)
                        var deliveredPhotoFingerprint: PhotoSourceFingerprint?
                        var deliveredVideoFingerprint: PhotoSourceFingerprint?
                        if let library = libraryCopySources[sourceURL], mediaKind != .rawPhoto {
                            let copy = try await PhotoLibraryAssetReplacement.exportCopyWithFingerprints(
                                identifier: library.identifier, expectedModificationDate: library.modificationDate,
                                point: point, profile: profile,
                                outputDirectory: effectiveOutputDirectory ?? FileManager.default.temporaryDirectory)
                            taggedCopy = (copy.photo, true)
                            pairedVideoURL = copy.pairedVideo
                            deliveredPhotoFingerprint = copy.photoFingerprint
                            deliveredVideoFingerprint = copy.pairedVideoFingerprint
                        } else {
                            let written = try await writeTaggedCopy(sourceURL: sourceURL, outputName: outputName,
                                mediaKind: mediaKind, point: point, captureDate: captureDate,
                                fileCaptureDate: sourceCaptureDate,
                                profile: profile, outputDirectory: effectiveOutputDirectory)
                            taggedCopy = (written.url, written.embeddedGPS)
                            deliveredPhotoFingerprint = written.fingerprint
                        }
                        if exportedCopySourceURLs.contains(sourceURL) {
                            undoBatch?.recordExportedFile(
                                at: taggedCopy.url,
                                accessURL: effectiveOutputDirectory,
                                trustedFingerprint: deliveredPhotoFingerprint
                            )
                            if let pairedVideoURL {
                                undoBatch?.recordExportedFile(
                                    at: pairedVideoURL,
                                    accessURL: effectiveOutputDirectory,
                                    trustedFingerprint: deliveredVideoFingerprint
                                )
                            }
                        }
                        write = (taggedCopy.url, taggedCopy.embeddedGPS)
                    } catch is CancellationError {
                        firstUnprocessedIndex = index
                        break
                    } catch {
                        results.append(TaggedPhotoResult(
                            sourceURL: sourceURL,
                            sourceName: sourceName,
                            outcome: .matchedOnly(
                                point: point,
                                captureDate: captureDate,
                                timeDifference: abs(
                                    point.timestamp.timeIntervalSince(captureDate)
                                ),
                                mediaKind: mediaKind,
                                outputMessage: L10n.format(
                                    "已匹配地点，但无法生成输出：%@",
                                    error.localizedDescription
                                )
                            )
                        ))
                        continue
                    }
                }
                results.append(TaggedPhotoResult(
                    sourceURL: sourceURL,
                    sourceName: sourceName,
                    outcome: .success(
                        outputURL: write.url,
                        point: point,
                        captureDate: captureDate,
                        timeDifference: abs(point.timestamp.timeIntervalSince(captureDate)),
                        embeddedGPS: write.embeddedGPS,
                        mediaKind: mediaKind
                    ),
                    sourceFingerprint: sourceFingerprint, pairedVideoURL: pairedVideoURL
                ))
            } catch is CancellationError {
                firstUnprocessedIndex = index
                break
            } catch {
                results.append(TaggedPhotoResult(
                    sourceURL: sourceURL,
                    sourceName: sourceName,
                    outcome: .failure(message: error.localizedDescription)
                ))
            }
        }
        // Keep every selected item represented after cancellation. Completed
        // outputs stay unchanged; only the unfinished suffix becomes retryable.
        if let firstUnprocessedIndex {
            results.append(contentsOf: urls[firstUnprocessedIndex...].map { sourceURL in
                TaggedPhotoResult(
                    sourceURL: sourceURL,
                    sourceName: sourceNames[sourceURL] ?? sourceURL.lastPathComponent,
                    outcome: .failure(message: L10n.text("已停止处理，可重试。")),
                    wasUnprocessedWhenCancelled: true
                )
            })
        }
        return results
    }

    func replaceOriginalFile(
        at sourceURL: URL, with taggedURL: URL,
        expectedFingerprint: PhotoSourceFingerprint?,
        expectedOutputFingerprint: PhotoSourceFingerprint? = nil,
        undoBatch: PhotoEditUndoBatch? = nil
    ) throws {
        guard let expectedFingerprint else {
            throw PhotoFileReplacementError.missingSourceFingerprint
        }
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        try PhotoSourceFingerprint.validateDistinctFiles(source: sourceURL, output: taggedURL)

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var replacementError: Error?

        coordinator.coordinate(
            writingItemAt: sourceURL,
            options: .forReplacing,
            error: &coordinationError
        ) { writableURL in
            do {
                try PhotoSourceFingerprint.validateDistinctFiles(source: writableURL, output: taggedURL)
                // A picker grants access to the selected file, not permission
                // to create siblings in its parent. Use the system's staging
                // directory on the destination volume for an atomic replacement.
                let stagingDirectory = try FileManager.default.url(
                    for: .itemReplacementDirectory, in: .userDomainMask,
                    appropriateFor: writableURL, create: true
                )
                defer { try? FileManager.default.removeItem(at: stagingDirectory) }
                let stagedURL = stagingDirectory.appendingPathComponent(writableURL.lastPathComponent)
                try FileManager.default.copyItem(at: taggedURL, to: stagedURL)
                try PhotoSourceFingerprint.validateDistinctFiles(source: writableURL, output: stagedURL)
                // Undo must validate the staged backup against its original
                // bytes, independently of the current edited file's version.
                if let expectedOutputFingerprint {
                    guard try PhotoSourceFingerprint.capture(at: stagedURL) == expectedOutputFingerprint else {
                        throw PhotoEditUndoBatch.UndoError.unavailable
                    }
                }
                // Do this after staging, immediately before the atomic commit,
                // while coordinated writers are excluded. A conflict preserves
                // both the user's current original and the generated output.
                guard try PhotoSourceFingerprint.capture(at: writableURL) == expectedFingerprint else {
                    throw PhotoFileReplacementError.sourceChanged
                }
                let backup = try undoBatch?.prepareFile(at: sourceURL, reading: writableURL,
                    expectedFingerprint: expectedFingerprint)
                let writtenFingerprint = try undoBatch.map { _ in
                    try PhotoSourceFingerprint.capture(at: stagedURL)
                }
                try Task.checkCancellation()
                _ = try FileManager.default.replaceItemAt(writableURL, withItemAt: stagedURL)
                // Record the committed bytes before observing cancellation again.
                if let backup, let writtenFingerprint {
                    undoBatch?.recordFile(backup, writtenFingerprint: writtenFingerprint)
                }
            } catch {
                replacementError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let replacementError { throw replacementError }
        try? FileManager.default.removeItem(at: taggedURL)
    }

    private func readCaptureDate(
        from url: URL,
        mediaKind: TaggedMediaKind,
        profile: MetadataProfile,
        fallbackDate: Date?,
        preferFallbackDate: Bool
    ) async throws -> Date {
        if preferFallbackDate, let fallbackDate {
            return fallbackDate
        }

        if mediaKind == .video {
            return try await readVideoCaptureDate(
                from: url,
                fallbackDate: fallbackDate
            )
        }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any] else {
            if let fallbackDate {
                return fallbackDate
            }
            throw MetadataError.unreadableImage
        }

        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let fallbackTimeZone = TimeZone(identifier: profile.cameraTimeZoneIdentifier) ?? .autoupdatingCurrent
        // Each EXIF date has its own offset. Use the configured camera zone
        // only when that date has no valid offset; Photos dates are already absolute.
        let candidates: [(Any?, Any?, Any?)] = [
            (exif?[kCGImagePropertyExifDateTimeOriginal], exif?[kCGImagePropertyExifOffsetTimeOriginal],
             exif?[kCGImagePropertyExifSubsecTimeOriginal]),
            (exif?[kCGImagePropertyExifDateTimeDigitized], exif?[kCGImagePropertyExifOffsetTimeDigitized],
             exif?[kCGImagePropertyExifSubsecTimeDigitized]),
            (tiff?[kCGImagePropertyTIFFDateTime], exif?[kCGImagePropertyExifOffsetTime],
             exif?[kCGImagePropertyExifSubsecTime])
        ]
        let nativeDateRead = try? EXIFOriginalDirectoryPreservation.captureDates(at: url)
        let nativeDates = nativeDateRead ?? []
        let sourceType = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
        let canBorrowImageIOSubsecond = mediaKind != .rawPhoto
            && (sourceType?.conforms(to: .jpeg) == true || PhotoLibraryImagePreservation.isHEIF(source))
        let usesImageIOPrimaryXMP = canBorrowImageIOSubsecond || mediaKind != .rawPhoto
            && (sourceType?.conforms(to: .png) == true || sourceType?.identifier == "public.avif")
        // A successfully read TIFF primary directory returns three groups even
        // if every native date is absent. Its own tag-700 XMP can then supply
        // the complete date/zone; unsupported RAW layouts remain excluded.
        let canSupplementNativeDates = nativeDateRead != nil
            && (usesImageIOPrimaryXMP || !nativeDates.isEmpty)
        func parse(_ dateString: String, offset: Any?, subsecond: Any?) -> Date? {
            let timezone = PhotoMetadataDateFormatter.exifTimeZone(offset) ?? fallbackTimeZone
            for format in ["yyyy:MM:dd HH:mm:ss.SSS", "yyyy:MM:dd HH:mm:ss",
                           "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX", "yyyy-MM-dd'T'HH:mm:ssXXXXX",
                           "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss"] {
                if let date = PhotoMetadataDateFormatter.parseCaptureDate(
                    dateString,
                    format: format,
                    timezone: timezone
                ) {
                    // A date with embedded fractions already includes its
                    // subsecond value; the separate EXIF tag must not add it twice.
                    return dateString.contains(".") ? date
                        : PhotoMetadataDateFormatter.addingSubsecond(subsecond, to: date)
                }
            }
            return nil
        }
        var imageMetadata: CGImageMetadata?
        var primaryXMPDateFields: [String: String]?
        var hasPrimaryXMPPacket = false
        var didReadImageMetadata = false
        func zonedXMPDate(for index: Int) -> Date? {
            if !didReadImageMetadata {
                if usesImageIOPrimaryXMP {
                    imageMetadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
                } else {
                    do {
                        if let packet = try EXIFOriginalDirectoryPreservation.primaryCaptureXMP(at: url) {
                            hasPrimaryXMPPacket = true
                            primaryXMPDateFields = try EXIFOriginalDirectoryPreservation.captureXMPDateFields(in: packet)
                        }
                    } catch {
                        // Do not recover an invalid/auxiliary packet through
                        // ImageIO's flattened, unpaired EXIF properties.
                        hasPrimaryXMPPacket = true
                    }
                }
                didReadImageMetadata = true
            }
            guard imageMetadata != nil || primaryXMPDateFields != nil else { return nil }
            func text(_ path: String) -> String? {
                if let primaryXMPDateFields { return primaryXMPDateFields[path] }
                guard let imageMetadata else { return nil }
                return CGImageMetadataCopyStringValueWithPath(imageMetadata, nil, path as CFString) as String?
            }
            let paths = [["exif:DateTimeOriginal", "photoshop:DateCreated"],
                         ["exif:DateTimeDigitized", "xmp:CreateDate"],
                         ["tiff:DateTime", "xmp:ModifyDate"]][index]
            let subsecondPath = ["exif:SubsecTimeOriginal", "exif:SubsecTimeDigitized",
                                 "exif:SubsecTime"][index]
            let subsecond = text(subsecondPath)
            for path in paths {
                guard let value = text(path) else { continue }
                if primaryXMPDateFields != nil, let date = parse(value, offset: nil, subsecond: subsecond) {
                    return date
                }
                for format in ["yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX", "yyyy-MM-dd'T'HH:mm:ssXXXXX"] {
                    if let date = PhotoMetadataDateFormatter.parseCaptureDate(value,
                        format: format, timezone: fallbackTimeZone) {
                        // XMP can keep the fraction in a separate EXIF tag.
                        // Use only this date field's tag, and never add it to
                        // an ISO timestamp which already includes a fraction.
                        return value.contains(".") ? date
                            : PhotoMetadataDateFormatter.addingSubsecond(subsecond, to: date)
                    }
                }
            }
            return nil
        }
        for (index, candidate) in candidates.enumerated() {
            // Every native block contributes its Original, Digitized and TIFF
            // date in that order. Check the same field in every block before
            // moving to the lower-priority date field.
            let nativeCandidates = stride(from: index, to: nativeDates.count, by: candidates.count)
                .map { nativeDates[$0] }
            let imageIODate = candidate.0 as? String
            let matchingNativeIndices = nativeCandidates.indices.filter { nativeIndex in
                let native = nativeCandidates[nativeIndex]
                return native.0 != nil && native.0 == imageIODate
                    && (candidate.1 == nil || PhotoMetadataDateFormatter.exifTimeZone(candidate.1)
                        == PhotoMetadataDateFormatter.exifTimeZone(native.1))
            }
            for (nativeIndex, native) in nativeCandidates.enumerated() {
                guard let dateString = native.0 else { continue }
                // Keep the native date, zone and subsecond together. Borrow
                // ImageIO's subsecond only for a uniquely identified native
                // block which does not have its own subsecond field.
                let borrowedSubsecond = canBorrowImageIOSubsecond
                    && matchingNativeIndices.count == 1 && matchingNativeIndices[0] == nativeIndex
                    ? candidate.2 as? String : nil
                let subsecond = native.2 ?? borrowedSubsecond
                if let date = parse(dateString, offset: native.1, subsecond: subsecond) { return date }
            }
            // ImageIO can expose an XMP date as EXIF wall time while dropping
            // its embedded offset. Use the complete, explicitly zoned XMP date
            // only when this same native date field is absent; never lend its
            // zone or fractions to a different native camera timestamp.
            if canSupplementNativeDates, nativeCandidates.allSatisfy({ $0.0 == nil }), imageIODate != nil,
               let date = zonedXMPDate(for: index) { return date }
            if hasPrimaryXMPPacket, !usesImageIOPrimaryXMP,
               nativeCandidates.allSatisfy({ $0.0 == nil }) { continue }
            // Metadata exposed only through ImageIO (for example XMP) retains
            // its own date, offset and subsecond as one independent candidate.
            if let imageIODate,
               let date = parse(imageIODate, offset: candidate.1, subsecond: candidate.2) { return date }
        }

        if let fallbackDate {
            return fallbackDate
        }

        let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        if let date = values.creationDate ?? values.contentModificationDate {
            return date
        }
        throw MetadataError.missingCaptureDate
    }

    private func readVideoCaptureDate(
        from url: URL,
        fallbackDate: Date?
    ) async throws -> Date {
        if let fallbackDate {
            return fallbackDate
        }

        let asset = AVURLAsset(url: url)
        let metadata = try await asset.load(.commonMetadata)
        let creationItems = AVMetadataItem.metadataItems(
            from: metadata,
            filteredByIdentifier: .commonIdentifierCreationDate
        )
        for item in creationItems {
            if let date = try? await item.load(.dateValue) {
                return date
            }
            if let value = try? await item.load(.stringValue),
               let date = PhotoMetadataDateFormatter.parseVideoDate(value) {
                return date
            }
        }

        // Movie-header creation dates may be absent from commonMetadata.
        // Keep explicit metadata first, then use the embedded media date
        // before a downloaded file's filesystem date. These dates are absolute.
        if let item = try? await asset.load(.creationDate) {
            if let date = try? await item.load(.dateValue) {
                return date
            }
            if let value = try? await item.load(.stringValue),
               let date = PhotoMetadataDateFormatter.parseVideoDate(value) {
                return date
            }
        }

        let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        if let date = values.creationDate ?? values.contentModificationDate {
            return date
        }
        throw MetadataError.missingCaptureDate
    }

    func writeLibraryResource(
        sourceURL: URL, originalFilename: String, point: LocationPoint,
        captureDate: Date, profile: MetadataProfile, outputDirectory: URL
    ) async throws -> URL {
        guard let kind = TaggedMediaKind.infer(from: sourceURL), kind != .rawPhoto else {
            throw MetadataError.unsupportedFormat
        }
        // Photos supplies an absolute source date, before the camera-clock
        // correction. Match-derived metadata uses the correction once, while
        // the file date stays unchanged for a later filesystem-date fallback.
        let correctedCaptureDate = captureDate.addingTimeInterval(
            TimeInterval(profile.cameraClockOffsetSeconds)
        )
        return try await writeTaggedCopy(sourceURL: sourceURL, outputName: originalFilename,
            mediaKind: kind, point: point, captureDate: correctedCaptureDate, fileCaptureDate: captureDate,
            profile: profile,
            outputDirectory: outputDirectory).url
    }

    private func writeTaggedCopy(
        sourceURL: URL,
        outputName: String,
        mediaKind: TaggedMediaKind,
        point: LocationPoint,
        captureDate: Date,
        fileCaptureDate: Date,
        profile: MetadataProfile,
        outputDirectory: URL?
    ) async throws -> (url: URL, embeddedGPS: Bool, fingerprint: PhotoSourceFingerprint) {
        if mediaKind == .video {
            return try await writeTaggedVideoCopy(
                sourceURL: sourceURL,
                outputName: outputName,
                point: point,
                captureDate: captureDate,
                fileCaptureDate: fileCaptureDate,
                profile: profile,
                outputDirectory: outputDirectory
            )
        }
        if mediaKind == .rawPhoto {
            let sidecarURL = try makeRAWSidecarURL(
                for: sourceURL,
                outputName: outputName,
                outputDirectory: outputDirectory
            )
            let sidecarFingerprint = try RAWXMPWriter.write(
                to: sidecarURL,
                point: point,
                captureDate: captureDate,
                profile: profile
            )
            return (sidecarURL, false, sidecarFingerprint)
        }

        let imageSourceURL: URL
        if ["heif", "hif"].contains(sourceURL.pathExtension.lowercased()) {
            // ImageIO selects the generic `public.heif` type from the suffix,
            // but does not expose a matching destination encoder. A temporary
            // `.heic` alias lets ImageIO use its lossless HEIC metadata updater
            // while the user-visible output keeps the original `.heif` or `.hif` name.
            imageSourceURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-\(UUID().uuidString)")
                .appendingPathExtension("heic")
            try FileManager.default.copyItem(at: sourceURL, to: imageSourceURL)
        } else {
            imageSourceURL = sourceURL
        }
        defer {
            if imageSourceURL != sourceURL {
                try? FileManager.default.removeItem(at: imageSourceURL)
            }
        }

        guard let source = CGImageSourceCreateWithURL(imageSourceURL as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source),
              let sourceType = UTType(type as String) else {
            throw MetadataError.unreadableImage
        }
        guard sourceType.conforms(to: .jpeg)
            || sourceType.conforms(to: .heic)
            || sourceType.conforms(to: .heif)
            || sourceType.conforms(to: .png)
            || sourceType.conforms(to: .tiff) else {
            throw MetadataError.unsupportedImageFormat(
                sourceType.localizedDescription ?? sourceType.identifier
            )
        }
        let sourceMetadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        try XMPPacketReadWriteSafety.validateOriginalImage(at: imageSourceURL, type: sourceType)
        if sourceType.conforms(to: .png),
           try PNGEmbeddedXMPPolicy.requiresFailClosed(
            at: imageSourceURL,
            sourceMetadata: sourceMetadata
           ) {
            // A PNG XMP packet is safe to rewrite only when ImageIO exposes an
            // equivalent semantic tree. Refuse before creating an output when
            // a compressed, malformed, duplicate, or partially hidden packet
            // cannot be merged without risking silent metadata loss.
            throw MetadataError.pngEmbeddedXMPCannotMerge
        }

        // Work from ImageIO's mutable representation of the source packet and
        // remove only GPS plus fields whose switches are enabled. ImageIO may
        // normalize equivalent TIFF/IPTC/XMP representations while copying an
        // image, so this cannot promise byte-for-byte XMP preservation; it does
        // ensure that ShutterMap does not proactively delete disabled fields.
        let preservedFields = managedMetadataFields(
            from: source,
            metadata: sourceMetadata
        )
        let metadata: CGMutableImageMetadata
        if let sourceMetadata,
           let mutableCopy = CGImageMetadataCreateMutableCopy(sourceMetadata) {
            metadata = mutableCopy
        } else {
            metadata = CGImageMetadataCreateMutable()
        }
        // A camera may use a different prefix for the extended EXIF namespace.
        let sourceTags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? []
        for tag in sourceTags where isManagedExifGPSTag(tag) {
            if let prefix = CGImageMetadataTagCopyPrefix(tag), let name = CGImageMetadataTagCopyName(tag) {
                CGImageMetadataRemoveTagWithPath(metadata, nil, "\(prefix):\(name)" as CFString)
            }
        }
        let effectiveEmail = profile.isEmailEnabled
            ? profile.email
            : preservedFields.email
        let effectiveWebsite = profile.isWebsiteEnabled
            ? profile.website
            : preservedFields.website

        set(metadata, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSLatitude,
            value: NSNumber(value: abs(point.latitude)))
        set(metadata, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSLongitude,
            value: NSNumber(value: abs(point.longitude)))
        set(metadata, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSLatitudeRef,
            value: NSString(string: point.latitude >= 0 ? "N" : "S"))
        set(metadata, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSLongitudeRef,
            value: NSString(string: point.longitude >= 0 ? "E" : "W"))
        if let altitude = point.measuredAltitude {
            set(metadata, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSAltitude,
                value: NSNumber(value: abs(altitude)))
            set(metadata, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSAltitudeRef,
                value: NSNumber(value: altitude < 0 ? 1 : 0))
        }
        if let accuracy = point.measuredHorizontalAccuracy {
            set(metadata, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSHPositioningError,
                value: NSNumber(value: max(accuracy, 0)))
        }
        set(metadata, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSMapDatum,
            value: NSString(string: "WGS-84"))

        if profile.isAuthorEnabled {
            removeMetadataTags(
                ["tiff:Artist", "dc:creator"],
                from: metadata
            )
            if !profile.author.isEmpty {
                set(metadata, dictionary: kCGImagePropertyTIFFDictionary, property: kCGImagePropertyTIFFArtist,
                    value: NSString(string: profile.author))
                setMetadataTag(
                    metadata,
                    namespace: kCGImageMetadataNamespaceDublinCore,
                    prefix: kCGImageMetadataPrefixDublinCore,
                    name: "creator",
                    type: .arrayOrdered,
                    value: NSArray(object: NSString(string: profile.author))
                )
                setMetadataTag(
                    metadata,
                    namespace: kCGImageMetadataNamespaceTIFF,
                    prefix: kCGImageMetadataPrefixTIFF,
                    name: "Artist",
                    type: .string,
                    value: NSString(string: profile.author)
                )
            }
        }
        let copyrightNotice = profile.copyrightNotice(for: captureDate)
        if profile.isCopyrightEnabled {
            removeMetadataTags(
                ["tiff:Copyright", "dc:rights"],
                from: metadata
            )
            set(metadata, dictionary: kCGImagePropertyTIFFDictionary, property: kCGImagePropertyTIFFCopyright,
                value: NSString(string: copyrightNotice))
            set(metadata, dictionary: kCGImagePropertyIPTCDictionary, property: kCGImagePropertyIPTCCopyrightNotice,
                value: NSString(string: copyrightNotice))
            setMetadataTag(
                metadata,
                namespace: kCGImageMetadataNamespaceTIFF,
                prefix: kCGImageMetadataPrefixTIFF,
                name: "Copyright",
                type: .string,
                value: NSString(string: copyrightNotice)
            )
        }

        if profile.isEmailEnabled || profile.isWebsiteEnabled {
            removeMetadataTags(
                [
                    "Iptc4xmpCore:CreatorContactInfo",
                    "Iptc4xmpCore:CiEmailWork",
                    "Iptc4xmpCore:CiUrlWork"
                ],
                from: metadata
            )
            if !preservedFields.readableContact.isEmpty {
                let readableContact = (
                    [effectiveEmail, effectiveWebsite]
                        .filter { !$0.isEmpty }
                    + preservedFields.readableContactExtras
                )
                    .joined(separator: " · ")
                removeMetadataTags(["Iptc4xmpCore:Contact"], from: metadata)
                if !readableContact.isEmpty {
                    set(
                        metadata,
                        dictionary: kCGImagePropertyIPTCDictionary,
                        property: kCGImagePropertyIPTCContact,
                        value: NSString(string: readableContact)
                    )
                }
            }
            var contactValues = preservedFields.contactStructureValues
            if profile.isEmailEnabled {
                if profile.email.isEmpty {
                    contactValues.removeValue(forKey: "CiEmailWork" as NSString)
                } else {
                    contactValues["CiEmailWork"] = NSString(string: profile.email)
                }
            }
            if profile.isWebsiteEnabled {
                if profile.website.isEmpty {
                    contactValues.removeValue(forKey: "CiUrlWork" as NSString)
                } else {
                    contactValues["CiUrlWork"] = NSString(string: profile.website)
                }
            }
            if !contactValues.isEmpty {
                setMetadataTag(
                    metadata,
                    namespace: kCGImageMetadataNamespaceIPTCCore,
                    prefix: kCGImageMetadataPrefixIPTCCore,
                    name: "CreatorContactInfo",
                    type: .structure,
                    value: contactValues as NSDictionary
                )
            }
        }
        if profile.isWebsiteEnabled {
            removeMetadataTags(["xmpRights:WebStatement"], from: metadata)
            if !effectiveWebsite.isEmpty {
                setMetadataTag(
                    metadata,
                    namespace: kCGImageMetadataNamespaceXMPRights,
                    prefix: kCGImageMetadataPrefixXMPRights,
                    name: "WebStatement",
                    type: .string,
                    value: NSString(string: effectiveWebsite)
                )
            }
        }

        removeImageIOBookkeeping(metadata)
        let outputURL = try makeOutputURL(
            for: sourceURL,
            outputName: outputName,
            fileExtension: TaggedMediaContentTypeResolver.imageFilenameExtension(
                for: sourceType,
                preferredName: outputName,
                sourceURL: sourceURL
            ),
            outputDirectory: outputDirectory
        )
        let sourceFrameCount = CGImageSourceGetCount(source)
        // ImageIO identifies HEIF stills as HEIC and refuses to create a HEIC
        // destination whose URL ends in `.heif`. Keep that encoder-compatible
        // suffix on the hidden staging file; the user-visible filename remains
        // unchanged after the verified file is exclusively installed.
        let stagingPathExtension = ["heif", "hif"].contains(outputURL.pathExtension.lowercased())
            && sourceType.conforms(to: .heic)
            ? "heic"
            : outputURL.pathExtension
        let outputFingerprint = try ImageOutputStager.writeAndInstall(
            to: outputURL,
            stagingPathExtension: stagingPathExtension,
            creationDate: fileCaptureDate
        ) { stagedURL in
            if sourceType.conforms(to: .tiff) {
                let edits = (0..<sourceFrameCount).map { index in
                    TIFFMetadataDirectoryWriter.Edit(
                        metadata: index == 0 ? metadata
                            : (CGImageSourceCopyMetadataAtIndex(source, index, nil)
                                ?? CGImageMetadataCreateMutable()),
                        point: index == 0 ? point : nil, clearScope: nil,
                        profile: index == 0 ? profile : nil,
                        copyright: index == 0 ? copyrightNotice : nil)
                }
                try TIFFMetadataDirectoryWriter.write(sourceURL: imageSourceURL, outputURL: stagedURL, edits: edits)
                return
            }
            // PNG and TIFF need both paths: a property pass reliably persists
            // GPS (and every TIFF page), while the full-metadata pass preserves
            // all ImageIO-visible XMP. Replace the complete semantic tree so
            // fields intentionally removed by an empty value cannot return.
            if sourceType.conforms(to: .png) || sourceType.conforms(to: .tiff) {
                try writePropertyThenMetadataTaggedCopy(
                    source: source,
                    sourceURL: imageSourceURL,
                    type: type,
                    outputURL: stagedURL,
                    point: point,
                    profile: profile,
                    preservedFields: preservedFields,
                    copyrightNotice: copyrightNotice,
                    metadata: metadata,
                    frameCount: sourceFrameCount,
                    intermediatePathExtension: sourceType.conforms(to: .png)
                        ? "png"
                        : "tiff"
                )
                return
            }

            let copyMetadata = try normalizedImageMetadata(metadata, preservingSource: sourceMetadata)
            if sourceType.conforms(to: .jpeg),
               try JPEGMultiPicturePreservation.writeMetadataIfMultiPicture(
                sourceURL: imageSourceURL, outputURL: stagedURL, metadata: copyMetadata,
                excludingGPS: false) { return }
            guard let destination = CGImageDestinationCreateWithURL(
                stagedURL as CFURL,
                type,
                sourceFrameCount,
                nil
            ) else {
                throw MetadataError.cannotCreateDestination
            }

            let options: [CFString: Any] = [
                kCGImageDestinationMetadata: copyMetadata,
                kCGImageDestinationMergeMetadata: false,
                kCGImageMetadataShouldExcludeGPS: false
            ]
            var copyError: Unmanaged<CFError>?
            guard CGImageDestinationCopyImageSource(
                destination,
                source,
                options as CFDictionary,
                &copyError
            ) else {
                if let error = copyError?.takeRetainedValue() {
                    throw error as Error
                }
                throw MetadataError.losslessCopyFailed
            }
        } verify: { stagedURL in
            try JPEGCopiedXMPPreservation.removeStalePackets(sourceURL: imageSourceURL, outputURL: stagedURL)
            try ExifNumericPreservation.restore(sourceURL: imageSourceURL, outputURL: stagedURL,
                gpsChanges: .matchedLocation, nativeJPEGFieldsWillBePreserved: true)
            try EXIFOriginalDirectoryPreservation.preserve(sourceURL: imageSourceURL, outputURL: stagedURL,
                gpsChanges: .matchedLocation,
                managedRootTags: Set((profile.isAuthorEnabled ? [0x013b] : [])
                    + (profile.isCopyrightEnabled ? [0x8298] : [])))
            var heifMetadata: CGImageMetadata = metadata
            if sourceType.conforms(to: .heic) || sourceType.conforms(to: .heif) {
                guard let writtenSource = CGImageSourceCreateWithURL(stagedURL as CFURL, nil) else {
                    throw MetadataError.imageOutputValidationFailed
                }
                // HEIF encodes the hemisphere in the coordinate value. Keep
                // that verified GPS representation without introducing extra
                // standalone references into the complete camera XMP tree.
                heifMetadata = try metadataByReplacingGPS(in: metadata, withGPSFrom: writtenSource)
            }
            try HEIFNativeEXIFPreservation.preserve(sourceURL: imageSourceURL, outputURL: stagedURL,
                editedMetadata: heifMetadata)
            try JPEGMultiPicturePreservation.preserve(sourceURL: imageSourceURL, outputURL: stagedURL)
            var pngRootTags = Set<Int>()
            if profile.isAuthorEnabled { pngRootTags.insert(0x013b) }
            if profile.isCopyrightEnabled { pngRootTags.insert(0x8298) }
            try PNGEmbeddedXMPPolicy.preserve(sourceURL: imageSourceURL, outputURL: stagedURL,
                gpsChanges: .matchedLocation, managedRootTags: pngRootTags)
            try verifyImageOutput(
                at: stagedURL,
                expectedFrameCount: sourceFrameCount,
                point: point,
                expectedMetadata: metadata
            )
            try PhotoLibraryImagePreservation.verify(sourceURL: imageSourceURL, outputURL: stagedURL)
        }
        return (outputURL, true, outputFingerprint)
    }

    private func writeTaggedVideoCopy(
        sourceURL: URL, outputName: String, point: LocationPoint, captureDate: Date,
        fileCaptureDate: Date,
        profile: MetadataProfile, outputDirectory: URL?
    ) async throws -> (url: URL, embeddedGPS: Bool, fingerprint: PhotoSourceFingerprint) {
        let written = try await rewriteVideoMetadataWithFingerprint(sourceURL: sourceURL, outputName: outputName,
            point: point, profile: profile, captureDate: captureDate, clearScope: nil,
            outputDirectory: outputDirectory, fileCaptureDate: fileCaptureDate)
        return (written.url, true, written.fingerprint)
    }

    func inspectVideoInformation(sourceURL: URL, scope: PhotoMetadataClearScope) async throws -> PhotoMetadataClearSummary {
        let asset = AVURLAsset(url: sourceURL)
        let metadata = try await asset.load(.metadata) + videoTrackMetadata(asset)
        let xmp = try VideoXMPBox.read(at: sourceURL).flatMap { CGImageMetadataCreateFromXMPData($0 as CFData) }
        let xmpHasWrittenInformation = try PhotoLocationMetadataRemoval.hasWrittenInformation(properties: [:], metadata: xmp)
        let nestedXMP = try ISOVideoMetadataEditor.inspectNestedXMP(at: sourceURL)
        let freeSpace = try ISOVideoMetadataEditor.inspectFreeSpaceMetadata(at: sourceURL)
        let hasTimedLocationTrack = try await hasTimedLocationMetadataTrack(asset)
        return PhotoMetadataClearSummary(scope: scope,
            hadLocation: metadata.contains { VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier) }
                || PhotoLocationMetadataRemoval.hasGPS(xmp)
                || nestedXMP.hasLocation
                || freeSpace.hasLocation
                || hasTimedLocationTrack,
            hadWrittenInformation: metadata.contains { VideoWrittenMetadata.field(for: $0.identifier) != nil }
                || xmpHasWrittenInformation
                || nestedXMP.hasWrittenInformation
                || freeSpace.hasWrittenInformation)
    }

    private static let timedLocationTelemetrySubtypes: Set<FourCharCode> = Set(
        ["gpmd", "camm", "rtmd", "djmd", "gpx ", "nmea"].map { code in
            code.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
        }
    )

    private static let timedLocationIdentifierTokens: Set<String> = [
        "location", "gps", "nmea", "gpmd", "camm", "rtmd", "djmd", "gpx",
        "iso6709", "geolocation", "coordinates", "coordinate", "latitude", "longitude"
    ]

    private static let timedLocationCompoundSubstrings: [String] = [
        "latitude", "longitude", "iso6709", "geolocation", "geocoord", "geopoint"
    ]

    static func isTimedLocationMetadataIdentifier(_ raw: String) -> Bool {
        if VideoMetadataRetentionPolicy.isLocationIdentifier(AVMetadataIdentifier(rawValue: raw)) {
            return true
        }
        return metadataIdentifierTokens(raw).contains { token in
            timedLocationIdentifierTokens.contains(token)
                || token.hasPrefix("gps")
                || timedLocationCompoundSubstrings.contains(where: { token.contains($0) })
        }
    }

    private static func metadataIdentifierTokens(_ raw: String) -> [String] {
        let scalars = Array(raw.unicodeScalars)
        var tokens: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty {
                tokens.append(current.lowercased())
                current.removeAll(keepingCapacity: true)
            }
        }
        for index in scalars.indices {
            let scalar = scalars[index]
            guard CharacterSet.alphanumerics.contains(scalar) else {
                flush()
                continue
            }
            if !current.isEmpty {
                let prev = scalars[index - 1]
                let isUpper = CharacterSet.uppercaseLetters.contains(scalar)
                let prevIsLower = CharacterSet.lowercaseLetters.contains(prev)
                let prevIsUpper = CharacterSet.uppercaseLetters.contains(prev)
                let nextIsLower = (index + 1 < scalars.count)
                    && CharacterSet.lowercaseLetters.contains(scalars[index + 1])
                if (prevIsLower && isUpper) || (prevIsUpper && isUpper && nextIsLower) {
                    flush()
                }
            }
            current.unicodeScalars.append(scalar)
        }
        flush()
        return tokens
    }

    private static func isLocationMetadataDataType(_ rawDataType: String) -> Bool {
        let iso6709 = kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709 as String
        if rawDataType == iso6709 { return true }
        return CMMetadataDataTypeRegistryDataTypeConformsToDataType(
            rawDataType as CFString,
            conformsTo: kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709
        )
    }

    private static func formatDescriptionHasLocationDataType(_ description: CMFormatDescription) -> Bool {
        guard let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any],
              let keyTable = extensions[kCMFormatDescriptionExtensionKey_MetadataKeyTable as String] as? [AnyHashable: Any] else {
            return false
        }
        for entry in keyTable.values {
            guard let dict = entry as? [String: Any] else { continue }
            if let data = dict[kCMMetadataFormatDescriptionKey_DataType as String] as? Data,
               let dataType = String(data: data, encoding: .utf8),
               isLocationMetadataDataType(dataType) {
                return true
            }
            if let conforming = dict[kCMMetadataFormatDescriptionKey_ConformingDataTypes as String] as? [[String: Any]] {
                for item in conforming {
                    if let data = item[kCMMetadataFormatDescriptionKey_DataType as String] as? Data,
                       let dataType = String(data: data, encoding: .utf8),
                       isLocationMetadataDataType(dataType) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func hasTimedLocationMetadataTrack(_ asset: AVAsset) async throws -> Bool {
        for track in try await asset.load(.tracks) where track.mediaType == .metadata {
            let descriptions = try await track.load(.formatDescriptions)
            for description in descriptions {
                if Self.timedLocationTelemetrySubtypes.contains(CMFormatDescriptionGetMediaSubType(description)) {
                    return true
                }
                if Self.formatDescriptionHasLocationDataType(description) {
                    return true
                }
                if let identifiers = CMMetadataFormatDescriptionGetIdentifiers(description) as? [String] {
                    for raw in identifiers where Self.isTimedLocationMetadataIdentifier(raw) {
                        return true
                    }
                }
            }
        }
        return false
    }

    func clearVideoInformation(sourceURL: URL, outputName: String? = nil, scope: PhotoMetadataClearScope,
                               outputDirectory: URL) async throws -> (URL, PhotoMetadataClearSummary) {
        let (url, summary, _) = try await clearVideoInformationWithFingerprint(
            sourceURL: sourceURL, outputName: outputName ?? sourceURL.lastPathComponent,
            scope: scope, outputDirectory: outputDirectory)
        return (url, summary)
    }

    private func clearVideoInformationWithFingerprint(
        sourceURL: URL, outputName: String, scope: PhotoMetadataClearScope, outputDirectory: URL
    ) async throws -> (URL, PhotoMetadataClearSummary, PhotoSourceFingerprint) {
        let summary = try await inspectVideoInformation(sourceURL: sourceURL, scope: scope)
        let fileDates = try sourceURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let fileCaptureDate = fileDates.creationDate ?? fileDates.contentModificationDate
        let written = try await rewriteVideoMetadataWithFingerprint(
            sourceURL: sourceURL, outputName: outputName,
            point: nil, profile: nil, captureDate: fileCaptureDate ?? Date(), clearScope: scope,
            outputDirectory: outputDirectory, fileCaptureDate: fileCaptureDate)
        return (written.url, summary, written.fingerprint)
    }

    func writeClearedVideo(sourceURL: URL, outputName: String? = nil, scope: PhotoMetadataClearScope, outputDirectory: URL) async throws -> URL {
        let fileDates = try sourceURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let fileCaptureDate = fileDates.creationDate ?? fileDates.contentModificationDate
        return try await rewriteVideoMetadataWithFingerprint(sourceURL: sourceURL, outputName: outputName ?? sourceURL.lastPathComponent,
            point: nil, profile: nil, captureDate: fileCaptureDate ?? Date(), clearScope: scope,
            outputDirectory: outputDirectory, fileCaptureDate: fileCaptureDate).url
    }

    private func rewriteVideoMetadataWithFingerprint(sourceURL: URL, outputName: String,
        point: LocationPoint?, profile: MetadataProfile?, captureDate: Date,
        clearScope: PhotoMetadataClearScope?, outputDirectory: URL?, fileCaptureDate: Date? = nil
    ) async throws -> (url: URL, fingerprint: PhotoSourceFingerprint) {
        try Task.checkCancellation()
        let sourceAsset = AVURLAsset(url: sourceURL)
        if clearScope?.removesLocation == true,
           try await hasTimedLocationMetadataTrack(sourceAsset) {
            throw MetadataError.videoTimedLocationTrackUnsupported
        }
        let fileType = try videoFileType(for: sourceURL)
        let outputURL = try makeOutputURL(for: sourceURL, outputName: outputName,
            fileExtension: videoFilenameExtension(for: fileType, preferredName: outputName),
            outputDirectory: outputDirectory,
            suffixLabel: clearScope?.outputFilenameSuffix)
        let fields = profile.map { VideoWrittenMetadata.values(profile: $0, captureDate: captureDate) } ?? [:]
        let sourceMetadata = try await sourceAsset.load(.metadata)
        let sourceTrackMetadata = try await videoTrackMetadata(sourceAsset)
        // Strictly validate nested moov/udta/XMP_ during clear operations; on
        // ordinary location tagging, tolerate unrelated malformed camera XMP
        // while failing closed if a GPS-bearing nested XMP packet cannot be
        // scrubbed without risking non-GPS metadata loss.
        let sourceNestedXMP: ISOVideoMetadataEditor.NestedXMPInspection?
        if let clearScope {
            sourceNestedXMP = try ISOVideoMetadataEditor.inspectNestedXMP(at: sourceURL, clearScope: clearScope)
        } else if point != nil {
            do {
                sourceNestedXMP = try ISOVideoMetadataEditor.inspectNestedXMP(
                    at: sourceURL,
                    clearScope: .location,
                    tolerateMalformedNonGPS: true
                )
            } catch ISOVideoMetadataEditor.Failure.invalidContainer {
                sourceNestedXMP = nil
            }
        } else {
            sourceNestedXMP = nil
        }
        let rewritesNestedXMP = clearScope != nil || (point != nil && sourceNestedXMP?.hasLocation == true)
        func isNestedXMPMetadataItem(_ item: AVMetadataItem) async -> Bool {
            guard let raw = item.identifier?.rawValue else { return false }
            if raw == "udta/XMP_" || raw == "uiso/XMP_" { return true }
            if raw == "udta/uuid" || raw == "uiso/uuid",
               let data = try? await item.load(.dataValue),
               (data.starts(with: ISOVideoMetadataEditor.adobeXMPUUID)
                || sourceNestedXMP?.nestedUUIDPackets.contains(data) == true) {
                return true
            }
            return false
        }
        var retainedTrackMetadata: [AVMetadataItem] = []
        for item in sourceTrackMetadata {
            if rewritesNestedXMP, await isNestedXMPMetadataItem(item) { continue }
            if VideoMetadataRetentionPolicy.isLocationIdentifier(item.identifier),
               point != nil || clearScope?.removesLocation == true { continue }
            if let field = VideoWrittenMetadata.field(for: item.identifier),
               fields[field] != nil || clearScope?.removesWrittenInformation == true { continue }
            retainedTrackMetadata.append(item)
        }
        var retained: [AVMetadataItem] = []
        for item in sourceMetadata {
            _ = try? await item.load(.stringValue)
            if rewritesNestedXMP, await isNestedXMPMetadataItem(item) { continue }
            if VideoMetadataRetentionPolicy.isLocationIdentifier(item.identifier),
               point != nil || clearScope?.removesLocation == true { continue }
            if let field = VideoWrittenMetadata.field(for: item.identifier),
               fields[field] != nil || clearScope?.removesWrittenInformation == true { continue }
            retained.append(item)
        }
        let isISO = fileType != .mov
        // AVFoundation does not expose Adobe's XMP UUID as AVMetadataItems,
        // and a passthrough MOV export discards it. Preserve existing MOV XMP
        // with the same scoped edits as ISO files, without adding a new packet
        // to MOV files that did not contain one.
        let writesXMP = try isISO || VideoXMPBox.read(at: sourceURL) != nil
        let xmpPacket = writesXMP ? try videoXMPPacket(sourceURL: sourceURL, point: point,
            profile: profile, captureDate: captureDate, clearScope: clearScope) : nil
        var metadata = retained + fields.filter {
            !$0.value.isEmpty && (!isISO || ($0.key != .email && $0.key != .website))
        }.map {
            VideoWrittenMetadata.item(field: $0.key, value: $0.value, fileType: fileType)
        }
        if let point {
            metadata.append(videoLocationMetadataItem(identifier: fileType == .mov
                ? .quickTimeMetadataLocationISO6709 : .quickTimeUserDataLocationISO6709, point: point))
        }
        let finalMetadata = metadata
        let outputFingerprint = try await VideoOutputStager.writeAndInstall(to: outputURL,
            stagingPathExtension: outputURL.pathExtension, creationDate: fileCaptureDate ?? captureDate) { stagedURL in
            let isFragmented = try ISOVideoMetadataEditor.needsPassthrough(at: sourceURL)
            if isISO {
                if isFragmented {
                    // A fragment initialization header must precede its moof
                    // boxes. Normalize that layout only when necessary, then
                    // restore the original movie metadata before editing it.
                    guard let exporter = AVAssetExportSession(asset: sourceAsset, presetName: AVAssetExportPresetPassthrough)
                    else { throw MetadataError.videoPassthroughUnavailable }
                    exporter.metadata = sourceMetadata
                    try await exporter.export(to: stagedURL, as: fileType)
                    try ISOVideoMetadataEditor.preserveMovieCreationDate(from: sourceURL, at: stagedURL)
                } else {
                    try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
                }
                try ISOVideoMetadataEditor.rewrite(at: stagedURL, point: point, values: fields,
                    clearScope: clearScope, restoringMetadataFrom: isFragmented ? sourceURL : nil)
            } else if let clearScope, point == nil, fields.isEmpty,
                      (finalMetadata.isEmpty || sourceNestedXMP?.hasNestedXMP == true) {
                // An empty AVAssetExportSession.metadata array inherits the
                // original MOV metadata, and passthrough export can discard
                // non-target nested XMP_ entries. For fragmented MOVs, normalize
                // layout via passthrough first so moov never moves after moof,
                // then restore movie metadata from source and scrub in place.
                if isFragmented {
                    guard let exporter = AVAssetExportSession(asset: sourceAsset, presetName: AVAssetExportPresetPassthrough)
                    else { throw MetadataError.videoPassthroughUnavailable }
                    exporter.metadata = sourceMetadata
                    try Task.checkCancellation()
                    try await exporter.export(to: stagedURL, as: fileType)
                    try ISOVideoMetadataEditor.preserveMovieCreationDate(from: sourceURL, at: stagedURL)
                    try ISOVideoMetadataEditor.rewrite(at: stagedURL, point: nil,
                        values: [:], clearScope: clearScope, restoringMetadataFrom: sourceURL)
                } else {
                    try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
                    try ISOVideoMetadataEditor.rewrite(at: stagedURL, point: nil,
                        values: [:], clearScope: clearScope)
                }
            } else {
                guard let exporter = AVAssetExportSession(asset: sourceAsset, presetName: AVAssetExportPresetPassthrough)
                else { throw MetadataError.videoPassthroughUnavailable }
                exporter.metadata = finalMetadata
                try Task.checkCancellation()
                try await exporter.export(to: stagedURL, as: fileType)
                try ISOVideoMetadataEditor.preserveMovieCreationDate(from: sourceURL, at: stagedURL)
                if retainedTrackMetadata.count != sourceTrackMetadata.count {
                    // Passthrough exports replace movie metadata but inherit
                    // track tags. Remove only the old targeted track values;
                    // the new movie values and unrelated track tags stay intact.
                    try ISOVideoMetadataEditor.rewrite(at: stagedURL, point: point, values: fields,
                        clearScope: clearScope, trackMetadataOnly: true)
                }
                if let clearScope {
                    let hasNestedXMPToRewrite: Bool
                    if sourceNestedXMP?.hasNestedXMP == true {
                        hasNestedXMPToRewrite = true
                    } else {
                        hasNestedXMPToRewrite = try ISOVideoMetadataEditor.inspectNestedXMP(at: stagedURL).hasNestedXMP
                    }
                    if hasNestedXMPToRewrite {
                        try ISOVideoMetadataEditor.rewriteNestedXMPOnly(
                            at: stagedURL,
                            clearScope: clearScope,
                            restoringMovieNestedXMPFrom: sourceNestedXMP?.hasNestedXMP == true ? sourceURL : nil
                        )
                    }
                } else if point != nil, sourceNestedXMP?.hasLocation == true {
                    // Passthrough export strips movie-level udta/XMP_ omitted from
                    // finalMetadata. Reinstall scrubbed movie-level nested XMP from
                    // source and scrub any remaining track-level nested XMP in place
                    // so non-GPS tags survive while stale GPS is never left behind.
                    try ISOVideoMetadataEditor.rewriteNestedXMPOnly(
                        at: stagedURL,
                        clearScope: .location,
                        restoringMovieNestedXMPFrom: sourceURL,
                        scrubStaleLocationOnly: true
                    )
                }
            }
            if writesXMP { try VideoXMPBox.install(xmpPacket, at: stagedURL) }
        } verify: { stagedURL in
            if writesXMP, try VideoXMPBox.read(at: stagedURL) != xmpPacket { throw VideoXMPBox.Error.invalid }
            if let clearScope {
                let outputNestedXMP = try ISOVideoMetadataEditor.inspectNestedXMP(at: stagedURL)
                if clearScope.removesLocation, outputNestedXMP.hasLocation {
                    throw MetadataError.videoGPSVerificationFailed
                }
                if clearScope.removesWrittenInformation, outputNestedXMP.hasWrittenInformation {
                    throw MetadataError.videoMediaVerificationFailed
                }
                if let sourceNestedXMP,
                   outputNestedXMP.packetCanonicalDigests != sourceNestedXMP.survivingScrubbedDigests {
                    throw MetadataError.videoMediaVerificationFailed
                }
                let outputFreeSpace = try ISOVideoMetadataEditor.inspectFreeSpaceMetadata(at: stagedURL)
                if clearScope.removesLocation, outputFreeSpace.hasLocation {
                    throw MetadataError.videoGPSVerificationFailed
                }
                if clearScope.removesWrittenInformation, outputFreeSpace.hasWrittenInformation {
                    throw MetadataError.videoMediaVerificationFailed
                }
            } else if point != nil, let sourceNestedXMP, sourceNestedXMP.hasLocation {
                let outputNestedXMP = try ISOVideoMetadataEditor.inspectNestedXMP(
                    at: stagedURL,
                    tolerateMalformedNonGPS: true
                )
                if outputNestedXMP.hasLocation {
                    throw MetadataError.videoGPSVerificationFailed
                }
                if outputNestedXMP.packetCanonicalDigests != sourceNestedXMP.survivingScrubbedDigests {
                    throw MetadataError.videoMediaVerificationFailed
                }
            }
            if let point {
                try await verifyPassthroughVideo(sourceAsset: sourceAsset, outputURL: stagedURL, expectedPoint: point)
            }
            try await verifyEncodedVideoContent(source: sourceAsset, output: AVURLAsset(url: stagedURL))
            let outputAsset = AVURLAsset(url: stagedURL)
            if clearScope?.removesLocation == true,
               try await hasTimedLocationMetadataTrack(outputAsset) {
                throw MetadataError.videoTimedLocationTrackUnsupported
            }
            let actual = try await outputAsset.load(.metadata) + videoTrackMetadata(outputAsset)
            for field in VideoWrittenMetadata.Field.allCases {
                let expectedValues = try await videoFieldValues(finalMetadata + retainedTrackMetadata, field: field)
                let actualValues = try await videoFieldValues(actual, field: field)
                guard expectedValues == actualValues else {
                            throw MetadataError.videoMediaVerificationFailed
                }
            }
            if clearScope?.removesLocation == true,
               actual.contains(where: { VideoMetadataRetentionPolicy.isLocationIdentifier($0.identifier) }) {
                throw MetadataError.videoGPSVerificationFailed
            }
            // Live Photo pairing and all other non-location metadata must survive.
            for item in retained + retainedTrackMetadata {
                guard let id = item.identifier,
                      !VideoMetadataRetentionPolicy.isLocationIdentifier(id),
                      let value = try? await item.load(.value) as? NSObject else { continue }
                var found = false
                for candidate in actual where candidate.identifier == id {
                    if let actualValue = try await candidate.load(.value) as? NSObject,
                       actualValue == value { found = true; break }
                }
                guard found else {
                            throw MetadataError.videoMediaVerificationFailed
                }
            }
        }
        return (outputURL, outputFingerprint)
    }

    private func videoXMPPacket(sourceURL: URL, point: LocationPoint?, profile: MetadataProfile?,
                                captureDate: Date, clearScope: PhotoMetadataClearScope?) throws -> Data? {
        let existingPacket = try VideoXMPBox.read(at: sourceURL)
        if let existingPacket {
            do {
                try XMPPacketReadWriteSafety.validate(existingPacket)
            } catch {
                throw VideoXMPBox.Error.invalid
            }
        }
        let original = existingPacket.flatMap { CGImageMetadataCreateFromXMPData($0 as CFData) }
        let result: CGMutableImageMetadata
        if let clearScope {
            result = try PhotoLocationMetadataRemoval.removing(clearScope, from: original)
        } else {
            if let original {
                guard let copy = CGImageMetadataCreateMutableCopy(original) else {
                    throw VideoXMPBox.Error.invalid
                }
                result = copy
            } else {
                result = CGImageMetadataCreateMutable()
            }
            if point != nil {
                let existingTags = CGImageMetadataCopyTags(result) as? [CGImageMetadataTag] ?? []
                for tag in existingTags where isManagedExifGPSTag(tag) {
                    if let prefix = CGImageMetadataTagCopyPrefix(tag),
                       let name = CGImageMetadataTagCopyName(tag) {
                        CGImageMetadataRemoveTagWithPath(result, nil, "\(prefix):\(name)" as CFString)
                    }
                }
            }
        }
        // Keep unknown namespaces, non-managed GPS fields on normal geotagging,
        // and disabled values. Only this app's four writable fields plus managed
        // GPS (or explicit clearScope targets) may change.
        if let profile {
            for (enabled, dictionary, property, value) in [
                (profile.isAuthorEnabled, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist, profile.author),
                (profile.isCopyrightEnabled, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFCopyright,
                    profile.copyrightNotice(for: captureDate))
            ] where enabled {
                let path = property == kCGImagePropertyTIFFArtist ? "dc:creator" : "dc:rights"
                CGImageMetadataRemoveTagWithPath(result, nil, path as CFString)
                if !value.isEmpty { set(result, dictionary: dictionary, property: property, value: value as CFString) }
            }
            let path = "Iptc4xmpCore:CreatorContactInfo" as CFString
            var contact = CGImageMetadataCopyTagWithPath(result, nil, path)
                .flatMap { CGImageMetadataTagCopyValue($0) as? [String: Any] } ?? [:]
            for (enabled, name, value) in [(profile.isEmailEnabled, "CiEmailWork", profile.email),
                                          (profile.isWebsiteEnabled, "CiUrlWork", profile.website)] where enabled {
                contact.removeValue(forKey: name); contact.removeValue(forKey: "Iptc4xmpCore:" + name)
                if !value.isEmpty { contact[name] = value }
            }
            CGImageMetadataRemoveTagWithPath(result, nil, path)
            if !contact.isEmpty {
                CGImageMetadataRegisterNamespaceForPrefix(result, kCGImageMetadataNamespaceIPTCCore,
                    kCGImageMetadataPrefixIPTCCore, nil)
                setMetadataTag(result, namespace: kCGImageMetadataNamespaceIPTCCore,
                    prefix: kCGImageMetadataPrefixIPTCCore, name: "CreatorContactInfo",
                    type: .structure, value: contact as CFDictionary)
            }
            if profile.isWebsiteEnabled {
                CGImageMetadataRemoveTagWithPath(result, nil, "xmpRights:WebStatement" as CFString)
                if !profile.website.isEmpty {
                    setMetadataTag(result, namespace: kCGImageMetadataNamespaceXMPRights,
                        prefix: kCGImageMetadataPrefixXMPRights, name: "WebStatement", type: .string,
                        value: profile.website as CFString)
                }
            }
        }
        if let point {
            for (property, value): (CFString, CFTypeRef) in [
                (kCGImagePropertyGPSLatitude, NSNumber(value: abs(point.latitude))),
                (kCGImagePropertyGPSLatitudeRef, (point.latitude < 0 ? "S" : "N") as CFString),
                (kCGImagePropertyGPSLongitude, NSNumber(value: abs(point.longitude))),
                (kCGImagePropertyGPSLongitudeRef, (point.longitude < 0 ? "W" : "E") as CFString),
                (kCGImagePropertyGPSMapDatum, "WGS-84" as CFString)
            ] { set(result, dictionary: kCGImagePropertyGPSDictionary, property: property, value: value) }
            if let altitude = point.measuredAltitude {
                set(result, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSAltitude,
                    value: NSNumber(value: abs(altitude)))
                set(result, dictionary: kCGImagePropertyGPSDictionary, property: kCGImagePropertyGPSAltitudeRef,
                    value: NSNumber(value: altitude < 0 ? 1 : 0))
            }
        }
        removeImageIOBookkeeping(result)
        if (CGImageMetadataCopyTags(result) as? [CGImageMetadataTag])?.isEmpty != false { return nil }
        guard let packet = CGImageMetadataCreateXMPData(result, nil) as Data?,
              let readback = CGImageMetadataCreateFromXMPData(packet as CFData) else {
            throw VideoXMPBox.Error.invalid
        }
        if let profile {
            for (enabled, path, expected) in [
                (profile.isAuthorEnabled, "dc:creator[0]", profile.author),
                (profile.isCopyrightEnabled, "dc:rights[x-default]", profile.copyrightNotice(for: captureDate)),
                (profile.isEmailEnabled, "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork", profile.email),
                (profile.isWebsiteEnabled, "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork", profile.website)
            ] where enabled {
                let actual = CGImageMetadataCopyStringValueWithPath(readback, nil, path as CFString) as String? ?? ""
                guard actual == expected else {
                    throw VideoXMPBox.Error.invalid
                }
            }
        }
        return packet
    }

    private func videoFieldValues(_ items: [AVMetadataItem], field: VideoWrittenMetadata.Field) async throws -> [String] {
        var values: [String] = []
        for item in items where VideoWrittenMetadata.field(for: item.identifier) == field {
            if let value = try await item.load(.stringValue) { values.append(value) }
        }
        return values.sorted()
    }

    private func videoTrackMetadata(_ asset: AVAsset) async throws -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        for track in try await asset.load(.tracks) {
            for format in try await track.load(.availableMetadataFormats) {
                items.append(contentsOf: try await track.loadMetadata(for: format))
            }
        }
        return items
    }

    private func verifyEncodedVideoContent(source: AVAsset, output: AVAsset) async throws {
        let sourceDuration = try await source.load(.duration)
        let outputDuration = try await output.load(.duration)
        guard abs(CMTimeGetSeconds(sourceDuration) - CMTimeGetSeconds(outputDuration)) < 0.001 else {
            throw MetadataError.videoMediaVerificationFailed
        }
        let before = try await encodedTrackSignatures(source)
        let after = try await encodedTrackSignatures(output)
        guard before == after else {
            throw MetadataError.videoMediaVerificationFailed
        }
    }

    private func encodedTrackSignatures(_ asset: AVAsset) async throws -> [String] {
        var signatures: [String] = []
        for track in try await asset.load(.tracks) {
            try Task.checkCancellation()
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw MetadataError.videoMediaVerificationFailed }
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? MetadataError.videoMediaVerificationFailed }
            var hash = SHA256()
            var sampleCount = 0
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let buffer = CMSampleBufferGetDataBuffer(sample) else {
                    if CMSampleBufferGetNumSamples(sample) == 0 { continue }
                    throw MetadataError.videoMediaVerificationFailed
                }
                var bytes = Data(count: CMBlockBufferGetDataLength(buffer))
                let status = bytes.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { throw MetadataError.videoMediaVerificationFailed }
                hash.update(data: bytes)
                sampleCount += CMSampleBufferGetNumSamples(sample)
            }
            guard reader.status == .completed else { throw reader.error ?? MetadataError.videoMediaVerificationFailed }
            let formats = try await track.load(.formatDescriptions).map(CMFormatDescriptionGetMediaSubType)
            let transform = try await track.load(.preferredTransform)
            let size = try await track.load(.naturalSize)
            signatures.append("\(track.mediaType.rawValue)|\(formats)|\(transform)|\(size)|\(sampleCount)|\(Data(hash.finalize()).base64EncodedString())")
        }
        return signatures.sorted()
    }

    private func videoLocationMetadataItem(
        identifier: AVMetadataIdentifier,
        point: LocationPoint
    ) -> AVMutableMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = MetadataLocationWritePolicy.iso6709Location(point) as NSString
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        return item
    }

    private func videoFileType(for url: URL) throws -> AVFileType {
        if let detectedType = try detectedISOBaseMediaFileType(at: url) {
            return detectedType
        }
        guard let extensionType = videoFileType(
            forFilenameExtension: url.pathExtension
        ) else {
            throw MetadataError.videoContainerUnsupported
        }
        return extensionType
    }

    private func videoFilenameExtension(
        for fileType: AVFileType,
        preferredName: String
    ) -> String {
        let preferredExtension = URL(fileURLWithPath: preferredName).pathExtension
        let preferredType = videoFileType(
            forFilenameExtension: preferredExtension
        )
        if preferredType == fileType
            || ([.mp4, .m4v].contains(fileType)
                && preferredType.map { [.mp4, .m4v].contains($0) } == true) {
            return preferredExtension
        }
        switch fileType {
        case .mov: return "mov"
        case .mp4: return "mp4"
        case .m4v: return "m4v"
        default:
            return UTType(fileType.rawValue)?.preferredFilenameExtension ?? "mov"
        }
    }

    private func videoFileType(
        forFilenameExtension filenameExtension: String
    ) -> AVFileType? {
        switch filenameExtension.lowercased() {
        case "mov": return .mov
        case "mp4": return .mp4
        case "m4v": return .m4v
        default: return nil
        }
    }

    private func detectedISOBaseMediaFileType(at url: URL) throws -> AVFileType? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 4_096), header.count >= 12 else {
            return nil
        }

        let bytes = [UInt8](header)
        let ftyp: [UInt8] = [0x66, 0x74, 0x79, 0x70]
        guard let markerIndex = bytes.indices.first(where: { index in
            index + ftyp.count <= bytes.count
                && Array(bytes[index..<(index + ftyp.count)]) == ftyp
        }), markerIndex >= 4, markerIndex + 8 <= bytes.count else {
            return nil
        }

        let boxStart = markerIndex - 4
        let declaredSize = bytes[boxStart..<(boxStart + 4)].reduce(UInt32(0)) {
            ($0 << 8) | UInt32($1)
        }
        let boxEnd = min(
            bytes.count,
            declaredSize >= 16 ? boxStart + Int(declaredSize) : bytes.count
        )
        guard markerIndex + 8 <= boxEnd else { return nil }

        var brands: [String] = []
        let majorBrandRange = (markerIndex + 4)..<(markerIndex + 8)
        brands.append(String(decoding: bytes[majorBrandRange], as: UTF8.self))
        var brandStart = markerIndex + 12
        while brandStart + 4 <= boxEnd {
            brands.append(String(
                decoding: bytes[brandStart..<(brandStart + 4)],
                as: UTF8.self
            ))
            brandStart += 4
        }

        if brands.contains("qt  ") { return .mov }
        if brands.contains(where: { $0.uppercased().hasPrefix("M4V") }) {
            return .m4v
        }
        return .mp4
    }

    private func verifyPassthroughVideo(
        sourceAsset: AVURLAsset,
        outputURL: URL,
        expectedPoint: LocationPoint
    ) async throws {
        let outputAsset = AVURLAsset(url: outputURL)
        var outputMetadata = try await outputAsset.load(.metadata)
        // Container-specific QuickTime/ISO metadata is not guaranteed to be
        // included in AVAsset's top-level metadata array. Inspect every
        // advertised format before deciding that the written location is
        // missing, particularly for MP4 and M4V user-data atoms.
        let metadataFormats = try await outputAsset.load(.availableMetadataFormats)
        for format in metadataFormats {
            outputMetadata.append(contentsOf: try await outputAsset.loadMetadata(for: format))
        }
        outputMetadata.append(contentsOf: try await videoTrackMetadata(outputAsset))
        var foundLocation = false
        for item in outputMetadata where VideoMetadataRetentionPolicy.isLocationIdentifier(item.identifier) {
            guard let value = try? await item.load(.stringValue),
                  let coordinate = coordinate(fromISO6709: value),
            // ISO base-media writers commonly normalize ISO 6709 values to
            // four decimal places (roughly 11 m at the equator).
                  abs(coordinate.latitude - expectedPoint.latitude) < 0.000_1,
                  abs(coordinate.longitude - expectedPoint.longitude) < 0.000_1 else {
                // A new global coordinate cannot hide an old or unreadable
                // track coordinate in an otherwise successful export.
                throw MetadataError.videoGPSVerificationFailed
            }
            if let expectedAltitude = expectedPoint.measuredAltitude {
                guard let actualAltitude = coordinate.altitude,
                      abs(actualAltitude - expectedAltitude) < 1.0 else {
                    throw MetadataError.videoGPSVerificationFailed
                }
            } else {
                guard coordinate.isTwoDimensional else {
                    throw MetadataError.videoGPSVerificationFailed
                }
            }
            foundLocation = true
        }
        guard foundLocation else { throw MetadataError.videoGPSVerificationFailed }

        let sourceDuration = try await sourceAsset.load(.duration)
        let outputDuration = try await outputAsset.load(.duration)
        guard abs(CMTimeGetSeconds(sourceDuration) - CMTimeGetSeconds(outputDuration)) < 0.001 else {
            throw MetadataError.videoMediaVerificationFailed
        }

        let sourceSignatures = try await mediaTrackSignatures(sourceAsset)
        let outputSignatures = try await mediaTrackSignatures(outputAsset)
        guard sourceSignatures == outputSignatures else {
            throw MetadataError.videoMediaVerificationFailed
        }
    }

    private func coordinate(fromISO6709 value: String) -> (latitude: Double, longitude: Double, altitude: Double?, isTwoDimensional: Bool)? {
        guard let match = PhotoMetadataISOFitRegex.expression.firstMatch(
                in: value,
                range: NSRange(value.startIndex..., in: value)
              ),
              let latitudeRange = Range(match.range(at: 1), in: value),
              let longitudeRange = Range(match.range(at: 2), in: value),
              let latitude = Double(value[latitudeRange]),
              let longitude = Double(value[longitudeRange]) else { return nil }
        let altitude: Double?
        if match.range(at: 3).location != NSNotFound,
           let altitudeRange = Range(match.range(at: 3), in: value) {
            altitude = Double(value[altitudeRange])
        } else {
            altitude = nil
        }
        return (latitude, longitude, altitude, altitude == nil && value[longitudeRange.upperBound...] == "/")
    }

    private enum PhotoMetadataISOFitRegex {
        static let expression: NSRegularExpression = {
            let pattern = #"^([+-]\d{2}(?:\.\d+)?)([+-]\d{3}(?:\.\d+)?)([+-]\d+(?:\.\d+)?)?(?:CRS[^/]+)?/$"#
            return try! NSRegularExpression(pattern: pattern)
        }()
    }

    private struct MediaTrackSignature: Equatable {
        let mediaType: String
        let formatSubtypes: [FourCharCode]
    }

    private func mediaTrackSignatures(_ asset: AVAsset) async throws -> [MediaTrackSignature] {
        let tracks = try await asset.load(.tracks)
        var signatures: [MediaTrackSignature] = []
        signatures.reserveCapacity(tracks.count)
        for track in tracks where track.mediaType == .video || track.mediaType == .audio {
            let descriptions = try await track.load(.formatDescriptions)
            // A passthrough MOV export can normalize a few container bytes,
            // so AVAsset's totalSampleDataLength is not byte-identical even
            // though the encoded sample subtype and duration are unchanged.
            // The passthrough preset plus these checks ensure no transcode.
            signatures.append(MediaTrackSignature(
                mediaType: track.mediaType.rawValue,
                formatSubtypes: descriptions.map(CMFormatDescriptionGetMediaSubType)
            ))
        }
        return signatures.sorted {
            if $0.mediaType != $1.mediaType { return $0.mediaType < $1.mediaType }
            return $0.formatSubtypes.lexicographicallyPrecedes($1.formatSubtypes)
        }
    }

    // Normalize mutable tag structures without discarding ImageIO's opaque
    // source attachments, such as the MakerNote that links a Live Photo pair.
    private func normalizedImageMetadata(_ metadata: CGMutableImageMetadata,
                                         preservingSource source: CGImageMetadata?) throws -> CGImageMetadata {
        guard let packet = CGImageMetadataCreateXMPData(metadata, nil),
              let normalized = CGImageMetadataCreateFromXMPData(packet) else {
            if (CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag])?.isEmpty != false { return metadata }
            throw MetadataError.imageOutputValidationFailed
        }
        guard let source, let result = CGImageMetadataCreateMutableCopy(source) else { return normalized }
        for tag in CGImageMetadataCopyTags(result) as? [CGImageMetadataTag] ?? [] {
            guard let prefix = CGImageMetadataTagCopyPrefix(tag) as String?,
                  let name = CGImageMetadataTagCopyName(tag) as String? else { throw MetadataError.imageOutputValidationFailed }
            CGImageMetadataRemoveTagWithPath(result, nil, "\(prefix):\(name)" as CFString)
        }
        for tag in CGImageMetadataCopyTags(normalized) as? [CGImageMetadataTag] ?? [] {
            guard let prefix = CGImageMetadataTagCopyPrefix(tag),
                  let name = CGImageMetadataTagCopyName(tag),
                  let namespace = CGImageMetadataTagCopyNamespace(tag) else { throw MetadataError.imageOutputValidationFailed }
            CGImageMetadataRegisterNamespaceForPrefix(result, namespace, prefix, nil)
            guard CGImageMetadataSetTagWithPath(result, nil, "\(prefix):\(name)" as CFString, tag) else {
                throw MetadataError.imageOutputValidationFailed
            }
        }
        return result
    }

    private func removeImageIOBookkeeping(_ metadata: CGMutableImageMetadata) {
        var paths: [CFString] = []
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { path, tag in
            if CGImageMetadataTagCopyNamespace(tag) as String? == "http://ns.apple.com/ImageIO/1.0/",
               ["hasXMP", "hasIIM"].contains(CGImageMetadataTagCopyName(tag) as String? ?? "") {
                paths.append(path)
            }
            return true
        }
        paths.forEach { CGImageMetadataRemoveTagWithPath(metadata, nil, $0) }
    }

    private func set(
        _ metadata: CGMutableImageMetadata,
        dictionary: CFString,
        property: CFString,
        value: CFTypeRef
    ) {
        _ = CGImageMetadataSetValueMatchingImageProperty(metadata, dictionary, property, value)
    }

    private func setMetadataTag(
        _ metadata: CGMutableImageMetadata,
        namespace: CFString,
        prefix: CFString,
        name: String,
        type: CGImageMetadataType,
        value: CFTypeRef
    ) {
        guard let tag = CGImageMetadataTagCreate(
            namespace,
            prefix,
            name as CFString,
            type,
            value
        ) else { return }
        _ = CGImageMetadataSetTagWithPath(
            metadata,
            nil,
            "\(prefix):\(name)" as CFString,
            tag
        )
    }

    private func writePropertyBasedTaggedCopy(
        source: CGImageSource,
        sourceURL: URL,
        type: CFString,
        outputURL: URL,
        point: LocationPoint,
        profile: MetadataProfile,
        preservedFields: ManagedMetadataFields,
        copyrightNotice: String
    ) throws {
        let count = CGImageSourceGetCount(source)
        guard count > 0,
              let destination = CGImageDestinationCreateWithURL(
                outputURL as CFURL,
                type,
                count,
                nil
              ) else {
            throw MetadataError.cannotCreateDestination
        }

        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any]) ?? [:]
        if UTType(type as String)?.conforms(to: .png) == true {
            try preservePNGSourceCaptureDates(in: &properties, sourceURL: sourceURL,
                metadata: CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        }
        var gps = (properties[kCGImagePropertyGPSDictionary]
            as? [CFString: Any]) ?? [:]
        gps[kCGImagePropertyGPSLatitude] = abs(point.latitude)
        gps[kCGImagePropertyGPSLatitudeRef] = point.latitude >= 0 ? "N" : "S"
        gps[kCGImagePropertyGPSLongitude] = abs(point.longitude)
        gps[kCGImagePropertyGPSLongitudeRef] = point.longitude >= 0 ? "E" : "W"
        // AddImageFromSource merges omitted properties from the input, so use
        // ImageIO's explicit removal value when replacing a previous fix.
        if let altitude = point.measuredAltitude {
            gps[kCGImagePropertyGPSAltitude] = abs(altitude)
            gps[kCGImagePropertyGPSAltitudeRef] = altitude < 0 ? 1 : 0
        } else {
            gps[kCGImagePropertyGPSAltitude] = kCFNull
            gps[kCGImagePropertyGPSAltitudeRef] = kCFNull
        }
        if let accuracy = point.measuredHorizontalAccuracy {
            gps[kCGImagePropertyGPSHPositioningError] = max(accuracy, 0)
        } else {
            gps[kCGImagePropertyGPSHPositioningError] = kCFNull
        }
        gps[kCGImagePropertyGPSMapDatum] = "WGS-84"
        properties[kCGImagePropertyGPSDictionary] = gps

        var tiff = (properties[kCGImagePropertyTIFFDictionary]
            as? [CFString: Any]) ?? [:]
        if profile.isAuthorEnabled {
            if profile.author.isEmpty {
                tiff[kCGImagePropertyTIFFArtist] = kCFNull
            } else {
                tiff[kCGImagePropertyTIFFArtist] = profile.author
            }
        }
        if profile.isCopyrightEnabled {
            if copyrightNotice.isEmpty {
                tiff[kCGImagePropertyTIFFCopyright] = kCFNull
            } else {
                tiff[kCGImagePropertyTIFFCopyright] = copyrightNotice
            }
        }
        properties[kCGImagePropertyTIFFDictionary] = tiff

        var iptc = (properties[kCGImagePropertyIPTCDictionary]
            as? [CFString: Any]) ?? [:]
        if profile.isAuthorEnabled {
            if profile.author.isEmpty {
                iptc[kCGImagePropertyIPTCByline] = kCFNull
            } else {
                iptc[kCGImagePropertyIPTCByline] = [profile.author]
            }
        }
        if profile.isCopyrightEnabled {
            if copyrightNotice.isEmpty {
                iptc[kCGImagePropertyIPTCCopyrightNotice] = kCFNull
            } else {
                iptc[kCGImagePropertyIPTCCopyrightNotice] = copyrightNotice
            }
        }
        if profile.isEmailEnabled || profile.isWebsiteEnabled {
            let effectiveEmail = profile.isEmailEnabled
                ? profile.email
                : preservedFields.email
            let effectiveWebsite = profile.isWebsiteEnabled
                ? profile.website
                : preservedFields.website
            if !preservedFields.readableContact.isEmpty {
                let readableContact = (
                    [effectiveEmail, effectiveWebsite].filter { !$0.isEmpty }
                    + preservedFields.readableContactExtras
                )
                    .joined(separator: " · ")
                if readableContact.isEmpty {
                    iptc[kCGImagePropertyIPTCContact] = kCFNull
                } else {
                    iptc[kCGImagePropertyIPTCContact] = readableContact
                }
            }

            var contact = (iptc[kCGImagePropertyIPTCCreatorContactInfo]
                as? [CFString: Any]) ?? [:]
            if profile.isEmailEnabled {
                if profile.email.isEmpty {
                    contact[kCGImagePropertyIPTCContactInfoEmails] = kCFNull
                } else {
                    contact[kCGImagePropertyIPTCContactInfoEmails] = profile.email
                }
            }
            if profile.isWebsiteEnabled {
                if profile.website.isEmpty {
                    contact[kCGImagePropertyIPTCContactInfoWebURLs] = kCFNull
                } else {
                    contact[kCGImagePropertyIPTCContactInfoWebURLs] = profile.website
                }
            }
            if contact.isEmpty {
                iptc[kCGImagePropertyIPTCCreatorContactInfo] = kCFNull
            } else {
                iptc[kCGImagePropertyIPTCCreatorContactInfo] = contact
            }
        }
        properties[kCGImagePropertyIPTCDictionary] = iptc

        if UTType(type as String)?.conforms(to: .png) == true {
            var png = (properties[kCGImagePropertyPNGDictionary] as? [CFString: Any]) ?? [:]
            if profile.isAuthorEnabled {
                if profile.author.isEmpty { png[kCGImagePropertyPNGAuthor] = kCFNull }
                else { png[kCGImagePropertyPNGAuthor] = profile.author }
            }
            if profile.isCopyrightEnabled {
                if copyrightNotice.isEmpty { png[kCGImagePropertyPNGCopyright] = kCFNull }
                else { png[kCGImagePropertyPNGCopyright] = copyrightNotice }
            }
            properties[kCGImagePropertyPNGDictionary] = png
        }

        CGImageDestinationAddImageFromSource(
            destination,
            source,
            0,
            properties as CFDictionary
        )
        if count > 1 {
            for index in 1..<count {
                CGImageDestinationAddImageFromSource(destination, source, index, nil)
            }
        }
        guard CGImageDestinationFinalize(destination) else {
            throw MetadataError.losslessCopyFailed
        }
    }

    /// ImageIO can synthesize a PNG EXIF wall date from zoned XMP, then hide
    /// the XMP zone when reading the new native date. Do not manufacture a
    /// native group absent from the source; retain its complete XMP instead.
    private func preservePNGSourceCaptureDates(
        in properties: inout [CFString: Any], sourceURL: URL, metadata: CGImageMetadata?
    ) throws {
        guard let metadata else { return }
        let native = try EXIFOriginalDirectoryPreservation.captureDates(at: sourceURL)
        var exif = (properties[kCGImagePropertyExifDictionary] as? [CFString: Any]) ?? [:]
        var tiff = (properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        let fields: [(date: CFString, offset: CFString, subsecond: CFString, subsecondPath: String, paths: [String])] = [
            (kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal,
             kCGImagePropertyExifSubsecTimeOriginal, "exif:SubsecTimeOriginal", ["exif:DateTimeOriginal", "photoshop:DateCreated"]),
            (kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifOffsetTimeDigitized,
             kCGImagePropertyExifSubsecTimeDigitized, "exif:SubsecTimeDigitized", ["exif:DateTimeDigitized", "xmp:CreateDate"]),
            (kCGImagePropertyTIFFDateTime, kCGImagePropertyExifOffsetTime,
             kCGImagePropertyExifSubsecTime, "exif:SubsecTime", ["tiff:DateTime", "xmp:ModifyDate"])
        ]
        for (index, field) in fields.enumerated() {
            let ownNative = stride(from: index, to: native.count, by: fields.count).map { native[$0] }
            guard ownNative.allSatisfy({ $0.0 == nil && $0.1 == nil && $0.2 == nil }),
                  let wall = (index == 2 ? tiff[field.date] : exif[field.date]) as? String else { continue }
            for path in field.paths {
                guard let value = CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?,
                      ["yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX", "yyyy-MM-dd'T'HH:mm:ssXXXXX"].contains(where: {
                          PhotoMetadataDateFormatter.parseCaptureDate(value, format: $0,
                              timezone: TimeZone(secondsFromGMT: 0)!) != nil
                      }) else { continue }
                let isoWall = String(value.prefix(19))
                let exifWall = isoWall.prefix(10).replacingOccurrences(of: "-", with: ":")
                    + " " + isoWall.suffix(8)
                guard wall == exifWall || wall == isoWall else { continue }
                let offset = value.hasSuffix("Z") ? "+00:00" : String(value.suffix(6))
                guard PhotoMetadataDateFormatter.exifTimeZone(offset) != nil else { continue }
                if let existing = exif[field.offset] {
                    guard let text = existing as? String,
                          PhotoMetadataDateFormatter.exifTimeZone(text)?.secondsFromGMT()
                            == PhotoMetadataDateFormatter.exifTimeZone(offset)?.secondsFromGMT() else {
                        throw MetadataError.imageOutputValidationFailed
                    }
                }
                let subsecond: String?
                if let dot = value.firstIndex(of: ".") {
                    let end = value.index(value.endIndex, offsetBy: value.hasSuffix("Z") ? -1 : -6)
                    subsecond = String(value[value.index(after: dot)..<end])
                } else {
                    subsecond = CGImageMetadataCopyStringValueWithPath(metadata, nil,
                        field.subsecondPath as CFString) as String?
                }
                func validFraction(_ value: String) -> Bool {
                    !value.isEmpty && value.utf8.count <= 128
                        && value.utf8.allSatisfy({ (48...57).contains($0) })
                }
                if let subsecond, !validFraction(subsecond) { throw MetadataError.imageOutputValidationFailed }
                let expectedFraction = PhotoMetadataDateFormatter.exifSubsecond(subsecond)
                for existing in [exif[field.subsecond]] {
                    guard let existing else { continue }
                    guard let text = existing as? String, validFraction(text),
                          abs(PhotoMetadataDateFormatter.exifSubsecond(text) - expectedFraction) < 1e-9 else {
                        throw MetadataError.imageOutputValidationFailed
                    }
                }
                if index == 2 { tiff[field.date] = kCFNull }
                else { exif[field.date] = kCFNull }
                exif[field.offset] = kCFNull
                exif[field.subsecond] = kCFNull
                break
            }
        }
        properties[kCGImagePropertyExifDictionary] = exif
        properties[kCGImagePropertyTIFFDictionary] = tiff
    }

    private func writePropertyThenMetadataTaggedCopy(
        source: CGImageSource,
        sourceURL: URL,
        type: CFString,
        outputURL: URL,
        point: LocationPoint,
        profile: MetadataProfile,
        preservedFields: ManagedMetadataFields,
        copyrightNotice: String,
        metadata: CGImageMetadata,
        frameCount: Int,
        intermediatePathExtension: String
    ) throws {
        let propertyURL = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".ShutterMap-Image-\(UUID().uuidString)")
            .appendingPathExtension(intermediatePathExtension)
        defer { try? FileManager.default.removeItem(at: propertyURL) }

        try writePropertyBasedTaggedCopy(
            source: source,
            sourceURL: sourceURL,
            type: type,
            outputURL: propertyURL,
            point: point,
            profile: profile,
            preservedFields: preservedFields,
            copyrightNotice: copyrightNotice
        )
        guard let propertySource = CGImageSourceCreateWithURL(
            propertyURL as CFURL,
            nil
        ),
        CGImageSourceGetCount(propertySource) == frameCount else {
            throw MetadataError.cannotCreateDestination
        }

        let finalMetadata = try metadataByReplacingGPS(
            in: metadata, withGPSFrom: propertySource
        )

        if intermediatePathExtension == "png" {
            let canonicalMetadata = try PNGEmbeddedXMPPolicy.writeMetadataPacket(
                finalMetadata, from: propertyURL, to: outputURL
            )
            guard let outputSource = CGImageSourceCreateWithURL(outputURL as CFURL, nil),
                  PhotoLibraryRenderedPhotoWriter.preservesMetadata(canonicalMetadata,
                    in: CGImageSourceCopyMetadataAtIndex(outputSource, 0, nil)) else {
                throw MetadataError.imageOutputValidationFailed
            }
            return
        }
        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL, type, frameCount, nil
        ) else { throw MetadataError.cannotCreateDestination }

        let options: [CFString: Any] = [
            kCGImageDestinationMetadata: finalMetadata,
            kCGImageDestinationMergeMetadata: false,
            kCGImageMetadataShouldExcludeGPS: false
        ]
        var copyError: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(
            destination,
            propertySource,
            options as CFDictionary,
            &copyError
        ) else {
            if let error = copyError?.takeRetainedValue() {
                throw error as Error
            }
            throw MetadataError.losslessCopyFailed
        }
    }

    private func metadataByReplacingGPS(
        in metadata: CGImageMetadata,
        withGPSFrom source: CGImageSource
    ) throws -> CGImageMetadata {
        guard let propertyMetadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let result = CGImageMetadataCreateMutableCopy(metadata) else {
            throw MetadataError.losslessCopyFailed
        }
        let existingTags = (CGImageMetadataCopyTags(result)
            as? [CGImageMetadataTag]) ?? []
        for tag in existingTags where isManagedExifGPSTag(tag) {
            guard let name = CGImageMetadataTagCopyName(tag), let prefix = CGImageMetadataTagCopyPrefix(tag),
                  CGImageMetadataRemoveTagWithPath(
                    result,
                    nil,
                    "\(prefix):\(name)" as CFString
                  ) else {
                throw MetadataError.losslessCopyFailed
            }
        }

        let propertyTags = (CGImageMetadataCopyTags(propertyMetadata)
            as? [CGImageMetadataTag]) ?? []
        for tag in propertyTags where isManagedExifGPSTag(tag) {
            guard let name = CGImageMetadataTagCopyName(tag), let prefix = CGImageMetadataTagCopyPrefix(tag),
                  CGImageMetadataSetTagWithPath(
                    result,
                    nil,
                    "\(prefix):\(name)" as CFString,
                    tag
                  ) else {
                throw MetadataError.losslessCopyFailed
            }
        }
        return result
    }

    private func isManagedExifGPSTag(_ tag: CGImageMetadataTag) -> Bool {
        let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
        return PhotoLocationMetadataRemoval.isGPSTag(tag)
            && PNGEmbeddedXMPPolicy.alwaysReplacedGPSMetadataNames.contains(name)
    }

    private func removeMetadataTags(
        _ paths: [String],
        from metadata: CGMutableImageMetadata
    ) {
        for path in paths {
            _ = CGImageMetadataRemoveTagWithPath(metadata, nil, path as CFString)
        }
    }

    private struct ManagedMetadataFields {
        let email: String
        let website: String
        let readableContact: String
        let readableContactExtras: [String]
        let contactStructureValues: [NSString: Any]
    }

    private func managedMetadataFields(
        from source: CGImageSource,
        metadata: CGImageMetadata?
    ) -> ManagedMetadataFields {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any]
        let iptc = properties?[kCGImagePropertyIPTCDictionary]
            as? [CFString: Any]
        let contact = iptc?[kCGImagePropertyIPTCCreatorContactInfo]
            as? [CFString: Any]

        let contactMappings: [(property: CFString, xmpName: String)] = [
            (kCGImagePropertyIPTCContactInfoCity, "CiAdrCity"),
            (kCGImagePropertyIPTCContactInfoCountry, "CiAdrCtry"),
            (kCGImagePropertyIPTCContactInfoAddress, "CiAdrExtadr"),
            (kCGImagePropertyIPTCContactInfoPostalCode, "CiAdrPcode"),
            (kCGImagePropertyIPTCContactInfoStateProvince, "CiAdrRegion"),
            (kCGImagePropertyIPTCContactInfoEmails, "CiEmailWork"),
            (kCGImagePropertyIPTCContactInfoPhones, "CiTelWork"),
            (kCGImagePropertyIPTCContactInfoWebURLs, "CiUrlWork")
        ]
        // Preserve the parent structure's native tag values first. Rebuilding
        // from strings alone would discard unrecognized children or qualifiers
        // whenever only email or website is enabled.
        var contactStructureValues = metadataStructureValues(
            at: "Iptc4xmpCore:CreatorContactInfo",
            in: metadata
        )
        for mapping in contactMappings {
            let structureKey = NSString(string: mapping.xmpName)
            if contactStructureValues[structureKey] == nil {
                if let propertyValue = contact?[mapping.property] {
                    contactStructureValues[structureKey] = propertyValue
                } else {
                    let value = metadataString(
                        at: "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:\(mapping.xmpName)",
                        in: metadata
                    ) ?? ""
                    if !value.isEmpty {
                        contactStructureValues[structureKey] = NSString(string: value)
                    }
                }
            }
        }

        let readableContact = firstMetadataString([
            metadataString(at: "Iptc4xmpCore:Contact", in: metadata),
            propertyString(iptc?[kCGImagePropertyIPTCContact])
        ])
        let readableParts = splitReadableContact(readableContact)
        let email = firstMetadataString([
            metadataString(
                at: "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiEmailWork",
                in: metadata
            ),
            metadataString(at: "Iptc4xmpCore:CiEmailWork", in: metadata),
            propertyString(contact?[kCGImagePropertyIPTCContactInfoEmails]),
            readableParts.email
        ])
        let website = firstMetadataString([
            metadataString(
                at: "Iptc4xmpCore:CreatorContactInfo.Iptc4xmpCore:CiUrlWork",
                in: metadata
            ),
            metadataString(at: "Iptc4xmpCore:CiUrlWork", in: metadata),
            metadataString(at: "xmpRights:WebStatement", in: metadata),
            propertyString(contact?[kCGImagePropertyIPTCContactInfoWebURLs]),
            readableParts.website
        ])

        return ManagedMetadataFields(
            email: email,
            website: website,
            readableContact: readableContact,
            readableContactExtras: readableParts.extras,
            contactStructureValues: contactStructureValues
        )
    }

    private func splitReadableContact(
        _ value: String
    ) -> (email: String?, website: String?, extras: [String]) {
        let separators = CharacterSet(charactersIn: "·;|\n\r")
        let components = value
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var email: String?
        var website: String?
        var extras: [String] = []
        for component in components {
            let lowercased = component.lowercased()
            if email == nil, component.contains("@") {
                email = component
            } else if website == nil,
                      lowercased.hasPrefix("http://")
                        || lowercased.hasPrefix("https://")
                        || lowercased.hasPrefix("www.") {
                website = component
            } else {
                extras.append(component)
            }
        }
        return (email, website, extras)
    }

    private func metadataString(
        at path: String,
        in metadata: CGImageMetadata?
    ) -> String? {
        guard let metadata else { return nil }
        return CGImageMetadataCopyStringValueWithPath(
            metadata,
            nil,
            path as CFString
        ) as String?
    }

    private func metadataStructureValues(
        at path: String,
        in metadata: CGImageMetadata?
    ) -> [NSString: Any] {
        guard let metadata,
              let tag = CGImageMetadataCopyTagWithPath(
                metadata,
                nil,
                path as CFString
              ),
              let dictionary = CGImageMetadataTagCopyValue(tag) as? NSDictionary else {
            return [:]
        }
        var values: [NSString: Any] = [:]
        dictionary.forEach { key, value in
            guard let key = key as? NSString else { return }
            values[key] = value
        }
        return values
    }

    private func propertyString(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSString { return value as String }
        if let values = value as? [String] { return values.first }
        if let values = value as? [NSString] { return values.first as String? }
        if let values = value as? NSArray {
            return values.compactMap { $0 as? String }.first
        }
        return nil
    }

    private func firstMetadataString(_ candidates: [String?]) -> String {
        candidates.lazy.compactMap { candidate in
            guard let candidate, !candidate.isEmpty else { return nil }
            return candidate
        }.first ?? ""
    }

    private func hasEmbeddedGPS(at url: URL, point: LocationPoint) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              MetadataLocationWritePolicy.hasWGS84MapDatum(in: source) else {
            return false
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let gps = properties?[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        if point.measuredAltitude == nil || point.measuredHorizontalAccuracy == nil {
            var absentNames = Set<String>()
            if point.measuredAltitude == nil { absentNames.formUnion(["GPSAltitude", "GPSAltitudeRef"]) }
            if point.measuredHorizontalAccuracy == nil { absentNames.insert("GPSHPositioningError") }
            guard !absentNames.contains(where: { gps?[String($0.dropFirst(3)) as CFString] != nil })
            else { return false }
            if let metadata, let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag],
               tags.contains(where: { PhotoLocationMetadataRemoval.isGPSTag($0)
                   && absentNames.contains(CGImageMetadataTagCopyName($0) as String? ?? "") }) {
                return false
            }
        }
        if let gps,
           let latitudeMagnitude = decimal(gps[kCGImagePropertyGPSLatitude]),
           let longitudeMagnitude = decimal(gps[kCGImagePropertyGPSLongitude]),
           let latitude = signedGPSCoordinate(
               magnitude: latitudeMagnitude,
               reference: gps[kCGImagePropertyGPSLatitudeRef],
               positiveReference: "N",
               negativeReference: "S"
           ),
           let longitude = signedGPSCoordinate(
               magnitude: longitudeMagnitude,
               reference: gps[kCGImagePropertyGPSLongitudeRef],
               positiveReference: "E",
               negativeReference: "W"
           ),
           abs(latitude - point.latitude) < 0.000_1,
           abs(longitude - point.longitude) < 0.000_1 {
            return true
        }

        guard let metadata else { return false }
        let latitude = CGImageMetadataCopyStringValueWithPath(
            metadata,
            nil,
            "exif:GPSLatitude" as CFString
        ) as String?
        let longitude = CGImageMetadataCopyStringValueWithPath(
            metadata,
            nil,
            "exif:GPSLongitude" as CFString
        ) as String?
        guard let latitudeValue = decimalCoordinate(latitude),
              let longitudeValue = decimalCoordinate(longitude) else { return false }
        return abs(latitudeValue - point.latitude) < 0.000_1
            && abs(longitudeValue - point.longitude) < 0.000_1
    }

    private func signedGPSCoordinate(
        magnitude: Double,
        reference: Any?,
        positiveReference: String,
        negativeReference: String
    ) -> Double? {
        guard magnitude.isFinite,
              let reference = reference as? String else { return nil }
        switch reference.uppercased() {
        case positiveReference:
            return abs(magnitude)
        case negativeReference:
            return -abs(magnitude)
        default:
            return nil
        }
    }

    private func verifyImageOutput(
        at url: URL,
        expectedFrameCount: Int,
        point: LocationPoint,
        expectedMetadata: CGImageMetadata
    ) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == expectedFrameCount,
              expectedFrameCount > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil,
              hasEmbeddedGPS(at: url, point: point),
              PhotoMetadataOutputValidation.preservesRequestedMetadata(expectedMetadata,
                in: CGImageSourceCopyMetadataAtIndex(source, 0, nil),
                allowHEIFEncodingNormalization: PhotoLibraryImagePreservation.isHEIF(source)) else {
            throw MetadataError.imageOutputValidationFailed
        }
    }

    private func decimal(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private func decimalCoordinate(_ value: String?) -> Double? {
        guard let value else { return nil }
        if let decimal = Double(value) { return decimal }
        guard let direction = value.last else { return nil }
        let components = value.dropLast().split(separator: ",")
        guard components.count == 2,
              let degrees = Double(components[0]),
              let minutes = Double(components[1]) else { return nil }
        let decimal = degrees + minutes / 60
        return direction == "S" || direction == "W" ? -decimal : decimal
    }

    private func makeOutputURL(
        for sourceURL: URL,
        outputName: String,
        fileExtension: String,
        outputDirectory: URL?,
        suffixLabel: String? = nil
    ) throws -> URL {
        let base = outputDirectory
            ?? FileManager.default.urls(
                for: .documentDirectory,
                in: .userDomainMask
            ).first
            .map { $0.appendingPathComponent(L10n.text("已定位媒体"), isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent(L10n.text("已定位媒体"), isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        let sanitizedName = URL(fileURLWithPath: outputName).lastPathComponent
        let namingURL = sanitizedName.isEmpty
            ? sourceURL
            : URL(fileURLWithPath: sanitizedName)
        let stem = namingURL.deletingPathExtension().lastPathComponent
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let resolvedSuffixLabel = suffixLabel ?? L10n.text("已定位")
        let suffix = "-\(resolvedSuffixLabel)-\(PhotoMetadataDateFormatter.outputStemSuffix(from: Date()))"
        return MediaOutputFileNaming.unusedURL(
            in: base,
            stem: stem,
            suffix: suffix,
            pathExtension: ext
        )
    }

    private func makeRAWSidecarURL(
        for sourceURL: URL,
        outputName: String,
        outputDirectory: URL?
    ) throws -> URL {
        let base = outputDirectory
            ?? FileManager.default.urls(
                for: .documentDirectory,
                in: .userDomainMask
            ).first
            .map { $0.appendingPathComponent(L10n.text("已定位媒体"), isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent(L10n.text("已定位媒体"), isDirectory: true)
        let sanitizedName = URL(fileURLWithPath: outputName).lastPathComponent
        let namingURL = sanitizedName.isEmpty
            ? sourceURL
            : URL(fileURLWithPath: sanitizedName)
        let stem = namingURL.deletingPathExtension().lastPathComponent
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent(stem).appendingPathExtension("xmp")
    }

    private enum MetadataError: LocalizedError {
        case unreadableImage
        case missingCaptureDate
        case unsupportedFormat
        case unsupportedImageFormat(String)
        case cannotCreateDestination
        case losslessCopyFailed
        case imageOutputValidationFailed
        case videoContainerUnsupported
        case videoPassthroughUnavailable
        case videoGPSVerificationFailed
        case videoMediaVerificationFailed
        case videoTimedLocationTrackUnsupported
        case pngEmbeddedXMPCannotMerge

        var errorDescription: String? {
            switch self {
            case .unreadableImage: L10n.text("无法读取媒体")
            case .missingCaptureDate: L10n.text("媒体没有可识别的拍摄时间")
            case .unsupportedFormat:
                L10n.text("支持 JPEG、HEIC、HEIF、PNG、TIFF、常见 RAW、MOV、MP4 和 M4V")
            case .unsupportedImageFormat(let format):
                L10n.format("此图片的实际格式暂不支持无损写入：%@", format)
            case .cannotCreateDestination: L10n.text("无法创建输出文件")
            case .losslessCopyFailed: L10n.text("该图片无法在不重编码的情况下写入元数据")
            case .imageOutputValidationFailed:
                L10n.text("导出图片校验失败，未生成文件")
            case .videoContainerUnsupported: L10n.text("文件视频支持 MOV、MP4 和 M4V；Apple 照片中的视频可直接更新位置")
            case .videoPassthroughUnavailable: L10n.text("此视频无法在不转码的情况下写入位置")
            case .videoGPSVerificationFailed: L10n.text("视频位置写入后校验失败，原视频未修改")
            case .videoMediaVerificationFailed: L10n.text("视频质量校验失败，原视频未修改")
            case .videoTimedLocationTrackUnsupported:
                L10n.text("视频包含动态位置元数据轨道，暂不支持清除，原视频未修改")
            case .pngEmbeddedXMPCannotMerge:
                L10n.text("此 PNG 含有无法安全合并的内嵌 XMP，原文件未修改，也未生成副本")
            }
        }
    }
}


enum PhotoLibraryPhotoRenderBudgetPolicy {
    // Rendering requires an uncompressed RGBA image in memory. Keep ordinary
    // 12/24 MP photos editable, but preserve larger originals and update only
    // their Photos-library location instead of risking an out-of-memory exit.
    static let maximumRenderedPixelCount = 32_000_000

    static func usesLocationOnly(
        pixelWidth: Int,
        pixelHeight: Int
    ) -> Bool {
        guard pixelWidth > 0, pixelHeight > 0 else { return true }
        let (pixelCount, overflow) = pixelWidth.multipliedReportingOverflow(
            by: pixelHeight
        )
        return overflow || pixelCount > maximumRenderedPixelCount
    }
}

enum PhotoLibraryLocationFactory {
    static func location(for point: LocationPoint) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(
                latitude: point.latitude,
                longitude: point.longitude
            ),
            altitude: point.measuredAltitude ?? 0,
            // PhotoKit requires a CLLocation. Its coordinate-only initializer
            // uses 0 here. A negative value would invalidate the coordinate.
            horizontalAccuracy: point.measuredHorizontalAccuracy ?? 0,
            verticalAccuracy: -1,
            course: -1,
            speed: -1,
            timestamp: point.timestamp
        )
    }
}

enum PhotoLibraryBoundedRequest {
    static func value<Value>(
        timeoutNanoseconds: UInt64,
        timeoutError: @autoclosure @escaping () -> Error,
        start: (@escaping (Result<Value, Error>) -> Void) -> (() -> Void)
    ) async throws -> Value {
        let gate = OneShotGate<Value>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)

                let timeoutTask = Task {
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                        gate.finish(
                            .failure(timeoutError()),
                            shouldCancelRequest: true
                        )
                    } catch is CancellationError {
                        return
                    } catch {
                        return
                    }
                }
                gate.installTimeoutTask(timeoutTask)

                let cancelRequest = start { result in
                    gate.finish(result, shouldCancelRequest: false)
                }
                gate.installRequestCancellation(cancelRequest)
            }
        } onCancel: {
            gate.finish(
                .failure(CancellationError()),
                shouldCancelRequest: true
            )
        }
    }

    private final class OneShotGate<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Error>?
        private var result: Result<Value, Error>?
        private var requestCancellation: (() -> Void)?
        private var shouldCancelRequest = false
        private var timeoutTask: Task<Void, Never>?

        func install(_ continuation: CheckedContinuation<Value, Error>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func installRequestCancellation(_ cancellation: @escaping () -> Void) {
            lock.lock()
            if result != nil {
                let cancelImmediately = shouldCancelRequest
                lock.unlock()
                if cancelImmediately { cancellation() }
                return
            }
            requestCancellation = cancellation
            lock.unlock()
        }

        func installTimeoutTask(_ task: Task<Void, Never>) {
            lock.lock()
            if result != nil {
                lock.unlock()
                task.cancel()
                return
            }
            timeoutTask = task
            lock.unlock()
        }

        func finish(
            _ result: Result<Value, Error>,
            shouldCancelRequest: Bool
        ) {
            lock.lock()
            guard self.result == nil else {
                lock.unlock()
                return
            }
            self.result = result
            self.shouldCancelRequest = shouldCancelRequest
            let continuation = self.continuation
            self.continuation = nil
            let cancellation = shouldCancelRequest ? requestCancellation : nil
            requestCancellation = nil
            let timeoutTask = self.timeoutTask
            self.timeoutTask = nil
            lock.unlock()

            timeoutTask?.cancel()
            cancellation?()
            continuation?.resume(with: result)
        }
    }
}

/// Streams a Photos resource to a private staging file. Cancellation closes
/// the writer before removing the stage, so late PhotoKit callbacks cannot
/// recreate a cancelled download or publish partial video bytes.
enum PhotoLibraryResourceFileTransfer {
    typealias Start = (
        @escaping (Data) -> Void,
        @escaping (Error?) -> Void
    ) -> (() -> Void)

    static func write(
        to destination: URL,
        timeoutNanoseconds: UInt64 = 1_800_000_000_000,
        start: Start
    ) async throws {
        try Task.checkCancellation()
        let stage = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).download")
        let writer = try Writer(url: stage)
        defer { writer.discard() }
        let _: Void = try await PhotoLibraryBoundedRequest.value(
            timeoutNanoseconds: timeoutNanoseconds,
            timeoutError: VideoLoadError.timedOut
        ) { completion in
            start({ data in writer.append(data) }, { error in
                do {
                    if let error { throw error }
                    try writer.finish()
                    completion(.success(()))
                } catch {
                    completion(.failure(error))
                }
            })
        }
        try Task.checkCancellation()
        // This URL belongs to the selection's private cache, never the library
        // original. moveItem also refuses to replace an existing file.
        try FileManager.default.moveItem(at: stage, to: destination)
    }

    enum VideoLoadError: LocalizedError {
        case unavailable, timedOut, empty
        var errorDescription: String? {
            switch self {
            case .unavailable: L10n.text("无法读取图库视频，请检查照片权限后重试。")
            case .timedOut: L10n.text("视频载入超时，请检查网络后重试。")
            case .empty: L10n.text("视频文件未载入，请重试。")
            }
        }
    }

    private final class Writer: @unchecked Sendable {
        private let lock = NSLock()
        private let url: URL
        private var handle: FileHandle?
        private var failure: Error?
        private var byteCount = 0

        init(url: URL) throws {
            self.url = url
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            do { handle = try FileHandle(forWritingTo: url) }
            catch { try? FileManager.default.removeItem(at: url); throw error }
        }

        func append(_ data: Data) {
            lock.withLock {
                guard let handle, failure == nil else { return }
                do { try handle.write(contentsOf: data); byteCount += data.count }
                catch { failure = error }
            }
        }

        func finish() throws {
            try lock.withLock {
                guard let handle else { throw CancellationError() }
                self.handle = nil
                try handle.close()
                if let failure { throw failure }
                guard byteCount > 0 else { throw VideoLoadError.empty }
            }
        }

        func discard() {
            lock.withLock {
                try? handle?.close()
                handle = nil
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

enum PhotoLibraryVideoCopyLoader {
    static func preferredResourceIndex(types: [PHAssetResourceType]) -> Int? {
        // Use the current rendered video when Photos has edits. Never choose
        // a Live Photo's paired video or an adjustment-base resource.
        types.firstIndex(of: .fullSizeVideo) ?? types.firstIndex(of: .video)
    }

    static func load(
        assetIdentifier: String, to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject,
              asset.mediaType == .video else {
            throw PhotoLibraryResourceFileTransfer.VideoLoadError.unavailable
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let index = preferredResourceIndex(types: resources.map(\.type)) else {
            throw PhotoLibraryResourceFileTransfer.VideoLoadError.unavailable
        }
        let manager = PHAssetResourceManager.default()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { value in
            if value.isFinite { progress(min(1, max(0, value))) }
        }
        try await PhotoLibraryResourceFileTransfer.write(to: destination) { chunk, completion in
            let request = manager.requestData(for: resources[index], options: options,
                                              dataReceivedHandler: chunk, completionHandler: completion)
            return { manager.cancelDataRequest(request) }
        }
        progress(1)
    }
}

enum PhotoLibraryCreationRequestPolicy {
    static func allowsSuccess(requestWasCreated: Bool) -> Bool {
        requestWasCreated
    }
}

enum PhotoLibrarySaver {
    struct CurrentSelectionVersion: Sendable {
        let modificationDate: Date
        let captureDate: Date?
    }

    /// Refreshes a committed selection without downloading image or video bytes.
    /// No cancellation check: an already committed change still needs its new
    /// version recorded when the user stops the surrounding batch.
    static func currentSelectionVersion(assetIdentifier: String) throws -> CurrentSelectionVersion {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw PhotoLocationClearError.libraryAccessDenied
        }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject else {
            throw ReplacementError.assetUnavailable
        }
        return try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
            expectedModificationDate: asset.modificationDate, currentModificationDate: asset.modificationDate) {
                CurrentSelectionVersion(modificationDate: asset.modificationDate!, captureDate: asset.creationDate)
            }
    }
    static let contentEditingInputTimeoutNanoseconds: UInt64 = 120_000_000_000

    struct CurrentPhotoSnapshot: Sendable {
        let url: URL
        let modificationDate: Date
        let captureDate: Date?
        let orientation: Int32
        let contentTypeIdentifier: String
    }

    /// Re-reads the current rendered photo after our own successful library
    /// change. A version belongs to these bytes, never to the previous cache.
    /// This read uses existing access only and does not request broader access.
    static func copyCurrentPhotoSnapshot(
        assetIdentifier: String,
        sourceName: String,
        copyFile: @Sendable (URL, String) throws -> URL,
        removeFile: @Sendable (URL) -> Void
    ) async throws -> CurrentPhotoSnapshot {
        try Task.checkCancellation()
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else {
            throw PhotoLocationClearError.libraryAccessDenied
        }
        guard let asset = PHAsset.fetchAssets(
            withLocalIdentifiers: [assetIdentifier], options: nil
        ).firstObject, asset.mediaType == .image else {
            throw ReplacementError.assetUnavailable
        }
        // Validate before a potentially slow iCloud read as well as after it.
        try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
            expectedModificationDate: asset.modificationDate,
            currentModificationDate: asset.modificationDate
        ) {}
        let input = try await contentEditingInput(for: asset)
        guard let sourceURL = input.fullSizeImageURL else {
            throw ReplacementError.inputUnavailable
        }
        return try validatedCurrentPhotoSnapshot(
            sourceURL: sourceURL,
            sourceName: sourceName,
            modificationDate: asset.modificationDate,
            captureDate: asset.creationDate,
            orientation: input.fullSizeImageOrientation,
            copyFile: copyFile,
            removeFile: removeFile,
            readCurrentModificationDate: {
                PHAsset.fetchAssets(
                    withLocalIdentifiers: [assetIdentifier], options: nil
                ).firstObject?.modificationDate
            }
        )
    }

    /// The injectable copy/version boundary also exercises real temporary files
    /// in regression tests without granting Photos access.
    static func validatedCurrentPhotoSnapshot(
        sourceURL: URL,
        sourceName: String,
        modificationDate: Date?,
        captureDate: Date?,
        orientation: Int32,
        copyFile: (URL, String) throws -> URL,
        removeFile: (URL) -> Void,
        readCurrentModificationDate: () -> Date?
    ) throws -> CurrentPhotoSnapshot {
        try Task.checkCancellation()
        try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
            expectedModificationDate: modificationDate,
            currentModificationDate: modificationDate
        ) {}
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let typeIdentifier = CGImageSourceGetType(source) as String?,
              let contentType = UTType(typeIdentifier),
              contentType.conforms(to: .image), !contentType.conforms(to: .rawImage),
              (1...8).contains(orientation) else {
            throw ReplacementError.inputUnavailable
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let storedOrientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
        // Do not silently discard an orientation supplied separately by Photos.
        // A source requiring a pixel/metadata rewrite needs a fresh selection.
        guard storedOrientation == orientation else { throw ReplacementError.inputUnavailable }
        let ext = TaggedMediaContentTypeResolver.imageFilenameExtension(
            for: contentType, preferredName: sourceName, sourceURL: sourceURL
        )
        let name = URL(fileURLWithPath: sourceName).deletingPathExtension()
            .lastPathComponent + "." + ext
        let copiedURL = try copyFile(sourceURL, name)
        do {
            try Task.checkCancellation()
            return try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                expectedModificationDate: modificationDate,
                currentModificationDate: readCurrentModificationDate()
            ) {
                CurrentPhotoSnapshot(
                    url: copiedURL,
                    modificationDate: modificationDate!,
                    captureDate: captureDate,
                    orientation: orientation,
                    contentTypeIdentifier: typeIdentifier
                )
            }
        } catch {
            removeFile(copiedURL)
            throw error
        }
    }

    /// Clears only Photos' asset location property, including RAW/Live Photos.
    /// Original image resources, edits, capture time and author fields are not
    /// rewritten. Never describe this operation as clearing original-file GPS.
    static func clearLocations(
        assetIdentifiers: [String], undoBatch: PhotoEditUndoBatch? = nil,
        expectedModificationDates: [String: Date] = [:]
    ) async -> [String: PhotoLocationClearOutcome] {
        guard !assetIdentifiers.isEmpty, !Task.isCancelled else { return [:] }
        var outcomes: [String: PhotoLocationClearOutcome] = [:]
        do {
            let status = try await resolvedAuthorizationStatus(for: .readWrite)
            try Task.checkCancellation()
            guard status == .authorized || status == .limited else {
                throw PhotoLocationClearError.libraryAccessDenied
            }
        } catch is CancellationError {
            return outcomes
        } catch {
            for identifier in assetIdentifiers { outcomes[identifier] = .failure(error.localizedDescription) }
            return outcomes
        }
        for identifier in assetIdentifiers {
            guard !Task.isCancelled else { break }
            guard outcomes[identifier] == nil else { continue }
            do {
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
                guard let asset = fetched.firstObject else { throw ReplacementError.assetUnavailable }
                guard asset.mediaType == .image || asset.mediaType == .video else { throw PhotoLocationClearError.unsupportedImage }
                if let expected = expectedModificationDates[identifier] {
                    try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                        expectedModificationDate: expected, currentModificationDate: asset.modificationDate
                    ) {}
                }
                let summary = PhotoMetadataClearSummary(scope: .location,
                    hadLocation: asset.location != nil, hadWrittenInformation: false)
                if asset.location == nil {
                    outcomes[identifier] = .success(summary)
                    continue
                }
                guard asset.canPerform(.properties) else { throw ReplacementError.cannotEdit }
                try Task.checkCancellation()
                // Each asset is its own atomic transaction, so a stale or
                // unwritable asset cannot discard other completed clears.
                let before = try undoBatch?.prepareLibraryLocation(asset)
                let tracker = RenderedCommitRequestTracker()
                try await PHPhotoLibrary.shared().performChanges {
                    do {
                        if let before { try before.validateCurrentVersion() }
                        if let expected = expectedModificationDates[identifier] {
                            let current = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
                            try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                                expectedModificationDate: expected, currentModificationDate: current?.modificationDate
                            ) {}
                        }
                        PHAssetChangeRequest(for: asset).location = nil
                        tracker.record(.success(()))
                    } catch { tracker.record(.failure(error)) }
                }
                guard let commit = tracker.result else { throw ReplacementError.cannotEdit }
                try commit.get()
                if let before { undoBatch?.recordLibrary(before) }
                let readback = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
                guard let updatedAsset = readback.firstObject, updatedAsset.location == nil else {
                    throw PhotoLocationClearError.libraryVerificationFailed
                }
                // A committed transaction remains a success even if cancellation
                // arrives while PhotoKit is finishing it; stop before the next.
                outcomes[identifier] = .success(summary)
            } catch is CancellationError {
                break
            } catch {
                outcomes[identifier] = .failure(error.localizedDescription)
            }
        }
        return outcomes
    }

    /// The selected fields are absent from the current media resources. A library
    /// location, when requested, can be cleared and restored on the same asset.
    static func clearLibraryLocationIfNeeded(for asset: PHAsset, scope: PhotoMetadataClearScope,
                                             undoBatch: PhotoEditUndoBatch?) async throws -> PhotoMetadataClearSummary {
        let identifier = asset.localIdentifier
        let version = try currentSelectionVersion(assetIdentifier: identifier)
        try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
            expectedModificationDate: asset.modificationDate, currentModificationDate: version.modificationDate) {}
        try Task.checkCancellation()
        if scope.removesLocation {
            let result = await clearLocations(assetIdentifiers: [identifier], undoBatch: undoBatch,
                expectedModificationDates: [identifier: version.modificationDate])
            switch result[identifier] {
            case .success(let summary):
                return PhotoMetadataClearSummary(scope: scope, hadLocation: summary.hadLocation, hadWrittenInformation: false)
            case .failure(let message):
                throw PhotoLibraryAssetReplacement.ReplacementError.metadataUpdateFailed(message)
            case nil:
                throw CancellationError()
            }
        }
        return PhotoMetadataClearSummary(scope: scope, hadLocation: asset.location != nil, hadWrittenInformation: false)
    }

    /// Clear only the requested fields in the selected asset's current version.
    /// Clears the selected asset without changing the output mode. When Photos
    /// cannot accept a lossless edit, a verified same-format replacement is used.
    static func clearInformation(
        assetIdentifier: String, scope: PhotoMetadataClearScope,
        expectedModificationDate: Date?, undoBatch: PhotoEditUndoBatch,
        beforeReplacement: PhotoLibraryReplacementConfirmation? = nil
    ) async -> PhotoLocationClearOutcome {
        do {
            guard let expectedModificationDate,
                  expectedModificationDate.timeIntervalSinceReferenceDate.isFinite else {
                throw PhotoLibraryContentVersionPolicy.ValidationError.unavailable
            }
            let status = try await resolvedAuthorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else {
                throw PhotoLocationClearError.libraryAccessDenied
            }
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject,
                  asset.mediaType == .image || asset.mediaType == .video else { throw PhotoLocationClearError.unsupportedImage }
            try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                expectedModificationDate: expectedModificationDate,
                currentModificationDate: asset.modificationDate
            ) {}
            if PHAssetResource.assetResources(for: asset).contains(where: {
                UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) == true
            }) {
                var summary = try await clearLibraryLocationIfNeeded(for: asset, scope: scope, undoBatch: undoBatch)
                summary.writtenInformationNotice = L10n.text("RAW 原片不改动，写入信息请在 XMP 文件中管理。")
                return .success(summary)
            }
            if asset.mediaType == .video || asset.mediaSubtypes.contains(.photoLive)
                || PhotoLibraryAuxiliaryDataPolicy.usesLocationOnly(forAssetMediaSubtypes: asset.mediaSubtypes) {
                return .success(try await PhotoLibraryAssetReplacement.clearMetadata(
                    asset: asset, scope: scope, undoBatch: undoBatch, beforeReplacement: beforeReplacement))
            }
            let input = try await contentEditingInput(for: asset)
            guard let sourceURL = input.fullSizeImageURL else { throw PhotoLocationClearError.unsupportedImage }
            let embedded = try PhotoMetadataClearSummary.inspect(at: sourceURL, scope: scope)
            guard embedded.effectiveScope != nil else {
                return .success(try await clearLibraryLocationIfNeeded(for: asset, scope: scope, undoBatch: undoBatch))
            }
            let summary = PhotoMetadataClearSummary(scope: scope, hadLocation: embedded.hadLocation || asset.location != nil,
                hadWrittenInformation: embedded.hadWrittenInformation)
            try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                expectedModificationDate: expectedModificationDate,
                currentModificationDate: asset.modificationDate
            ) {}
            guard asset.canPerform(.content), !asset.mediaSubtypes.contains(.photoLive),
                  !PhotoLibraryAuxiliaryDataPolicy.usesLocationOnly(forAssetMediaSubtypes: asset.mediaSubtypes),
                  !PhotoLibraryPhotoRenderBudgetPolicy.usesLocationOnly(
                    pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight
                  ),
                  !PhotoLibraryOriginalImageSafetyPolicy.usesLocationOnly(forOriginalImageAt: sourceURL),
                  !PhotoLibraryAuxiliaryDataPolicy.usesLocationOnly(forImageAt: sourceURL),
                  !PhotoLibraryRenderedFramePolicy.usesLocationOnly(
                    frameCount: TaggedMediaContentTypeResolver.imageFrameCount(at: sourceURL)
                  ) else {
                return .success(try await PhotoLibraryAssetReplacement.clearMetadata(
                    asset: asset, scope: scope, undoBatch: undoBatch, beforeReplacement: beforeReplacement))
            }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-ClearInformation-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let cleared = await PhotoMetadataService.shared.clearLocations(
                urls: [sourceURL], scope: scope, outputDirectory: directory
            )
            guard let result = cleared.first else { throw CancellationError() }
            guard case .success(let clearedURL, _) = result.outcome else {
                if case .failure(let message) = result.outcome { return .failure(message) }
                throw PhotoLocationClearError.verificationFailed
            }
            let output = PHContentEditingOutput(contentEditingInput: input)
            let strategy = PhotoLibraryContentUpdateStrategy.resolve(
                sourceType: TaggedMediaContentTypeResolver.imageType(at: clearedURL),
                supportedRenderedContentTypes: output.supportedRenderedContentTypes)
            if strategy == .recreate {
                _ = try await PhotoLibraryAssetReplacement.replace(asset: asset, file: clearedURL,
                    location: scope.removesLocation ? nil : asset.location, undoBatch: undoBatch, beforeReplacement: beforeReplacement)
                return .success(summary)
            }
            guard case .rendered(let type) = strategy else { throw PhotoLocationClearError.unsupportedImage }
            do {
                try PhotoLibraryRenderedPhotoWriter.write(sourceURL: clearedURL,
                    destinationURL: output.renderedContentURL(for: type), outputType: type,
                    preserveUprightEncoding: true)
            } catch where PhotoLibraryRenderedPhotoWriter.requiresLocationOnlyFallback(after: error) {
                _ = try await PhotoLibraryAssetReplacement.replace(asset: asset, file: clearedURL,
                    location: scope.removesLocation ? nil : asset.location, undoBatch: undoBatch, beforeReplacement: beforeReplacement)
                return .success(summary)
            }
            output.adjustmentData = PHAdjustmentData(
                formatIdentifier: AppIdentity.photoAdjustmentFormatIdentifier, formatVersion: "1.0",
                data: Data("Clear \(scope.rawValue)".utf8)
            )
            let before = try await undoBatch.prepareLibraryContent(asset)
            try Task.checkCancellation()
            let tracker = RenderedCommitRequestTracker()
            try await PHPhotoLibrary.shared().performChanges {
                do {
                    try before.validateCurrentVersion()
                    guard let current = PHAsset.fetchAssets(
                        withLocalIdentifiers: [assetIdentifier], options: nil
                    ).firstObject else { throw ReplacementError.assetUnavailable }
                    try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                        expectedModificationDate: expectedModificationDate,
                        currentModificationDate: current.modificationDate
                    ) {
                        let request = PHAssetChangeRequest(for: current)
                        request.contentEditingOutput = output
                        if scope.removesLocation { request.location = nil }
                    }
                    tracker.record(.success(()))
                } catch { tracker.record(.failure(error)) }
            }
            guard let commit = tracker.result else { throw ReplacementError.cannotEdit }
            try commit.get()
            // Committed edits remain undoable even if cancellation arrives now.
            undoBatch.recordLibrary(before)
            return .success(summary)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    static func resolvedAuthorizationStatus(
        for accessLevel: PHAccessLevel
    ) async throws -> PHAuthorizationStatus {
        try Task.checkCancellation()
        let currentStatus = PHPhotoLibrary.authorizationStatus(for: accessLevel)
        guard currentStatus == .notDetermined else { return currentStatus }
        return try await waitForAuthorization { completion in
            PHPhotoLibrary.requestAuthorization(for: accessLevel, handler: completion)
        }
    }

    /// Stop waiting when the batch is cancelled. PhotoKit owns the system
    /// prompt; a late answer must not resume a cancelled batch or start a save.
    static func waitForAuthorization(
        requestAuthorization: (@escaping @Sendable (PHAuthorizationStatus) -> Void) -> Void
    ) async throws -> PHAuthorizationStatus {
        let gate = AuthorizationRequestGate()
        let status = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation) else { return }
                guard !Task.isCancelled else {
                    gate.finish(.failure(CancellationError()))
                    return
                }
                requestAuthorization { status in gate.finish(.success(status)) }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
        // Cancellation may win just after PhotoKit delivered its answer.
        try Task.checkCancellation()
        return status
    }

    private final class AuthorizationRequestGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<PHAuthorizationStatus, Error>?
        private var result: Result<PHAuthorizationStatus, Error>?

        func install(_ continuation: CheckedContinuation<PHAuthorizationStatus, Error>) -> Bool {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func finish(_ result: Result<PHAuthorizationStatus, Error>) {
            lock.lock()
            guard self.result == nil else {
                lock.unlock()
                return
            }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
        }
    }

    @discardableResult
    static func save(
        _ url: URL,
        mediaKind: TaggedMediaKind,
        point: LocationPoint,
        undoBatch: PhotoEditUndoBatch? = nil, pairedVideoURL: URL? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        guard MetadataLocationWritePolicy.canWrite(point) else {
            throw SaveError.invalidLocation
        }
        return try await saveCopy(url, mediaKind: mediaKind, location: PhotoLibraryLocationFactory.location(for: point), undoBatch: undoBatch, pairedVideoURL: pairedVideoURL)
    }

    /// Import the already scrubbed copy as a new asset, explicitly clearing
    /// its library location as well as the GPS removed from the file.
    @discardableResult
    static func saveWithoutLocation(_ url: URL, mediaKind: TaggedMediaKind,
                                    undoBatch: PhotoEditUndoBatch? = nil) async throws -> String {
        try await saveCopy(url, mediaKind: mediaKind, location: nil, undoBatch: undoBatch)
    }

    private static func saveCopy(
        _ url: URL, mediaKind: TaggedMediaKind, location: CLLocation?, undoBatch: PhotoEditUndoBatch?,
        pairedVideoURL: URL? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        guard mediaKind != .rawPhoto else {
            throw SaveError.rawRequiresOriginalAsset
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let status = try await resolvedAuthorizationStatus(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw SaveError.denied
        }
        try Task.checkCancellation()
        let fingerprint = try undoBatch.map { _ in try PhotoSourceFingerprint.capture(at: url) }
        let pairedFingerprint = try pairedVideoURL.map { try PhotoSourceFingerprint.capture(at: $0) }
        if let pairedVideoURL { try await PhotoLibraryAssetReplacement.validateLivePhoto(photo: url, video: pairedVideoURL) }
        let creationTracker = CreationRequestTracker()
        try await PHPhotoLibrary.shared().performChanges {
            let request: PHAssetChangeRequest?
            switch mediaKind {
            case .photo:
                if let pairedVideoURL {
                    let creation = PHAssetCreationRequest.forAsset()
                    creation.addResource(with: .photo, fileURL: url, options: nil)
                    creation.addResource(with: .pairedVideo, fileURL: pairedVideoURL, options: nil)
                    request = creation
                } else { request = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url) }
            case .rawPhoto:
                request = nil
            case .video:
                request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            guard let request else { return }
            creationTracker.markCreated(identifier: request.placeholderForCreatedAsset?.localIdentifier)
            request.location = location
        }
        guard PhotoLibraryCreationRequestPolicy.allowsSuccess(
            requestWasCreated: creationTracker.requestWasCreated
        ) else {
            throw SaveError.creationRequestUnavailable
        }
        // Keep the committed ID even when cancellation arrives during Photos'
        // transaction. Temporary import files are never deletion targets.
        guard let identifier = creationTracker.identifier else { throw SaveError.creationRequestUnavailable }
        if let fingerprint {
            undoBatch?.recordExportedLibraryAsset(identifier: identifier,
                sourceFingerprint: fingerprint, location: location, pairedFingerprint: pairedFingerprint)
        }
        return identifier
    }

    static func replaceCurrentVersions(
        _ replacements: [PhotoLibraryReplacement], undoBatch: PhotoEditUndoBatch? = nil,
        beforeReplacement: PhotoLibraryReplacementConfirmation? = nil,
        progress: (@MainActor @Sendable (PhotoLibraryReplacementProgress) -> Void)? = nil
    ) async -> [UUID: PhotoReplacementOutcome] {
        guard !replacements.isEmpty else { return [:] }

        var outcomes: [UUID: PhotoReplacementOutcome] = [:]
        do { try PhotoLibraryReplacementBatchPolicy.validate(replacements) }
        catch {
            for replacement in replacements {
                outcomes[replacement.resultID] = .failure(error.localizedDescription)
            }
            return outcomes
        }
        let validReplacements = replacements.filter { replacement in
            guard MetadataLocationWritePolicy.canWrite(replacement.point) else {
                outcomes[replacement.resultID] = .failure(
                    ReplacementError.invalidLocation.localizedDescription
                )
                return false
            }
            return true
        }
        guard !validReplacements.isEmpty else { return outcomes }

        let status: PHAuthorizationStatus
        do {
            status = try await resolvedAuthorizationStatus(for: .readWrite)
        } catch is CancellationError {
            for replacement in validReplacements {
                outcomes[replacement.resultID] = .failure(
                    ReplacementError.cancelled.localizedDescription
                )
            }
            return outcomes
        } catch {
            for replacement in validReplacements {
                outcomes[replacement.resultID] = .failure(error.localizedDescription)
            }
            return outcomes
        }
        guard status == .authorized || status == .limited else {
            for replacement in validReplacements {
                outcomes[replacement.resultID] = .failure(
                    L10n.text("没有修改照片图库的权限")
                )
            }
            return outcomes
        }

        var stagedReplacements: [PhotoLibraryAssetReplacement.PreparedReplacement] = []
        var stagedResults: [(replacement: PhotoLibraryReplacement, message: String)] = []
        var directChanges: [PreparedDirectLibraryChange] = []
        await progress?(.preparing(completed: 0, total: validReplacements.count))
        for (index, replacement) in validReplacements.enumerated() {
            if Task.isCancelled {
                for item in validReplacements where outcomes[item.resultID] == nil {
                    outcomes[item.resultID] = .failure(ReplacementError.cancelled.localizedDescription)
                }
                return outcomes
            }

            do {
                switch try await prepareAuthorizedReplacement(replacement) {
                case .rendered(let prepared):
                    let snapshot = try await undoBatch?.prepareLibraryContent(prepared.asset)
                    directChanges.append(PreparedDirectLibraryChange(
                        replacement: replacement, asset: prepared.asset, output: prepared.output,
                        snapshot: snapshot, successMessage: L10n.text("已更新 Apple 照片当前版本")))
                case .recreate(let prepared):
                    let asset = try currentAsset(for: prepared)
                    try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                        expectedModificationDate: prepared.expectedModificationDate,
                        currentModificationDate: asset.modificationDate) {}
                    let staged: PhotoLibraryAssetReplacement.PreparedReplacement
                    if let profile = prepared.metadataProfile {
                        staged = try await PhotoLibraryAssetReplacement.prepareMetadata(
                            asset: asset, point: prepared.point, profile: profile)
                    } else {
                        guard let taggedURL = prepared.taggedURL else {
                            throw ReplacementError.taggedFileUnavailable
                        }
                        staged = try await PhotoLibraryAssetReplacement.prepareReplacement(
                            asset: asset, file: taggedURL,
                            location: PhotoLibraryLocationFactory.location(for: prepared.point))
                    }
                    let message = prepared.mediaKind == .video
                        ? L10n.text("已更新视频信息，画面和声音未改变。")
                        : asset.mediaSubtypes.contains(.photoLive)
                            ? L10n.text("已更新实况照片，动态和声音已保留。")
                            : L10n.text("已按原格式替换照片")
                    stagedReplacements.append(staged)
                    stagedResults.append((prepared, message))
                case .locationOnly(let prepared):
                    let snapshot = try undoBatch?.prepareLibraryLocation(prepared.asset)
                    directChanges.append(PreparedDirectLibraryChange(
                        replacement: replacement, asset: prepared.asset, output: nil,
                        snapshot: snapshot, successMessage: prepared.successMessage))
                }
            } catch is CancellationError {
                for item in validReplacements where outcomes[item.resultID] == nil {
                    outcomes[item.resultID] = .failure(ReplacementError.cancelled.localizedDescription)
                }
                return outcomes
            } catch {
                outcomes[replacement.resultID] = .failure(error.localizedDescription)
            }
            await progress?(.preparing(completed: index + 1, total: validReplacements.count))
        }
        guard !stagedReplacements.isEmpty || !directChanges.isEmpty else { return outcomes }
        let preparedDirectChanges = directChanges
        let journal = DirectLibraryCommitJournal()
        let commitCount = stagedReplacements.count + directChanges.count
        let hasRecreatedAssets = !stagedReplacements.isEmpty
        let confirmation: PhotoLibraryReplacementConfirmation = {
            try Task.checkCancellation()
            if hasRecreatedAssets { try await beforeReplacement?() }
            try Task.checkCancellation()
            progress?(.committing(total: commitCount))
        }
        let supplementalChanges: (@Sendable () throws -> (@Sendable () -> Void))?
        if preparedDirectChanges.isEmpty { supplementalChanges = nil }
        else { supplementalChanges = { try validatedDirectMutations(preparedDirectChanges) } }
        let onCommitted: @Sendable () -> Void = {
            // This must be synchronous and precede every readback await.
            for item in preparedDirectChanges {
                if let snapshot = item.snapshot { undoBatch?.recordLibrary(snapshot) }
            }
            journal.recordCommitted()
        }
        let committed = await PhotoLibraryAssetReplacement.commitPreparedBatch(
            stagedReplacements, undoBatch: undoBatch, beforeReplacement: confirmation,
            supplementalChanges: supplementalChanges, onCommitted: onCommitted,
            onFailure: { journal.recordFailure($0) })
        for (item, result) in zip(stagedResults, committed) {
            switch result {
            case .success:
                outcomes[item.replacement.resultID] = .success(item.message)
            case .failure(let error):
                outcomes[item.replacement.resultID] = .failure(error.localizedDescription)
            }
        }
        for item in preparedDirectChanges {
            if journal.didCommit {
                outcomes[item.replacement.resultID] = item.output == nil
                    ? .locationOnly(item.successMessage) : .success(item.successMessage)
            } else {
                let error = committed.compactMap { result -> Error? in
                    if case .failure(let error) = result { return error }
                    return nil
                }.first
                outcomes[item.replacement.resultID] = .failure(
                    error?.localizedDescription ?? journal.failureMessage
                        ?? ReplacementError.cannotEdit.localizedDescription)
            }
        }
        return outcomes
    }

    private static func validatedDirectMutations(
        _ items: [PreparedDirectLibraryChange]
    ) throws -> (@Sendable () -> Void) {
        // Check all selected versions and backups before issuing the first
        // change request; the returned mutation block cannot throw halfway.
        let assets = try items.map { item in
            let asset = try currentAsset(for: item.replacement)
            try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                expectedModificationDate: item.asset.modificationDate,
                currentModificationDate: asset.modificationDate) {}
            try item.snapshot?.validateCurrentVersion()
            return asset
        }
        return {
            for (item, asset) in zip(items, assets) {
                let request = PHAssetChangeRequest(for: asset)
                if let output = item.output { request.contentEditingOutput = output }
                request.location = PhotoLibraryLocationFactory.location(for: item.replacement.point)
            }
        }
    }

    private static func prepareAuthorizedReplacement(
        _ replacement: PhotoLibraryReplacement, sourceIsCurrent: Bool = false
    ) async throws -> PreparedLibraryUpdate {
        try Task.checkCancellation()
        let fetchResult = PHAsset.fetchAssets(
            withLocalIdentifiers: [replacement.assetIdentifier],
            options: nil
        )
        guard let asset = fetchResult.firstObject else {
            throw ReplacementError.assetUnavailable
        }
        // Location-only changes (including RAW and disabled writing fields)
        // must honor the same selected version as a content replacement.
        try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
            expectedModificationDate: replacement.expectedModificationDate,
            currentModificationDate: asset.modificationDate
        ) {}
        // Disabled fields can still have saved values. With all four switches
        // off, change only the Photos location, before any content preparation
        // or format-specific replacement (including video and Live Photos).
        if let profile = replacement.metadataProfile, !profile.hasEnabledWrittenInformation {
            guard asset.mediaType == (replacement.mediaKind == .video ? .video : .image) else {
                throw ReplacementError.mediaTypeMismatch
            }
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text("已更新位置，原片未改动。")
            ))
        }
        if replacement.mediaKind == .video {
            guard asset.mediaType == .video else {
                throw ReplacementError.mediaTypeMismatch
            }
            if replacement.metadataProfile != nil { return .recreate(replacement) }
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text("已更新视频位置，画质未改变")
            ))
        }
        guard asset.mediaType == .image else {
            throw ReplacementError.mediaTypeMismatch
        }
        if replacement.mediaKind == .rawPhoto {
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text("已更新 RAW 图库位置，RAW 原文件未修改")
            ))
        }

        // A PhotosPicker representation may be JPEG even when the actual
        // current asset is HEIC. Never use that preview to replace its content.
        if let profile = replacement.metadataProfile, !sourceIsCurrent {
            try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                expectedModificationDate: replacement.expectedModificationDate,
                currentModificationDate: asset.modificationDate) {}
            if asset.mediaSubtypes.contains(.photoLive)
                || PhotoLibraryAuxiliaryDataPolicy.usesLocationOnly(forAssetMediaSubtypes: asset.mediaSubtypes)
                || !asset.canPerform(.content) {
                return .recreate(replacement)
            }
            let input = try await contentEditingInput(for: asset)
            guard let sourceURL = input.fullSizeImageURL,
                  !PhotoLibraryOriginalImageSafetyPolicy.usesLocationOnly(forOriginalImageAt: sourceURL),
                  !PhotoLibraryPhotoRenderBudgetPolicy.usesLocationOnly(
                    pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight) else {
                return .recreate(replacement)
            }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShutterMap-CurrentMetadata-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let taggedURL = try await PhotoMetadataService.shared.writeLibraryResource(
                sourceURL: sourceURL, originalFilename: sourceURL.lastPathComponent,
                point: replacement.point, captureDate: asset.creationDate
                    ?? replacement.point.timestamp.addingTimeInterval(-TimeInterval(profile.cameraClockOffsetSeconds)),
                profile: profile, outputDirectory: directory)
            let currentReplacement = PhotoLibraryReplacement(resultID: replacement.resultID,
                assetIdentifier: replacement.assetIdentifier, taggedURL: taggedURL,
                point: replacement.point, mediaKind: replacement.mediaKind,
                expectedModificationDate: replacement.expectedModificationDate, metadataProfile: profile)
            let prepared = try await prepareAuthorizedReplacement(currentReplacement, sourceIsCurrent: true)
            // Rendered output owns its data; recreate must regenerate from the
            // library resources instead of retaining this temporary URL.
            if case .recreate = prepared { return .recreate(replacement) }
            return prepared
        }

        let isLivePhoto = asset.mediaSubtypes.contains(.photoLive)
        let canEditContent = asset.canPerform(.content)
        if PhotoLibraryPhotoUpdatePolicy.usesLocationOnly(
            hasTaggedFile: replacement.taggedURL != nil,
            isLivePhoto: isLivePhoto,
            canEditContent: canEditContent
        ) {
            let successMessage: String
            if replacement.taggedURL == nil {
                successMessage = L10n.text(
                    "已匹配并更新图库位置；原图格式与画质未改变"
                )
            } else if isLivePhoto {
                successMessage = L10n.text(
                    "已更新 Live Photo 图库位置；照片与动态部分均未重编码"
                )
            } else {
                successMessage = L10n.text(
                    "已更新图库位置；原图内容未改写"
                )
            }
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: successMessage
            ))
        }
        if PhotoLibraryAuxiliaryDataPolicy.usesLocationOnly(
            forAssetMediaSubtypes: asset.mediaSubtypes
        ) {
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text(
                    "已更新图库位置；原图内容未改写"
                )
            ))
        }

        if PhotoLibraryPhotoRenderBudgetPolicy.usesLocationOnly(
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        ) {
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text(
                    "已更新图库位置；原片尺寸较大，未重编码当前版本。含写入信息的副本可另行导出。"
                )
            ))
        }

        guard let taggedURL = replacement.taggedURL else {
            throw ReplacementError.taggedFileUnavailable
        }
        let taggedAccessed = taggedURL.startAccessingSecurityScopedResource()
        defer { if taggedAccessed { taggedURL.stopAccessingSecurityScopedResource() } }

        if PhotoLibraryRenderedFramePolicy.usesLocationOnly(
            frameCount: TaggedMediaContentTypeResolver.imageFrameCount(at: taggedURL)
        ) {
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text(
                    "已更新图库位置；多帧或多页原内容未重编码。含写入信息的副本可另行导出。"
                )
            ))
        }
        if PhotoLibraryAuxiliaryDataPolicy.usesLocationOnly(forImageAt: taggedURL) {
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text(
                    "已更新图库位置；原图内容未改写"
                )
            ))
        }
        try Task.checkCancellation()
        let input = try await contentEditingInput(for: asset)
        try Task.checkCancellation()
        if PhotoLibraryOriginalImageSafetyPolicy.usesLocationOnly(
            forOriginalImageAt: input.fullSizeImageURL
        ) {
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text(
                    "已更新图库位置；原图内容未改写"
                )
            ))
        }
        let output = PHContentEditingOutput(contentEditingInput: input)
        let strategy = PhotoLibraryContentUpdateStrategy.resolve(
            sourceType: TaggedMediaContentTypeResolver.imageType(at: taggedURL),
            supportedRenderedContentTypes: output.supportedRenderedContentTypes
        )
        if strategy == .recreate {
            return .recreate(replacement)
        }
        guard case .rendered(let outputType) = strategy else {
            return .locationOnly(PreparedLibraryLocation(
                replacement: replacement,
                asset: asset,
                successMessage: L10n.text("已更新位置；作者等信息请使用“导出副本”写入。")
            ))
        }

        // Location-only paths above never replace image content and need no
        // selected-content version. A cached PhotosPicker copy does: fetching a
        // new editing input must not authorize overwriting edits made meanwhile.
        try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
            expectedModificationDate: replacement.expectedModificationDate,
            currentModificationDate: asset.modificationDate
        ) {}
        let currentAsset = try currentAsset(for: replacement)
        let renderedURL = try output.renderedContentURL(for: outputType)
        do {
            try PhotoLibraryContentVersionPolicy.withUnchangedVersion(
                expectedModificationDate: replacement.expectedModificationDate,
                currentModificationDate: currentAsset.modificationDate
            ) {
                try PhotoLibraryRenderedPhotoWriter.write(
                    sourceURL: taggedURL,
                    destinationURL: renderedURL,
                    outputType: outputType,
                    preserveUprightEncoding: true
                )
            }
        } catch where PhotoLibraryRenderedPhotoWriter.requiresLocationOnlyFallback(after: error) {
            return .recreate(replacement)
        }

        let recipe = "ShutterMap metadata \(replacement.point.latitude),\(replacement.point.longitude)"
        output.adjustmentData = PHAdjustmentData(
            formatIdentifier: AppIdentity.photoAdjustmentFormatIdentifier,
            formatVersion: "1.0",
            data: Data(recipe.utf8)
        )
        return .rendered(PreparedLibraryReplacement(
            replacement: replacement,
            asset: asset,
            output: output
        ))
    }

    private static func currentAsset(for replacement: PhotoLibraryReplacement) throws -> PHAsset {
        guard let asset = PHAsset.fetchAssets(
            withLocalIdentifiers: [replacement.assetIdentifier],
            options: nil
        ).firstObject else {
            throw ReplacementError.assetUnavailable
        }
        return asset
    }

    static func contentEditingInput(for asset: PHAsset, handlesAdjustments: Bool = false) async throws -> PHContentEditingInput {
        try Task.checkCancellation()
        let transferred: TransferredContentEditingInput = try await PhotoLibraryBoundedRequest.value(
            timeoutNanoseconds: contentEditingInputTimeoutNanoseconds,
            timeoutError: ReplacementError.inputTimedOut
        ) { completion in
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = true
            options.canHandleAdjustmentData = { _ in handlesAdjustments }
            let requestID = asset.requestContentEditingInput(with: options) { input, info in
                if let error = info[PHContentEditingInputErrorKey] as? Error {
                    completion(.failure(error))
                } else if (info[PHContentEditingInputCancelledKey] as? Bool) == true {
                    completion(.failure(ReplacementError.cancelled))
                } else if let input {
                    completion(.success(TransferredContentEditingInput(value: input)))
                } else {
                    completion(.failure(ReplacementError.inputUnavailable))
                }
            }
            return {
                asset.cancelContentEditingInputRequest(requestID)
            }
        }
        try Task.checkCancellation()
        return transferred.value
    }

    /// Photos hands this Objective-C object to a one-shot completion handler.
    /// The box documents and confines that ownership transfer across the
    /// continuation; the value is only unwrapped by the awaiting task.
    private struct TransferredContentEditingInput: @unchecked Sendable {
        let value: PHContentEditingInput
    }

    private final class CreationRequestTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var created = false
        private var createdIdentifier: String?
        var identifier: String? { lock.withLock { createdIdentifier } }

        var requestWasCreated: Bool {
            lock.lock()
            defer { lock.unlock() }
            return created
        }

        func markCreated(identifier: String?) {
            lock.lock()
            created = true
            createdIdentifier = identifier
            lock.unlock()
        }
    }

    private final class RenderedCommitRequestTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var recordedResult: Result<Void, Error>?

        var result: Result<Void, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return recordedResult
        }

        func record(_ result: Result<Void, Error>) {
            lock.lock()
            recordedResult = result
            lock.unlock()
        }
    }

    /// Prepared outputs and their backups stay alive through the one batch
    /// transaction; they are never mutated while PhotoKit imports them.
    private struct PreparedDirectLibraryChange: @unchecked Sendable {
        let replacement: PhotoLibraryReplacement
        let asset: PHAsset
        let output: PHContentEditingOutput?
        let snapshot: PhotoEditUndoBatch.LibrarySnapshot?
        let successMessage: String
    }

    private final class DirectLibraryCommitJournal: @unchecked Sendable {
        private let lock = NSLock()
        private var committed = false
        private var failure: String?
        var didCommit: Bool { lock.withLock { committed } }
        var failureMessage: String? { lock.withLock { failure } }
        func recordCommitted() { lock.withLock { committed = true } }
        func recordFailure(_ error: Error) { lock.withLock { failure = error.localizedDescription } }
    }

    private struct PreparedLibraryReplacement {
        let replacement: PhotoLibraryReplacement
        let asset: PHAsset
        let output: PHContentEditingOutput
    }

    private struct PreparedLibraryLocation {
        let replacement: PhotoLibraryReplacement
        let asset: PHAsset
        let successMessage: String
    }

    private enum PreparedLibraryUpdate {
        case rendered(PreparedLibraryReplacement)
        case recreate(PhotoLibraryReplacement)
        case locationOnly(PreparedLibraryLocation)
    }

    private enum SaveError: LocalizedError {
        case denied
        case rawRequiresOriginalAsset
        case creationRequestUnavailable
        case invalidLocation

        var errorDescription: String? {
            switch self {
            case .denied:
                L10n.text("没有添加到照片图库的权限")
            case .rawRequiresOriginalAsset:
                L10n.text("RAW 的 XMP 旁车文件不能单独存入 Apple 照片")
            case .creationRequestUnavailable:
                L10n.text("无法创建照片图库项目，未存入 Apple 照片")
            case .invalidLocation:
                L10n.text("地点记录包含无效的时间、坐标或精度")
            }
        }
    }

    private enum ReplacementError: LocalizedError {
        case assetUnavailable
        case mediaTypeMismatch
        case livePhotoUnsupported
        case cannotEdit
        case taggedFileUnavailable
        case inputUnavailable
        case inputTimedOut
        case cancelled
        case invalidLocation

        var errorDescription: String? {
            switch self {
            case .assetUnavailable: L10n.text("找不到所选 Apple 照片")
            case .mediaTypeMismatch: L10n.text("所选媒体的类型发生变化，请重新选择")
            case .livePhotoUnsupported: L10n.text("Live Photo 暂不支持覆盖，请选择导出副本")
            case .cannotEdit: L10n.text("这张 Apple 照片不允许修改")
            case .taggedFileUnavailable: L10n.text("找不到已写入位置的照片副本")
            case .inputUnavailable: L10n.text("无法取得照片图库的编辑版本")
            case .inputTimedOut:
                L10n.text("载入 Apple 照片超时，已取消。请在“照片”中确认原片可用后重试。")
            case .cancelled: L10n.text("照片图库编辑已取消")
            case .invalidLocation:
                L10n.text("地点记录包含无效的时间、坐标或精度")
            }
        }
    }
}

/// One user-initiated batch: restore modified originals and delete only the
/// copies this batch successfully created. Backups are private and temporary;
/// failed or conflicting undo entries remain retryable.
final class PhotoEditUndoBatch: @unchecked Sendable {
    enum UndoError: LocalizedError {
        case changed, unavailable, alreadyRunning, overlappingLibraryItems
        var errorDescription: String? {
            switch self {
            case .changed: L10n.text("项目之后又被修改，未撤回，以保留新的更改。")
            case .unavailable: L10n.text("无法读取恢复信息，原件未修改。")
            case .alreadyRunning: L10n.text("正在撤回，请稍候。")
            case .overlappingLibraryItems: L10n.text("本批次的照片更改相互重叠，未撤回这些项目。")
            }
        }
    }

    final class FileSnapshot: @unchecked Sendable {
        let sourceURL: URL
        let backupURL: URL
        let originalFingerprint: PhotoSourceFingerprint
        private let accessed: Bool
        init(sourceURL: URL, backupURL: URL, originalFingerprint: PhotoSourceFingerprint) {
            self.sourceURL = sourceURL
            self.backupURL = backupURL
            self.originalFingerprint = originalFingerprint
            accessed = sourceURL.startAccessingSecurityScopedResource()
        }
        deinit {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
            try? FileManager.default.removeItem(at: backupURL)
        }
    }

    final class LibrarySnapshot: @unchecked Sendable {
        var identifier: String
        let location: CLLocation?
        let modificationDate: Date?
        // nil means a location-only edit. For content edits, .original is safe
        // only when Photos supplied no preceding adjustment recipe.
        enum Content {
            case original
            case edited(URL, PHAdjustmentData)
        }
        var content: Content?

        init(asset: PHAsset) throws {
            identifier = asset.localIdentifier
            location = asset.location
            modificationDate = asset.modificationDate
            guard let modificationDate,
                  modificationDate.timeIntervalSinceReferenceDate.isFinite else {
                throw UndoError.unavailable
            }
        }

        func validateCurrentVersion() throws {
            guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
                  current.modificationDate == modificationDate,
                  PhotoEditUndoBatch.sameLocation(current.location, location) else {
                throw UndoError.changed
            }
        }
    }

    final class ExportedFile: @unchecked Sendable {
        let url: URL
        let fingerprint: PhotoSourceFingerprint?
        private let accessURL: URL
        private let accessed: Bool
        init(url: URL, accessURL: URL?, trustedFingerprint: PhotoSourceFingerprint? = nil) {
            self.url = url
            self.accessURL = accessURL ?? url
            accessed = self.accessURL.startAccessingSecurityScopedResource()
            // Prefer a pre-move staged fingerprint when available so a race on
            // the public output path can never establish trust in another file.
            fingerprint = trustedFingerprint
                ?? (try? PhotoSourceFingerprint.capture(at: url, checksCancellation: false))
        }
        deinit { if accessed { accessURL.stopAccessingSecurityScopedResource() } }
    }

    struct ExportedLibraryAsset {
        let identifier: String
        let version: Date?
        let location: CLLocation?
        let sourceFingerprint: PhotoSourceFingerprint
        var pairedFingerprint: PhotoSourceFingerprint? = nil
    }

    private enum Target {
        case file(FileSnapshot, PhotoSourceFingerprint)
        case library(LibrarySnapshot, Date?, CLLocation?)
        case exportedFile(ExportedFile)
        case exportedLibrary(ExportedLibraryAsset)
        case recreatedLibrary(PhotoLibraryAssetReplacement.Change)
    }
    private struct Entry {
        let id: UUID
        let target: Target
        init(id: UUID = UUID(), target: Target) {
            self.id = id
            self.target = target
        }
        var libraryIdentifiers: Set<String> {
            switch target {
            case .library(let snapshot, _, _): [snapshot.identifier]
            case .exportedLibrary(let copy): [copy.identifier]
            case .recreatedLibrary(let change): [change.backup.original.identifier, change.current.identifier]
            default: []
            }
        }
    }
    struct LibraryVersion: @unchecked Sendable {
        let modificationDate: Date
        let location: CLLocation?
    }
    struct PreparedLibraryRestoration: @unchecked Sendable {
        let asset: PHAsset
        let snapshot: LibrarySnapshot
        let expectedVersion: Date
        let expectedLocation: CLLocation?
        let output: PHContentEditingOutput?

        func unchangedAsset() throws -> PHAsset {
            guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil).firstObject,
                  current.modificationDate == expectedVersion,
                  PhotoEditUndoBatch.sameLocation(current.location, expectedLocation) else { throw UndoError.changed }
            guard current.canPerform(.properties) else { throw UndoError.unavailable }
            if case .some = snapshot.content {
                guard current.canPerform(.content) else { throw UndoError.unavailable }
            }
            return current
        }

        func apply(to current: PHAsset) {
            let request = PHAssetChangeRequest(for: current)
            if case .original = snapshot.content { request.revertAssetContentToOriginal() }
            if let output { request.contentEditingOutput = output }
            request.location = snapshot.location
        }

        func validatedMutation() throws -> (@Sendable () -> Void) {
            let validated = PreparedLibraryRestoration(asset: try unchangedAsset(), snapshot: snapshot,
                expectedVersion: expectedVersion, expectedLocation: expectedLocation, output: output)
            return { validated.apply(to: validated.asset) }
        }

    }
    struct Report: Sendable {
        let restoredCount: Int
        let remainingCount: Int
        let errors: [String]
        var restoredLibraryVersions: [String: LibraryVersion] = [:]
        var libraryIdentifierChanges: [String: String] = [:]
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private struct CommittedLibraryRestoration {
        let modificationDate: Date?
    }
    private var committedLibraryRestorations: [UUID: CommittedLibraryRestoration] = [:]
    private var restoring = false
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShutterMap-Undo-\(UUID().uuidString)", isDirectory: true)

    var hasChanges: Bool { lock.withLock { !entries.isEmpty } }
    var changeCount: Int { lock.withLock { entries.count } }
    var retainedFileURLs: [URL] {
        lock.withLock {
            entries.flatMap { entry -> [URL] in
                switch entry.target {
                case .file(let snapshot, _):
                    return [snapshot.sourceURL, snapshot.backupURL]
                case .exportedFile(let copy):
                    return [copy.url]
                case .library(let snapshot, _, _):
                    if case .edited(let url, _) = snapshot.content { return [url] }
                    return []
                case .recreatedLibrary(let change):
                    return change.backup.resources.map(\.url)
                case .exportedLibrary:
                    return []
                }
            }
        }
    }
    deinit {
        // Location-only and export-only batches never create a backup folder.
        if FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func backupURL(extension suffix: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(suffix)
    }

    /// Call only after a verified exclusive install of a NEW output succeeds.
    func recordExportedFile(
        at url: URL,
        accessURL: URL? = nil,
        trustedFingerprint: PhotoSourceFingerprint? = nil
    ) {
        let copy = ExportedFile(url: url, accessURL: accessURL, trustedFingerprint: trustedFingerprint)
        lock.withLock { entries.append(Entry(target: .exportedFile(copy))) }
    }

    /// The identifier must come from this successful creation request's placeholder.
    func recordExportedLibraryAsset(identifier: String,
                                   sourceFingerprint: PhotoSourceFingerprint, location: CLLocation?,
                                   pairedFingerprint: PhotoSourceFingerprint? = nil) {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let asset = authorization == .authorized || authorization == .limited
            ? PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject : nil
        let copy = ExportedLibraryAsset(identifier: identifier, version: asset?.modificationDate,
            location: location, sourceFingerprint: sourceFingerprint, pairedFingerprint: pairedFingerprint)
        recordExportedLibraryAsset(copy)
    }

    func recordExportedLibraryAsset(_ copy: ExportedLibraryAsset) {
        lock.withLock { entries.append(Entry(target: .exportedLibrary(copy))) }
    }

    var replacementIdentifiers: [String: String] {
        lock.withLock {
            var result: [String: String] = [:]
            for entry in entries {
                if case .recreatedLibrary(let change) = entry.target {
                    result[change.backup.original.identifier] = change.current.identifier
                }
            }
            return result
        }
    }

    func recordRecreatedLibraryAsset(_ change: PhotoLibraryAssetReplacement.Change) {
        lock.withLock { entries.append(Entry(target: .recreatedLibrary(change))) }
    }

    func remapLibraryIdentifiers(_ changes: [String: String]) {
        lock.withLock {
            for index in entries.indices {
                switch entries[index].target {
                case .library(let snapshot, _, _):
                    if let identifier = changes[snapshot.identifier] { snapshot.identifier = identifier }
                case .recreatedLibrary(let change):
                    if let identifier = changes[change.current.identifier] { change.current.identifier = identifier }
                case .exportedLibrary(let copy):
                    if let identifier = changes[copy.identifier] {
                        entries[index] = Entry(id: entries[index].id, target: .exportedLibrary(.init(identifier: identifier,
                            version: copy.version, location: copy.location, sourceFingerprint: copy.sourceFingerprint, pairedFingerprint: copy.pairedFingerprint)))
                    }
                default: break
                }
            }
        }
    }

    func prepareFile(at sourceURL: URL, reading coordinatedURL: URL,
                     expectedFingerprint: PhotoSourceFingerprint) throws -> FileSnapshot {
        let backup = try backupURL(extension: sourceURL.pathExtension)
        let snapshot = FileSnapshot(sourceURL: sourceURL, backupURL: backup,
            originalFingerprint: expectedFingerprint)
        try FileManager.default.copyItem(at: coordinatedURL, to: backup)
        guard try PhotoSourceFingerprint.capture(at: backup) == expectedFingerprint else {
            throw PhotoFileReplacementError.sourceChanged
        }
        return snapshot
    }

    func recordFile(_ snapshot: FileSnapshot, writtenFingerprint: PhotoSourceFingerprint) {
        lock.withLock {
            if let index = entries.firstIndex(where: {
                if case .file(let old, _) = $0.target {
                    return old.sourceURL.standardizedFileURL == snapshot.sourceURL.standardizedFileURL
                }
                return false
            }), case .file(let first, _) = entries[index].target {
                entries[index] = Entry(target: .file(first, writtenFingerprint))
            } else { entries.append(Entry(target: .file(snapshot, writtenFingerprint))) }
        }
    }

    func prepareLibraryLocation(_ asset: PHAsset) throws -> LibrarySnapshot {
        try LibrarySnapshot(asset: asset)
    }

    func prepareLibraryContent(_ asset: PHAsset) async throws -> LibrarySnapshot {
        let snapshot = try LibrarySnapshot(asset: asset)
        let original = try await PhotoLibrarySaver.contentEditingInput(for: asset, handlesAdjustments: true)
        if let adjustment = original.adjustmentData {
            // Keep the existing rendered version AND its original recipe. A
            // revert-to-original request here would erase edits from other apps.
            let current = try await PhotoLibrarySaver.contentEditingInput(for: asset)
            guard let source = current.fullSizeImageURL,
                  let type = TaggedMediaContentTypeResolver.imageType(at: source),
                  let image = CGImageSourceCreateWithURL(source as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                  (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1 == 1 else {
                throw UndoError.unavailable
            }
            let output = PHContentEditingOutput(contentEditingInput: original)
            guard output.supportedRenderedContentTypes.contains(type) else { throw UndoError.unavailable }
            let backup = try backupURL(extension: source.pathExtension)
            try FileManager.default.copyItem(at: source, to: backup)
            snapshot.content = .edited(backup, adjustment)
        } else {
            snapshot.content = .original
        }
        try snapshot.validateCurrentVersion()
        return snapshot
    }

    func recordLibrary(_ snapshot: LibrarySnapshot) {
        let current = PHAsset.fetchAssets(withLocalIdentifiers: [snapshot.identifier], options: nil).firstObject
        lock.withLock {
            if let index = entries.firstIndex(where: {
                if case .library(let old, _, _) = $0.target { return old.identifier == snapshot.identifier }
                return false
            }), case .library(let first, _, _) = entries[index].target {
                // Retain the pre-batch location. If an earlier change only
                // touched location, a later content edit also needs its backup.
                if first.content == nil { first.content = snapshot.content }
                entries[index] = Entry(target: .library(first, current?.modificationDate, current?.location))
            } else {
                entries.append(Entry(target: .library(snapshot, current?.modificationDate, current?.location)))
            }
        }
    }

    /// A successful undo creates a new Photos modification date. Rebase only
    /// the nearest earlier entry for each restored asset, retaining its original
    /// backup and expected location. External changes never supply these tokens.
    func rebaseAfterUndo(_ versions: inout [String: LibraryVersion]) {
        lock.withLock {
            for index in entries.indices {
                switch entries[index].target {
                case .library(let snapshot, _, let location):
                    guard let version = versions.removeValue(forKey: snapshot.identifier),
                          Self.sameLocation(version.location, location) else { continue }
                    entries[index] = Entry(id: entries[index].id, target: .library(snapshot, version.modificationDate, location))
                case .exportedLibrary(let copy):
                    guard let version = versions.removeValue(forKey: copy.identifier),
                          Self.sameLocation(version.location, copy.location) else { continue }
                    entries[index] = Entry(id: entries[index].id, target: .exportedLibrary(.init(identifier: copy.identifier,
                        version: version.modificationDate, location: copy.location,
                        sourceFingerprint: copy.sourceFingerprint, pairedFingerprint: copy.pairedFingerprint)))
                case .recreatedLibrary(let change):
                    guard let version = versions.removeValue(forKey: change.current.identifier),
                          Self.sameLocation(version.location, change.current.location) else { continue }
                    change.current.modificationDate = version.modificationDate
                default: break
                }
            }
        }
    }

    static func sameLocation(_ lhs: CLLocation?, _ rhs: CLLocation?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs?, rhs?):
            return abs(lhs.coordinate.latitude - rhs.coordinate.latitude) < 0.000_000_01
                && abs(lhs.coordinate.longitude - rhs.coordinate.longitude) < 0.000_000_01
                && abs(lhs.altitude - rhs.altitude) < 0.01
        default: return false
        }
    }

    /// An asset's original and current identities belong to one undo step.
    /// Sharing either identity across steps requires ordered dependency handling,
    /// so those steps cannot safely enter one atomic Photos transaction.
    static func overlappingLibraryEntries(_ footprints: [Set<String>]) -> Set<Int> {
        var owners: [String: Int] = [:]
        var overlapping = Set<Int>()
        for (index, identifiers) in footprints.enumerated() {
            for identifier in identifiers {
                if let previous = owners[identifier] {
                    overlapping.insert(previous)
                    overlapping.insert(index)
                } else {
                    owners[identifier] = index
                }
            }
        }
        return overlapping
    }

    func undo() async -> Report {
        let pending: [Entry]? = lock.withLock {
            guard !restoring else { return nil }
            restoring = true
            return entries.reversed()
        }
        guard let pending else {
            return Report(restoredCount: 0, remainingCount: changeCount,
                          errors: [UndoError.alreadyRunning.localizedDescription])
        }
        defer { lock.withLock { restoring = false } }
        var restored = 0
        var errors: [String] = []
        var restoredLibraryVersions: [String: LibraryVersion] = [:]
        var identifierChanges: [String: String] = [:]
        let overlapping = Self.overlappingLibraryEntries(pending.map(\.libraryIdentifiers))
        if !overlapping.isEmpty { errors.append(UndoError.overlappingLibraryItems.localizedDescription) }
        var preparedUndos: [(Entry, PhotoLibraryAssetReplacement.PreparedUndo)] = []
        var preparedRestorations: [(Entry, PreparedLibraryRestoration)] = []
        var libraryCopies: [Entry] = []
        func complete(_ entry: Entry, state: PhotoLibraryAssetReplacement.State? = nil) {
            if let state, let version = state.modificationDate {
                restoredLibraryVersions[state.identifier] = LibraryVersion(
                    modificationDate: version, location: state.location)
            }
            // Verification or a confirmed deletion already succeeded. A late
            // cancellation must never cause this entry to run a second time.
            lock.withLock {
                entries.removeAll { $0.id == entry.id }
                committedLibraryRestorations.removeValue(forKey: entry.id)
            }
            restored += 1
        }
        func collectIdentifierChanges() {
            // A commit can succeed while any later readback fails. Publish
            // every committed identity without consuming its backup or entry.
            for entry in pending {
                if case .recreatedLibrary(let change) = entry.target {
                    identifierChanges.merge(change.committedUndoIdentifierChanges) { _, new in new }
                }
            }
        }
        for (index, entry) in pending.enumerated() {
            if Task.isCancelled { break }
            guard !overlapping.contains(index) else { continue }
            do {
                switch entry.target {
                case .file(let snapshot, let fingerprint):
                    try await PhotoMetadataService.shared.replaceOriginalFile(
                        at: snapshot.sourceURL, with: snapshot.backupURL,
                        expectedFingerprint: fingerprint,
                        expectedOutputFingerprint: snapshot.originalFingerprint)
                case .library(let snapshot, let version, let location):
                    if let verified = try committedLibraryVersion(entryID: entry.id, snapshot: snapshot) {
                        restoredLibraryVersions[snapshot.identifier] = verified
                        complete(entry)
                        continue
                    }
                    preparedRestorations.append((entry, try await prepareLibraryRestoration(
                        snapshot, expectedVersion: version, expectedLocation: location)))
                    continue
                case .recreatedLibrary(let change):
                    let prepared = try await change.prepareUndo()
                    if prepared.needsExchange {
                        preparedUndos.append((entry, prepared))
                    } else {
                        // A previous transaction restored this asset, and this
                        // preparation strictly verified its original resources.
                        complete(entry, state: prepared.expected)
                    }
                    continue
                case .exportedFile(let copy):
                    try deleteExportedFile(copy)
                case .exportedLibrary:
                    libraryCopies.append(entry)
                    continue
                }
                complete(entry)
            } catch is CancellationError {
                break
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        if (!preparedUndos.isEmpty || !preparedRestorations.isEmpty || !libraryCopies.isEmpty), !Task.isCancelled {
            let deletion = await prepareExportedLibraryDeletions(libraryCopies)
            for entry in libraryCopies where deletion.completed.contains(entry.id) { complete(entry) }
            errors += deletion.errors
            do {
                try Task.checkCancellation()
                if preparedUndos.isEmpty, preparedRestorations.isEmpty {
                    try await commitExportedLibraryDeletions(deletion.ready)
                } else {
                    // Recreated originals and verified exported copies enter
                    // one Photos transaction and one native deletion prompt.
                    let restorations = preparedRestorations.map { $0.1 }
                    let restorationRecords = preparedRestorations.map { ($0.0.id, $0.1) }
                    try await PhotoLibraryAssetReplacement.commitPreparedUndos(
                        preparedUndos.map { $0.1 }, additionalDeletions: deletion.ready.map { $0.asset },
                        supplementalChanges: {
                            let mutations = try restorations.map { try $0.validatedMutation() }
                            return { mutations.forEach { $0() } }
                        }, onCommitted: {
                            self.recordCommittedLibraryRestorations(restorationRecords)
                        })
                }
                // The core synchronously recorded every new identifier before
                // returning. Capture all of them before the first readback await.
                collectIdentifierChanges()
                for item in deletion.ready { complete(item.entry) }
                for (entry, prepared) in preparedRestorations {
                    do {
                        guard let version = try committedLibraryVersion(entryID: entry.id, snapshot: prepared.snapshot) else {
                            throw UndoError.unavailable
                        }
                        restoredLibraryVersions[prepared.asset.localIdentifier] = version
                        complete(entry)
                    } catch { errors.append(error.localizedDescription) }
                }
                for (entry, prepared) in preparedUndos {
                    do {
                        let state = try await prepared.change.verifyCommittedUndo()
                        complete(entry, state: state)
                    } catch {
                        // A failed readback retains this entry and its backup;
                        // other committed members can still verify independently.
                        if !(error is CancellationError) { errors.append(error.localizedDescription) }
                    }
                }
            } catch is CancellationError { /* Keep every uncommitted entry. */ }
            catch { errors.append(error.localizedDescription) }
        }
        collectIdentifierChanges()
        return Report(restoredCount: restored, remainingCount: changeCount, errors: errors,
                      restoredLibraryVersions: restoredLibraryVersions, libraryIdentifierChanges: identifierChanges)
    }

    private func deleteExportedFile(_ copy: ExportedFile) throws {
        try Task.checkCancellation()
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: copy.url, options: .forDeleting,
                                      error: &coordinationError) { url in
            result = Result {
                var fileState = stat()
                let status = url.withUnsafeFileSystemRepresentation { path in
                    guard let path else { return Int32(-1) }
                    return lstat(path, &fileState)
                }
                if status != 0, errno == ENOENT,
                   FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) {
                    return // Already deleted; don't block earlier undo steps.
                }
                guard let fingerprint = copy.fingerprint else { throw UndoError.unavailable }
                guard try PhotoSourceFingerprint.capture(at: url) == fingerprint else { throw UndoError.changed }
                try Task.checkCancellation()
                try FileManager.default.removeItem(at: url)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw UndoError.unavailable }
        try result.get()
    }

    private struct PreparedExportedLibraryDeletion {
        let entry: Entry
        let asset: PHAsset
    }

    /// Record only the immediate commit observation, before any asynchronous
    /// resource readback. A missing version is retained as unavailable; a retry
    /// must never learn a fresh version that could belong to an external edit.
    private func recordCommittedLibraryRestorations(_ prepared: [(UUID, PreparedLibraryRestoration)]) {
        let observations = prepared.map { id, item in
            (id, CommittedLibraryRestoration(modificationDate:
                PHAsset.fetchAssets(withLocalIdentifiers: [item.asset.localIdentifier], options: nil)
                    .firstObject?.modificationDate))
        }
        lock.withLock {
            for (id, observation) in observations { committedLibraryRestorations[id] = observation }
        }
    }

    private func committedLibraryVersion(entryID: UUID, snapshot: LibrarySnapshot) throws -> LibraryVersion? {
        guard let committed = lock.withLock({ committedLibraryRestorations[entryID] }) else { return nil }
        guard let expectedVersion = committed.modificationDate,
              let current = PHAsset.fetchAssets(withLocalIdentifiers: [snapshot.identifier], options: nil).firstObject,
              current.modificationDate == expectedVersion,
              Self.sameLocation(current.location, snapshot.location) else { throw UndoError.unavailable }
        return LibraryVersion(modificationDate: expectedVersion, location: current.location)
    }

    private func prepareExportedLibraryDeletions(_ candidates: [Entry]) async
        -> (completed: Set<UUID>, ready: [PreparedExportedLibraryDeletion], errors: [String]) {
        var completed: Set<UUID> = []
        var errors: [String] = []
        var ready: [PreparedExportedLibraryDeletion] = []
        guard !candidates.isEmpty else { return (completed, ready, errors) }
        do {
            let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else { throw UndoError.unavailable }
            for entry in candidates {
                try Task.checkCancellation()
                guard case .exportedLibrary(let copy) = entry.target else { continue }
                do {
                    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [copy.identifier], options: nil).firstObject else {
                        // Missing under limited access can mean hidden, not deleted.
                        if status == .authorized { completed.insert(entry.id); continue }
                        throw UndoError.unavailable
                    }
                    guard Self.sameLocation(asset.location, copy.location) else { throw UndoError.changed }
                    if let version = copy.version {
                        guard asset.modificationDate == version else { throw UndoError.changed }
                    } else {
                        // Add-only permission cannot read the initial version.
                        // On undo, verify the original bytes and absence of edits
                        // before accepting a freshly authorized asset version.
                        let resources = PHAssetResource.assetResources(for: asset)
                        guard !asset.isFavorite, !asset.isHidden,
                              !resources.contains(where: { $0.type == .adjustmentData }),
                              let resource = resources.first(where: { $0.type == .photo || $0.type == .video }),
                              try await PhotoSourceFingerprint.capture(resource: resource) == copy.sourceFingerprint else {
                            throw UndoError.changed
                        }
                    }
                    if let expected = copy.pairedFingerprint {
                        let resources = PHAssetResource.assetResources(for: asset).filter { $0.type == .pairedVideo }
                        guard resources.count == 1,
                              try await PhotoSourceFingerprint.capture(resource: resources[0]) == expected else {
                            throw UndoError.changed
                        }
                    }
                    guard asset.modificationDate != nil, asset.canPerform(.delete) else { throw UndoError.unavailable }
                    ready.append(PreparedExportedLibraryDeletion(entry: entry, asset: asset))
                } catch is CancellationError { throw CancellationError() }
                catch { errors.append(error.localizedDescription) }
            }
        } catch is CancellationError { /* Keep uncommitted entries for retry. */ }
        catch { errors.append(error.localizedDescription) }
        return (completed, ready, errors)
    }

    private func commitExportedLibraryDeletions(_ ready: [PreparedExportedLibraryDeletion]) async throws {
        guard !ready.isEmpty else { return }
        try Task.checkCancellation()
        let tracker = UndoCommitTracker()
        let assetsToDelete = ready.map(\.asset)
        try await PHPhotoLibrary.shared().performChanges {
            do {
                for asset in assetsToDelete {
                    guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil).firstObject,
                          current.modificationDate == asset.modificationDate,
                          Self.sameLocation(current.location, asset.location) else { throw UndoError.changed }
                }
                PHAssetChangeRequest.deleteAssets(assetsToDelete as NSArray)
                tracker.record(.success(()))
            } catch { tracker.record(.failure(error)) }
        }
        guard let result = tracker.result else { throw UndoError.unavailable }
        try result.get()
    }

    private func prepareLibraryRestoration(_ snapshot: LibrarySnapshot, expectedVersion: Date?,
                                           expectedLocation: CLLocation?) async throws -> PreparedLibraryRestoration {
        let status = try await PhotoLibrarySaver.resolvedAuthorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw UndoError.unavailable }
        guard let expectedVersion else { throw UndoError.changed }
        func unchangedAsset() throws -> PHAsset {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [snapshot.identifier], options: nil).firstObject,
                  asset.modificationDate == expectedVersion,
                  Self.sameLocation(asset.location, expectedLocation) else { throw UndoError.changed }
            return asset
        }
        let asset = try unchangedAsset()
        var restoredOutput: PHContentEditingOutput?
        if case .edited(let backup, let adjustment) = snapshot.content {
            let input = try await PhotoLibrarySaver.contentEditingInput(for: asset, handlesAdjustments: true)
            let output = PHContentEditingOutput(contentEditingInput: input)
            guard let type = TaggedMediaContentTypeResolver.imageType(at: backup),
                  output.supportedRenderedContentTypes.contains(type) else { throw UndoError.unavailable }
            let rendered = try output.renderedContentURL(for: type)
            try FileManager.default.copyItem(at: backup, to: rendered)
            output.adjustmentData = adjustment
            restoredOutput = output
        }
        try Task.checkCancellation()
        _ = try unchangedAsset()
        return PreparedLibraryRestoration(asset: asset, snapshot: snapshot, expectedVersion: expectedVersion,
            expectedLocation: expectedLocation, output: restoredOutput)
    }

    private final class UndoCommitTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<Void, Error>?
        var result: Result<Void, Error>? { lock.withLock { value } }
        func record(_ result: Result<Void, Error>) { lock.withLock { value = result } }
    }
}


/// History for the current imported selection. Empty/failed operations don't
/// replace earlier entries, and a partially undone operation stays on top.
@MainActor @Observable
final class PhotoEditUndoHistory {
    private(set) var batches: [PhotoEditUndoBatch] = []
    private(set) var isUndoing = false
    var currentBatch: PhotoEditUndoBatch? { batches.last(where: \.hasChanges) }
    var hasChanges: Bool { currentBatch != nil }
    var operationCount: Int { batches.filter(\.hasChanges).count }

    func register(_ batch: PhotoEditUndoBatch) {
        guard batch.hasChanges, !batches.contains(where: { $0 === batch }) else { return }
        batches.append(batch)
    }

    func undo() async -> PhotoEditUndoBatch.Report {
        guard !isUndoing else {
            return .init(restoredCount: 0, remainingCount: currentBatch?.changeCount ?? 0,
                         errors: [PhotoEditUndoBatch.UndoError.alreadyRunning.localizedDescription])
        }
        guard let batch = currentBatch else {
            return .init(restoredCount: 0, remainingCount: 0, errors: [])
        }
        isUndoing = true
        defer { isUndoing = false }
        let report = await batch.undo()
        applyUndoReport(report, from: batch)
        return report
    }

    /// Identity updates include committed members whose readback failed. Only
    /// verified members carry version tokens that can authorize an earlier step.
    func applyUndoReport(_ report: PhotoEditUndoBatch.Report, from batch: PhotoEditUndoBatch) {
        var versions = report.restoredLibraryVersions
        if let index = batches.firstIndex(where: { $0 === batch }) {
            for earlier in batches[..<index] { earlier.remapLibraryIdentifiers(report.libraryIdentifierChanges) }
            for earlier in batches[..<index].reversed() {
                earlier.rebaseAfterUndo(&versions)
                if versions.isEmpty { break }
            }
        }
        batches = batches.filter(\.hasChanges)
    }
}
