import Foundation

/// Persists recently opened `.syncproj` URLs without blocking app startup on slow/unmounted volumes.
public enum RecentProjectsStore {
    private static let defaultsKey = "com.resolvesync.recentProjects"
    private static let maxEntries = 10

    /// Returns stored recent project URLs immediately without touching the filesystem.
    public static func loadUnchecked() -> [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        return paths.map { URL(fileURLWithPath: $0) }
    }

    /// Filters stored URLs on a background thread so unmounted RAID/NAS paths never stall startup.
    public static func validateExisting(_ urls: [URL]) async -> [URL] {
        guard !urls.isEmpty else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let fm = FileManager.default
                let existing = urls.filter { fm.fileExists(atPath: $0.path) }
                continuation.resume(returning: existing)
            }
        }
    }

    public static func record(_ url: URL, current: [URL]) -> [URL] {
        var list = current.filter { $0.path != url.path }
        list.insert(url, at: 0)
        if list.count > maxEntries {
            list = Array(list.prefix(maxEntries))
        }
        UserDefaults.standard.set(list.map(\.path), forKey: defaultsKey)
        return list
    }

    public static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}
