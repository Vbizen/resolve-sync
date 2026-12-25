import AppKit
import Foundation

#if canImport(Sparkle)
import Sparkle
#endif

/// Direct-download auto-update controller wrapping Sparkle 2 (`SPUStandardUpdaterController`)
/// with a clean fallback to the public GitHub Releases page if Sparkle is unavailable.
@MainActor
public final class UpdaterController {
    private static let releasesPageURL = URL(string: "https://github.com/Vbizen/resolve-sync/releases")!

    #if canImport(Sparkle)
    private let sparkleController: SPUStandardUpdaterController
    #endif

    public init() {
        #if canImport(Sparkle)
        self.sparkleController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        #endif
    }

    public func checkForUpdates() {
        #if canImport(Sparkle)
        sparkleController.checkForUpdates(nil)
        #else
        NSWorkspace.shared.open(Self.releasesPageURL)
        #endif
    }
}
