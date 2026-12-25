import AVFoundation
import CoreMedia
import Foundation

/// Safe synchronous bridge for calling macOS 14+ async `AVFoundation` loading APIs from
/// Rust Rayon worker threads (never blocks MainActor).
private final class SendableResultBox<T: Sendable>: @unchecked Sendable {
    var result: Result<T, Error>?
}

private func runBlocking<T: Sendable>(
    _ operation: @escaping @Sendable () async throws -> T
) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = SendableResultBox<T>()
    Task.detached(priority: .userInitiated) {
        do {
            box.result = .success(try await operation())
        } catch {
            box.result = .failure(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    switch box.result! {
    case .success(let value):
        return value
    case .failure(let error):
        throw error
    }
}

/// Native macOS `ForeignMediaDecoder` backed by modern macOS 14+ `AVFoundation` / `CoreAudio`.
///
/// Decodes MOV/MP4 (H.264, HEVC, ProRes) and WAV/MP3/AAC/AIFF directly to mono `Float32` PCM
/// at the Rust sync core's target analysis sample rate (default 8 kHz) using CoreAudio's
/// hardware-accelerated resampling and downmixing.
public final class AVFoundationMediaDecoder: ForeignMediaDecoder, @unchecked Sendable {
    public static let supportedExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mxf", "mts", "m2ts",
        "wav", "bwf", "mp3", "aac", "m4a", "aif", "aiff", "caf", "flac"
    ]

    public static let audioOnlyExtensions: Set<String> = [
        "wav", "bwf", "mp3", "aac", "m4a", "aif", "aiff", "caf", "flac"
    ]

    public init() {}

    public func probe(path: String) throws -> FfiMediaMetadata {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            throw FfiError.Io(message: "File not found: \(path)")
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let fsCreation = (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date)
        let fsCreationUnix = fsCreation.map { Int64($0.timeIntervalSince1970) }

        return try runBlocking {
            let asset = AVURLAsset(
                url: url,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
            )
            let cmDuration = try await asset.load(.duration)
            let durationSec = CMTimeGetSeconds(cmDuration)
            guard durationSec.isFinite, durationSec > 0 else {
                throw FfiError.Decode(
                    message: "Invalid or zero duration for \(url.lastPathComponent)"
                )
            }

            // Video frame rate (if camera clip)
            var detectedFps: FfiFrameRate? = nil
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            if let videoTrack = videoTracks.first {
                let nominal = Double(try await videoTrack.load(.nominalFrameRate))
                if nominal > 0 {
                    detectedFps = Self.mapFrameRate(nominal)
                }
            }

            // Audio format properties (sample rate & channel count)
            var sampleRate: UInt32 = 48_000
            var channels: UInt16 = 2
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            if let audioTrack = audioTracks.first {
                let formatDescriptions = try await audioTrack.load(.formatDescriptions)
                if let cmDesc = formatDescriptions.first,
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(cmDesc)?.pointee
                {
                    if asbd.mSampleRate > 0 {
                        sampleRate = UInt32(asbd.mSampleRate.rounded())
                    }
                    if asbd.mChannelsPerFrame > 0 {
                        channels = UInt16(asbd.mChannelsPerFrame)
                    }
                }
            }

            // Prefer container creationDate metadata over filesystem mtime when available
            var creationUnix = fsCreationUnix
            if let creationItem = try? await asset.load(.creationDate),
               let metaDate = try? await creationItem.load(.dateValue)
            {
                creationUnix = Int64(metaDate.timeIntervalSince1970)
            }

            return FfiMediaMetadata(
                path: path,
                fileSize: fileSize,
                sampleRate: sampleRate,
                channels: channels,
                durationSeconds: durationSec,
                frameRate: detectedFps,
                startTimecodeSeconds: nil,
                creationTimestampUnix: creationUnix
            )
        }
    }

    public func decodeMonoPcm(path: String, targetSampleRate: UInt32) throws -> [Float] {
        let url = URL(fileURLWithPath: path)
        return try runBlocking {
            let asset = AVURLAsset(
                url: url,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
            )
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard !audioTracks.isEmpty else {
                throw FfiError.Decode(message: "No audio tracks found in \(url.lastPathComponent)")
            }

            let cmDuration = try await asset.load(.duration)
            let reader: AVAssetReader
            do {
                reader = try AVAssetReader(asset: asset)
            } catch {
                throw FfiError.Decode(
                    message: "AVAssetReader init failed for \(url.lastPathComponent): \(error.localizedDescription)"
                )
            }

            let outputSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Double(targetSampleRate),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]

            let output = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: outputSettings
            )
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                throw FfiError.Decode(
                    message: "Cannot attach audio mix output for \(url.lastPathComponent)"
                )
            }
            reader.add(output)

            guard reader.startReading() else {
                let reason = reader.error?.localizedDescription ?? "unknown AVAssetReader error"
                throw FfiError.Decode(
                    message: "AVAssetReader failed to start for \(url.lastPathComponent): \(reason)"
                )
            }

            let estDuration = CMTimeGetSeconds(cmDuration)
            let estSamples = estDuration.isFinite && estDuration > 0
                ? Int((estDuration * Double(targetSampleRate)).rounded()) + 1024
                : 65_536
            var samples: [Float] = []
            samples.reserveCapacity(estSamples)

            while reader.status == .reading {
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    break
                }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    continue
                }

                var lengthAtOffset = 0
                var totalLength = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                let status = CMBlockBufferGetDataPointer(
                    blockBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &dataPointer
                )
                guard status == kCMBlockBufferNoErr, let ptr = dataPointer, totalLength > 0 else {
                    continue
                }

                let floatCount = totalLength / MemoryLayout<Float>.size
                ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
                    let buf = UnsafeBufferPointer(start: floatPtr, count: floatCount)
                    samples.append(contentsOf: buf)
                }
            }

            if reader.status == .failed {
                let reason = reader.error?.localizedDescription ?? "unknown decode error"
                throw FfiError.Decode(
                    message: "AVAssetReader failed mid-stream for \(url.lastPathComponent): \(reason)"
                )
            }

            return samples
        }
    }

    private static func mapFrameRate(_ fps: Double) -> FfiFrameRate? {
        let candidates: [(FfiFrameRate, Double)] = [
            (.fps23976, 24_000.0 / 1001.0),
            (.fps24, 24.0),
            (.fps25, 25.0),
            (.fps2997, 30_000.0 / 1001.0),
            (.fps30, 30.0),
            (.fps50, 50.0),
            (.fps5994, 60_000.0 / 1001.0),
            (.fps60, 60.0),
        ]
        guard let best = candidates.min(by: { abs($0.1 - fps) < abs($1.1 - fps) }),
              abs(best.1 - fps) < 0.08
        else {
            return nil
        }
        return best.0
    }
}
