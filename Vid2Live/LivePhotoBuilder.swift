import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum LivePhotoError: LocalizedError {
    case noVideoTrack
    case videoTooShort
    case imageGenerationFailed
    case imageWriteFailed
    case readerSetupFailed(String)
    case writerSetupFailed(String)
    case readerFailed(String)
    case writerFailed(String)
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "That file doesn't contain a video track."
        case .videoTooShort:
            return "That video is too short."
        case .imageGenerationFailed:
            return "Couldn't grab a frame from that video."
        case .imageWriteFailed:
            return "Couldn't write the still image."
        case .readerSetupFailed(let detail):
            return "Couldn't read the video: \(detail)"
        case .writerSetupFailed(let detail):
            return "Couldn't prepare the output: \(detail)"
        case .readerFailed(let detail):
            return "Reading the video failed: \(detail)"
        case .writerFailed(let detail):
            return "Writing the Live Photo failed: \(detail)"
        case .exportFailed(let detail):
            return "Trimming the video failed: \(detail)"
        }
    }
}

struct LivePhotoOutput {
    let stillImageURL: URL
    let videoURL: URL
    let keyImage: CGImage
}

private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    func store(_ error: Error) {
        lock.lock()
        if stored == nil { stored = error }
        lock.unlock()
    }

    var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// Builds the two files iOS needs for a Live Photo:
///  - a still image whose Apple maker note carries the asset identifier
///  - a QuickTime movie with the same identifier plus a still-image-time track
enum LivePhotoBuilder {
    static let maxDuration: Double = 3.0
    private static let timescale: CMTimeScale = 600

    static func make(from sourceURL: URL, keyTimeSeconds: Double, outputDirectory: URL) async throws -> LivePhotoOutput {
        let asset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else {
            throw LivePhotoError.noVideoTrack
        }

        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0.1 else {
            throw LivePhotoError.videoTooShort
        }

        let window = min(maxDuration, duration)
        let key = min(max(keyTimeSeconds, 0), max(duration - 0.05, 0))
        var start = key - window / 2
        start = min(max(start, 0), max(duration - window, 0))
        let stillOffset = min(max(key - start, 0), max(window - 0.05, 0))

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let identifier = UUID().uuidString
        let short = identifier.prefix(8)
        let stillURL = outputDirectory.appendingPathComponent("IMG_\(short).jpg")
        let trimmedURL = outputDirectory.appendingPathComponent("trimmed.mov")
        let movieURL = outputDirectory.appendingPathComponent("IMG_\(short).mov")

        let keyImage = try await renderStill(asset: asset, at: key)
        try writeStill(keyImage, identifier: identifier, to: stillURL)
        try await exportTrimmed(asset: asset, start: start, duration: window, to: trimmedURL)
        try await remux(trimmedURL: trimmedURL, stillOffset: stillOffset, identifier: identifier, to: movieURL)
        try? FileManager.default.removeItem(at: trimmedURL)

        return LivePhotoOutput(stillImageURL: stillURL, videoURL: movieURL, keyImage: keyImage)
    }

    // MARK: - Still image

    private static func renderStill(asset: AVAsset, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 4096, height: 4096)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 60)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 60)

        let time = CMTime(seconds: seconds, preferredTimescale: timescale)
        do {
            return try await generator.image(at: time).image
        } catch {
            throw LivePhotoError.imageGenerationFailed
        }
    }

    private static func writeStill(_ image: CGImage, identifier: String, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw LivePhotoError.imageWriteFailed
        }

        // Apple's maker note tag 0x11 (key "17") pairs the still with the movie.
        let makerApple: [String: Any] = ["17": identifier]
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.94,
            kCGImagePropertyMakerAppleDictionary: makerApple as CFDictionary,
            kCGImagePropertyOrientation: 1
        ]

        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw LivePhotoError.imageWriteFailed
        }
    }

    // MARK: - Trimmed clip

    private static func exportTrimmed(asset: AVAsset, start: Double, duration: Double, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)

        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw LivePhotoError.exportFailed("no export session available")
        }
        guard session.supportedFileTypes.contains(.mov) else {
            throw LivePhotoError.exportFailed("this video can't be exported as a .mov")
        }

        session.outputURL = url
        session.outputFileType = .mov
        session.shouldOptimizeForNetworkUse = false
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: timescale),
            duration: CMTime(seconds: duration, preferredTimescale: timescale)
        )

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously {
                continuation.resume()
            }
        }

        guard session.status == .completed else {
            throw LivePhotoError.exportFailed(session.error?.localizedDescription ?? "unknown error")
        }
    }

    // MARK: - Remux with Live Photo metadata

    private static func remux(trimmedURL: URL, stillOffset: Double, identifier: String, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)

        let asset = AVURLAsset(url: trimmedURL)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.metadata = metadataItems(identifier: identifier)

        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []

        for mediaType in [AVMediaType.video, AVMediaType.audio] {
            let tracks = try await asset.loadTracks(withMediaType: mediaType)
            for track in tracks {
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw LivePhotoError.readerSetupFailed("can't read \(mediaType.rawValue)")
                }
                reader.add(output)

                let input = AVAssetWriterInput(mediaType: mediaType, outputSettings: nil)
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else {
                    throw LivePhotoError.writerSetupFailed("can't write \(mediaType.rawValue)")
                }
                writer.add(input)
                pairs.append((output, input))
            }
        }

        guard !pairs.isEmpty else {
            throw LivePhotoError.noVideoTrack
        }

        let adaptor = try stillImageTimeAdaptor()
        guard writer.canAdd(adaptor.assetWriterInput) else {
            throw LivePhotoError.writerSetupFailed("can't add the still-image-time track")
        }
        writer.add(adaptor.assetWriterInput)

        guard writer.startWriting() else {
            throw LivePhotoError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        guard reader.startReading() else {
            writer.cancelWriting()
            throw LivePhotoError.readerFailed(reader.error?.localizedDescription ?? "startReading failed")
        }

        writer.startSession(atSourceTime: .zero)
        appendStillImageTime(adaptor, at: stillOffset)

        try await pump(pairs, reader: reader)

        if reader.status == .failed {
            writer.cancelWriting()
            throw LivePhotoError.readerFailed(reader.error?.localizedDescription ?? "unknown")
        }
        if writer.status == .failed {
            throw LivePhotoError.writerFailed(writer.error?.localizedDescription ?? "unknown")
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                continuation.resume()
            }
        }

        guard writer.status == .completed else {
            throw LivePhotoError.writerFailed(writer.error?.localizedDescription ?? "unknown")
        }
    }

    private static func pump(
        _ pairs: [(AVAssetReaderOutput, AVAssetWriterInput)],
        reader: AVAssetReader
    ) async throws {
        let box = FailureBox()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let group = DispatchGroup()
            let queue = DispatchQueue(label: "com.vid2live.copy", attributes: .concurrent)

            for (output, input) in pairs {
                group.enter()
                input.requestMediaDataWhenReady(on: queue) {
                    while input.isReadyForMoreMediaData {
                        if let sample = output.copyNextSampleBuffer() {
                            if !input.append(sample) {
                                box.store(LivePhotoError.writerFailed(
                                    input.error?.localizedDescription ?? "append failed"
                                ))
                                reader.cancelReading()
                                input.markAsFinished()
                                group.leave()
                                return
                            }
                        } else {
                            input.markAsFinished()
                            group.leave()
                            return
                        }
                    }
                }
            }

            group.notify(queue: queue) {
                if let error = box.error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Metadata

    private static func metadataItems(identifier: String) -> [AVMetadataItem] {
        func item(_ key: String, _ value: String) -> AVMetadataItem {
            let metadata = AVMutableMetadataItem()
            metadata.keySpace = .quickTimeMetadata
            metadata.key = key as NSString
            metadata.value = value as NSString
            metadata.dataType = "com.apple.metadata.datatype.UTF-8"
            return metadata
        }

        return [
            item("com.apple.quicktime.content.identifier", identifier),
            item("com.apple.quicktime.live-photo.auto", "1"),
            item("com.apple.quicktime.full-frame-rate-playback-intent", "0"),
            item("com.apple.quicktime.live-photo.vitality-score", "1.000000"),
            item("com.apple.quicktime.live-photo.vitality-scoring-version", "0")
        ]
    }

    private static func stillImageTimeAdaptor() throws -> AVAssetWriterInputMetadataAdaptor {
        let specification: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                "com.apple.metadata.datatype.int8"
        ]

        var formatDescription: CMMetadataFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            kCFAllocatorDefault,
            kCMMetadataFormatType_Boxed,
            [specification] as CFArray,
            &formatDescription
        )

        guard status == noErr, let formatDescription else {
            throw LivePhotoError.writerSetupFailed("metadata description error \(status)")
        }

        let input = AVAssetWriterInput(
            mediaType: .metadata,
            outputSettings: nil,
            sourceFormatHint: formatDescription
        )
        input.expectsMediaDataInRealTime = false
        return AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
    }

    private static func appendStillImageTime(_ adaptor: AVAssetWriterInputMetadataAdaptor, at seconds: Double) {
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = "com.apple.quicktime.still-image-time" as NSString
        item.value = NSNumber(value: 0)
        item.dataType = "com.apple.metadata.datatype.int8"

        let group = AVTimedMetadataGroup(
            items: [item],
            timeRange: CMTimeRange(
                start: CMTime(seconds: seconds, preferredTimescale: timescale),
                duration: CMTime(value: 1, timescale: timescale)
            )
        )

        _ = adaptor.append(group)
        adaptor.assetWriterInput.markAsFinished()
    }
}
