import AppKit
import Sparkle

/// Bridges Sparkle's updater to the panel: a found update shows as the Update row (gentle-reminders
/// delegate) instead of a focus-stealing alert, which matters for an LSUIElement app.
@MainActor
final class UpdateService: NSObject, ObservableObject {
    static let shared = UpdateService()

    /// Local fork build: upstream Sparkle appcast points to `didriksg/Crisp`, which would
    /// overwrite a custom build with upstream releases. Automatic updates are disabled in
    /// the local build's Info.plist; the Update row instead opens our fork's Releases page.
    static let releasesURL = URL(string: "https://github.com/chasezcz/Crisp/releases")!
    static let updatesUpstreamDisabled = true

    let currentVersion: String = {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }()

    @Published var hasUpdate: Bool = false
    @Published var latestVersion: String? = nil

    private lazy var updaterController: SPUStandardUpdaterController? = {
        guard !Self.updatesUpstreamDisabled else { return nil }
        return SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
    }()

    private override init() {
        super.init()
        if Self.updatesUpstreamDisabled {
            UserDefaults.standard.set(false, forKey: "SUAutomaticallyUpdate")
            UserDefaults.standard.set(false, forKey: "SUEnableAutomaticChecks")
        }
        _ = updaterController
    }

    // MARK: - Install

    func installUpdate() {
        NSWorkspace.shared.open(Self.releasesURL)
    }
}

// Sparkle calls these on the main thread; conformance says so outright.
extension UpdateService: @MainActor SPUStandardUserDriverDelegate {

    /// Without this a dockless app gets Sparkle's focus-stealing default UI plus a log warning.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // Never let a scheduled check pop UI; the panel's Update row is the reminder.
        false
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        latestVersion = update.displayVersionString
        hasUpdate = true
        // Not cleared on session end: a dismissed update is still pending, and an
        // installed one relaunches the app anyway.
    }
}
