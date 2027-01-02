import AppKit
import Foundation
import UniformTypeIdentifiers

/// Non-blocking window-sheet macOS file & alert dialog helpers.
///
/// Uses `beginSheetModal(for:)` attached to the active window whenever available
/// (falling back to `runModal()` only if no window is currently open) so the app
/// menu bar and background operations remain responsive.
@MainActor
public enum TimelinePanels {
    private static let timelineContentTypes: [UTType] = {
        let exts = ["otio", "fcpxml", "fcpxmld", "xml", "aaf", "syncproj"]
        var types = exts.compactMap { UTType(filenameExtension: $0) }
        if !types.contains(.xml) {
            types.append(.xml)
        }
        return types
    }()

    private static let unifiedImportContentTypes: [UTType] = {
        var types: [UTType] = timelineContentTypes
        types.append(contentsOf: [.folder, .movie, .video, .audio, .mpeg4Movie, .quickTimeMovie, .wav, .aiff, .mp3])
        for ext in AVFoundationMediaDecoder.supportedExtensions {
            if let ut = UTType(filenameExtension: ext), !types.contains(ut) {
                types.append(ut)
            }
        }
        return types
    }()

    private static func presentOpenPanelURLs(_ panel: NSOpenPanel) async -> [URL] {
        if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil {
            let response = await panel.beginSheetModal(for: window)
            return response == .OK ? panel.urls : []
        }
        return panel.runModal() == .OK ? panel.urls : []
    }

    private static func presentPanel(_ panel: NSSavePanel) async -> URL? {
        if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil {
            let response = await panel.beginSheetModal(for: window)
            return response == .OK ? panel.url : nil
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    public static func openTimeline(vm: SyncWorkspaceViewModel) {
        Task { @MainActor in
            let panel = NSOpenPanel()
            panel.title = "Import Timeline or Media"
            panel.message = "Choose a timeline (.otio, .fcpxml, .fcpxmld, .xml, .aaf, .syncproj) OR camera folders & media files."
            panel.allowedContentTypes = unifiedImportContentTypes
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            let urls = await presentOpenPanelURLs(panel)
            if !urls.isEmpty {
                vm.importDroppedOrPickedURLs(urls)
            }
        }
    }

    public static func addMediaToTrack(vm: SyncWorkspaceViewModel, trackId: UInt32) {
        Task { @MainActor in
            let trackName = vm.snapshot.tracks.first(where: { $0.id == trackId })?.name ?? "Track \(trackId + 1)"
            let panel = NSOpenPanel()
            panel.title = "Add Media to \(trackName)"
            panel.message = "Select camera folders or media files to append to \(trackName)."
            panel.allowedContentTypes = unifiedImportContentTypes
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            let urls = await presentOpenPanelURLs(panel)
            if !urls.isEmpty {
                vm.importDroppedOrPickedURLs(urls, targetTrackId: trackId)
            }
        }
    }

    public static func promptRenameTrack(vm: SyncWorkspaceViewModel, trackId: UInt32, currentName: String) {
        Task { @MainActor in
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Rename Track"
            alert.informativeText = "Enter a name for this camera or audio recorder track."
            alert.addButton(withTitle: "Rename")
            alert.addButton(withTitle: "Cancel")

            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            field.stringValue = currentName
            alert.accessoryView = field
            alert.window.initialFirstResponder = field

            let response: NSApplication.ModalResponse
            if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil {
                response = await alert.beginSheetModal(for: window)
            } else {
                response = alert.runModal()
            }
            if response == .alertFirstButtonReturn {
                let nextName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !nextName.isEmpty {
                    vm.renameTrack(trackId: trackId, newName: nextName)
                }
            }
        }
    }

    public static func confirmReplaceWithTimeline(vm: SyncWorkspaceViewModel, url: URL) {
        Task { @MainActor in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Replace current workspace with \"\(url.lastPathComponent)\"?"
            alert.informativeText = "Opening a new timeline file will replace the currently loaded tracks and clips."
            alert.addButton(withTitle: "Open Timeline")
            alert.addButton(withTitle: "Cancel")

            let response: NSApplication.ModalResponse
            if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil {
                response = await alert.beginSheetModal(for: window)
            } else {
                response = alert.runModal()
            }
            if response == .alertFirstButtonReturn {
                vm.importTimeline(from: url)
            }
        }
    }

    public static func openProject(vm: SyncWorkspaceViewModel) {
        Task { @MainActor in
            let panel = NSOpenPanel()
            panel.title = "Open ResolveSync Project"
            if let syncprojType = UTType(filenameExtension: "syncproj") {
                panel.allowedContentTypes = [syncprojType]
            }
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            if let url = await presentPanel(panel) {
                vm.openProjectAsync(from: url)
            }
        }
    }

    public static func saveProject(vm: SyncWorkspaceViewModel, forceSaveAs: Bool) {
        Task { @MainActor in
            _ = await saveProjectAsync(vm: vm, forceSaveAs: forceSaveAs)
        }
    }

    @discardableResult
    public static func saveProjectAsync(vm: SyncWorkspaceViewModel, forceSaveAs: Bool) async -> Bool {
        if !forceSaveAs, await vm.saveCurrentProjectIfBoundAsync() {
            return true
        }
        let panel = NSSavePanel()
        panel.title = "Save ResolveSync Project"
        panel.nameFieldStringValue = "\(vm.snapshot.name).syncproj"
        if let syncprojType = UTType(filenameExtension: "syncproj") {
            panel.allowedContentTypes = [syncprojType]
        }
        guard let url = await presentPanel(panel) else {
            return false
        }
        return await vm.saveProjectAsync(to: url)
    }

    public static func closeProject(vm: SyncWorkspaceViewModel) {
        guard vm.hasUnsavedChanges && !vm.snapshot.clips.isEmpty else {
            vm.resetToEmptyProject()
            return
        }
        Task { @MainActor in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Save project \"\(vm.snapshot.name)\" before closing?"
            alert.informativeText = "Your synced timeline state will be cleared if you don't save a .syncproj file."
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Don't Save")
            alert.addButton(withTitle: "Cancel")

            let response: NSApplication.ModalResponse
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                response = await alert.beginSheetModal(for: window)
            } else {
                response = alert.runModal()
            }

            switch response {
            case .alertFirstButtonReturn:
                let saved = await saveProjectAsync(vm: vm, forceSaveAs: false)
                if saved {
                    vm.resetToEmptyProject()
                }
            case .alertSecondButtonReturn:
                vm.resetToEmptyProject()
            default:
                break
            }
        }
    }

    public static func relinkMediaFolder(vm: SyncWorkspaceViewModel) {
        Task { @MainActor in
            let panel = NSOpenPanel()
            panel.title = "Relink Offline Media Folder"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            if let dir = await presentPanel(panel) {
                vm.relinkMediaFolderAsync(at: dir)
            }
        }
    }

    public static func exportDiagnostics(vm: SyncWorkspaceViewModel) {
        Task { @MainActor in
            let panel = NSSavePanel()
            panel.title = "Export Diagnostic Report"
            panel.nameFieldStringValue = "ResolveSync-Diagnostics.json"
            panel.allowedContentTypes = [.json]
            guard let url = await presentPanel(panel) else { return }
            do {
                try await DiagnosticExporter.exportAsync(from: vm, to: url)
                vm.reportStatusBanner("Exported diagnostic report to \(url.lastPathComponent)")
            } catch {
                vm.reportStatusBanner("Failed to export diagnostics: \(error.localizedDescription)")
            }
        }
    }

    public static func chooseExportFolder(
        initialDirectory: URL,
        onSelect: @escaping @MainActor (URL) -> Void
    ) {
        Task { @MainActor in
            let panel = NSOpenPanel()
            panel.title = "Choose Export Folder"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.directoryURL = initialDirectory
            if let dir = await presentPanel(panel) {
                onSelect(dir)
            }
        }
    }
}
