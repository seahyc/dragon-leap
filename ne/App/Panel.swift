// The menu bar panel: a switch for on/off, then three separate choices (Selection.swift): the exit
// (where traffic comes out), the road (straight, or by a relay), and 外罩 (an optional layer such as
// WARP, carried inside the exit; one of any number set up). A card asks (never acts) when the current exit stops working. Modelled on the macOS Wi-Fi menu.
import SwiftUI

/// Lucky red and imperial gold, not system blue.
enum Theme {
    static let red = Color(red: 0.78, green: 0.06, blue: 0.13)      // 中国红
    static let gold = Color(red: 0.96, green: 0.76, blue: 0.30)     // 金
    static let jade = Color(red: 0.16, green: 0.62, blue: 0.42)     // working
    /// Red for text and line art: deep red on light, a lighter vermilion on dark, where 中国红 is hard to read.
    static let ink = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua]) != nil
            ? NSColor(red: 1.0, green: 0.52, blue: 0.44, alpha: 1)
            : NSColor(red: 0.72, green: 0.05, blue: 0.12, alpha: 1)
    })
}

final class PanelModel: ObservableObject {
    let engine: Engine
    let installer: ExtensionInstaller
    let advisor: Advisor
    var approve: (String) -> Void = { _ in }
    var dismiss: (String) -> Void = { _ in }
    var choose: (String?) -> Void = { _ in }
    var select: (Selection) -> Void = { _ in }
    var addExit: () -> Void = {}
    var quit: () -> Void = {}
    @Published var busy = false
    /// "Stay put" on a suggestion hides it until this exit works again.
    @Published var dismissed: String?
    /// Snapshot only (Snapshot.swift): draw a state without changing the engine or the advisor.
    var healthOverride: String?
    var proposalOverride: Proposal?
    var selectionOverride: Selection?
    /// Snapshot only: AppKit controls draw grey offscreen, so draw lookalikes instead.
    var snapshotting = false
    /// The 外罩 chooser is open (it folds to one line; Snapshot opens it).
    @Published var layersOpen = false
    var health: String { healthOverride ?? demo?.health ?? engine.health }

    init(engine: Engine, installer: ExtensionInstaller, advisor: Advisor) {
        self.engine = engine
        self.installer = installer
        self.advisor = advisor
    }

    func changed() {
        if health == "working" { dismissed = nil }
        objectWillChange.send()
    }

    var isOn: Bool { choice != "none" }
    /// The exit, road and layer as the panel shows them.
    var sel: Selection { selectionOverride ?? demo.map { Routes.decompose(choice: $0.choice, vias: $0.vias, exits: $0.exits) } ?? engine.selection }
    /// The exit row that is lit (a destination, never a relay copy or WARP).
    var current: String? { isOn ? sel.exit : nil }
    /// The configuration that runs: what health, packets and quality belong to.
    var running: String { choice }
    /// Snapshot's demo mode: made-up exits and numbers drawn through the real panel; the engine is never read or touched.
    var demo: Demo?
    var exits: [String] { demo?.exits ?? engine.exits }
    var destinations: [String] { Routes.destinations(exits) }
    func roads(_ exit: String) -> [String] { Routes.roads(exit, exits: exits) }
    var choice: String { demo?.choice ?? engine.choice }
    var detail: String { demo?.detail ?? engine.detail }
    var keepHomeLink: Bool { demo == nil && engine.keepHomeLink }
    var site: String? { demo == nil ? engine.site : nil }
    var pathMs: [String: Int] { demo?.pathMs ?? engine.pathMs }
    var latencyMs: Int? { demo != nil ? demo?.latencyMs : engine.latencyMs }
    var localCountry: String? { demo != nil ? demo?.localCountry : engine.localCountry }
    var family: [String: String] { demo != nil ? [:] : engine.family }
    func via(_ exit: String) -> String? { demo != nil ? demo?.vias[exit] : engine.via(exit) }
    func lastWorked(_ name: String) -> Date? { demo != nil ? demo?.lastWorked[name] : engine.lastWorked(name) }
    /// Every layer set up (WARP, others added with dragonctl layer add).
    var layers: [String] { Routes.layers(exits) }
    /// A road's numbers (Snapshot can stand in made-up ones).
    func roadMeasure(exit: String, road: String) -> Engine.RoadMeasure {
        if let fake = measureOverride?(exit, road) { return fake }
        guard let d = demo else { return engine.measure(exit: exit, road: road, layer: sel.layer) }
        var r = d.measures["\(exit)|\(road)"] ?? Engine.RoadMeasure()
        r.block = Routes.block(exit: exit, road: road, layer: sel.layer, exits: exits)
        return r
    }
    /// A layer's numbers on top of the chosen exit and road, and why it can't go on (if so).
    func layerMeasure(_ layer: String) -> Engine.RoadMeasure {
        guard let d = demo else { return engine.measure(layer: layer, exit: sel.exit, road: sel.road) }
        var r = d.measures["layer|\(layer)"] ?? Engine.RoadMeasure()
        if r.ms == nil { r.ms = d.pathMs[layer] }
        r.block = Routes.block(layer: layer, exit: sel.exit, road: sel.road, exits: exits)
        return r
    }
    /// "warp" -> "WARP", "layer-mullvad" -> "mullvad".
    func layerName(_ layer: String) -> String { Routes.layerLabel(layer) }
    /// Who sites see with this layer on.
    func layerFace(_ layer: String) -> String {
        layer == "warp" || layer.hasPrefix("warp-") ? "Cloudflare" : "「\(layerName(layer))」"
    }
    /// One line under a layer: who sites see, or why it can't go on now.
    func layerNote(_ layer: String?, block: Block?) -> String {
        let exit = sel.exit.map(short) ?? "出口"
        switch block {
        case .layerOnTunnel?: return "这条路已是隧道套隧道，再罩一层就是三层，龙不做。换直达或中转的路再罩。"
        case .noSuchLayer?: return "没有设好，dragonctl layers 看看"
        default: break
        }
        guard let layer else { return "网站看到的是\(exit)的地址" }
        return "网站看到的是 \(layerFace(layer)) 的地址，不是\(exit)的；多绕一层，会慢一点"
    }
    /// The numbers under a measured road or layer: "丢包 0% · 上行 550 KB/s · 下行 2.1 MB/s".
    func speeds(loss: Int?, up: Int?, down: Int?) -> String {
        var parts: [String] = []
        if let loss { parts.append("丢包 \(loss)%") }
        if let up { parts.append("↑上行 \(PacketPolicy.rate(up))") }
        if let down { parts.append("↓下行 \(PacketPolicy.rate(down))") }
        // Lines may break between the numbers, never inside one ("1.8 / MB/s").
        // Chinese may break between any two characters, so each part is glued with word joiners (U+2060).
        let glued = parts.map { p in p.replacingOccurrences(of: " ", with: "\u{00A0}").map(String.init).joined(separator: "\u{2060}") }
        return glued.joined(separator: " · ")
    }
    var measureOverride: ((String, String) -> Engine.RoadMeasure?)?
    /// One line under a road: what kind of road it is, or why it can't be used now.
    func roadNote(exit: String, road: String, block: Block?) -> String {
        switch block {
        case .layerOnTunnel?: return "罩着\(sel.layer.map(layerName) ?? "外罩")时不能用：会套三层"
        case .missing?, .carrierIsExit?, .noSuchLayer?: return "\(short(exit))没有这条路"
        case nil: break
        }
        switch Routes.hops(road).first {
        case nil: return "直接连到\(short(exit))"
        case .relay(let r)?: return "先到\(roadName(r))中转，同一把钥匙"
        case .tunnel(let c)?: return "装进\(short(c))的隧道里再走"
        }
    }

    /// The exit to suggest when the current one fails: the one that worked most recently.
    var suggestion: String? {
        guard isOn, health == "trouble", let now = sel.exit, dismissed != now else { return nil }
        return destinations.filter { $0 != now }
            .max { (worked($0) ?? .distantPast) < (worked($1) ?? .distantPast) }
    }

    /// When this exit last worked by any road.
    func worked(_ exit: String) -> Date? {
        roads(exit).compactMap { lastWorked(Routes.manager(exit: exit, road: $0, exits: exits)) }.max()
    }

    /// Pick another exit: its last road, the layer as it is.
    func pick(_ exit: String) {
        select(Selection(exit: exit, road: Routes.road(for: exit, remembered: (demo != nil ? [:] : engine.rememberedRoads), exits: exits), layer: sel.layer))
    }
    func pick(road: String) { var s = sel; s.road = road; select(s) }
    /// A layer, or nil for none. Folds the chooser again.
    func pick(layer: String?) { var s = sel; s.layer = layer; layersOpen = false; select(s) }

    /// The journey, station by station: 📍此地 → 🐎甲骨文 → 🏯家 → 🎭罩 WARP → 🌐网站. The mark is a picture
    /// beside the word, never instead of it (and left out of what VoiceOver reads).
    var stations: [(mark: String, name: String, lit: Bool)] {
        Routes.stations(sel).map { st -> (mark: String, name: String, lit: Bool) in
            if st == "here" { return (Marks.here, "此地", false) }
            if st == "site" { return (Marks.site, "网站", false) }
            if st.hasPrefix("layer:") { return (Marks.layer, "罩 " + layerName(String(st.dropFirst(6))), false) }
            if st.hasPrefix("road:") { return (Marks.relay, roadName(String(st.dropFirst(5))), false) }
            if st.hasPrefix("carrier:") { let c = String(st.dropFirst(8)); return (mark(c), short(c), false) }
            let e = String(st.dropFirst(5))
            return (mark(e), short(e), true)
        }
    }
    /// The exit's picture: the one the user set (dragonctl mark), else read from its name.
    func mark(_ exit: String) -> String {
        let own = UserDefaults(suiteName: DragonLeap.appGroup)?.dictionary(forKey: "marks") as? [String: String]
        return Marks.of(exit, override: own?[exit])
    }
    /// "de-home" -> "家": the last word, for the journey line.
    func short(_ exit: String) -> String { label(exit).split(separator: "·").last.map(String.init) ?? label(exit) }
    /// What it is now, in a few words: "德国·家（经甲骨文），罩 WARP".
    var place: String {
        guard let e = sel.exit else { return sel.layer.map(layerName) ?? "" }
        return label(e) + (sel.road == Selection.direct ? "" : "（经\(roadName(sel.road))）") + (sel.layer.map { "，罩 \(layerName($0))" } ?? "")
    }

    /// The exit the switch turns on: the last one used, else the first.
    var lastExit: String? {
        let last = UserDefaults(suiteName: DragonLeap.appGroup)?.string(forKey: "lastExit")
        return exits.contains(last ?? "") ? last : exits.first
    }

    var headline: String {
        // One picture leads each state, so the mood reads before the words do.
        if busy, isOn { return "🐲 正在飞往\(place)…" }
        switch (isOn, health) {
        case (_, "offline"): return "📡 没网，龙飞不起来"
        case (false, _): return "💤 龙在打盹"
        case (true, "working"): return "🐉 经\(sel.exit.map(label) ?? place)，腾云驾雾"   // the road and layer are on the journey line
        case (true, "connecting"): return "🐲 正在飞往\(place)…"
        default: return "🚪 \(place)的门关了"
        }
    }

    var subline: String {
        if !isOn {
            var s = "直接走本地网络"
            if detail == "on the home network" { return "到家了，不用龙了。" }
            if keepHomeLink, site != nil { s += detail == "home link up" ? " · 回家通道已连" : " · 回家通道连接中" }
            return s
        }
        switch health {
        case "working":
            if let q = quality, q.lossPct >= 5 {
                return "能用，但这条路丢包 \(q.lossPct)%：大文件上传会慢。" + (q.uploadKBps.map { "上行约 \(PacketPolicy.rate($0))。" } ?? "")
            }
            if let road = pathMs[carrier], road >= 250 {
                return "能用，但今天路慢：光到\(label(carrier))就要 \(road) 毫秒，不怪隧道。"
            }
            let local = localCountry == nil ? "" : " · 本地网站直连"
            return (latencyMs.map { "正常 · \($0) 毫秒" } ?? "正常") + local
        case "connecting": return "扇两三下翅膀就好"
        case "offline": return "连上 Wi-Fi，我接着飞"
        default: return detail.isEmpty ? "没有回应" : sentence(detail)
        }
    }

    /// A four-character idiom for the moment, its plain sense, and a picture of the idiom itself
    /// (顺风 a sail, 蓄势 a drawn bow), not of the state.
    var idiom: (String, String, String) {
        if busy { return ("马到成功", "马上就好", "🐎") }
        switch (isOn, health) {
        case (_, "offline"): return ("望穿秋水", "等网中", "🍂")
        case (false, _): return ("养精蓄锐", "歇会儿，待会儿再飞", "🍵")
        case (true, "working"):
            if let road = pathMs[carrier], road >= 250 { return ("好事多磨", "路慢，多担待", "🐢") }
            return ("一路顺风", "一路畅通", "⛵")
        case (true, "connecting"): return ("蓄势待发", "准备起飞", "🏹")
        default: return ("塞翁失马", "换条路也许更好，你决定", "🐴")
        }
    }

    /// The configuration packets leave this Mac in: the exit by its road (a layer rides inside it).
    var carrier: String { sel.exit.map { Routes.manager(exit: $0, road: sel.road, exits: exits) } ?? running }

    func rowDetail(_ name: String) -> String {
        if name == current {
            switch health {
            case "working":
                // Several lines: the row is too narrow for all of it, and nothing here may be cut off.
                var first = latencyMs.map { "已连接 · \($0) 毫秒" } ?? "已连接"
                if family[name] == "IPv6" { first += " · IPv6" }
                var more: [String] = []
                if let q = quality {
                    more.append(speeds(loss: q.lossPct, up: q.uploadKBps, down: q.downloadKBps))
                }
                if let d = demo { more.append("包 \(d.mtu) 字节，刚测") }
                else if let m = engine.manager(running) {
                    var pk = "包 \(engine.mtu(m)) 字节"
                    if let f = engine.packets.fit(exit: running, network: engine.packetNetwork) {
                        if f.mtu > engine.mtu(m) { pk += "（可放至 \(f.mtu)）" }
                        pk += "，" + ago(Date(timeIntervalSince1970: f.checked ?? f.measured)) + "测"
                    }
                    more.append(pk)
                }
                return ([first] + more).joined(separator: "\n")   // speeds, then the packet size: each its own line, nothing cut
            case "connecting": return "连接中…"
            default: return detail.isEmpty ? "没有回应" : sentence(detail)
            }
        }
        let best = roads(name).compactMap { pathMs[Routes.manager(exit: name, road: $0, exits: exits)] }.min()
        let road = best.map { " · 距离 \($0) 毫秒" } ?? ""
        guard let t = worked(name) else { return "还没试过" + road }
        return "上次可用：" + ago(t) + road
    }

    /// The current exit's loss, upload and download on this network (PacketSize), if measured.
    var quality: PacketSize.Quality? { demo != nil ? demo?.quality : engine.packets.quality(exit: engine.routeKey(running), network: engine.packetNetwork) }

    func rowHealth(_ name: String) -> Color {
        guard name == current else { return worked(name) == nil ? .gray : Theme.jade.opacity(0.55) }
        switch health {
        case "working": return Theme.jade
        case "connecting": return Theme.gold
        default: return .red
        }
    }

    private func sentence(_ d: String) -> String { zhDetail(d) }

    func ago(_ t: Date) -> String {
        let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "zh_CN")
        return f.localizedString(for: t, relativeTo: Date())
    }
}

struct PanelView: View {
    @ObservedObject var m: PanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !m.installer.problem.isEmpty { banner(m.installer.problem) }
            if let other = m.suggestion { suggestionCard(other) }
            else if let p = m.proposalOverride ?? m.advisor.proposal { routeCard(p) }
            if m.isOn, m.sel.exit != nil { journey }
            Divider().padding(.vertical, 6)
            if m.exits.isEmpty {
                emptyState
            } else {
                section("出口", "从哪儿出去")
                ForEach(m.destinations, id: \.self) { name in exitRow(name) }
                if m.isOn, m.sel.exit != nil {
                    if m.roads(m.sel.exit ?? "").count > 1 { roadControl }
                    if !m.layers.isEmpty { layerControl }
                }
            }
            HStack(spacing: 6) {
                Text(m.idiom.2).font(.system(size: 12)).accessibilityHidden(true)
                Text(m.idiom.0).font(.system(size: 12, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
                Text(m.idiom.1).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 6).padding(.top, 8)
            Divider().padding(.vertical, 6)
            footer
        }
        .padding(10)
        .frame(width: 290)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("龙").font(.system(size: 16, weight: .heavy, design: .serif))
                .frame(width: 30, height: 30)
                // A seal (印章): square, with a hairline frame inside the edge.
                .background(RoundedRectangle(cornerRadius: 4).fill(m.isOn ? Theme.red : Color.secondary.opacity(0.2)))
                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(m.isOn ? Theme.gold : Color.secondary.opacity(0.5), lineWidth: 0.9).padding(2.5))
                .foregroundStyle(m.isOn ? Theme.gold : .secondary)
                .rotationEffect(.degrees(m.busy ? 8 : 0))
                .animation(m.busy ? .easeInOut(duration: 0.35).repeatForever(autoreverses: true) : .default, value: m.busy)
            VStack(alignment: .leading, spacing: 1) {
                Text(m.headline).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Text(m.subline).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if m.snapshotting { SnapSwitch(on: m.isOn) } else { Toggle("", isOn: Binding(
                get: { m.isOn },
                set: { on in m.choose(on ? m.lastExit : nil) }
            ))
            .toggleStyle(.switch).labelsHidden().controlSize(.small).tint(Theme.red)
            .disabled(m.busy || (m.exits.isEmpty && !m.isOn))
            .help(m.isOn ? "关闭：直接走本地网络" : "开启：经\(m.lastExit.map(label) ?? "出口")上网") }
        }
        .padding(.horizontal, 4).padding(.top, 2)
    }

    private func section(_ title: String, _ hint: String) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.system(size: 11, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
            Text(hint).font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6).padding(.bottom, 2)
    }

    /// 驿路: the stations the packets pass, the exit in red. Wraps rather than cut anything.
    private var journey: some View {
        FlowRow(spacing: 3) {
            ForEach(Array(m.stations.enumerated()), id: \.offset) { i, st in
                HStack(spacing: 3) {
                    if i > 0 { Text("→").font(.system(size: 10)).foregroundStyle(.tertiary) }
                    (Text(st.mark + " ").font(.system(size: 9.5)) + Text(st.name).font(.system(size: 10.5, weight: st.lit ? .semibold : .regular)))
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .foregroundStyle(st.lit ? Theme.ink : .secondary)
                        .background(Capsule().fill(st.lit ? Theme.red.opacity(0.16) : Color.secondary.opacity(0.12)))
                }
            }
        }
        .padding(.horizontal, 4).padding(.top, 7)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("路线：" + m.stations.map(\.name).joined(separator: "，"))
    }

    /// 路: one row per road, so it keeps working with many. Each row says how packets get there (直达, a relay
    /// in front, or another exit carrying this one), what that road measured last, and why when it can't be used.
    private var roadControl: some View {
        let exit = m.sel.exit ?? ""
        return VStack(alignment: .leading, spacing: 2) {
            section("路", "怎么到\(m.short(exit))")
            VStack(spacing: 1) {
                ForEach(m.roads(exit), id: \.self) { road in roadRow(exit: exit, road: road) }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.10)))
            .padding(.horizontal, 4)
        }
        .padding(.top, 8)
    }

    private func roadRow(exit: String, road: String) -> some View {
        let q = m.roadMeasure(exit: exit, road: road)
        let on = road == m.sel.road, ok = q.block == nil
        let hop = Routes.hops(road).first
        return Button { if ok && !on { m.pick(road: road) } } label: {
            HStack(alignment: .center, spacing: 8) {
                // The hop as a seal: 直 straight, 驿 a relay station, 套 a tunnel inside a tunnel.
                Text(hop == nil ? "直" : { if case .relay = hop! { return "驿" } else { return "套" } }())
                    .font(.system(size: 10.5, weight: .bold, design: .serif))
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 3).fill(on ? Theme.red.opacity(0.85) : Color.secondary.opacity(0.16)))
                    .foregroundStyle(on ? Theme.gold : .secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(road == Selection.direct ? "直达" : "经\(roadName(road))")
                        .font(.system(size: 12, weight: on ? .semibold : .regular))
                    Text(m.roadNote(exit: exit, road: road, block: q.block))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 0) {
                    Text(q.ms.map { "\($0) 毫秒" } ?? "未测")
                        .font(.system(size: 11, weight: on ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(q.ms == nil ? .tertiary : .primary)
                    if let l = q.loss { Text("丢包 \(l)%").font(.system(size: 9.5).monospacedDigit()).foregroundStyle(l >= 3 ? Theme.ink : .secondary) }
                    else if q.ms != nil, !q.endToEnd { Text("到第一站").font(.system(size: 9.5)).foregroundStyle(.tertiary) }
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .foregroundStyle(ok ? .primary : .tertiary)
            .opacity(ok ? 1 : 0.6)
            .background(RoundedRectangle(cornerRadius: 5).fill(on ? Color(nsColor: .controlColor) : .clear)
                .shadow(color: .black.opacity(on ? 0.18 : 0), radius: 0.8, y: 0.5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? Theme.ink.opacity(0.55) : .clear, lineWidth: 0.8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!ok || m.busy)
        .accessibilityLabel((road == Selection.direct ? "直达" : "经\(roadName(road))") + (on ? "，当前" : "") + "，" + m.roadNote(exit: exit, road: road, block: q.block))
    }

    /// 外罩: an optional layer (WARP, or any other set up) carried inside the chosen exit. Folded, one line
    /// says which; open, one row per layer like the 路 list, so it keeps working with many.
    private var layerControl: some View {
        let on = m.sel.layer
        return VStack(alignment: .leading, spacing: 2) {
            Button { withAnimation(.easeOut(duration: 0.15)) { m.layersOpen.toggle() } } label: {
                HStack(spacing: 5) {
                    Text("外罩").font(.system(size: 11, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
                    Text("出口之外，再罩一层").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(on.map { Marks.layer + " " + m.layerName($0) } ?? "无").font(.system(size: 11, weight: on == nil ? .regular : .semibold))
                        .foregroundStyle(on == nil ? .secondary : .primary)
                    Image(systemName: m.layersOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6).padding(.bottom, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("外罩：" + (on.map(m.layerName) ?? "无") + (m.layersOpen ? "，已展开" : "，点按展开"))
            if m.layersOpen {
                VStack(spacing: 1) {
                    layerRow(nil)
                    ForEach(m.layers, id: \.self) { l in layerRow(l) }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.10)))
                .padding(.horizontal, 4)
            }
        }
        .padding(.top, 8)
        .help("外罩不是另一个出口：它套在出口里面走，一条隧道里再包一层，由龙统一管理。")
    }

    /// One layer (nil: none). The seal says 罩 or 无; numbers are from the last time it ran on this exit and road.
    private func layerRow(_ layer: String?) -> some View {
        let q = layer.map(m.layerMeasure) ?? Engine.RoadMeasure()
        let on = layer == m.sel.layer, ok = q.block == nil
        let numbers = m.speeds(loss: q.loss, up: q.upload, down: q.download)
        return Button { if ok && !on { m.pick(layer: layer) } } label: {
            HStack(alignment: .center, spacing: 8) {
                Text(layer == nil ? "无" : "罩")
                    .font(.system(size: 10.5, weight: .bold, design: .serif))
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 3).fill(on ? Theme.red.opacity(0.85) : Color.secondary.opacity(0.16)))
                    .foregroundStyle(on ? Theme.gold : .secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(layer.map(m.layerName) ?? "不罩").font(.system(size: 12, weight: on ? .semibold : .regular))
                    Text(m.layerNote(layer, block: q.block))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !numbers.isEmpty, ok {
                        Text(numbers).font(.system(size: 9.5).monospacedDigit()).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if layer != nil {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(q.ms.map { "\($0) 毫秒" } ?? "未测")
                            .font(.system(size: 11, weight: on ? .semibold : .regular).monospacedDigit())
                            .foregroundStyle(q.ms == nil ? .tertiary : .primary)
                        if q.ms != nil, !q.endToEnd { Text("到第一站").font(.system(size: 9.5)).foregroundStyle(.tertiary) }
                    }
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .foregroundStyle(ok ? .primary : .tertiary)
            .opacity(ok ? 1 : 0.6)
            .background(RoundedRectangle(cornerRadius: 5).fill(on ? Color(nsColor: .controlColor) : .clear)
                .shadow(color: .black.opacity(on ? 0.18 : 0), radius: 0.8, y: 0.5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? Theme.ink.opacity(0.55) : .clear, lineWidth: 0.8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!ok || m.busy)
        .accessibilityLabel((layer.map(m.layerName) ?? "不罩") + (on ? "，当前" : "") + "，" + m.layerNote(layer, block: q.block))
    }

    private func banner(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.15)))
            .padding(.top, 8)
    }

    private func suggestionCard(_ other: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(m.place)没有回应").font(.system(size: 12, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            Text(m.worked(other).map { "\(label(other))上次可用是\(m.ago($0))。你来决定。" }
                 ?? "\(label(other))在这儿还没试过。你来决定。")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Button("飞往\(label(other))") { m.pick(other) }.panelButton(true, snapshot: m.snapshotting)
                Button("原地不动") { m.dismissed = m.sel.exit }.panelButton(false, snapshot: m.snapshotting)
            }
        }
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.gold.opacity(0.16)))
        .padding(.top, 8)
    }

    /// The route advisor (or an agent) found a faster road: ask, never act.
    private func routeCard(_ p: Proposal) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("有条近路：\(p.rule.name)").font(.system(size: 12, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            Text((p.why.isEmpty ? "" : p.why + "。") + (p.by == "龙" ? "" : "\(p.by)建议。") + "直连会重连出口一两秒。")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("以后直连") { m.approve(p.id) }.panelButton(true, snapshot: m.snapshotting)
                Button("保持现状") { m.dismiss(p.id) }.panelButton(false, snapshot: m.snapshotting)
            }
        }
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.jade.opacity(0.13)))
        .padding(.top, 8)
    }

    private func exitRow(_ name: String) -> some View {
        let isCurrent = name == m.current
        return Button { if !isCurrent { m.pick(name) } } label: {
            HStack(spacing: 9) {
                // The exit's own picture in the round seal (🏯 家, 🏢 公司, ☁️ 云主机, 🏮 otherwise).
                Text(m.mark(name)).font(.system(size: 13))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(isCurrent ? Theme.red : Color.secondary.opacity(0.18)))
                    .foregroundStyle(isCurrent ? Theme.gold : .primary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label(name) + (m.via(name).map { "（经\(label($0))）" } ?? ""))
                        .font(.system(size: 13, weight: isCurrent ? .semibold : .regular)).fixedSize(horizontal: false, vertical: true)
                    Text(m.rowDetail(name)).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Circle().fill(m.rowHealth(name)).frame(width: 7, height: 7)
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 7).fill(isCurrent ? Theme.red.opacity(0.14) : .clear))
        }
        .buttonStyle(RowStyle())
        .disabled(m.busy)
        .help(isCurrent ? "正骑着这条龙" : "经\(label(name))上网")
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("还没有出口").font(.system(size: 12, weight: .semibold))
            Text("喂龙一个 WireGuard 配置文件，我们就起飞。").font(.system(size: 11.5)).foregroundStyle(.secondary)
            Button("添加出口…") { m.addExit() }.controlSize(.small)
        }
        .padding(.horizontal, 6)
    }

    private var footer: some View {
        HStack {
            Button("添加出口…") { m.addExit() }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Theme.ink)
            Spacer()
            Button("退出") { m.quit() }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Theme.ink)
                .help("退出菜单。隧道会继续运行；要断开请先关掉开关。")
        }
        .padding(.horizontal, 6)
    }
}

/// Lays children left to right and wraps to the next line instead of truncating.
struct FlowRow: Layout {
    var spacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(proposal.width ?? .infinity, subviews)
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0,
                      height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0)))
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = b.minY
        for row in arrange(b.width, subviews) {
            var x = b.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - s.height) / 2), proposal: .unspecified)
                x += s.width + spacing
            }
            y += row.height + spacing
        }
    }
    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> [(items: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], width: CGFloat, height: CGFloat)] = []
        var cur: (items: [Int], width: CGFloat, height: CGFloat) = ([], 0, 0)
        for (i, v) in subviews.enumerated() {
            let s = v.sizeThatFits(.unspecified)
            let w = cur.items.isEmpty ? s.width : cur.width + spacing + s.width
            if w > width, !cur.items.isEmpty { rows.append(cur); cur = ([i], s.width, s.height) }
            else { cur.items.append(i); cur.width = w; cur.height = max(cur.height, s.height) }
        }
        if !cur.items.isEmpty { rows.append(cur) }
        return rows
    }
}

/// Highlights a row on hover, like a menu item, without the system button chrome.
struct RowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovered in
            configuration.label
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(configuration.isPressed ? 0.12 : hovered ? 0.06 : 0)))
        }
    }
}

struct Hovering<Content: View>: View {
    @State private var hovered = false
    let content: (Bool) -> Content
    init(@ViewBuilder content: @escaping (Bool) -> Content) { self.content = content }
    var body: some View { content(hovered).onHover { hovered = $0 } }
}

/// The panel's buttons; in a snapshot, drawn by hand to look like the real ones.
extension View {
    @ViewBuilder func panelButton(_ prominent: Bool, snapshot: Bool) -> some View {
        if snapshot { buttonStyle(SnapButton(prominent: prominent)) }
        else if prominent { buttonStyle(.borderedProminent).tint(Theme.red).controlSize(.small) }
        else { controlSize(.small) }
    }
}

struct SnapButton: ButtonStyle {
    let prominent: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 11.5))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .background(RoundedRectangle(cornerRadius: 5).fill(prominent ? Theme.red : Color(nsColor: .controlColor)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(prominent ? 0 : 0.18), lineWidth: 0.5))
    }
}

struct SnapSwitch: View {
    let on: Bool
    var body: some View {
        Capsule().fill(on ? Theme.red : Color.secondary.opacity(0.3))
            .frame(width: 32, height: 18)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(.white).shadow(color: .black.opacity(0.25), radius: 0.8, y: 0.5).padding(1.5)
            }
    }
}
