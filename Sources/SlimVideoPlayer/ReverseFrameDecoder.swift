@preconcurrency import AVFoundation
import CoreVideo

struct ReverseFrame: @unchecked Sendable {
    let sampleBuffer: CMSampleBuffer
    let time: Double
}

enum ReverseFrameDecoder {
    static func decode(
        url: URL,
        start: Double,
        end: Double
    ) async throws -> [ReverseFrame] {
        try await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw ReverseDecodeError.missingVideoTrack
            }

            async let loadedNaturalSize = track.load(.naturalSize)
            async let loadedTransform = track.load(.preferredTransform)
            async let loadedFrameRate = track.load(.nominalFrameRate)
            async let loadedDuration = asset.load(.duration)
            let naturalSize = try await loadedNaturalSize
            let preferredTransform = try await loadedTransform
            let nominalFrameRate = try await loadedFrameRate
            let assetDuration = try await loadedDuration

            let reader = try AVAssetReader(asset: asset)
            let outputSettings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String:
                    Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            ]
            // AVPlayer shows the track's preferredTransform. Reader samples stay
            // in encoded orientation, so bounce would otherwise turn the picture.
            let output: AVAssetReaderOutput
            if let composition = uprightVideoComposition(
                track: track,
                naturalSize: naturalSize,
                preferredTransform: preferredTransform,
                coveredDuration: coveredDuration(assetDuration, readingThrough: end),
                nominalFrameRate: nominalFrameRate
            ) {
                let compositionOutput = AVAssetReaderVideoCompositionOutput(
                    videoTracks: [track],
                    videoSettings: outputSettings
                )
                compositionOutput.videoComposition = composition
                compositionOutput.alwaysCopiesSampleData = true
                output = compositionOutput
            } else {
                let trackOutput = AVAssetReaderTrackOutput(
                    track: track,
                    outputSettings: outputSettings
                )
                trackOutput.alwaysCopiesSampleData = false
                output = trackOutput
            }

            guard reader.canAdd(output) else {
                throw ReverseDecodeError.cannotAddTrackOutput
            }
            reader.add(output)
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                end: CMTime(seconds: end, preferredTimescale: 600)
            )

            guard reader.startReading() else {
                throw reader.error ?? ReverseDecodeError.cannotStartReader
            }

            var frames: [ReverseFrame] = []
            while !Task.isCancelled,
                  let sampleBuffer = output.copyNextSampleBuffer() {
                guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else {
                    continue
                }
                let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                guard time.isFinite, time >= start, time <= end else { continue }
                frames.append(ReverseFrame(sampleBuffer: sampleBuffer, time: time))
            }

            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            if reader.status == .failed {
                throw reader.error ?? ReverseDecodeError.readingFailed
            }

            return frames.sorted { $0.time < $1.time }
        }.value
    }
}

/// A composition that renders the track the way AVPlayer displays it, or nil
/// when the encoded frames are already upright.
private func uprightVideoComposition(
    track: AVAssetTrack,
    naturalSize: CGSize,
    preferredTransform: CGAffineTransform,
    coveredDuration: CMTime,
    nominalFrameRate: Float
) -> AVMutableVideoComposition? {
    guard naturalSize.width > 1, naturalSize.height > 1 else { return nil }

    let transformed = CGRect(origin: .zero, size: naturalSize)
        .applying(preferredTransform)
        .standardized
    guard transformed.width > 1, transformed.height > 1 else { return nil }

    let translation = CGAffineTransform(
        translationX: -transformed.origin.x,
        y: -transformed.origin.y
    )
    let upright = translation.concatenating(preferredTransform)
    let isIdentity =
        abs(upright.a - 1) < 0.000_1
        && abs(upright.b) < 0.000_1
        && abs(upright.c) < 0.000_1
        && abs(upright.d - 1) < 0.000_1
        && abs(upright.tx) < 0.5
        && abs(upright.ty) < 0.5
    guard !isIdentity else { return nil }

    let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
    layerInstruction.setTransform(upright, at: .zero)

    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, duration: coveredDuration)
    instruction.layerInstructions = [layerInstruction]

    let composition = AVMutableVideoComposition()
    composition.renderSize = CGSize(
        width: evenVideoDimension(transformed.width),
        height: evenVideoDimension(transformed.height)
    )
    composition.frameDuration = CMTime(
        value: 1,
        timescale: CMTimeScale(max(1, Int(nominalFrameRate.rounded())))
    )
    composition.sourceTrackIDForFrameTiming = track.trackID
    composition.instructions = [instruction]
    return composition
}

private func coveredDuration(_ assetDuration: CMTime, readingThrough end: Double) -> CMTime {
    let assetSeconds = assetDuration.seconds
    let seconds = assetSeconds.isFinite && assetSeconds > 0
        ? max(assetSeconds, end)
        : max(end, 0)
    return CMTime(seconds: seconds, preferredTimescale: 600)
}

private func evenVideoDimension(_ value: CGFloat) -> Int {
    let rounded = max(2, Int(value.rounded()))
    return rounded.isMultiple(of: 2) ? rounded : rounded + 1
}

private enum ReverseDecodeError: LocalizedError {
    case missingVideoTrack
    case cannotAddTrackOutput
    case cannotStartReader
    case readingFailed

    var errorDescription: String? {
        switch self {
        case .missingVideoTrack:
            "The video does not contain a readable video track."
        case .cannotAddTrackOutput:
            "The reverse decoder could not configure its video output."
        case .cannotStartReader:
            "The reverse decoder could not start reading the video."
        case .readingFailed:
            "The reverse decoder stopped while reading the video."
        }
    }
}
