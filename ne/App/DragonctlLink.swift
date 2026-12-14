// dragonctl ships inside the app (Contents/Resources/dragonctl, copied at build time from bin/ and
// lib/), so it updates whenever the app does. At launch the app points a `dragonctl` link on the
// PATH at that copy:
//  - an existing `dragonctl` link (to an older app, or to a source checkout) is repointed, unless
//    `defaults write com.seahyc.dragonleap dragonctlKeepLink -bool true` (developers);
//  - a real file named dragonctl is someone's own: left alone;
//  - none yet: a link in the first writable of /opt/homebrew/bin, /usr/local/bin, ~/.local/bin.
import Foundation

enum DragonctlLink {
    static func ensure() {
        let fm = FileManager.default
        guard let src = Bundle.main.resourceURL?.appendingPathComponent("dragonctl/bin/dragonctl").path,
              fm.isExecutableFile(atPath: src) else { return }
        let home = fm.homeDirectoryForCurrentUser.path
        for dir in ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] {
            let path = dir + "/dragonctl"
            if let dest = try? fm.destinationOfSymbolicLink(atPath: path) {
                guard dest != src, !UserDefaults.standard.bool(forKey: "dragonctlKeepLink") else { return }
                do {
                    try fm.removeItem(atPath: path)
                    try fm.createSymbolicLink(atPath: path, withDestinationPath: src)
                    Engine.log("dragonctl: \(path) now points at the app's copy (was \(dest))")
                } catch { Engine.log("dragonctl: couldn't repoint \(path): \(error.localizedDescription)") }
                return
            }
            if fm.fileExists(atPath: path) { return }
        }
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"] {
            if dir.hasPrefix(home) { try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            guard fm.isWritableFile(atPath: dir) else { continue }
            if (try? fm.createSymbolicLink(atPath: dir + "/dragonctl", withDestinationPath: src)) != nil {
                Engine.log("dragonctl: linked \(dir)/dragonctl to the app's copy")
                return
            }
        }
    }
}
