// Dragon Leap (Network Extension engine): a menu bar panel to pick an exit or turn it off.
// 龙 solid = an exit is on, outlined = off, notched = trouble. The user's choice always wins;
// trouble produces a question (panel card, notification), never a switch.
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

/// "home" -> "新加坡·家". Known words are translated; anything else is kept as written.
let labelWords: [String: String] = [
    "sg": "新加坡", "hk": "香港", "cn": "中国", "us": "美国", "jp": "日本", "tw": "台湾", "my": "马来西亚",
    "uk": "英国", "de": "德国", "au": "澳洲", "kr": "韩国", "id": "印尼",
    "home": "家", "office": "办公室", "lan": "局域网", "link": "通道", "work": "公司", "vps": "云主机",
    "oracle": "甲骨文", "relay": "中转站", "warp": "WARP",
]
/// A road's name: "oracle" -> "甲骨文", "ts" -> "Tailscale"; "direct" -> "直达".
/// A tunnel road names the exit that carries: "via:de-office" -> "办公室".
func roadName(_ road: String) -> String {
    if let c = Routes.carrier(road) { return shortLabel(c) }
    return road == Selection.direct ? "直达" : road == "ts" ? "Tailscale" : labelWords[road] ?? road
}
/// An exit's last word only: "de-office" -> "办公室" (the place, without the country).
func shortLabel(_ name: String) -> String {
    let w = name.split(separator: "-").last.map(String.init) ?? name
    return labelWords[w.lowercased()] ?? label(name)
}
func label(_ name: String) -> String {
    var base = name
    var via = ""
    if base.hasSuffix("-ts") { base = String(base.dropLast(3)); via = "（Tailscale）" }
    if base.hasSuffix("-oracle") { base = String(base.dropLast(7)); via = "（经甲骨文）" }
    if base == "home-link" { return "回家通道" }
    let words = base.split(separator: "-").map { w -> String in
        labelWords[w.lowercased()] ?? (w.count <= 2 ? w.uppercased() : w.prefix(1).uppercased() + w.dropFirst())
    }
    return words.joined(separator: "·") + via
}

/// Country code -> its Chinese name ("CN" -> "中国").
func countryName(_ cc: String) -> String {
    Locale(identifier: "zh_CN").localizedString(forRegionCode: cc) ?? cc
}

/// The engine's English details, in Chinese ("office: no reply from the far end" -> "对端没有回应").
func zhDetail(_ d: String) -> String {
    let s = d.split(separator: ":", maxSplits: 1).last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? d
    let known: [String: String] = [
        "no reply from the far end": "对端没有回应", "starting": "正在启动", "no Wi-Fi or network": "没有 Wi-Fi 或网络",
        "home link up": "回家通道已连", "on the home network": "在家里的网络上", "not answering": "没有回应",
    ]
    if let k = known[s] { return k }
    if s.hasSuffix("did not come up") { return "没能连上" }
    if s.hasSuffix("is not set up") { return "还没设置" }
    return s
}

final class Bar: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let engine = Engine()
    let advisor = Advisor()
    let installer = ExtensionInstaller()
    let updater = Updater()
    let popover = NSPopover()
    lazy var model = PanelModel(engine: engine, installer: installer, advisor: advisor)
    var busy = false { didSet { model.busy = busy } }
    var troubleSince: Date?
    var notifiedAt: [String: Date] = [:]
    var drawn: (on: Bool, trouble: Bool)?

    // 龙 in a rounded tile. On: a lucky-red tile with a gold glyph (in colour, the one moment it
    // should stand out). Off: an outline that follows the menu bar's own colour. Trouble: a dot
    // cut into the top-right corner.
    func icon(on: Bool, trouble: Bool) -> NSImage {
        let red = NSColor(srgbRed: 0.78, green: 0.06, blue: 0.13, alpha: 1)
        let gold = NSColor(srgbRed: 0.98, green: 0.80, blue: 0.33, alpha: 1)
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in
            let tile = NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 4.5, yRadius: 4.5)
            let font = NSFont(name: "PingFangSC-Semibold", size: 12.5) ?? NSFont.systemFont(ofSize: 12.5, weight: .semibold)
            if on {
                red.setFill(); tile.fill()
                let text = NSAttributedString(string: "龙", attributes: [.font: font, .foregroundColor: gold])
                let sz = text.size()
                text.draw(at: NSPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2 + 0.3))
            } else {
                NSColor.black.set(); tile.lineWidth = 1.3; tile.stroke()
                let text = NSAttributedString(string: "龙", attributes: [.font: font, .foregroundColor: NSColor.black])
                let sz = text.size()
                text.draw(at: NSPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2 + 0.3))
            }
            if trouble {
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: NSRect(x: r.maxX - 8, y: r.maxY - 8, width: 9, height: 9)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                (on ? gold : NSColor.black).setFill()
                NSBezierPath(ovalIn: NSRect(x: r.maxX - 6, y: r.maxY - 6, width: 5, height: 5)).fill()
            }
            return true
        }
        img.isTemplate = !on
        return img
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // Relaunched by an update through Launch Services: let the login item's job run the app.
        if Updater.handOverToLaunchd() { exit(0) }
        DragonctlLink.ensure()
        model.choose = { [weak self] name in self?.choose(name) }
        model.select = { [weak self] sel in self?.select(sel) }
        model.addExit = { [weak self] in self?.popover.performClose(nil); self?.addExit() }
        model.quit = { NSApp.terminate(nil) }
        popover.behavior = .transient
        // The popover must know its real size before it opens: positioned at a provisional size,
        // it re-fits after SwiftUI measures and ends up hanging far below the menu bar.
        let host = NSHostingController(rootView: PanelView(m: model))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.animates = false
        item.button?.target = self
        item.button?.action = #selector(clicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        engine.onChange = { [weak self] in self?.draw(); self?.watchForTrouble() }
        engine.onShrink = { exit, from, to in
            let c = UNMutableNotificationContent()
            c.title = "🐉 此路窄，大包难过"
            c.body = "已将「\(label(exit))」的包长（MTU）由 \(from) 收至 \(to) 字节，重连片刻即好。大图与上传，从此可过。"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "shrink-\(exit)", content: c, trigger: nil))
        }
        engine.onGrow = { exit, from, to in
            let c = UNMutableNotificationContent()
            c.title = "🎐 路宽了，包也放大"
            c.body = "趁「\(label(exit))」空闲，包长（MTU）由 \(from) 放至 \(to) 字节，重连只一瞬。大文件会快一些。"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "grow-\(exit)", content: c, trigger: nil))
        }
        // Route advisor: watch while an exit is on; approved rules go to the tunnel on reconnect.
        engine.directRules = { [advisor] in advisor.directPrefixes() }
        advisor.exitOn = { [weak self] in self.map { $0.engine.choice != "none" && $0.engine.health == "working" } ?? false }
        advisor.country = { [weak self] in self?.engine.localCountry }
        advisor.directCountry = { [weak self] in self.flatMap { $0.engine.localStaysLocal ? $0.engine.localCountry : nil } }
        advisor.onChange = { [weak self] in self?.model.changed() }
        advisor.onRules = { [weak self] in self?.engine.restartExit() }
        model.approve = { [weak self] id in self?.advisor.approve(id) }
        model.dismiss = { [weak self] id in self?.advisor.dismiss(id) }
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.advisor.tick() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.advisor.tick() }
        // A new tunnel build replaces the running extension, which stops the tunnel: bring the
        // user's choice straight back instead of waiting for the next timer tick.
        installer.onChange = { [weak self] in
            self?.draw()
            if self?.installer.problem.isEmpty == true { self?.engine.apply() }
        }
        installer.activate()
        setUpNotifications()
        // Re-apply the saved choice (only ever the chosen exit, the home link, or nothing).
        engine.load { [weak self] in self?.engine.apply() }
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.engine.apply(); self?.updater.tick()
        }
        updater.safe = { [weak self] in self?.engine.quietForUpdate ?? false }
        updater.start()
        if let v = Updater.justUpdated() {
            let c = UNMutableNotificationContent()
            c.title = "🧧 DragonLeap已更新到 \(v)"
            c.body = "趁隧道空闲时换的新版，你的出口没变。"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "updated", content: c, trigger: nil))
        }
        draw()
    }

    /// Opening the app again (Spotlight, Finder, Dock) shows the panel. If the menu bar icon is
    /// hidden (a crowded menu bar puts new icons under the notch), the panel opens in its own window.
    private var floating: NSPanel?
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel(); return false
    }

    func showPanel() {
        engine.refresh()
        engine.measurePaths(force: true)
        if let button = item.button, let w = button.window, w.occlusionState.contains(.visible), w.frame.maxY > 0 {
            if !popover.isShown { fitPopover(); popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
            popover.contentViewController?.view.window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let panel = floating ?? {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 310, height: 320),
                            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
            p.titleVisibility = .hidden; p.titlebarAppearsTransparent = true; p.isFloatingPanel = true
            p.contentViewController = NSHostingController(rootView: PanelView(m: model))
            p.isReleasedWhenClosed = false
            return p
        }()
        floating = panel
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: f.maxX - panel.frame.width - 12, y: f.maxY - 8))
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func fitPopover() {
        guard let view = popover.contentViewController?.view else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        if size.width > 0, size.height > 0 { popover.contentSize = size }
    }

    @objc func clicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp { return showRareMenu() }
        if popover.isShown { popover.performClose(nil); return }
        engine.refresh()
        fitPopover()
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    @objc func checkUpdates() { updater.checkNow() }

    /// Right-click: the things you need rarely, kept out of the everyday panel.
    func showRareMenu() {
        let m = NSMenu()
        m.addItem(withTitle: "添加出口…", action: #selector(addExit), keyEquivalent: "").target = self
        if !engine.exits.isEmpty {
            let remove = NSMenuItem(title: "移除出口", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for e in engine.exits {
                let mi = NSMenuItem(title: label(e), action: #selector(removeExit(_:)), keyEquivalent: "")
                mi.representedObject = e; mi.target = self
                sub.addItem(mi)
            }
            remove.submenu = sub
            m.addItem(remove)
        }
        let local = NSMenuItem(title: "本地流量直连" + (engine.localCountry.map { "（\(countryName($0))）" } ?? ""), action: #selector(toggleLocal), keyEquivalent: "")
        local.state = engine.localStaysLocal ? .on : .off; local.target = self
        local.toolTip = "你所在国家的网站不走出口，直接走本地网络：更快，出口只负责真正需要它的流量。"
        m.addItem(local)
        let rules = NSMenuItem(title: "路由规则", action: nil, keyEquivalent: "")
        let rsub = NSMenu()
        rsub.addItem(withTitle: "添加直连规则…", action: #selector(addRule), keyEquivalent: "").target = self
        if !advisor.state.rules.isEmpty {
            rsub.addItem(.separator())
            rsub.addItem(NSMenuItem(title: "点一下即移除：", action: nil, keyEquivalent: ""))
            for r in advisor.state.rules {
                let mi = NSMenuItem(title: "直连 \(r.name)" + (r.why.map { "（\($0)）" } ?? ""), action: #selector(removeRule(_:)), keyEquivalent: "")
                mi.representedObject = r.key; mi.target = self
                rsub.addItem(mi)
            }
        }
        rules.submenu = rsub
        m.addItem(rules)
        if let site = engine.site {
            let keep = NSMenuItem(title: "关闭时保持回家通道", action: #selector(toggleHomeLink), keyEquivalent: "")
            keep.state = engine.keepHomeLink ? .on : .off; keep.target = self
            m.addItem(keep)
        }
        m.addItem(.separator())
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        m.addItem(withTitle: updater.pending.map { "新版 \($0) 已备好，空闲时自动换上" } ?? "检查更新（现为 \(ver)）",
                  action: #selector(checkUpdates), keyEquivalent: "").target = self
        m.addItem(withTitle: "退出DragonLeap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = m
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc func toggleHomeLink() { engine.keepHomeLink.toggle() }
    @objc func removeRule(_ sender: NSMenuItem) { (sender.representedObject as? String).map(advisor.remove) }

    /// A domain, an address or range, or an AS number that should skip the exit.
    @objc func addRule() {
        let a = NSAlert()
        a.messageText = "哪些地方直连，不走出口？"
        a.informativeText = "填一个域名（example.com）、地址或网段（1.2.3.0/24），或网络编号（AS64500）。出口会重连一两秒。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "example.com"
        a.accessoryView = field
        a.addButton(withTitle: "直连"); a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return }
        guard let r = advisor.parse(field.stringValue, by: "你", why: nil) else {
            let e = NSAlert(); e.messageText = "看不懂“\(field.stringValue)”"; e.informativeText = "试试 example.com、1.2.3.0/24 或 AS64500。"; e.runModal(); return
        }
        guard r.kind == "domain" else { return advisor.add(r) }
        DispatchQueue.global(qos: .userInitiated).async {
            let found = !Advisor.addresses(r.value).isEmpty
            DispatchQueue.main.async {
                if found { return self.advisor.add(r) }
                self.alert("“\(r.value)”查不到地址", "这条规则什么也匹配不到。域名规则不包括子域名，请填应用实际连接的完整主机名。")
            }
        }
    }
    @objc func toggleLocal() { engine.localStaysLocal.toggle() }

    func choose(_ name: String?) {
        if let name { UserDefaults(suiteName: DragonLeap.appGroup)?.set(name, forKey: "lastExit") }
        busy = true; draw()
        engine.choose(name) { [weak self] error in
            self?.busy = false; self?.draw()
            if let error { self?.alert("飞不起来", error) }
        }
    }

    /// Exit, road and layer from the panel or dragonctl: one reconnect at most.
    func select(_ sel: Selection, then log: ((String) -> Void)? = nil) {
        busy = true; draw()
        engine.select(sel) { [weak self] error in
            guard let self else { return }
            if self.engine.choice != "none" { UserDefaults(suiteName: DragonLeap.appGroup)?.set(self.engine.choice, forKey: "lastExit") }
            self.busy = false; self.draw()
            if let log { log(error.map { "error \($0.localizedDescription)" } ?? "ok \(self.engine.choice)") }
            else if let error { self.alert("飞不起来", error) }
        }
    }

    /// Another exit, keeping the layer as it is and the road last used with that exit.
    func leap(_ exit: String) {
        let sel = engine.selection
        select(Selection(exit: exit, road: Routes.road(for: exit, remembered: engine.rememberedRoads, exits: engine.exits), layer: sel.layer))
    }

    // MARK: notify, never act (docs/DESIGN.md: the user decides every switch)

    func setUpNotifications() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let stay = UNNotificationAction(identifier: "stay", title: "原地不动")
        c.setNotificationCategories([UNNotificationCategory(identifier: "trouble", actions: [stay], intentIdentifiers: [])])
    }

    /// After a minute of trouble on the chosen exit, ask once (per exit, per 15 minutes).
    func watchForTrouble() {
        guard engine.choice != "none", engine.health == "trouble" else { troubleSince = nil; return }
        let now = Date()
        let since = troubleSince ?? now
        troubleSince = since
        let x = engine.selection.exit ?? engine.choice
        guard now.timeIntervalSince(since) >= 60, now.timeIntervalSince(notifiedAt[x] ?? .distantPast) >= 900 else { return }
        notifiedAt[x] = now
        let other = model.suggestion ?? engine.destinations.first { $0 != x }
        let content = UNMutableNotificationContent()
        content.title = "🚪 \(label(x))的门关了"
        let why = zhDetail(engine.detail.isEmpty ? "not answering" : engine.detail)
        content.body = other.map { "\(why)。要飞往\(label($0))吗？你说了才换。" } ?? "\(why)。你说了才换。"
        content.categoryIdentifier = "trouble"
        content.userInfo = ["other": other ?? ""]
        var actions: [UNNotificationAction] = [UNNotificationAction(identifier: "stay", title: "原地不动")]
        if let other {
            actions.insert(UNNotificationAction(identifier: "leap", title: "飞往\(label(other))"), at: 0)
        }
        UNUserNotificationCenter.current().setNotificationCategories([UNNotificationCategory(identifier: "trouble", actions: actions, intentIdentifiers: [])])
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "trouble-\(x)", content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let other = response.notification.request.content.userInfo["other"] as? String ?? ""
        DispatchQueue.main.async {
            switch response.actionIdentifier {
            case "leap" where !other.isEmpty: self.leap(other)
            case UNNotificationDefaultActionIdentifier: self.item.button.map { self.clicked($0) }
            default: break
            }
            done()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    // MARK: control from scripts and agents
    //
    //   open -g 'dragonleap://choose?exit=home'      (or exit=none)
    //   open -g 'dragonleap://select?exit=home&road=oracle&layer=warp'   (layer=off; any left out stays as it is; warp=1/0 still works)
    //   open -g 'dragonleap://import?path=/path/home.conf'   (named after the file)
    //   open -g 'dragonleap://import?path=/path/home-lan.conf&name=home&full=1'   (same key, as a full exit)
    //   open -g 'dragonleap://via?exit=home&through=office'   (a tunnel inside a tunnel; through=none)
    //   open -g 'dragonleap://relay?from=home&name=home-oracle&endpoint=1.2.3.4:51820'   (same exit via a UDP relay)
    //   open -g 'dragonleap://endpoint6?exit=home&endpoint=home6.example.com:51820'   (IPv6 front door, used when the network has IPv6)
    //   open -g 'dragonleap://remove?exit=sg-old'
    //   open -g 'dragonleap://local?on=0'                 (Local Traffic Stays Local off; on=1 on)
    //   open -g 'dragonleap://rule?add=example.com&by=agent'   (or remove=domain:example.com)
    //   open -g 'dragonleap://propose?rule=AS64500&why=...&by=agent'   (asks the user in the panel)
    //   open -g 'dragonleap://proposal?id=asn:64500&accept=1'  (relays the user's answer)
    //   open -g 'dragonleap://advise'                      (sample now; data in routes.json)
    //
    // These do exactly what the menu does, nothing more: the choice is still the only input.
    // Results go to control.log, one line each, in the group container and in ~/Library/Application Support/DragonLeap.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { control(url) }
    }

    func control(_ url: URL) {
        guard url.scheme == "dragonleap", let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let q = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        let log: (String) -> Void = { line in Self.controlLog("\(url.host ?? "?") \(line)") }
        let run = { [weak self] in
            guard let self else { return }
            switch url.host {
            case "choose":
                let x = q["exit"] ?? ""
                guard x == "none" || self.engine.exits.contains(x) else { return log("error unknown exit \(x)") }
                if x != "none" { UserDefaults(suiteName: DragonLeap.appGroup)?.set(x, forKey: "lastExit") }
                self.busy = true; self.draw()
                self.engine.choose(x == "none" ? nil : x) { error in
                    self.busy = false; self.draw()
                    log(error.map { "error \($0.localizedDescription)" } ?? "ok \(x)")
                }
            case "select":
                // open -g 'dragonleap://select?exit=de-home&road=oracle&layer=warp'   exit=none: off, layer=off: no layer
                var sel = self.engine.selection
                if let x = q["exit"] {
                    if x == "none" { sel.exit = nil }
                    else {
                        guard self.engine.destinations.contains(x) else { return log("error unknown exit \(x) (have \(self.engine.destinations.joined(separator: " ")))") }
                        if x != sel.exit { sel.road = Routes.road(for: x, remembered: self.engine.rememberedRoads, exits: self.engine.exits) }
                        sel.exit = x
                    }
                }
                if let r = q["road"] {
                    guard let x = sel.exit, let id = Routes.resolve(road: r, exit: x, exits: self.engine.exits) else { return log("error no road \(r) to \(sel.exit ?? "none") (have \(sel.exit.map { self.engine.roads($0).joined(separator: " ") } ?? "none"))") }
                    sel.road = id
                }
                let layers = Routes.layers(self.engine.exits)
                if let w = q["warp"] {   // the older switch: WARP on or off
                    if w == "1" {
                        guard let l = layers.first(where: { !$0.hasPrefix(Routes.layerPrefix) }) ?? layers.first else { return log("error no layer is set up") }
                        sel.layer = l
                    } else { sel.layer = nil }
                }
                if let l = q["layer"] {
                    if ["off", "none", "无", ""].contains(l) { sel.layer = nil }
                    else {
                        guard let id = Routes.resolve(layer: l, exits: self.engine.exits) else {
                            return log("error no layer \(l) (have \(layers.isEmpty ? "none" : layers.joined(separator: " ")))")
                        }
                        sel.layer = id
                    }
                }
                self.select(sel, then: log)
            case "import":
                let path = q["path"] ?? ""
                let name = (q["name"] ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent).lowercased()
                guard name.range(of: "^[a-z0-9-]{1,15}$", options: .regularExpression) != nil,
                      let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                    return log("error cannot read \(path)")
                }
                self.engine.add(name: name, wgQuick: text, full: q["full"] == "1") { error in
                    log(error.map { "error \($0.localizedDescription)" } ?? "ok \(name)")
                }
            case "via":
                // open -g 'dragonleap://via?exit=home&through=office'   (through=none: straight again)
                let x = q["exit"] ?? "", through = q["through"] ?? ""
                if let why = self.engine.setVia(x, through: through == "none" ? nil : through) { return log("error \(why)") }
                self.draw()
                log("ok \(x) \(through)")
            case "relay":
                // open -g 'dragonleap://relay?from=home&name=home-oracle&endpoint=203.0.113.7:51820'
                guard let from = q["from"], let name = q["name"]?.lowercased(), let ep = q["endpoint"],
                      name.range(of: "^[a-z0-9-]{1,15}$", options: .regularExpression) != nil else {
                    return log("error needs from=, name= (a-z0-9-, up to 15) and endpoint=")
                }
                self.engine.addRelay(from: from, name: name, endpoint: ep) { error in
                    log(error.map { "error \($0.localizedDescription)" } ?? "ok \(name) via \(ep)")
                }
            case "endpoint6":
                // open -g 'dragonleap://endpoint6?exit=home&endpoint=home6.example.com:51820'   (empty endpoint: remove)
                guard let exit = q["exit"] else { return log("error needs exit= and endpoint= (empty to remove)") }
                let ep = (q["endpoint"] ?? "").isEmpty ? nil : q["endpoint"]
                self.engine.setEndpoint6(exit: exit, endpoint: ep) { error in
                    log(error.map { "error \($0.localizedDescription)" } ?? "ok \(exit) IPv6 \(ep ?? "removed"); used from its next connect")
                }
            case "homelink":
                // open -g 'dragonleap://homelink?from=home&routes=192.168.1.0/24'
                guard let from = q["from"], let routes = q["routes"] else { return log("homelink: needs from= and routes=") }
                self.engine.addHomeLink(from: from, routes: routes.split(separator: ",").map(String.init)) { error in
                    log("homelink from \(from) \(routes): \(error?.localizedDescription ?? "ok")")
                    self.engine.apply()
                }
            case "home":
                // open -g 'dragonleap://home?gateway=aa:bb:cc:dd:ee:ff'   (or gateway=here while on the home network, or gateway=none)
                guard let g = q["gateway"] else { return log("home: needs gateway=") }
                switch g {
                case "none": self.engine.homeGateway = nil
                case "here": self.engine.homeGateway = PacketSize.network()
                default: self.engine.homeGateway = g.lowercased()
                }
                log("ok home gateway \(self.engine.homeGateway ?? "unset")")
                Engine.log("home gateway stored: \(self.engine.homeGateway ?? "unset"); this network: \(PacketSize.network() ?? "unknown"); at home: \(self.engine.atHome)")
                self.engine.apply()
            case "local":
                // open -g 'dragonleap://local?on=0'   (or on=1): the "Local Traffic Stays Local" menu item
                guard let on = q["on"], on == "0" || on == "1" else { return log("error needs on=0 or on=1") }
                self.engine.localStaysLocal = on == "1"
                log("ok \(on)")
            case "rule":
                // open -g 'dragonleap://rule?add=example.com&by=agent&why=...'   (or remove=domain:example.com)
                if let key = q["remove"] {
                    guard self.advisor.state.rules.contains(where: { $0.key == key }) else { return log("error no rule \(key)") }
                    self.advisor.remove(key); return log("ok removed \(key)")
                }
                guard let r = self.advisor.parse(q["add"] ?? "", by: q["by"] ?? "agent", why: q["why"]) else { return log("error unreadable rule") }
                self.advisor.add(r); log("ok \(r.key)")
            case "propose":
                // open -g 'dragonleap://propose?rule=AS64500&why=...&by=agent&here=1'   shown in the panel for approval
                guard let r = self.advisor.parse(q["rule"] ?? "", by: q["by"] ?? "agent", why: q["why"]) else { return log("error unreadable rule") }
                self.advisor.propose(r, why: q["why"] ?? "", by: q["by"] ?? "agent", here: q["here"] == "1"); log("ok \(r.key)")
            case "proposal":
                // open -g 'dragonleap://proposal?id=asn:64500&accept=0'   (the user's answer, relayed)
                guard let id = q["id"], self.advisor.state.proposals.contains(where: { $0.id == id }) else { return log("error no proposal") }
                if q["accept"] == "1" { self.advisor.approve(id) } else { self.advisor.dismiss(id) }
                log("ok \(id) \(q["accept"] ?? "0")")
            case "snapshot":
                // open -g 'dragonleap://snapshot?dir=/tmp/dragonleap-shots'   PNGs of the panel for docs
                let dir = URL(fileURLWithPath: q["dir"] ?? NSTemporaryDirectory() + "dragonleap-shots")
                Snapshot.run(self.model, dir: dir, demo: q["demo"] == "1") { files in log(files.isEmpty ? "error nothing drawn" : "ok \(files.joined(separator: " "))") }
            case "update":
                // open -g 'dragonleap://update'   check for an update now (dragonctl update)
                self.updater.checkNow(); log("ok \(self.updater.pending ?? "checking")")
            case "advise":
                // open -g 'dragonleap://advise'   take a sample now
                self.advisor.tick(); log("ok")
            case "mark":
                // open -g 'dragonleap://mark?exit=home&glyph=🐼'   the exit's picture in the panel (glyph empty: from its name again)
                guard let x = q["exit"], self.engine.manager(x) != nil else { return log("error unknown exit \(q["exit"] ?? "")") }
                let g = (q["glyph"] ?? "").trimmingCharacters(in: .whitespaces)
                guard g.isEmpty || Marks.valid(g) else { return log("error a mark is one emoji or one character") }
                let d = UserDefaults(suiteName: DragonLeap.appGroup)
                var marks = d?.dictionary(forKey: "marks") as? [String: String] ?? [:]
                marks[x] = g.isEmpty ? nil : g
                d?.set(marks, forKey: "marks")
                self.draw()
                log("ok \(x) \(Marks.of(x, override: marks[x]))")
            case "remove":
                let x = q["exit"] ?? ""
                guard self.engine.manager(x) != nil else { return log("error unknown exit \(x)") }
                self.engine.remove(x) { error in log(error.map { "error \($0.localizedDescription)" } ?? "ok \(x)") }
            default:
                log("error unknown command")
            }
        }
        // URLs can arrive before the first load finishes; act on the loaded list.
        if engine.managers.isEmpty { engine.load(run) } else { run() }
    }

    static func controlLog(_ line: String) {
        // Also next to app-status.json: macOS hides the group container from Terminal (and dragonctl).
        let urls = [Engine.statusURL?.deletingLastPathComponent().appendingPathComponent("control.log"),
                    Engine.publicStatusURL.deletingLastPathComponent().appendingPathComponent("control.log")].compactMap { $0 }
        let text = "\(Int(Date().timeIntervalSince1970)) \(line)\n"
        for url in urls {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close()
            } else {
                try? Data(text.utf8).write(to: url)
            }
        }
    }

    func draw() {
        let on = engine.choice != "none"
        let trouble = (on && ["trouble", "offline"].contains(engine.health)) || !installer.problem.isEmpty
        if drawn?.on != on || drawn?.trouble != trouble {
            item.button?.image = icon(on: on, trouble: trouble)
            drawn = (on, trouble)
        }
        item.button?.toolTip = model.headline + " · " + model.subline
        item.button?.appearsDisabled = busy
        model.changed()
    }

    /// Import a wg-quick file; the exit is named after the file (home.conf → "home").
    @objc func addExit() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.message = "选择一个 WireGuard（wg-quick）配置文件"
        panel.allowedContentTypes = [UTType(filenameExtension: "conf") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        guard name.range(of: "^[a-z0-9-]{1,15}$", options: .regularExpression) != nil else {
            return alert("无法添加\(name)", "文件名只能用小写字母、数字和横线（最多 15 个字符）。")
        }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            engine.add(name: name, wgQuick: text) { [weak self] error in
                if let error { self?.alert("无法添加\(name)", error) }
            }
        } catch {
            alert("无法读取\(url.lastPathComponent)", error)
        }
    }

    @objc func removeExit(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        engine.remove(name) { [weak self] error in
            if let error { self?.alert("无法移除\(name)", error) }
        }
    }

    func alert(_ title: String, _ why: Any) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = (why as? Error)?.localizedDescription ?? "\(why)"
        a.runModal()
    }
}

let app = NSApplication.shared
let bar = Bar()
app.delegate = bar
app.setActivationPolicy(.accessory)
app.run()
