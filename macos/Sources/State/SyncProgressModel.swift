import Foundation
import Observation

/// Swift 6 strict-concurrency-safe repeating main-queue timer whose `stop()` can be
/// called safely from `nonisolated deinit` without touching `@MainActor`-isolated properties.
private final class MainTickTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?

    func start(interval: TimeInterval, handler: @escaping @MainActor @Sendable () -> Void) {
        stop()
        let source = DispatchSource.makeTimerSource(queue: .main)
        let nanos = Int((max(0.05, interval) * 1_000_000_000.0).rounded())
        source.schedule(deadline: .now() + .nanoseconds(nanos), repeating: .nanoseconds(nanos))
        source.setEventHandler {
            MainActor.assumeIsolated {
                handler()
            }
        }
        lock.lock()
        timer = source
        lock.unlock()
        source.resume()
    }

    func stop() {
        lock.lock()
        let active = timer
        timer = nil
        lock.unlock()
        active?.cancel()
    }

    deinit {
        stop()
    }
}

/// Isolated high-frequency progress state for timeline import, synchronization, and export.
///
/// Separating 4 Hz timer ticks and progress updates into their own `@Observable` model
/// ensures only the compact bottom status bar and toolbar action button re-render during sync,
/// leaving the Metal timeline view completely untouched.
@MainActor
@Observable
public final class SyncProgressModel {
    public var isSyncing: Bool = false
    public var isImporting: Bool = false
    public var isExporting: Bool = false
    public var progressText: String = "Ready"
    public var progressFraction: Double = 0.0
    public var syncElapsedSeconds: Double = 0.0

    @ObservationIgnored private let tickTimer = MainTickTimer()
    @ObservationIgnored private var syncStartUptime: TimeInterval?
    @ObservationIgnored private var phaseLabel: String = "Starting sync..."
    @ObservationIgnored private var completedCount: UInt32 = 0
    @ObservationIgnored private var totalCount: UInt32 = 0

    public init() {}

    deinit {
        tickTimer.stop()
    }

    public func beginSync(totalClips: UInt32) {
        isSyncing = true
        phaseLabel = "Decoding & fingerprinting"
        completedCount = 0
        totalCount = totalClips
        progressFraction = 0.0
        syncElapsedSeconds = 0.0
        syncStartUptime = ProcessInfo.processInfo.systemUptime
        refreshLiveText()

        tickTimer.start(interval: 0.25) { [weak self] in
            guard let self, self.isSyncing, let start = self.syncStartUptime else { return }
            self.syncElapsedSeconds = max(0.0, ProcessInfo.processInfo.systemUptime - start)
            self.refreshLiveText()
        }
    }

    public func updateSyncPhase(label: String, completed: UInt32, total: UInt32) {
        guard isSyncing else { return }
        phaseLabel = label
        completedCount = completed
        totalCount = total
        progressFraction = total > 0 ? Double(completed) / Double(total) : 0.0
        refreshLiveText()
    }

    public func finishSync(summary: String) {
        tickTimer.stop()
        syncStartUptime = nil
        isSyncing = false
        progressFraction = 1.0
        progressText = summary
    }

    public func stopSync(message: String) {
        tickTimer.stop()
        syncStartUptime = nil
        isSyncing = false
        progressText = message
    }

    public func reset() {
        tickTimer.stop()
        syncStartUptime = nil
        isSyncing = false
        isImporting = false
        isExporting = false
        progressFraction = 0.0
        syncElapsedSeconds = 0.0
        progressText = "Ready"
    }

    private func refreshLiveText() {
        let elapsedStr = String(format: "%.1fs", syncElapsedSeconds)
        if totalCount > 0 {
            progressText = "\(phaseLabel) (\(completedCount)/\(totalCount)) • \(elapsedStr)"
        } else {
            progressText = "\(phaseLabel) • \(elapsedStr)"
        }
    }
}
