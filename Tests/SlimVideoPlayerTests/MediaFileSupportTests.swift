@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import UniformTypeIdentifiers
import XCTest

@testable import SlimVideoPlayer

final class MediaFileSupportTests: XCTestCase {
    func testKindRecognizesVideoExtensions() {
        XCTAssertEqual(MediaFileSupport.kind(for: URL(fileURLWithPath: "/tmp/clip.mp4")), .video)
        XCTAssertEqual(MediaFileSupport.kind(for: URL(fileURLWithPath: "/tmp/clip.mov")), .video)
        XCTAssertEqual(MediaFileSupport.kind(for: URL(fileURLWithPath: "/tmp/CLIP.MOV")), .video)
    }

    func testKindRecognizesImageExtensions() {
        XCTAssertEqual(MediaFileSupport.kind(for: URL(fileURLWithPath: "/tmp/a.jpg")), .image)
        XCTAssertEqual(MediaFileSupport.kind(for: URL(fileURLWithPath: "/tmp/a.jpeg")), .image)
        XCTAssertEqual(MediaFileSupport.kind(for: URL(fileURLWithPath: "/tmp/a.png")), .image)
    }

    func testKindRejectsUnsupportedExtensions() {
        XCTAssertNil(MediaFileSupport.kind(for: URL(fileURLWithPath: "/tmp/a.avi")))
        XCTAssertNil(MediaFileSupport.kind(for: URL(fileURLWithPath: "/tmp/a.mkv")))
        XCTAssertFalse(MediaFileSupport.isSupported(URL(fileURLWithPath: "/tmp/a.txt")))
    }

    func testAllowedContentTypesIncludeQuickTimeAndMpeg4() {
        XCTAssertTrue(MediaFileSupport.allowedContentTypes.contains(.quickTimeMovie))
        XCTAssertTrue(MediaFileSupport.allowedContentTypes.contains(.mpeg4Movie))
    }

    func testQuickTimeMovieLoadsAndReverseDecodesLikeMpeg4() async throws {
        for (fileType, ext) in [(AVFileType.mov, "mov"), (AVFileType.mp4, "mp4")] {
            let url = try await Self.writeSampleVideo(fileType: fileType, ext: ext)
            defer { try? FileManager.default.removeItem(at: url) }

            XCTAssertEqual(MediaFileSupport.kind(for: url), .video, ext)

            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration).seconds
            XCTAssertEqual(duration, 1.0, accuracy: 0.05, ext)

            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first, ext)
            let frameRate = try await track.load(.nominalFrameRate)
            XCTAssertEqual(Double(frameRate), 30, accuracy: 0.5, ext)

            let frames = try await ReverseFrameDecoder.decode(url: url, start: 0, end: 1)
            XCTAssertEqual(frames.count, 30, ext)
            XCTAssertEqual(frames.map(\.time), frames.map(\.time).sorted(), ext)
            let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(frames[0].sampleBuffer))
            XCTAssertEqual(CVPixelBufferGetWidth(buffer), 64, ext)
            XCTAssertEqual(CVPixelBufferGetHeight(buffer), 64, ext)
        }
    }

    func testReverseDecodeKeepsUnrotatedFrameSize() async throws {
        let url = try await Self.writeSampleVideo(
            fileType: .mp4,
            ext: "mp4",
            width: 64,
            height: 32
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let frames = try await ReverseFrameDecoder.decode(url: url, start: 0, end: 1)
        let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(frames[0].sampleBuffer))
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), 64)
        XCTAssertEqual(CVPixelBufferGetHeight(buffer), 32)
    }

    func testQuadrantSamplerTreatsBitmapFirstRowAsTop() throws {
        let width = 32
        let height = 32
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<(height / 2) {
            for x in 0..<(width / 2) {
                let offset = (y * width + x) * 4
                pixels[offset] = 255
                pixels[offset + 1] = 255
                pixels[offset + 2] = 255
                pixels[offset + 3] = 255
            }
        }
        let image = pixels.withUnsafeMutableBytes { raw -> CGImage? in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }
            return context.makeImage()
        }
        let cgImage = try XCTUnwrap(image)
        XCTAssertEqual(brightestQuadrant(of: cgImage), 0)
    }

    func testReverseDecodeMatchesPlayerOrientation() async throws {
        let encodedWidth = 64
        let encodedHeight = 32
        // 90° counterclockwise, shifted into positive coordinates. Display size swaps.
        let transform = CGAffineTransform(
            a: 0, b: 1, c: -1, d: 0, tx: CGFloat(encodedHeight), ty: 0
        )
        let url = try await Self.writeSampleVideo(
            fileType: .mp4,
            ext: "mp4",
            width: encodedWidth,
            height: encodedHeight,
            transform: transform,
            pattern: .topLeftQuadrantWhite
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let displayed = try await generator.image(
            at: CMTime(value: 8, timescale: 30)
        ).image

        let frames = try await ReverseFrameDecoder.decode(url: url, start: 0, end: 1)
        XCTAssertEqual(frames.count, 30)
        let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(frames[0].sampleBuffer))
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), displayed.width)
        XCTAssertEqual(CVPixelBufferGetHeight(buffer), displayed.height)
        XCTAssertEqual(
            brightestQuadrant(of: buffer),
            brightestQuadrant(of: displayed)
        )
    }

    /// Writes a 1 second, 30 fps H.264 clip in the given container.
    private static func writeSampleVideo(
        fileType: AVFileType,
        ext: String,
        width: Int = 64,
        height: Int = 64,
        transform: CGAffineTransform = .identity,
        pattern: SamplePattern = .grayRamp
    ) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("slim-test-\(UUID().uuidString)")
            .appendingPathExtension(ext)

        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
            ]
        )
        input.transform = transform
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        XCTAssertTrue(writer.startWriting(), writer.error?.localizedDescription ?? "")
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pixelBuffer)
            let buffer = try XCTUnwrap(pixelBuffer)
            CVPixelBufferLockBaseAddress(buffer, [])
            switch pattern {
            case .grayRamp:
                memset(
                    CVPixelBufferGetBaseAddress(buffer),
                    Int32(frame * 8),
                    CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
                )
            case .topLeftQuadrantWhite:
                fillTopLeftQuadrantWhite(buffer)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let time = CMTime(value: CMTimeValue(frame), timescale: 30)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: time))
        }

        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        return url
    }
}

private enum SamplePattern {
    case grayRamp
    case topLeftQuadrantWhite
}

private func fillTopLeftQuadrantWhite(_ buffer: CVPixelBuffer) {
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
        let row = bytes.advanced(by: y * bytesPerRow)
        for x in 0..<width {
            let white = x < width / 2 && y < height / 2
            let value: UInt8 = white ? 255 : 0
            let pixel = x * 4
            row[pixel] = value
            row[pixel + 1] = value
            row[pixel + 2] = value
            row[pixel + 3] = 255
        }
    }
}

/// 0 top-left, 1 top-right, 2 bottom-left, 3 bottom-right. Row 0 is the top.
private func brightestQuadrant(of image: CGImage) -> Int {
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    return pixels.withUnsafeMutableBytes { raw in
        guard let context = CGContext(
            data: raw.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return -1
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = raw.bindMemory(to: UInt8.self)
        return brightestQuadrant(width: width, height: height) { x, y in
            let offset = (y * width + x) * 4
            return (Int(bytes[offset]) + Int(bytes[offset + 1]) + Int(bytes[offset + 2])) / 3
        }
    }
}

private func brightestQuadrant(of buffer: CVPixelBuffer) -> Int {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)

    if CVPixelBufferIsPlanar(buffer),
       let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        return brightestQuadrant(width: width, height: height) { x, y in
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            return Int(row[x])
        }
    }

    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return -1 }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    return brightestQuadrant(width: width, height: height) { x, y in
        let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        let pixel = x * 4
        return (Int(row[pixel]) + Int(row[pixel + 1]) + Int(row[pixel + 2])) / 3
    }
}

private func brightestQuadrant(
    width: Int,
    height: Int,
    sample: (Int, Int) -> Int
) -> Int {
    let centers = [
        (width / 4, height / 4),
        ((width * 3) / 4, height / 4),
        (width / 4, (height * 3) / 4),
        ((width * 3) / 4, (height * 3) / 4),
    ]
    let scores = centers.map { center in
        var total = 0
        var count = 0
        for dy in -1...1 {
            for dx in -1...1 {
                let x = min(max(center.0 + dx, 0), width - 1)
                let y = min(max(center.1 + dy, 0), height - 1)
                total += sample(x, y)
                count += 1
            }
        }
        return total / max(count, 1)
    }
    return scores.enumerated().max { $0.element < $1.element }?.offset ?? -1
}
