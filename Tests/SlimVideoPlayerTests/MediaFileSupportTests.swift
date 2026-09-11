@preconcurrency import AVFoundation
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
        }
    }

    /// Writes a 1 second, 30 fps, 64x64 H.264 clip in the given container.
    private static func writeSampleVideo(
        fileType: AVFileType, ext: String
    ) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("slim-test-\(UUID().uuidString)")
            .appendingPathExtension(ext)

        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 64,
                AVVideoHeightKey: 64,
            ]
        )
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64,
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
            memset(
                CVPixelBufferGetBaseAddress(buffer),
                Int32(frame * 8),
                CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
            )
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
