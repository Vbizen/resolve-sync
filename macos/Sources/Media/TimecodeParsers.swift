import AVFoundation
import CoreMedia
import Foundation

/// Pure-Swift embedded SMPTE & Broadcast Wave timecode parsers extracted from `AVFoundationMediaDecoder`.
///
/// Covers:
/// 1. QuickTime / MP4 `tmcd` & `tc64` timecode tracks (Canon, ProRes, Blackmagic, Panasonic, Nikon, DJI, GoPro)
/// 2. Sony XAVC-S / XAVC-HS / XAVC-S-I `<NonRealTimeMeta><LtcChangeTable>` (both `*M01.XML` sidecar and
///    in-container ISO-BMFF box scan skipping `mdat` via `seek()`)
/// 3. Broadcast Wave Format (`bext`) `TimeReferenceLow/High` (Zoom, Sound Devices, Tascam)
/// 4. Generic SMPTE `HH:MM:SS:FF` / `HH:MM:SS;FF` string parsing
public enum TimecodeParsers {
    /// Reads the first timecode sample from a QuickTime/MP4 `tmcd` or `tc64` track in < 1 ms.
    public static func readQuickTimeTimecodeSeconds(
        asset: AVURLAsset,
        track: AVAssetTrack,
        fallbackFps: FfiFrameRate?
    ) -> Double? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }

        guard let sampleBuffer = output.copyNextSampleBuffer(),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else {
            return nil
        }

        let cmFrameDur = CMTimeCodeFormatDescriptionGetFrameDuration(formatDesc)
        var frameDurSec = CMTimeGetSeconds(cmFrameDur)
        if !frameDurSec.isFinite || frameDurSec <= 0 {
            frameDurSec = FrameRateFormatting.frameDurationSeconds(for: fallbackFps) ?? 0
        }
        guard frameDurSec.isFinite, frameDurSec > 0 else { return nil }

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
        guard status == kCMBlockBufferNoErr, let ptr = dataPointer, totalLength >= 4 else {
            return nil
        }

        let bytes = UnsafeRawBufferPointer(start: ptr, count: totalLength)
        let subType = CMFormatDescriptionGetMediaSubType(formatDesc)
        let frameNumber: Int64
        if subType == kCMTimeCodeFormatType_TimeCode64, totalLength >= 8 {
            var raw: UInt64 = 0
            for i in 0..<8 {
                raw = (raw << 8) | UInt64(bytes[i])
            }
            frameNumber = Int64(bitPattern: raw)
        } else {
            var raw: UInt32 = 0
            for i in 0..<4 {
                raw = (raw << 8) | UInt32(bytes[i])
            }
            frameNumber = Int64(Int32(bitPattern: raw))
        }

        guard frameNumber >= 0 else { return nil }
        let seconds = Double(frameNumber) * frameDurSec
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    /// Reads Sony XAVC-S / XAVC-HS / XAVC-S-I SMPTE timecode from `<NonRealTimeMeta><LtcChangeTable>`
    /// (used by Sony FX3, FX30, A7S III, A7 IV, A1, ZV-E1, FX6 where AVFoundation sees no `tmcd` track).
    /// Safe to run on OS worker threads; skips `mdat` via `seek()` (< 0.5 ms even on 50+ GB 4K60 files).
    public static func readSonyNonRealTimeMetaTimecodeSeconds(
        url: URL,
        fallbackFps: FfiFrameRate?
    ) -> Double? {
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        for suffix in ["M01.XML", "M01.xml"] {
            let sidecar = dir.appendingPathComponent("\(stem)\(suffix)")
            if let text = try? String(contentsOf: sidecar, encoding: .utf8),
               let tc = parseSonyLtcChangeTable(xml: text, fallbackFps: fallbackFps)
            {
                return tc
            }
        }

        guard let handle = try? FileHandle(forReadingFrom: url),
              let fileSize = try? handle.seekToEnd(),
              fileSize >= 16
        else {
            return nil
        }
        defer { try? handle.close() }

        let needle = Data("<LtcChangeTable".utf8)
        let closeNeedle = Data("</LtcChangeTable>".utf8)

        func scanSlice(at fileOffset: UInt64, length: Int) -> Double? {
            guard length > 0, fileOffset < fileSize else { return nil }
            let clamped = Int(min(UInt64(length), fileSize - fileOffset))
            guard (try? handle.seek(toOffset: fileOffset)) != nil,
                  let data = try? handle.read(upToCount: clamped),
                  let startRange = data.range(of: needle)
            else {
                return nil
            }
            let endIdx: Data.Index
            if let closeRange = data.range(of: closeNeedle, in: startRange.lowerBound..<data.endIndex) {
                endIdx = closeRange.upperBound
            } else {
                endIdx = min(data.endIndex, startRange.lowerBound + 2048)
            }
            let snippet = String(decoding: data[startRange.lowerBound..<endIdx], as: UTF8.self)
            return parseSonyLtcChangeTable(xml: snippet, fallbackFps: fallbackFps)
        }

        var offset: UInt64 = 0
        var boxCount = 0
        while offset + 8 <= fileSize && boxCount < 64 {
            boxCount += 1
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let hdr = try? handle.read(upToCount: 8),
                  hdr.count == 8
            else {
                break
            }
            let hBytes = [UInt8](hdr)
            let size32 = readUInt32BE(hBytes, at: 0)
            let boxType = String(bytes: hBytes[4..<8], encoding: .ascii) ?? ""

            var headerSize: UInt64 = 8
            var boxSize: UInt64
            if size32 == 1 {
                guard offset + 16 <= fileSize,
                      let extHdr = try? handle.read(upToCount: 8),
                      extHdr.count == 8
                else {
                    break
                }
                headerSize = 16
                boxSize = readUInt64BE([UInt8](extHdr), at: 0)
            } else if size32 == 0 {
                boxSize = fileSize - offset
            } else {
                boxSize = UInt64(size32)
            }

            guard boxSize >= headerSize, boxSize <= fileSize - offset else {
                break
            }

            if boxType != "mdat" && boxType != "free" && boxType != "skip" && boxType != "wide" {
                let payloadOffset = offset + headerSize
                let payloadLen = boxSize - headerSize
                let maxWindow: UInt64 = 2_097_152 // 2 MB
                if payloadLen <= maxWindow {
                    if let tc = scanSlice(at: payloadOffset, length: Int(payloadLen)) {
                        return tc
                    }
                } else {
                    if let tc = scanSlice(at: payloadOffset, length: 262_144) {
                        return tc
                    }
                    let tailStart = payloadOffset + payloadLen - maxWindow
                    if let tc = scanSlice(at: tailStart, length: Int(maxWindow)) {
                        return tc
                    }
                }
            }

            offset += boxSize
        }

        return nil
    }

    /// Parses Sony `<LtcChangeTable tcFps="..." halfStep="...">` reversed-BCD `LtcChange` value.
    public static func parseSonyLtcChangeTable(
        xml: String,
        fallbackFps: FfiFrameRate?
    ) -> Double? {
        guard let tableStart = xml.range(of: "<LtcChangeTable"),
              let tableTagEnd = xml.range(of: ">", range: tableStart.lowerBound..<xml.endIndex)
        else {
            return nil
        }
        let tableHeader = String(xml[tableStart.lowerBound..<tableTagEnd.upperBound])
        let tcFpsVal = extractXmlAttribute("tcFps", from: tableHeader).flatMap(Int.init)
        let halfStep = extractXmlAttribute("halfStep", from: tableHeader)?.lowercased() == "true"

        var chosenValue: String? = nil
        var searchStart = tableTagEnd.upperBound
        while let tagStart = xml.range(of: "<LtcChange", range: searchStart..<xml.endIndex),
              let tagEnd = xml.range(of: ">", range: tagStart.lowerBound..<xml.endIndex)
        {
            let tag = String(xml[tagStart.lowerBound..<tagEnd.upperBound])
            searchStart = tagEnd.upperBound
            guard let val = extractXmlAttribute("value", from: tag), val.count == 8 else {
                continue
            }
            let fc = extractXmlAttribute("frameCount", from: tag)
            let status = extractXmlAttribute("status", from: tag)?.lowercased()
            if fc == "0" {
                chosenValue = val
                break
            }
            if chosenValue == nil && status != "end" {
                chosenValue = val
            }
        }

        guard let hex = chosenValue, hex.count == 8 else { return nil }
        let chars = Array(hex)
        guard let b0 = UInt8(String(chars[0..<2]), radix: 16),
              let b1 = UInt8(String(chars[2..<4]), radix: 16),
              let b2 = UInt8(String(chars[4..<6]), radix: 16),
              let b3 = UInt8(String(chars[6..<8]), radix: 16)
        else {
            return nil
        }

        let isDropFrame = (b0 & 0x40) != 0
        let ffBase = Int64(((b0 >> 4) & 0x03) * 10 + (b0 & 0x0F))
        let oddHalfStep = (b1 & 0x80) != 0
        let ss = Int64(((b1 >> 4) & 0x07) * 10 + (b1 & 0x0F))
        let mm = Int64(((b2 >> 4) & 0x07) * 10 + (b2 & 0x0F))
        let hh = Int64(((b3 >> 4) & 0x03) * 10 + (b3 & 0x0F))
        guard hh < 24, mm < 60, ss < 60 else { return nil }

        let effectiveFps: FfiFrameRate
        if let fps = fallbackFps {
            effectiveFps = fps
        } else {
            switch tcFpsVal {
            case 24: effectiveFps = .fps23976
            case 25: effectiveFps = halfStep ? .fps50 : .fps25
            case 30: effectiveFps = halfStep ? .fps5994 : .fps2997
            case 50: effectiveFps = .fps50
            case 60: effectiveFps = .fps5994
            default: effectiveFps = .fps23976
            }
        }

        guard let frameDurSec = FrameRateFormatting.frameDurationSeconds(for: effectiveFps) else {
            return nil
        }
        let nominal = Int64(FrameRateFormatting.nominalInt(for: effectiveFps))
        guard nominal > 0 else { return nil }

        let ff: Int64
        if halfStep && (nominal == 50 || nominal == 60) {
            ff = ffBase * 2 + (oddHalfStep ? 1 : 0)
        } else {
            ff = ffBase
        }
        guard ff < nominal else { return nil }

        var totalFrames = ((hh * 60 + mm) * 60 + ss) * nominal + ff
        if isDropFrame && (nominal == 30 || nominal == 60) {
            let dropPerMin: Int64 = (nominal == 60) ? 4 : 2
            let totalMinutes = hh * 60 + mm
            let dropped = dropPerMin * (totalMinutes - totalMinutes / 10)
            totalFrames = max(0, totalFrames - dropped)
        }

        let seconds = Double(totalFrames) * frameDurSec
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    /// Reads Broadcast Wave Format (`bext`) `TimeReferenceLow/High` sample offset per EBU Tech 3285.
    public static func readBwfTimecodeSeconds(url: URL, sampleRate: Double) -> Double? {
        guard sampleRate > 0,
              let handle = try? FileHandle(forReadingFrom: url)
        else {
            return nil
        }
        defer { try? handle.close() }

        guard let data = try? handle.read(upToCount: 131_072), data.count >= 12 else {
            return nil
        }
        let bytes = [UInt8](data)
        let riff = String(bytes: bytes[0..<4], encoding: .ascii)
        let wave = String(bytes: bytes[8..<12], encoding: .ascii)
        guard (riff == "RIFF" || riff == "RF64"), wave == "WAVE" else {
            return nil
        }

        var offset = 12
        while offset + 8 <= bytes.count {
            let chunkId = String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(bytes, at: offset + 4))
            let payloadStart = offset + 8

            if chunkId == "bext" {
                guard chunkSize >= 346, payloadStart + 346 <= bytes.count else {
                    return nil
                }
                let lo = readUInt32LE(bytes, at: payloadStart + 338)
                let hi = readUInt32LE(bytes, at: payloadStart + 342)
                let timeRefSamples = (UInt64(hi) << 32) | UInt64(lo)
                guard timeRefSamples > 0 else { return nil }
                let seconds = Double(timeRefSamples) / sampleRate
                return seconds.isFinite && seconds >= 0 ? seconds : nil
            }

            if chunkId == "data" {
                break
            }

            let paddedSize = chunkSize + (chunkSize & 1)
            guard paddedSize >= 0, payloadStart <= bytes.count - paddedSize else {
                break
            }
            offset = payloadStart + paddedSize
        }

        return nil
    }

    /// Reads the Broadcast Wave Format (`bext`) 32-byte ASCII `Originator` string
    /// (e.g. "ZOOM F6", "Sound Devices MixPre-6", "TASCAM DR-10L") in < 0.2 ms.
    public static func readBwfOriginator(url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65_536), data.count >= 44 else {
            return nil
        }
        let bytes = [UInt8](data)
        let riff = String(bytes: bytes[0..<4], encoding: .ascii)
        let wave = String(bytes: bytes[8..<12], encoding: .ascii)
        guard (riff == "RIFF" || riff == "RF64"), wave == "WAVE" else {
            return nil
        }
        var offset = 12
        while offset + 8 <= bytes.count {
            let chunkId = String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(bytes, at: offset + 4))
            let payloadStart = offset + 8
            if chunkId == "bext" {
                // BWF bext layout: Description[256] (0..255), Originator[32] (256..287)
                guard chunkSize >= 288, payloadStart + 288 <= bytes.count else {
                    return nil
                }
                let slice = bytes[(payloadStart + 256)..<(payloadStart + 288)]
                let raw = String(bytes: slice.prefix(while: { $0 != 0 }), encoding: .ascii) ?? ""
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if chunkId == "data" { break }
            let paddedSize = chunkSize + (chunkSize & 1)
            guard paddedSize >= 0, payloadStart <= bytes.count - paddedSize else { break }
            offset = payloadStart + paddedSize
        }
        return nil
    }

    /// Reads Sony `<Device manufacturer="..." modelName="..." serialNo="..."/>` from `*M01.XML`
    /// sidecar (if present) so loose files from two identical Sony FX3 bodies can still be separated
    /// cleanly onto distinct camera tracks.
    public static func readSonyCameraDeviceId(url: URL) -> String? {
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        for suffix in ["M01.XML", "M01.xml"] {
            let sidecar = dir.appendingPathComponent("\(stem)\(suffix)")
            guard let xml = try? String(contentsOf: sidecar, encoding: .utf8),
                  let devStart = xml.range(of: "<Device"),
                  let devEnd = xml.range(of: ">", range: devStart.lowerBound..<xml.endIndex)
            else {
                continue
            }
            let tag = String(xml[devStart.lowerBound..<devEnd.upperBound])
            let mfg = extractXmlAttribute("manufacturer", from: tag)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = extractXmlAttribute("modelName", from: tag)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let serial = extractXmlAttribute("serialNo", from: tag)?.trimmingCharacters(in: .whitespacesAndNewlines)
            var parts: [String] = []
            if let mfg, !mfg.isEmpty { parts.append(mfg) }
            if let model, !model.isEmpty { parts.append(model) }
            var label = parts.joined(separator: " ")
            if let serial, !serial.isEmpty {
                let suffix4 = serial.count > 6 ? String(serial.suffix(6)) : serial
                label = label.isEmpty ? "Camera \(suffix4)" : "\(label) #\(suffix4)"
            }
            if !label.isEmpty {
                return label
            }
        }
        return nil
    }

    public static func extractTimecodeTag(from tags: [String: Any]) -> String? {
        for (key, value) in tags {
            if key.lowercased() == "timecode", let tc = value as? String, !tc.isEmpty {
                return tc
            }
        }
        return nil
    }

    public static func parseSmpteTimecode(_ raw: String, fps: FfiFrameRate?) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDropFrame = trimmed.contains(";")
        let parts = trimmed.split(whereSeparator: { $0 == ":" || $0 == ";" })
        guard parts.count == 4,
              let hh = Int64(parts[0]),
              let mm = Int64(parts[1]),
              let ss = Int64(parts[2]),
              let ff = Int64(parts[3]),
              hh >= 0, mm >= 0, mm < 60, ss >= 0, ss < 60, ff >= 0
        else {
            return nil
        }

        let effectiveFps = fps ?? .fps23976
        guard let frameDurSec = FrameRateFormatting.frameDurationSeconds(for: effectiveFps) else {
            return nil
        }
        let nominal = Int64(FrameRateFormatting.nominalInt(for: effectiveFps))
        guard nominal > 0 else { return nil }

        var totalFrames = ((hh * 60 + mm) * 60 + ss) * nominal + ff
        if isDropFrame && (nominal == 30 || nominal == 60) {
            let dropPerMin: Int64 = (nominal == 60) ? 4 : 2
            let totalMinutes = hh * 60 + mm
            let dropped = dropPerMin * (totalMinutes - totalMinutes / 10)
            totalFrames = max(0, totalFrames - dropped)
        }
        let seconds = Double(totalFrames) * frameDurSec
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    private static func extractXmlAttribute(_ name: String, from tag: String) -> String? {
        let key = "\(name)=\""
        guard let start = tag.range(of: key),
              let end = tag.range(of: "\"", range: start.upperBound..<tag.endIndex)
        else {
            return nil
        }
        return String(tag[start.upperBound..<end.lowerBound])
    }

    private static func readUInt32BE(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (UInt32(bytes[index]) << 24)
            | (UInt32(bytes[index + 1]) << 16)
            | (UInt32(bytes[index + 2]) << 8)
            | UInt32(bytes[index + 3])
    }

    private static func readUInt64BE(_ bytes: [UInt8], at index: Int) -> UInt64 {
        var out: UInt64 = 0
        for i in 0..<8 {
            out = (out << 8) | UInt64(bytes[index + i])
        }
        return out
    }

    private static func readUInt32LE(_ bytes: [UInt8], at index: Int) -> UInt32 {
        UInt32(bytes[index])
            | (UInt32(bytes[index + 1]) << 8)
            | (UInt32(bytes[index + 2]) << 16)
            | (UInt32(bytes[index + 3]) << 24)
    }
}
