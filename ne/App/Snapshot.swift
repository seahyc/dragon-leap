// Pictures of the panel for the README, drawn by the app itself: no Screen Recording permission,
// no menu bar click. Each state is drawn from the live model, light and dark, at 2x.
//   open -g 'dragonleap://snapshot?dir=/tmp/dragonleap-shots'
// The proposal and "no answer" states are drawn over the real data; nothing is saved or switched.
//   open -g 'dragonleap://snapshot?dir=/tmp/shots&demo=1'   the same states over made-up data (Demo), for public pictures
import AppKit
import SwiftUI

enum Snapshot {
    static func run(_ m: PanelModel, dir: URL, demo: Bool = false, done: @escaping ([String]) -> Void) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if demo { m.demo = .standard }
        let sample = Proposal(
            id: "asn:64500",
            rule: RouteRule(kind: "asn", value: "64500", name: "Example CDN AS64500", added: Date().timeIntervalSince1970, why: nil, by: "龙"),
            why: demo ? "直连 38 毫秒，走出口 290 毫秒" : "直连 95 毫秒，走出口 414 毫秒", by: "龙", network: "", created: Date().timeIntervalSince1970)
        var states: [(String, String?, Proposal?, Selection?)] = [("panel", nil, nil, nil), ("proposal", nil, sample, nil), ("trouble", "trouble", nil, nil)]
        // The layer chooser open, with a layer drawn on (or off) over the live choice, without switching anything.
        if m.isOn, let first = m.layers.first {
            var s = m.sel; s.layer = s.layer == nil ? first : nil
            states.append((s.layer != nil ? "layer" : "nolayer", nil, nil, s))
        }
        // A tunnel road (this exit carried inside another), when there is another exit to carry it.
        if m.isOn, let e = m.sel.exit, let t = m.roads(e).first(where: { Routes.carrier($0) != nil }) {
            var s = m.sel; s.road = t; s.layer = nil; states.append(("tunnel", nil, nil, s))
        }
        var jobs: [(String, String?, Proposal?, Selection?, Bool)] = []
        for dark in [false, true] { for s in states { jobs.append((s.0, s.1, s.2, s.3, dark)) } }
        var written: [String] = []
        m.snapshotting = true
        func next() {
            guard !jobs.isEmpty else {
                m.healthOverride = nil; m.proposalOverride = nil; m.selectionOverride = nil; m.demo = nil; m.snapshotting = false
                m.layersOpen = false; m.objectWillChange.send()
                return done(written)
            }
            let (name, health, proposal, sel, dark) = jobs.removeFirst()
            m.healthOverride = health; m.proposalOverride = proposal; m.selectionOverride = sel
            m.layersOpen = name == "layer" || name == "nolayer"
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

/// Made-up exits and numbers for pictures anyone can see: generic names, invented latencies, no addresses.
struct Demo {
    var exits = ["home", "home-relay", "work", "vps", "warp", "layer-另一层"]
    var choice = "home-relay"
    var vias: [String: String] = [:]
    var health = "working"
    var detail = ""
    var latencyMs: Int? = 46
    var localCountry: String? = "XX"
    var pathMs = ["home": 31, "home-relay": 12, "work": 9, "vps": 58]
    var lastWorked: [String: Date] = [:]
    var quality: PacketSize.Quality? = PacketSize.Quality(lossPct: 0, rttMs: 46, uploadKBps: 2400, uploadOK: true,
                                                                downloadKBps: 6800, measured: Date().timeIntervalSince1970)
    var mtu = 1380
    var measures: [String: Engine.RoadMeasure] = [:]

    static var standard: Demo {
        var d = Demo()
        let now = Date()
        d.lastWorked = ["home-relay": now.addingTimeInterval(-60), "home": now.addingTimeInterval(-3 * 3600),
                        "work": now.addingTimeInterval(-26 * 3600)]
        func m(_ ms: Int?, _ loss: Int?, e2e: Bool = true, up: Int? = nil, down: Int? = nil) -> Engine.RoadMeasure {
            var r = Engine.RoadMeasure(); r.ms = ms; r.loss = loss; r.endToEnd = e2e && loss != nil
            r.upload = up; r.download = down; return r
        }
        d.measures = ["home|direct": m(112, 4), "home|relay": m(46, 0), "home|via:work": m(61, 0), "home|via:vps": m(74, 1),
                      "work|direct": m(9, nil, e2e: false), "vps|direct": m(58, nil, e2e: false),
                      // layers on top of home by the relay
                      "layer|warp": m(71, 0, up: 1900, down: 5200), "layer|layer-另一层": m(nil, nil)]
        d.pathMs["layer-另一层"] = 164
        return d
    }
}
