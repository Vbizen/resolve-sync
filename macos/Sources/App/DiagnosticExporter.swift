import Darwin
import Foundation

/// Privacy-safe diagnostic report exported for troubleshooting without leaking
/// private media paths, license keys, or footage.
public struct DiagnosticReport: Codable, Sendable {
    public let generatedAtISO8601: String
    public let appVersion: String
    public let buildNumber: String
    public let macOSVersion: String
    public let architecture: String
    public let storageIOMode: String
    public let peakMemoryMB: Double
    public let entitlementSummary: String
    public let hasAmwaAafSdk: Bool
    public let resolveStatus: String
    public let trackCount: Int
    public let clipCount: Int
    public let islandCount: Int
    public let unmatchedCount: Int
    public let driftWarningCount: Int
    public let offlineCount: Int
    public let lastSyncIngestMs: UInt64?
    public let lastSyncIndexMs: UInt64?
    public let lastSyncFineAlignMs: UInt64?
    public let lastSyncRescueMs: UInt64?
    public let lastSyncSolveMs: UInt64?
    public let lastSyncTotalMs: UInt64?
    public let lastCacheHits: UInt32?
    public let lastCacheMisses: UInt32?
    public let cacheHitRatePercent: Double?
    public let unmatchedReasons: [String: Int]
    public let decoderFailuresRedacted: [String]
    public let lastExportValidationSummary: String?
}

public enum DiagnosticExporter {
    private static func currentPeakMemoryMB() -> Double {
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            // On macOS, ru_maxrss is in bytes.
            return (Double(usage.ru_maxrss) / (1024.0 * 1024.0) * 10.0).rounded() / 10.0
        }
        return 0.0
    }

    @MainActor
    public static func buildReport(from vm: SyncWorkspaceViewModel) -> DiagnosticReport {
        let info = Bundle.main.infoDictionary
        let appVer = info?["CFBundleShortVersionString"] as? String ?? "0.9.1"
        let buildNum = info?["CFBundleVersion"] as? String ?? "1"
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif

        var unmatchedReasonCounts: [String: Int] = [:]
        for clip in vm.derived.unmatchedClips {
            let rawReason = clip.reviewReason ?? clip.syncNote ?? "Unmatched (no confident audio overlap)"
            let sanitized = AVFoundationMediaDecoder.redactPaths(in: rawReason)
            unmatchedReasonCounts[sanitized, default: 0] += 1
        }

        let cacheRate: Double?
        if let m = vm.lastMetrics, (m.cacheHits + m.cacheMisses) > 0 {
            let pct = Double(m.cacheHits) * 100.0 / Double(m.cacheHits + m.cacheMisses)
            cacheRate = (pct * 10.0).rounded() / 10.0
        } else {
            cacheRate = nil
        }

        return DiagnosticReport(
            generatedAtISO8601: ISO8601DateFormatter().string(from: Date()),
            appVersion: appVer,
            buildNumber: buildNum,
            macOSVersion: osVer,
            architecture: arch,
            storageIOMode: vm.storageIOMode.rawValue,
            peakMemoryMB: currentPeakMemoryMB(),
            entitlementSummary: "Open Source (GPL-3.0)",
            hasAmwaAafSdk: vm.hasAmwaAafSdk,
            resolveStatus: vm.resolveStatusText,
            trackCount: vm.snapshot.tracks.count,
            clipCount: vm.snapshot.clips.count,
            islandCount: vm.snapshot.islands.count,
            unmatchedCount: vm.derived.unmatchedClips.count,
            driftWarningCount: vm.derived.driftedClips.count,
            offlineCount: vm.offlineClipIds.count,
            lastSyncIngestMs: vm.lastMetrics?.ingestMs,
            lastSyncIndexMs: vm.lastMetrics?.indexMs,
            lastSyncFineAlignMs: vm.lastMetrics?.fineAlignMs,
            lastSyncRescueMs: vm.lastMetrics?.rescueMs,
            lastSyncSolveMs: vm.lastMetrics?.solveMs,
            lastSyncTotalMs: vm.lastMetrics?.totalMs,
            lastCacheHits: vm.lastMetrics?.cacheHits,
            lastCacheMisses: vm.lastMetrics?.cacheMisses,
            cacheHitRatePercent: cacheRate,
            unmatchedReasons: unmatchedReasonCounts,
            decoderFailuresRedacted: vm.recentDecoderFailures(),
            lastExportValidationSummary: vm.lastExportValidationSummary
        )
    }

    @MainActor
    public static func exportAsync(from vm: SyncWorkspaceViewModel, to url: URL) async throws {
        let report = buildReport(from: vm)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    let data = try encoder.encode(report)
                    try data.write(to: url, options: .atomic)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
