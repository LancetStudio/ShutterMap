import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

private enum ReviewSampleError: Error {
    case invalidArguments
    case cannotReadImage
    case cannotCreateDestination
    case cannotFinalizeImage
    case cannotCreatePixelBuffer
    case cannotCreateVideoWriter
    case cannotStartVideoWriter
    case cannotAppendVideoFrame
}

private let captureDateText = "2026:08:01 09:29:07"
private let captureDateISO8601 = "2026-08-01T01:29:07Z"

private func writeJPEG(from sourceURL: URL, to outputURL: URL) throws -> CGImage {
    guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw ReviewSampleError.cannotReadImage
    }
    guard let destination = CGImageDestinationCreateWithURL(
        outputURL as CFURL,
        UTType.jpeg.identifier as CFString,
        1,
        nil
    ) else {
        throw ReviewSampleError.cannotCreateDestination
    }

    let properties: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: 0.92,
        kCGImagePropertyOrientation: 1,
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: captureDateText,
            kCGImagePropertyExifDateTimeDigitized: captureDateText,
            kCGImagePropertyExifUserComment: "Synthetic App Review sample for ShutterMap"
        ],
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFDateTime: captureDateText,
            kCGImagePropertyTIFFMake: "Lancet Studio",
            kCGImagePropertyTIFFModel: "ShutterMap Review Sample"
        ]
    ]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
        throw ReviewSampleError.cannotFinalizeImage
    }
    return image
}

private func makePixelBuffer(from image: CGImage, width: Int, height: Int) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attributes: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true
    ]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attributes as CFDictionary,
        &pixelBuffer
    )
    guard status == kCVReturnSuccess, let pixelBuffer else {
        throw ReviewSampleError.cannotCreatePixelBuffer
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    guard let context = CGContext(
        data: CVPixelBufferGetBaseAddress(pixelBuffer),
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
    ) else {
        throw ReviewSampleError.cannotCreatePixelBuffer
    }

    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let sourceAspect = CGFloat(image.width) / CGFloat(image.height)
    let targetAspect = CGFloat(width) / CGFloat(height)
    let drawRect: CGRect
    if sourceAspect > targetAspect {
        let drawHeight = CGFloat(width) / sourceAspect
        drawRect = CGRect(x: 0, y: (CGFloat(height) - drawHeight) / 2, width: CGFloat(width), height: drawHeight)
    } else {
        let drawWidth = CGFloat(height) * sourceAspect
        drawRect = CGRect(x: (CGFloat(width) - drawWidth) / 2, y: 0, width: drawWidth, height: CGFloat(height))
    }
    context.draw(image, in: drawRect)
    return pixelBuffer
}

private func writeMOV(from image: CGImage, to outputURL: URL) async throws {
    let width = 1280
    let height = 720
    let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
    let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
    )
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
    )
    guard writer.canAdd(input) else {
        throw ReviewSampleError.cannotCreateVideoWriter
    }
    writer.add(input)

    let creationDate = AVMutableMetadataItem()
    creationDate.identifier = .quickTimeMetadataCreationDate
    creationDate.dataType = kCMMetadataBaseDataType_UTF8 as String
    creationDate.value = captureDateISO8601 as NSString
    writer.metadata = [creationDate]

    guard writer.startWriting() else {
        throw writer.error ?? ReviewSampleError.cannotStartVideoWriter
    }
    writer.startSession(atSourceTime: .zero)

    let pixelBuffer = try makePixelBuffer(from: image, width: width, height: height)
    let frameRate: Int32 = 30
    let frameCount = 90
    for frame in 0..<frameCount {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(5))
        }
        let presentationTime = CMTime(value: CMTimeValue(frame), timescale: frameRate)
        guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
            throw writer.error ?? ReviewSampleError.cannotAppendVideoFrame
        }
    }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else {
        throw writer.error ?? ReviewSampleError.cannotStartVideoWriter
    }
}

@main
private enum GenerateReviewSampleMedia {
    static func main() async throws {
        guard CommandLine.arguments.count == 4 else {
            throw ReviewSampleError.invalidArguments
        }
        let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let jpegURL = URL(fileURLWithPath: CommandLine.arguments[2])
        let movURL = URL(fileURLWithPath: CommandLine.arguments[3])
        let image = try writeJPEG(from: sourceURL, to: jpegURL)
        try await writeMOV(from: image, to: movURL)
        print("Generated review JPEG and MOV with capture time \(captureDateISO8601)")
    }
}

