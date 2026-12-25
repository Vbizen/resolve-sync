import AppKit
import Foundation

#if canImport(Sparkle)
import Sparkle
#endif

/// Direct-download auto-update controller wrapping Sparkle 2 when linked, with a
/// clean fallback to the releases page during local development.
@MainActor
public final class UpdaterController {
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
        if let feed = Bundle.main.infoDictionary?["SUFeedURL"] as? String,
           let url = URL(string: feed)
        {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}
