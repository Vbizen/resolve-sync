import Foundation

/// Pure-Swift smart folder & loose-file intake planner for PluralEyes-style direct media drops.
///
/// Handles all real-world camera card and shoot folder structures automatically:
/// 1. Separates timeline documents (`.xml`, `.fcpxml`, `.fcpxmld`, `.otio`, `.aaf`, `.syncproj`)
///    from raw camera folders & loose media files.
/// 2. Auto-skips proxies, thumbnails, photos, sidecars, and macOS AppleDouble junk (`SUB/*S03.MP4`,
///    `THMBNL`, GoPro `.LRV`/`.THM`, DJI `.LRF`, `._*`, `.JPG`/`.ARW`/`.CR3`/`.XML`).
/// 3. Transparently unwraps camera card folder wrappers (`PRIVATE/M4ROOT/CLIP`, `DCIM/*`,
///    `CONTENTS/CLIP`, `XDROOT/Clip`, `AVCHD/BDMV/STREAM`, `BPAV/CLPR`).
/// 4. Whole-shoot folder intelligence:
///    - Camera-first (`Wedding/Cam A/Card 1+2`, `Cam B/`, `Zoom F6/`) -> 1 track per camera folder.
///    - Event-first (`Wedding/Ceremony/Cam A` + `Wedding/Reception/Cam A`) -> auto-merges matching
///      camera subfolder names across events onto the same track.
///    - Mixed video + audio inside one folder -> auto-splits audio-only files onto an External Audio track.
/// 5. Loose file drops (no subfolders):
///    - Separates video vs audio-only files.
///    - Uses embedded camera/recorder metadata (Sony `*M01.XML` model+serial, BWF `Originator`)
///      to auto-separate cameras; when 2–4 loose video files have no distinct camera tags, places
///      each file on its own track so dropping 4 random clips + 1 WAV syncs immediately.
public enum MediaIntakePlanner {
    public struct Plan: Sendable {
        public let timelineURLs: [URL]
        public let projectURLs: [URL]
        public let trackBatches: [FfiMediaTrackBatch]
        public let suggestedProjectName: String?
        public let skippedJunkCount: Int
    }

    public static let timelineExtensions: Set<String> = [
        "otio", "fcpxml", "fcpxmld", "xml", "aaf"
    ]

    public static let projectExtensions: Set<String> = ["syncproj"]

    /// Camera proxy, thumbnail, cache, and metadata directories to skip completely.
    private static let ignoredDirectoryNames: Set<String> = [
        "sub", "thmbnl", "thumbnail", "thumbnails", "proxy", "proxies",
        "cache", "clipinfo", "miscellaneous", "general", "sony", "avf_info",
        "__macosx", ".trashes", ".spotlight-v100", ".fseventsd"
    ]

    /// Camera card wrapper folders whose internal structure should be unwrapped transparently
    /// instead of becoming track names. Real user folders like AUDIO / VIDEO / MEDIA are NOT wrappers.
    private static let cardWrapperDirectoryNames: Set<String> = [
        "private", "m4root", "clip", "dcim", "contents",
        "xdroot", "avchd", "bdmv", "stream", "bpav", "clpr", "bmd"
    ]

    /// Non-media proxy/photo/sidecar extensions explicitly counted as skipped junk.
    private static let ignoredExtensions: Set<String> = [
        "lrv", "thm", "lrf", "xml", "bim", "smi", "cpf", "sif", "bin", "dat", "ind",
        "jpg", "jpeg", "png", "gif", "heic", "tif", "tiff", "arw", "cr2", "cr3", "nef", "dng",
        "txt", "pdf", "srt", "vtt", "cube", "lut", "db", "ini", "plist"
    ]

    public static func isTimelineURL(_ url: URL) -> Bool {
        timelineExtensions.contains(url.pathExtension.lowercased())
    }

    public static func isProjectURL(_ url: URL) -> Bool {
        projectExtensions.contains(url.pathExtension.lowercased())
    }

    public static func isAudioOnlyURL(_ url: URL) -> Bool {
        AVFoundationMediaDecoder.audioOnlyExtensions.contains(url.pathExtension.lowercased())
    }

    public static func isSupportedMediaFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix(".") || name.hasPrefix("._") {
            return false
        }
        let ext = url.pathExtension.lowercased()
        guard AVFoundationMediaDecoder.supportedExtensions.contains(ext) else {
            return false
        }
        // Filter out Sony low-res proxy MP4s (e.g. C0001S03.MP4 / C0001S01.MP4) and *_PROXY.* files
        let stemUpper = url.deletingPathExtension().lastPathComponent.uppercased()
        if ext == "mp4" && (stemUpper.hasSuffix("S03") || stemUpper.hasSuffix("S01")) {
            return false
        }
        if stemUpper.hasSuffix("_PROXY") || stemUpper.hasSuffix(".PROXY") {
            return false
        }
        return true
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        return isDir.boolValue
    }

    /// Build a complete intake plan from any dropped or selected mix of folders, media files,
    /// and timeline files.
    public static func plan(
        urls: [URL],
        targetTrackId: UInt32? = nil,
        targetTrackName: String? = nil,
        targetTrackKind: FfiTrackKind? = nil
    ) -> Plan {
        var timelineURLs: [URL] = []
        var projectURLs: [URL] = []
        var folders: [URL] = []
        var looseMedia: [URL] = []
        var skippedJunk = 0

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            if isProjectURL(url) {
                projectURLs.append(url)
            } else if isTimelineURL(url) {
                // Note: .fcpxmld is a directory bundle; treat as timeline, never as camera folder!
                timelineURLs.append(url)
            } else if isDirectory(url) {
                folders.append(url)
            } else if isSupportedMediaFile(url) {
                looseMedia.append(url)
            } else {
                skippedJunk += 1
            }
        }

        // Case 0: Dropped directly onto a specific track lane (e.g. Card 2 onto Cam A)
        if let tid = targetTrackId {
            var collected: [URL] = looseMedia
            for folder in folders {
                let scan = scanMediaFiles(in: folder)
                collected.append(contentsOf: scan.files)
                skippedJunk += scan.skipped
            }
            let filtered: [URL]
            if let kind = targetTrackKind {
                let wantAudioOnly = (kind == .externalAudio)
                let matching = collected.filter { isAudioOnlyURL($0) == wantAudioOnly }
                filtered = matching.isEmpty ? collected : matching
            } else {
                filtered = collected
            }
            var batches: [FfiMediaTrackBatch] = []
            if !filtered.isEmpty {
                batches.append(FfiMediaTrackBatch(
                    trackName: targetTrackName ?? "Track \(tid + 1)",
                    kind: targetTrackKind ?? (isAudioOnlyURL(filtered[0]) ? .externalAudio : .camera),
                    targetTrackId: tid,
                    filePaths: sortedPaths(filtered)
                ))
            }
            return Plan(
                timelineURLs: timelineURLs,
                projectURLs: projectURLs,
                trackBatches: batches,
                suggestedProjectName: nil,
                skippedJunkCount: skippedJunk
            )
        }

        var batches: [FfiMediaTrackBatch] = []
        var suggestedName: String? = nil

        // Case 1: Single root shoot folder dropped (no other folders)
        if folders.count == 1 && looseMedia.isEmpty {
            let root = folders[0]
            suggestedName = cleanTrackName(root.lastPathComponent)
            let (rootBatches, skipped) = planSingleRootFolder(root)
            batches.append(contentsOf: rootBatches)
            skippedJunk += skipped
        } else {
            // Case 2: Multiple camera/audio folders dropped together
            if !folders.isEmpty {
                if folders.count == 1 {
                    suggestedName = cleanTrackName(folders[0].lastPathComponent)
                } else {
                    let parent = folders[0].deletingLastPathComponent().lastPathComponent
                    if !parent.isEmpty && parent != "/" && parent != "Desktop" && parent != "Downloads" {
                        suggestedName = cleanTrackName(parent)
                    } else {
                        suggestedName = "Multicam Shoot"
                    }
                }
                for folder in folders.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                    let scan = scanMediaFiles(in: folder)
                    skippedJunk += scan.skipped
                    batches.append(contentsOf: splitMixedFolderBatches(
                        baseName: cleanTrackName(folder.lastPathComponent),
                        files: scan.files
                    ))
                }
            }

            // Case 3: Loose individual media files dropped (1 file, 1 video + 1 WAV, or 2-4 loose clips)
            if !looseMedia.isEmpty {
                if suggestedName == nil {
                    let parent = looseMedia[0].deletingLastPathComponent().lastPathComponent
                    if !parent.isEmpty && parent != "/" && parent != "Desktop" && parent != "Downloads" {
                        suggestedName = cleanTrackName(parent)
                    } else {
                        suggestedName = cleanTrackName(looseMedia[0].deletingPathExtension().lastPathComponent)
                    }
                }
                batches.append(contentsOf: planLooseMediaFiles(looseMedia))
            }
        }

        return Plan(
            timelineURLs: timelineURLs,
            projectURLs: projectURLs,
            trackBatches: batches,
            suggestedProjectName: suggestedName,
            skippedJunkCount: skippedJunk
        )
    }

    // MARK: - Single Root Shoot Folder (Camera-First & Event-First Intelligence)

    private static func planSingleRootFolder(_ root: URL) -> ([FfiMediaTrackBatch], Int) {
        let fm = FileManager.default
        let children = (try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var subdirs: [URL] = []
        var rootFiles: [URL] = []
        var skipped = 0

        for child in children {
            let name = child.lastPathComponent
            if name.hasPrefix(".") || name.hasPrefix("._") { continue }
            if isDirectory(child) {
                let lower = name.lowercased()
                if ignoredDirectoryNames.contains(lower) || isTimelineURL(child) {
                    continue
                }
                subdirs.append(child)
            } else if isSupportedMediaFile(child) {
                rootFiles.append(child)
            } else if ignoredExtensions.contains(child.pathExtension.lowercased()) {
                skipped += 1
            }
        }

        // If the dropped folder itself is a camera card root (e.g. contains ONLY PRIVATE / DCIM / CONTENTS)
        let nonWrapperSubdirs = subdirs.filter { !cardWrapperDirectoryNames.contains($0.lastPathComponent.lowercased()) }
        if nonWrapperSubdirs.isEmpty {
            let scan = scanMediaFiles(in: root)
            // Flat folder with mixed cameras or single camera card
            let base = cleanTrackName(root.lastPathComponent)
            if subdirs.isEmpty && rootFiles.count >= 2 {
                let looseBatches = planLooseMediaFiles(scan.files, fallbackVideoTrackName: base)
                return (looseBatches, scan.skipped)
            }
            return (splitMixedFolderBatches(baseName: base, files: scan.files), scan.skipped)
        }

        // Check Event-First structure (e.g. Wedding/Ceremony/Cam A + Wedding/Reception/Cam A):
        // If >= 2 top-level subfolders have child subfolders sharing matching names, merge matching camera names!
        if nonWrapperSubdirs.count >= 2 {
            var childNamesPerEvent: [Set<String>] = []
            var eventChildMap: [(eventDir: URL, subdirs: [URL], directFiles: [URL])] = []

            for evDir in nonWrapperSubdirs {
                let evChildren = (try? fm.contentsOfDirectory(
                    at: evDir,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                var evSubs: [URL] = []
                var evFiles: [URL] = []
                for c in evChildren {
                    let cname = c.lastPathComponent
                    if cname.hasPrefix(".") || cname.hasPrefix("._") { continue }
                    if isDirectory(c) {
                        let lower = cname.lowercased()
                        if !ignoredDirectoryNames.contains(lower) && !cardWrapperDirectoryNames.contains(lower) {
                            evSubs.append(c)
                        }
                    } else if isSupportedMediaFile(c) {
                        evFiles.append(c)
                    }
                }
                eventChildMap.append((evDir, evSubs, evFiles))
                let normalizedSet = Set(evSubs.map { normalizeCameraKey($0.lastPathComponent) })
                if !normalizedSet.isEmpty {
                    childNamesPerEvent.append(normalizedSet)
                }
            }

            if childNamesPerEvent.count >= 2 {
                // Count how many distinct events share at least one normalized camera subfolder name
                var keyFrequency: [String: Int] = [:]
                for s in childNamesPerEvent {
                    for k in s {
                        keyFrequency[k, default: 0] += 1
                    }
                }
                let sharedCameraKeys = keyFrequency.values.filter { $0 >= 2 }.count
                if sharedCameraKeys >= 1 {
                    var mergedByCamera: [String: (displayName: String, files: [URL])] = [:]
                    var orderedKeys: [String] = []

                    for ev in eventChildMap.sorted(by: { $0.eventDir.lastPathComponent.localizedStandardCompare($1.eventDir.lastPathComponent) == .orderedAscending }) {
                        for camDir in ev.subdirs.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                            let key = normalizeCameraKey(camDir.lastPathComponent)
                            let scan = scanMediaFiles(in: camDir)
                            skipped += scan.skipped
                            if scan.files.isEmpty { continue }
                            if mergedByCamera[key] == nil {
                                orderedKeys.append(key)
                                mergedByCamera[key] = (cleanTrackName(camDir.lastPathComponent), scan.files)
                            } else {
                                mergedByCamera[key]!.files.append(contentsOf: scan.files)
                            }
                        }
                        if !ev.directFiles.isEmpty {
                            let key = normalizeCameraKey(ev.eventDir.lastPathComponent)
                            if mergedByCamera[key] == nil {
                                orderedKeys.append(key)
                                mergedByCamera[key] = (cleanTrackName(ev.eventDir.lastPathComponent), ev.directFiles)
                            } else {
                                mergedByCamera[key]!.files.append(contentsOf: ev.directFiles)
                            }
                        }
                    }

                    var out: [FfiMediaTrackBatch] = []
                    for key in orderedKeys {
                        if let entry = mergedByCamera[key] {
                            out.append(contentsOf: splitMixedFolderBatches(
                                baseName: entry.displayName,
                                files: entry.files
                            ))
                        }
                    }
                    if !rootFiles.isEmpty {
                        out.append(contentsOf: planLooseMediaFiles(rootFiles))
                    }
                    return (out, skipped)
                }
            }
        }

        // Standard Camera-First structure (e.g. Wedding/Cam A/Card 1+2, Cam B/, Zoom F6/):
        // Each 1st-level subfolder becomes a track (absorbing Card 1, Card 2, PRIVATE/M4ROOT/CLIP inside it).
        var out: [FfiMediaTrackBatch] = []
        for dir in nonWrapperSubdirs.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let scan = scanMediaFiles(in: dir)
            skipped += scan.skipped
            out.append(contentsOf: splitMixedFolderBatches(
                baseName: cleanTrackName(dir.lastPathComponent),
                files: scan.files
            ))
        }
        // Also collect any wrapper dirs alongside camera folders if present
        for dir in subdirs where cardWrapperDirectoryNames.contains(dir.lastPathComponent.lowercased()) {
            let scan = scanMediaFiles(in: dir)
            skipped += scan.skipped
            out.append(contentsOf: splitMixedFolderBatches(
                baseName: cleanTrackName(root.lastPathComponent),
                files: scan.files
            ))
        }
        if !rootFiles.isEmpty {
            out.append(contentsOf: planLooseMediaFiles(rootFiles))
        }
        return (out, skipped)
    }

    // MARK: - Loose File Grouping (Embedded Camera Serial / BWF Originator + Quick 2–4 Clip Sync)

    private static func planLooseMediaFiles(
        _ files: [URL],
        fallbackVideoTrackName: String = "Camera 1"
    ) -> [FfiMediaTrackBatch] {
        let sorted = files.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        let videos = sorted.filter { !isAudioOnlyURL($0) }
        let audios = sorted.filter { isAudioOnlyURL($0) }

        var batches: [FfiMediaTrackBatch] = []

        if !videos.isEmpty {
            // Try fast embedded camera metadata separation (Sony *M01.XML serial/model)
            var byDevice: [String: [URL]] = [:]
            var deviceOrder: [String] = []
            var untagged: [URL] = []

            for url in videos {
                if let dev = TimecodeParsers.readSonyCameraDeviceId(url: url) {
                    if byDevice[dev] == nil { deviceOrder.append(dev) }
                    byDevice[dev, default: []].append(url)
                } else {
                    untagged.append(url)
                }
            }

            if deviceOrder.count >= 2 {
                for dev in deviceOrder {
                    batches.append(FfiMediaTrackBatch(
                        trackName: dev,
                        kind: .camera,
                        targetTrackId: nil,
                        filePaths: sortedPaths(byDevice[dev] ?? [])
                    ))
                }
                if !untagged.isEmpty {
                    batches.append(FfiMediaTrackBatch(
                        trackName: "Camera \(deviceOrder.count + 1)",
                        kind: .camera,
                        targetTrackId: nil,
                        filePaths: sortedPaths(untagged)
                    ))
                }
            } else if videos.count >= 2 && videos.count <= 4 && deviceOrder.isEmpty {
                // Quick 2–4 loose video files dropped directly without folders:
                // place each on its own camera track so dropping 4 random camera clips syncs immediately!
                for (idx, url) in videos.enumerated() {
                    let stem = cleanTrackName(url.deletingPathExtension().lastPathComponent)
                    batches.append(FfiMediaTrackBatch(
                        trackName: stem.isEmpty ? "Camera \(idx + 1)" : stem,
                        kind: .camera,
                        targetTrackId: nil,
                        filePaths: [url.path]
                    ))
                }
            } else {
                let name = deviceOrder.first ?? (videos.count == 1
                    ? cleanTrackName(videos[0].deletingPathExtension().lastPathComponent)
                    : fallbackVideoTrackName)
                batches.append(FfiMediaTrackBatch(
                    trackName: name.isEmpty ? "Camera 1" : name,
                    kind: .camera,
                    targetTrackId: nil,
                    filePaths: sortedPaths(videos)
                ))
            }
        }

        if !audios.isEmpty {
            // Separate multiple distinct BWF recorders if Originator tags identify real hardware
            // (e.g. ZOOM F6, TASCAM, Sound Devices); otherwise default cleanly to "Audio" / "Audio 2".
            var byRec: [String: [URL]] = [:]
            var recOrder: [String] = []
            var untaggedAudio: [URL] = []

            for url in audios {
                let ext = url.pathExtension.lowercased()
                if (ext == "wav" || ext == "bwf"),
                   let orig = cleanRecorderOriginator(TimecodeParsers.readBwfOriginator(url: url))
                {
                    if byRec[orig] == nil { recOrder.append(orig) }
                    byRec[orig, default: []].append(url)
                } else {
                    untaggedAudio.append(url)
                }
            }

            if recOrder.count >= 2 {
                for rec in recOrder {
                    batches.append(FfiMediaTrackBatch(
                        trackName: rec,
                        kind: .externalAudio,
                        targetTrackId: nil,
                        filePaths: sortedPaths(byRec[rec] ?? [])
                    ))
                }
                if !untaggedAudio.isEmpty {
                    batches.append(FfiMediaTrackBatch(
                        trackName: "Audio \(recOrder.count + 1)",
                        kind: .externalAudio,
                        targetTrackId: nil,
                        filePaths: sortedPaths(untaggedAudio)
                    ))
                }
            } else if let singleRecorder = recOrder.first {
                batches.append(FfiMediaTrackBatch(
                    trackName: singleRecorder,
                    kind: .externalAudio,
                    targetTrackId: nil,
                    filePaths: sortedPaths(byRec[singleRecorder] ?? [])
                ))
                if !untaggedAudio.isEmpty {
                    batches.append(FfiMediaTrackBatch(
                        trackName: "Audio 2",
                        kind: .externalAudio,
                        targetTrackId: nil,
                        filePaths: sortedPaths(untaggedAudio)
                    ))
                }
            } else {
                batches.append(FfiMediaTrackBatch(
                    trackName: "Audio",
                    kind: .externalAudio,
                    targetTrackId: nil,
                    filePaths: sortedPaths(audios)
                ))
            }
        }

        return batches
    }

    private static let genericAudioOriginators: [String] = [
        "lavf", "ffmpeg", "adobe", "premiere", "resolve", "davinci", "logic",
        "audition", "pro tools", "protools", "reaper", "quicktime", "apple",
        "macos", "unknown", "recorder", "audio", "default", "none"
    ]

    private static func cleanRecorderOriginator(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard collapsed.count >= 2, collapsed.count <= 32 else { return nil }
        let lower = collapsed.lowercased()
        for noise in genericAudioOriginators where lower.contains(noise) {
            return nil
        }
        return collapsed
    }

    // MARK: - Helpers

    private static func splitMixedFolderBatches(
        baseName: String,
        files: [URL]
    ) -> [FfiMediaTrackBatch] {
        guard !files.isEmpty else { return [] }
        let videos = files.filter { !isAudioOnlyURL($0) }
        let audios = files.filter { isAudioOnlyURL($0) }
        var out: [FfiMediaTrackBatch] = []

        if !videos.isEmpty && !audios.isEmpty {
            out.append(FfiMediaTrackBatch(
                trackName: baseName,
                kind: .camera,
                targetTrackId: nil,
                filePaths: sortedPaths(videos)
            ))
            out.append(FfiMediaTrackBatch(
                trackName: "\(baseName) (Audio)",
                kind: .externalAudio,
                targetTrackId: nil,
                filePaths: sortedPaths(audios)
            ))
        } else if !videos.isEmpty {
            out.append(FfiMediaTrackBatch(
                trackName: baseName,
                kind: .camera,
                targetTrackId: nil,
                filePaths: sortedPaths(videos)
            ))
        } else if !audios.isEmpty {
            out.append(FfiMediaTrackBatch(
                trackName: baseName,
                kind: .externalAudio,
                targetTrackId: nil,
                filePaths: sortedPaths(audios)
            ))
        }
        return out
    }

    private static func scanMediaFiles(in directory: URL) -> (files: [URL], skipped: Int) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return ([], 0)
        }

        var files: [URL] = []
        var skipped = 0

        for case let itemURL as URL in enumerator {
            let name = itemURL.lastPathComponent
            if name.hasPrefix(".") || name.hasPrefix("._") {
                enumerator.skipDescendants()
                continue
            }
            let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                let lower = name.lowercased()
                if ignoredDirectoryNames.contains(lower) || isTimelineURL(itemURL) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if isSupportedMediaFile(itemURL) {
                files.append(itemURL)
            } else if ignoredExtensions.contains(itemURL.pathExtension.lowercased()) {
                skipped += 1
            } else {
                // Sony proxy MP4s (C0001S03.MP4) or *_PROXY.* skipped by isSupportedMediaFile
                let ext = itemURL.pathExtension.lowercased()
                if AVFoundationMediaDecoder.supportedExtensions.contains(ext) {
                    skipped += 1
                }
            }
        }
        return (files, skipped)
    }

    private static func sortedPaths(_ urls: [URL]) -> [String] {
        urls.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }.map(\.path)
    }

    private static func normalizeCameraKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .joined(separator: " ")
    }

    private static func cleanTrackName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Camera" : trimmed
    }
}
