import AppKit
import SwiftUI

@main
struct ResolveSyncApp: App {
    @State private var vm = SyncWorkspaceViewModel()
    private let updater = UpdaterController()

    var body: some Scene {
        WindowGroup {
            SyncWorkspaceView(vm: vm, updater: updater)
                .frame(minWidth: 900, minHeight: 560)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    vm.handleOpenedURL(url)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 800)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    updater.checkForUpdates()
                }
            }

            CommandGroup(after: .help) {
                Divider()
                Button("Export Diagnostic Report...") {
                    TimelinePanels.exportDiagnostics(vm: vm)
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("Import Timeline...") {
                    TimelinePanels.openTimeline(vm: vm)
                }
                .keyboardShortcut("i", modifiers: [.command])
                .disabled(vm.progress.isSyncing || vm.progress.isImporting)

                Button("Pull Timeline from DaVinci Resolve Studio") {
                    vm.pullFromResolveStudio()
                }
                .disabled(vm.progress.isSyncing || vm.isResolveBridgeBusy)

                Divider()

                Button("Open Project...") {
                    TimelinePanels.openProject(vm: vm)
                }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(vm.progress.isSyncing || vm.progress.isImporting)

                Menu("Open Recent") {
                    if vm.recentProjectURLs.isEmpty {
                        Text("No Recent Projects")
                    } else {
                        ForEach(vm.recentProjectURLs, id: \.path) { url in
                            Button(url.lastPathComponent) {
                                vm.openProjectAsync(from: url)
                            }
                        }
                        Divider()
                        Button("Clear Menu") {
                            vm.clearRecentProjects()
                        }
                    }
                }

                Divider()

                Button("Save Project") {
                    TimelinePanels.saveProject(vm: vm, forceSaveAs: false)
                }
                .keyboardShortcut("s", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty || vm.progress.isSyncing)

                Button("Save Project As...") {
                    TimelinePanels.saveProject(vm: vm, forceSaveAs: true)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(vm.snapshot.clips.isEmpty || vm.progress.isSyncing)

                Button("Relink Media Folder...") {
                    TimelinePanels.relinkMediaFolder(vm: vm)
                }
                .disabled(vm.snapshot.clips.isEmpty || vm.progress.isSyncing)

                Divider()

                Button("Export Synced Timeline...") {
                    vm.showExportSheet = true
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty || vm.progress.isSyncing || vm.progress.isExporting)

                Button("Push to DaVinci Resolve Studio") {
                    vm.pushToResolveStudio()
                }
                .disabled(vm.snapshot.clips.isEmpty || vm.progress.isSyncing || vm.isResolveBridgeBusy)

                Divider()

                Button("Close Project") {
                    TimelinePanels.closeProject(vm: vm)
                }
                .keyboardShortcut("w", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty && vm.currentProjectURL == nil)

                Divider()

                Button("Export Diagnostic Report...") {
                    TimelinePanels.exportDiagnostics(vm: vm)
                }
            }

            CommandMenu("View") {
                Button("Fit Timeline to Window") {
                    vm.zoomToFitTimeline()
                }
                .keyboardShortcut("z", modifiers: [.shift])
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Zoom In") {
                    vm.zoomIn()
                }
                .keyboardShortcut("=", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Zoom Out") {
                    vm.zoomOut()
                }
                .keyboardShortcut("-", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty)

                Divider()

                Menu("Track Height") {
                    ForEach(TrackHeightPreset.allCases, id: \.rawValue) { preset in
                        Button(preset.rawValue) {
                            vm.applyHeightPreset(preset)
                        }
                    }
                }
                .disabled(vm.snapshot.clips.isEmpty)

                Divider()

                Toggle("Clip Inspector", isOn: $vm.showInspector)
                    .keyboardShortcut("i", modifiers: [.command, .option])

                Toggle("Sync Log & Issues", isOn: $vm.showSyncLogPopover)
                    .keyboardShortcut("l", modifiers: [.command, .option])
            }
        }

        Settings {
            SyncSettingsView(vm: vm, exportConfig: vm.exportConfig, isSettingsWindow: true)
                .preferredColorScheme(.dark)
        }
    }
}
