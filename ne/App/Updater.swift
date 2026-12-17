// Keeps every copy of the app up to date by itself: the menu bar app, the tunnel extension inside
// it, and dragonctl (also inside it, linked from the PATH; see DragonctlLink.swift).
//
// Sparkle 2 checks the appcast every six hours (feed in Info.plist, SUFeedURL: the latest GitHub
// release of seahyc/dragon-leap; `defaults write com.seahyc.dragonleap updateFeed <url>` overrides
// it, for testing). Updates are signed with an EdDSA key (public half in Info.plist, SUPublicEDKey);
// Sparkle refuses anything else. It downloads in the background and then asks us when to install.
//
// When to install. Installing quits and relaunches the app (a second); if the update carries a new
// tunnel build, macOS swaps the extension too and the tunnel drops for a few seconds. So:
//  - only while the tunnel is quiet (nothing but keepalives for a minute) or off: never in the
//    middle of a call or an upload;
//  - only while someone is at the Mac (input in the last two minutes), so an approval prompt from
//    macOS is seen, and they get a notification right after: "DragonLeap已更新到 0.2.0";
//  - otherwise when the app quits anyway (logout, restart): Sparkle installs on quit.
// The app never switches exits for an update; after the relaunch it re-applies the saved choice.
import AppKit
import CoreGraphics
import Sparkle

final class Updater: NSObject, SPUUpdaterDelegate {
    static let feedKey = "updateFeed"
    static let updatedToKey = "updatedTo"
    private var controller: SPUStandardUpdaterController?
    private var install: (() -> Void)?
    private(set) var pending: String?           // version downloaded and waiting for a safe moment
    private var lastWait = Date.distantPast
    /// True when an install can't hurt: the tunnel is off or quiet (Engine.quietForUpdate).
    var safe: () -> Bool = { false }
    var onChange: (() -> Void)?

    func start() {
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        Engine.log("updates: feed \(feedURLString(for: controller!.updater) ?? Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? "none"), automatic \(controller!.updater.automaticallyDownloadsUpdates)")
    }

    /// Check now instead of at the next six-hour mark (right-click menu, `dragonleap://update`).
    func checkNow() { controller?.updater.checkForUpdatesInBackground() }

    // MARK: SPUUpdaterDelegate

    func feedURLString(for updater: SPUUpdater) -> String? {
        UserDefaults.standard.string(forKey: Self.feedKey)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        Engine.log("updates: found \(item.displayVersionString) (build \(item.versionString))")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        Engine.log("updates: up to date")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        Engine.log("updates: \(error.localizedDescription)")
    }

    /// The update is downloaded and ready. Keep the go-ahead and use it at the first safe moment.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock: @escaping () -> Void) -> Bool {
        install = immediateInstallationBlock
        pending = item.displayVersionString
        Engine.log("updates: \(item.displayVersionString) downloaded, installing at a quiet moment")
        onChange?()
        tick()
        return true
    }

    // MARK: when to install

    /// Seconds since the last keyboard, mouse or trackpad input (no permission needed).
    static var userIdle: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// Called every 20 seconds.
    func tick() {
        guard let go = install, let version = pending else { return }
        let idle = Self.userIdle, ok = safe()
        // test-update.sh only: install at once, to see the whole flow without waiting for quiet
        let test = UserDefaults.standard.bool(forKey: "updateTestInstallNow")
        guard test || (idle < 120 && ok) else {
            if Date().timeIntervalSince(lastWait) > 600 {
                lastWait = Date()
                Engine.log("updates: \(version) waiting (\(idle < 120 ? "someone at the Mac" : "nobody at the Mac"), tunnel \(ok ? "quiet" : "busy"))")
            }
            return
        }
        install = nil
        Engine.log("updates: installing \(version) now (tunnel quiet, someone at the Mac)")
        UserDefaults.standard.set(version, forKey: Self.updatedToKey)
        go()
    }

    /// After a relaunch: was this an update? Then say so, once.
    static func justUpdated() -> String? {
        let d = UserDefaults.standard
        guard let v = d.string(forKey: updatedToKey) else { return nil }
        d.removeObject(forKey: updatedToKey)
        return v == (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ? v : nil
    }

    /// Sparkle relaunches the new app through Launch Services, outside the login item's launchd job,
    /// which would leave it without crash-restart. Hand over: start the job and quit this copy.
    /// Returns true if this process should quit now.
    static func handOverToLaunchd() -> Bool {
        let label = "com.seahyc.dragonleap.app"
        guard ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != label else { return false }
        let plist = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard FileManager.default.fileExists(atPath: plist.path) else { return false }
        let target = "gui/\(getuid())/\(label)"
        let state = Engine.run("/bin/launchctl", ["print", target])
        if state.contains("state = running") { return false }   // the job is up: Launch Services just reopened it
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The job isn't loaded (first run, or after `launchctl bootout`): load it; else start it.
        p.arguments = ["-c", "sleep 1; /bin/launchctl kickstart \(target) 2>/dev/null || /bin/launchctl bootstrap gui/\(getuid()) '\(plist.path)'"]
        try? p.run()
        Engine.log("updates: started from Launch Services; handing over to the login item")
        return true
    }
}
