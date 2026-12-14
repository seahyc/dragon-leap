// Pictures of the panel for the README, drawn by the app itself: no Screen Recording permission,
// no menu bar click. Each state is drawn from the live model, light and dark, at 2x.
//   open -g 'dragonleap://snapshot?dir=/tmp/dragonleap-shots'
// The proposal and "no answer" states are drawn over the real data; nothing is saved or switched.
import AppKit
import SwiftUI

enum Snapshot {
    static func run(_ m: PanelModel, dir: URL, done: @escaping ([String]) -> Void) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sample = Proposal(
            id: "asn:64500",
            rule: RouteRule(kind: "asn", value: "64500", name: "Example CDN AS64500", added: Date().timeIntervalSince1970, why: nil, by: "龙"),
            why: "直连 95 毫秒，走出口 414 毫秒", by: "龙", network: "", created: Date().timeIntervalSince1970)
        var states: [(String, String?, Proposal?, Selection?)] = [("panel", nil, nil, nil), ("proposal", nil, sample, nil), ("trouble", "trouble", nil, nil)]
        // WARP drawn on (or off) over the live choice, without switching anything.
        if m.isOn, m.hasWarp { var s = m.engine.selection; s.warp.toggle(); states.append((s.warp ? "warp" : "nowarp", nil, nil, s)) }
        var jobs: [(String, String?, Proposal?, Selection?, Bool)] = []
        for dark in [false, true] { for s in states { jobs.append((s.0, s.1, s.2, s.3, dark)) } }
        var written: [String] = []
        m.snapshotting = true
        func next() {
            guard !jobs.isEmpty else {
                m.healthOverride = nil; m.proposalOverride = nil; m.selectionOverride = nil; m.snapshotting = false; m.objectWillChange.send()
                return done(written)
            }
            let (name, health, proposal, sel, dark) = jobs.removeFirst()
            m.healthOverride = health; m.proposalOverride = proposal; m.selectionOverride = sel
            let url = dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
            if draw(m, dark: dark, to: url) { written.append(url.path) }
            DispatchQueue.main.async(execute: next)
        }
        next()
    }

    /// Lays the panel out in an offscreen window and draws it into a 2x bitmap.
    private static func draw(_ m: PanelModel, dark: Bool, to url: URL) -> Bool {
        let root = PanelView(m: m)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .environment(\.colorScheme, dark ? .dark : .light)
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        let window = KeyLookingWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false   // ARC owns it; the default double-frees on close()
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = host.appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        window.contentView = nil
        window.close()
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}

/// Controls in a window that isn't key draw grey (a switch looks off, a red button goes plain).
/// The offscreen window is never key, so it says it is.
private final class KeyLookingWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}
