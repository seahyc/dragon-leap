// The menu bar panel: a switch for on/off, the exits as rows with health, and a card that asks
// (never acts) when the current exit stops working. Modelled on the macOS Wi-Fi menu.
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
    var addExit: () -> Void = {}
    var quit: () -> Void = {}
    @Published var busy = false
    /// "Stay put" on a suggestion hides it until this exit works again.
    @Published var dismissed: String?
    /// Snapshot only (Snapshot.swift): draw a state without changing the engine or the advisor.
    var healthOverride: String?
    var proposalOverride: Proposal?
    /// Snapshot only: AppKit controls draw grey offscreen, so draw lookalikes instead.
    var snapshotting = false
    var health: String { healthOverride ?? engine.health }

    init(engine: Engine, installer: ExtensionInstaller, advisor: Advisor) {
        self.engine = engine
        self.installer = installer
        self.advisor = advisor
    }

    func changed() {
        if health == "working" { dismissed = nil }
        objectWillChange.send()
    }

    var isOn: Bool { engine.choice != "none" }
    var current: String? { isOn ? engine.choice : nil }

    /// The exit to suggest when the current one fails: the one that worked most recently.
    var suggestion: String? {
        guard isOn, health == "trouble", dismissed != engine.choice else { return nil }
        return engine.exits.filter { $0 != engine.choice }
            .max { (engine.lastWorked($0) ?? .distantPast) < (engine.lastWorked($1) ?? .distantPast) }
    }

    /// The exit the switch turns on: the last one used, else the first.
    var lastExit: String? {
        let last = UserDefaults(suiteName: DragonLeap.appGroup)?.string(forKey: "lastExit")
        return engine.exits.contains(last ?? "") ? last : engine.exits.first
    }

    var headline: String {
        if busy, let c = current { return "正在飞往\(label(c))…" }
        switch (isOn, health) {
        case (_, "offline"): return "没网，龙飞不起来"
        case (false, _): return "龙在打盹"
        case (true, "working"): return "经\(label(engine.choice))，腾云驾雾"
        case (true, "connecting"): return "正在飞往\(label(engine.choice))…"
        default: return "\(label(engine.choice))的门关了"
        }
    }

    var subline: String {
        if !isOn {
            var s = "直接走本地网络"
            if engine.detail == "on the home network" { return "到家了，不用龙了。" }
            if engine.keepHomeLink, engine.site != nil { s += engine.detail == "home link up" ? " · 回家通道已连" : " · 回家通道连接中" }
            return s
        }
        switch health {
        case "working":
            if let q = quality, q.lossPct >= 5 {
                return "能用，但这条路丢包 \(q.lossPct)%：大文件上传会慢。" + (q.uploadKBps.map { "上传约 \($0) KB/s。" } ?? "")
            }
            if let road = engine.pathMs[engine.choice], road >= 250 {
                return "能用，但今天路慢：光到\(label(engine.choice))就要 \(road) 毫秒，不怪隧道。"
            }
            let local = engine.localCountry == nil ? "" : " · 本地网站直连"
            return (engine.latencyMs.map { "正常 · \($0) 毫秒" } ?? "正常") + local
        case "connecting": return "扇两三下翅膀就好"
        case "offline": return "连上 Wi-Fi，我接着飞"
        default: return engine.detail.isEmpty ? "没有回应" : sentence(engine.detail)
        }
    }

    /// A four-character idiom for the moment, with its sense in English.
    var idiom: (String, String) {
        if busy { return ("马到成功", "马上就好") }
        switch (isOn, health) {
        case (_, "offline"): return ("望穿秋水", "等网中")
        case (false, _): return ("养精蓄锐", "歇会儿，待会儿再飞")
        case (true, "working"):
            if let road = engine.pathMs[engine.choice], road >= 250 { return ("好事多磨", "路慢，多担待") }
            return ("一路顺风", "一路畅通")
        case (true, "connecting"): return ("蓄势待发", "准备起飞")
        default: return ("塞翁失马", "换条路也许更好，你决定")
        }
    }

    func rowDetail(_ name: String) -> String {
        if name == current {
            switch health {
            case "working":
                // Several lines: the row is too narrow for all of it, and nothing here may be cut off.
                var first = engine.latencyMs.map { "已连接 · \($0) 毫秒" } ?? "已连接"
                if engine.family[name] == "IPv6" { first += " · IPv6" }
                var more: [String] = []
                if let q = quality { more.append("丢包 \(q.lossPct)%") }
                if let m = engine.manager(name) {
                    var pk = "包 \(engine.mtu(m)) 字节"
                    if let f = engine.packets.fit(exit: name, network: engine.packetNetwork) {
                        if f.mtu > engine.mtu(m) { pk += "（可放至 \(f.mtu)）" }
                        pk += "，" + ago(Date(timeIntervalSince1970: f.checked ?? f.measured)) + "测"
                    }
                    more.append(pk)
                }
                return more.isEmpty ? first : first + "\n" + more.joined(separator: " · ")
            case "connecting": return "连接中…"
            default: return engine.detail.isEmpty ? "没有回应" : sentence(engine.detail)
            }
        }
        let road = engine.pathMs[name].map { " · 距离 \($0) 毫秒" } ?? ""
        guard let t = engine.lastWorked(name) else { return "还没试过" + road }
        return "上次可用：" + ago(t) + road
    }

    /// The current exit's loss and upload on this network (PacketSize), if measured.
    var quality: PacketSize.Quality? { engine.packets.quality(exit: engine.choice, network: engine.packetNetwork) }

    func rowHealth(_ name: String) -> Color {
        guard name == current else { return engine.lastWorked(name) == nil ? .gray : Theme.jade.opacity(0.55) }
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
            Divider().padding(.vertical, 6)
            if m.engine.exits.isEmpty {
                emptyState
            } else {
                Text("出口").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.bottom, 2)
                ForEach(m.engine.exits, id: \.self) { name in exitRow(name) }
            }
            HStack(spacing: 6) {
                Cloud().stroke(Theme.ink.opacity(0.85), style: StrokeStyle(lineWidth: 1, lineCap: .round))
                    .frame(width: 16, height: 9)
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
            .disabled(m.busy || (m.engine.exits.isEmpty && !m.isOn))
            .help(m.isOn ? "关闭：直接走本地网络" : "开启：经\(m.lastExit.map(label) ?? "出口")上网") }
        }
        .padding(.horizontal, 4).padding(.top, 2)
    }

    private func banner(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.15)))
            .padding(.top, 8)
    }

    private func suggestionCard(_ other: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(label(m.engine.choice))没有回应").font(.system(size: 12, weight: .semibold))
            Text(m.engine.lastWorked(other).map { "\(label(other))上次可用是\(m.ago($0))。你来决定。" }
                 ?? "\(label(other))在这儿还没试过。你来决定。")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Button("飞往\(label(other))") { m.choose(other) }.panelButton(true, snapshot: m.snapshotting)
                Button("原地不动") { m.dismissed = m.engine.choice }.panelButton(false, snapshot: m.snapshotting)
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
        return Button { if !isCurrent { m.choose(name) } } label: {
            HStack(spacing: 9) {
                Text("龙").font(.system(size: 11, weight: .bold, design: .serif))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(isCurrent ? Theme.red : Color.secondary.opacity(0.18)))
                    .foregroundStyle(isCurrent ? Theme.gold : .primary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label(name) + (m.engine.via(name).map { "（经\(label($0))）" } ?? ""))
                        .font(.system(size: 13, weight: isCurrent ? .semibold : .regular))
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

/// 祥云: a small auspicious cloud, two curls on a base line.
struct Cloud: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let u = r.height
        p.move(to: CGPoint(x: r.minX, y: r.maxY)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addArc(center: CGPoint(x: r.minX + u * 0.55, y: r.maxY - u * 0.4), radius: u * 0.4, startAngle: .degrees(90), endAngle: .degrees(-180), clockwise: false)
        p.move(to: CGPoint(x: r.minX + u * 0.55, y: r.maxY))
        p.addArc(center: CGPoint(x: r.minX + u * 1.1, y: r.maxY - u * 0.5), radius: u * 0.5, startAngle: .degrees(180), endAngle: .degrees(-90), clockwise: false)
        p.addArc(center: CGPoint(x: r.minX + u * 1.1, y: r.maxY - u * 0.62), radius: u * 0.2, startAngle: .degrees(-90), endAngle: .degrees(120), clockwise: false)
        return p
    }
}
