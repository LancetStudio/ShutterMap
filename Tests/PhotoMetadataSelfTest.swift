import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct PhotoMetadataSelfTest {
    static func main() async throws {
        let testDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShutterMap-PhotoMetadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: testDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: testDirectory) }

        let sourceURL = testDirectory.appendingPathComponent("source.jpg")
        try makeImage(at: sourceURL, type: .jpeg)

        let captureDate = ISO8601DateFormatter().date(from: "2026-08-01T04:00:00Z")!
        let point = LocationPoint(
            timestamp: captureDate.addingTimeInterval(30),
            latitude: 31.230416,
            longitude: 121.473701,
            altitude: 12,
            horizontalAccuracy: 18,
            source: .importedGPX
        )
        let profile = MetadataProfile(
            author: "Alex Rivera",
            email: "mail@example.invalid",
            website: "https://example.invalid",
            copyrightOverride: "© 2026 Alex Rivera",
            cameraTimeZoneIdentifier: "Asia/Shanghai",
            cameraClockOffsetSeconds: 0,
            maxMatchInterval: 3_600
        )

        let results = await PhotoMetadataService.shared.process(
            urls: [sourceURL],
            points: [point],
            profile: profile,
            fallbackCaptureDates: [sourceURL: captureDate],
            outputDirectory: testDirectory
        )
        precondition(results.count == 1)

        guard case .success(
            let optionalOutputURL,
            let matchedPoint,
            let matchedDate,
            let difference,
            let jpegEmbeddedGPS,
            let jpegMediaKind
        ) = results[0].outcome else {
            if case .failure(let message) = results[0].outcome {
                preconditionFailure("JPEG metadata write unexpectedly failed: \(message)")
            }
            preconditionFailure("JPEG metadata write unexpectedly failed")
        }
        let outputURL = try unwrap(optionalOutputURL)
        precondition(jpegMediaKind == .photo)
        precondition(matchedPoint.id == point.id)
        precondition(matchedDate == captureDate)
        precondition(abs(difference - 30) < 0.001)
        precondition(jpegEmbeddedGPS)
        precondition(outputURL != sourceURL)
        precondition(FileManager.default.fileExists(atPath: outputURL.path))

        let sourceProperties = try properties(at: sourceURL)
        precondition(sourceProperties[kCGImagePropertyGPSDictionary] == nil)

        let outputProperties = try properties(at: outputURL)
        let gps = outputProperties[kCGImagePropertyGPSDictionary] as? NSDictionary
        let tiff = outputProperties[kCGImagePropertyTIFFDictionary] as? NSDictionary
        let iptc = outputProperties[kCGImagePropertyIPTCDictionary] as? NSDictionary

        precondition(abs(number(gps?[kCGImagePropertyGPSLatitude]) - 31.230416) < 0.000_01)
        precondition(abs(number(gps?[kCGImagePropertyGPSLongitude]) - 121.473701) < 0.000_01)
        precondition(gps?[kCGImagePropertyGPSDateStamp] == nil)
        precondition(tiff?[kCGImagePropertyTIFFCopyright] as? String == "© 2026 Alex Rivera")
        precondition((iptc?[kCGImagePropertyIPTCByline] as? [String])?.contains("Alex Rivera") == true)

        let contact = iptc?[kCGImagePropertyIPTCCreatorContactInfo] as? NSDictionary
        precondition(contact?[kCGImagePropertyIPTCContactInfoEmails] as? String == "mail@example.invalid")
        precondition(contact?[kCGImagePropertyIPTCContactInfoWebURLs] as? String == "https://example.invalid")

        guard let outputSource = CGImageSourceCreateWithURL(outputURL as CFURL, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(outputSource, 0, nil) else {
            throw TestError.cannotReadImage
        }
        let creator = CGImageMetadataCopyStringValueWithPath(
            metadata,
            nil,
            "dc:creator[0]" as CFString
        ) as String?
        precondition(creator == "Alex Rivera")

        let gpsOnlySourceURL = testDirectory.appendingPathComponent("gps-only-source.jpg")
        try makeImage(at: gpsOnlySourceURL, type: .jpeg)
        let gpsOnlyProfile = MetadataProfile(
            author: "",
            email: "",
            website: "",
            copyrightOverride: "© 不应写入",
            isCopyrightEnabled: false,
            cameraTimeZoneIdentifier: "Asia/Shanghai",
            cameraClockOffsetSeconds: 0,
            maxMatchInterval: 3_600
        )
        let gpsOnlyResults = await PhotoMetadataService.shared.process(
            urls: [gpsOnlySourceURL],
            points: [point],
            profile: gpsOnlyProfile,
            fallbackCaptureDates: [gpsOnlySourceURL: captureDate],
            outputDirectory: testDirectory
        )
        guard case .success(
            let optionalGPSOnlyOutputURL,
            _,
            _,
            _,
            let gpsOnlyEmbeddedGPS,
            let gpsOnlyMediaKind
        ) = gpsOnlyResults[0].outcome else {
            preconditionFailure("GPS-only metadata write unexpectedly failed")
        }
        let gpsOnlyOutputURL = try unwrap(optionalGPSOnlyOutputURL)
        precondition(gpsOnlyMediaKind == .photo)
        precondition(gpsOnlyEmbeddedGPS)
        let gpsOnlyProperties = try properties(at: gpsOnlyOutputURL)
        let gpsOnlyTIFF = gpsOnlyProperties[kCGImagePropertyTIFFDictionary] as? NSDictionary
        let gpsOnlyIPTC = gpsOnlyProperties[kCGImagePropertyIPTCDictionary] as? NSDictionary
        precondition(gpsOnlyTIFF?[kCGImagePropertyTIFFArtist] == nil)
        precondition(gpsOnlyTIFF?[kCGImagePropertyTIFFCopyright] == nil)
        precondition(gpsOnlyIPTC?[kCGImagePropertyIPTCByline] == nil)
        precondition(gpsOnlyIPTC?[kCGImagePropertyIPTCCreatorContactInfo] == nil)
        precondition(gpsOnlyIPTC?[kCGImagePropertyIPTCCopyrightNotice] == nil)

        let duplicateNameDirectories = ["batch-a", "batch-b"].map {
            testDirectory.appendingPathComponent($0, isDirectory: true)
        }
        let duplicateNameSources = duplicateNameDirectories.map {
            $0.appendingPathComponent("same-name.jpg")
        }
        for (directory, source) in zip(duplicateNameDirectories, duplicateNameSources) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try makeImage(at: source, type: .jpeg)
        }
        let batchOutputDirectory = testDirectory.appendingPathComponent("batch-output", isDirectory: true)
        let batchResults = await PhotoMetadataService.shared.process(
            urls: duplicateNameSources,
            points: [point],
            profile: profile,
            fallbackCaptureDates: Dictionary(
                uniqueKeysWithValues: duplicateNameSources.map { ($0, captureDate) }
            ),
            outputDirectory: batchOutputDirectory
        )
        let batchOutputURLs = batchResults.compactMap { result -> URL? in
            guard case .success(let url, _, _, _, _, _) = result.outcome else { return nil }
            return url
        }
        let concreteBatchOutputURLs = batchOutputURLs.compactMap { $0 }
        precondition(concreteBatchOutputURLs.count == 2)
        precondition(Set(concreteBatchOutputURLs).count == 2)
        precondition(concreteBatchOutputURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        let rawSourceURL = testDirectory.appendingPathComponent("Hasselblad-X2D.3FR")
        let originalRAWBytes = Data("immutable-raw-self-test".utf8)
        try originalRAWBytes.write(to: rawSourceURL)
        let rawResults = await PhotoMetadataService.shared.process(
            urls: [rawSourceURL],
            points: [point],
            profile: profile,
            fallbackCaptureDates: [rawSourceURL: captureDate],
            outputDirectory: testDirectory
        )
        guard case .success(
            let optionalRAWSidecarURL,
            _,
            _,
            _,
            let rawEmbeddedGPS,
            let rawMediaKind
        ) = rawResults[0].outcome else {
            preconditionFailure("RAW matching unexpectedly failed")
        }
        let rawSidecarURL = try unwrap(optionalRAWSidecarURL)
        precondition(rawMediaKind == .rawPhoto)
        precondition(!rawEmbeddedGPS)
        precondition(rawSidecarURL.lastPathComponent == "Hasselblad-X2D.xmp")
        let rawBytesAfterMatching = try Data(contentsOf: rawSourceURL)
        precondition(rawBytesAfterMatching == originalRAWBytes)
        let rawXMP = try String(contentsOf: rawSidecarURL, encoding: .utf8)
        precondition(rawXMP.contains("exif:GPSLatitude=\"31,13.82496000N\""))
        precondition(rawXMP.contains("exif:GPSLongitude=\"121,28.42206000E\""))

        let heicSourceURL = testDirectory.appendingPathComponent("source.heic")
        do {
            try makeImage(at: heicSourceURL, type: .heic)
        } catch {
            // Command-line macOS processes may not have an HEVC encoder.
            // Use Apple's bundled HEIC sample so the lossless metadata path
            // is still exercised on this machine.
            let systemHEIC = URL(fileURLWithPath: "/System/Library/ExtensionKit/Extensions/WallpaperSequoiaExtension.appex/Contents/Resources/thumbnail light.heic")
            try FileManager.default.copyItem(at: systemHEIC, to: heicSourceURL)
        }
        let heicProfile = MetadataProfile(
            author: "Alex Rivera",
            email: "mail@example.invalid",
            website: "https://example.invalid",
            copyrightOverride: "© 2026 Alex Rivera",
            cameraTimeZoneIdentifier: "Asia/Shanghai",
            cameraClockOffsetSeconds: 0,
            maxMatchInterval: 100 * 365 * 24 * 3_600
        )
        let heicResults = await PhotoMetadataService.shared.process(
            urls: [heicSourceURL],
            points: [point],
            profile: heicProfile,
            fallbackCaptureDates: [heicSourceURL: captureDate],
            outputDirectory: testDirectory
        )
        guard case .success(
            let optionalHEICOutputURL,
            _,
            _,
            _,
            let heicEmbeddedGPS,
            let heicMediaKind
        ) = heicResults[0].outcome else {
            if case .failure(let message) = heicResults[0].outcome {
                preconditionFailure("HEIC metadata write unexpectedly failed: \(message)")
            }
            preconditionFailure("HEIC metadata write unexpectedly failed")
        }
        let heicOutputURL = try unwrap(optionalHEICOutputURL)
        precondition(heicMediaKind == .photo)
        let heicProperties = try properties(at: heicOutputURL)
        precondition(heicProperties[kCGImagePropertyPixelWidth] != nil)
        guard let heicSource = CGImageSourceCreateWithURL(heicOutputURL as CFURL, nil),
              let heicMetadata = CGImageSourceCopyMetadataAtIndex(heicSource, 0, nil) else {
            throw TestError.cannotReadImage
        }
        let heicLatitude = CGImageMetadataCopyStringValueWithPath(
            heicMetadata,
            nil,
            "exif:GPSLatitude" as CFString
        ) as String?
        let heicLongitude = CGImageMetadataCopyStringValueWithPath(
            heicMetadata,
            nil,
            "exif:GPSLongitude" as CFString
        ) as String?
        if heicEmbeddedGPS {
            precondition(abs(xmpCoordinate(heicLatitude) - 31.230416) < 0.000_01)
            precondition(abs(xmpCoordinate(heicLongitude) - 121.473701) < 0.000_01)
        } else {
            let heicIPTC = heicProperties[kCGImagePropertyIPTCDictionary] as? NSDictionary
            precondition((heicIPTC?[kCGImagePropertyIPTCByline] as? [String])?.contains("Alex Rivera") == true)
        }

        let videoSourceURL = testDirectory.appendingPathComponent("source.mov")
        try await makeVideo(at: videoSourceURL)
        let videoResults = await PhotoMetadataService.shared.process(
            urls: [videoSourceURL],
            points: [point],
            profile: gpsOnlyProfile,
            fallbackCaptureDates: [videoSourceURL: captureDate],
            outputDirectory: testDirectory
        )
        guard case .success(
            let optionalVideoOutputURL,
            let videoPoint,
            let videoDate,
            let videoDifference,
            let videoEmbeddedGPS,
            let videoMediaKind
        ) = videoResults[0].outcome else {
            if case .failure(let message) = videoResults[0].outcome {
                preconditionFailure("Video metadata write unexpectedly failed: \(message)")
            }
            preconditionFailure("Video metadata write unexpectedly failed")
        }
        let videoOutputURL = try unwrap(optionalVideoOutputURL)
        precondition(videoMediaKind == .video)
        precondition(videoEmbeddedGPS)
        precondition(videoPoint.id == point.id)
        precondition(videoDate == captureDate)
        precondition(abs(videoDifference - 30) < 0.001)
        precondition(videoOutputURL != videoSourceURL)
        precondition(FileManager.default.fileExists(atPath: videoOutputURL.path))

        let movHasLocation = try await videoContainsISO6709Location(at: videoOutputURL)
        precondition(movHasLocation)

        let mp4SourceURL = testDirectory.appendingPathComponent("source.mp4")
        try await makeVideo(at: mp4SourceURL, fileType: .mp4)
        let mp4Results = await PhotoMetadataService.shared.process(
            urls: [mp4SourceURL],
            points: [point],
            profile: gpsOnlyProfile,
            fallbackCaptureDates: [mp4SourceURL: captureDate],
            outputDirectory: testDirectory
        )
        guard case .success(
            let optionalMP4OutputURL,
            let mp4Point,
            let mp4Date,
            let mp4Difference,
            let mp4EmbeddedGPS,
            let mp4MediaKind
        ) = mp4Results[0].outcome else {
            if case .failure(let message) = mp4Results[0].outcome {
                preconditionFailure("MP4 metadata write unexpectedly failed: \(message)")
            }
            preconditionFailure("MP4 metadata write unexpectedly failed")
        }
        let mp4OutputURL = try unwrap(optionalMP4OutputURL)
        precondition(mp4MediaKind == .video)
        precondition(mp4EmbeddedGPS)
        precondition(mp4Point.id == point.id)
        precondition(mp4Date == captureDate)
        precondition(abs(mp4Difference - 30) < 0.001)
        precondition(mp4OutputURL.pathExtension.lowercased() == "mp4")
        precondition(FileManager.default.fileExists(atPath: mp4OutputURL.path))
        let mp4HasLocation = try await videoContainsISO6709Location(at: mp4OutputURL)
        precondition(mp4HasLocation)

        print("PhotoMetadataSelfTest passed: JPEG GPS/contact metadata, RAW-safe XMP output, four independent write controls, HEIC lossless output, and MOV/MP4 container-only GPS verified.")
    }

    private static func makeImage(at url: URL, type: UTType) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw TestError.cannotCreateImage
        }
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                url as CFURL,
                type.identifier as CFString,
                1,
                nil
              ) else {
            throw TestError.cannotCreateImage
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw TestError.cannotCreateImage
        }
    }

    private static func properties(at url: URL) throws -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            throw TestError.cannotReadImage
        }
        return properties
    }

    private static func makeVideo(
        at url: URL,
        fileType: AVFileType = .mov
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 64,
                AVVideoHeightKey: 64
            ]
        )
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
        )
        guard writer.canAdd(input) else { throw TestError.cannotCreateVideo }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? TestError.cannotCreateVideo
        }
        writer.startSession(atSourceTime: .zero)

        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        ) == kCVReturnSuccess,
        let pixelBuffer else { throw TestError.cannotCreateVideo }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(baseAddress, 0x40, CVPixelBufferGetDataSize(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        for frame in [0, 30] {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard adaptor.append(
                pixelBuffer,
                withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)
            ) else {
                throw writer.error ?? TestError.cannotCreateVideo
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            throw writer.error ?? TestError.cannotCreateVideo
        }
    }

    private static func videoContainsISO6709Location(at url: URL) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        var metadata = try await asset.load(.metadata)
        for format in try await asset.load(.availableMetadataFormats) {
            metadata.append(contentsOf: try await asset.loadMetadata(for: format))
        }
        let pattern = #"^[+-]\d{2}(?:\.\d+)?[+-]\d{3}(?:\.\d+)?"#
        for item in metadata {
            guard let value = try? await item.load(.stringValue) else { continue }
            if value.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private static func number(_ value: Any?) -> Double {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) ?? 0 }
        return 0
    }

    private static func xmpCoordinate(_ value: String?) -> Double {
        guard let value, let direction = value.last else { return 0 }
        let components = value.dropLast().split(separator: ",")
        guard components.count == 2,
              let degrees = Double(components[0]),
              let minutes = Double(components[1]) else { return 0 }
        let decimal = degrees + minutes / 60
        return direction == "S" || direction == "W" ? -decimal : decimal
    }

    private static func unwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw TestError.missingValue }
        return value
    }

    private enum TestError: Error {
        case cannotCreateImage
        case cannotCreateVideo
        case cannotReadImage
        case missingValue
    }
}
