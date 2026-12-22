import Foundation
import NetworkExtension
import BackgroundTasks
import UIKit

@MainActor
final class Model: ObservableObject {
    @Published var vpn = "not set up"            // the iOS VPN configuration's state
    @Published var status: Status?
    @Published var settings = Settings()
    @Published var control: ControlConfig?
    @Published var message = ""
    @Published var publicKey = ""
    @Published var enrolURL = ""
    @Published var enrolCode = ""
    @Published var busy = false
    private var manager: NETunnelProviderManager?
    private var timer: Timer?

    init() {
        load()
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in Task { @MainActor in self?.load(); await self?.pollStatus() } }
    }

    func load() {
        settings = Vault.getJSON("settings") ?? Settings()
        control = Vault.getJSON("control")
        status = Vault.getJSON("status")
        publicKey = WGIdentity.publicKeyBase64
    }

    // MARK: the iOS VPN configuration

    func refresh() async {
        manager = try? await NETunnelProviderManager.loadAllFromPreferences().first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == DL.tunnelBundleID }
        vpn = describe(manager)
        load()
        if control != nil { await syncOnce() }
    }

    private func describe(_ m: NETunnelProviderManager?) -> String {
        guard let m else { return "not set up" }
        let s: String
        switch m.connection.status {
        case .connected: s = "connected"; case .connecting: s = "connecting"; case .reasserting: s = "reasserting"
        case .disconnecting: s = "disconnecting"; default: s = "stopped"
        }
        return s + (m.isOnDemandEnabled ? ", on-demand" : "")
    }

    private func configure(onDemand: Bool) async throws -> NETunnelProviderManager {
        let m = manager ?? NETunnelProviderManager()
        let p = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        p.providerBundleIdentifier = DL.tunnelBundleID
        p.serverAddress = "Dragon Leap"
        p.disconnectOnSleep = false
        m.protocolConfiguration = p
        m.localizedDescription = "Dragon Leap"
        m.isEnabled = true
        m.onDemandRules = [NEOnDemandRuleConnect()]      // every network: the extension decides what to carry
        m.isOnDemandEnabled = onDemand
        try await m.saveToPreferences()                  // the first time, iOS asks to allow the VPN configuration
        try await m.loadFromPreferences()
        manager = m
        return m
    }

    /// Install the VPN configuration without starting anything: this is what shows iOS's "Allow" prompt.
    func installConfiguration() {
        run("Installing the VPN configuration") { _ = try await self.configure(onDemand: false) }
    }

    /// Start the tunnel and turn on connect-on-demand: from here Dragon Leap is the phone's one VPN.
    func takeOver() {
        run("Taking over") {
            let m = try await self.configure(onDemand: true)
            if m.connection.status == .disconnected || m.connection.status == .invalid { try m.connection.startVPNTunnel() }
        }
    }

    func release() {
        run("Releasing") {
            let m = try await self.configure(onDemand: false)
            m.connection.stopVPNTunnel()
        }
    }

    private func run(_ what: String, _ work: @escaping () async throws -> Void) {
        busy = true; message = "\(what)…"
        Task {
            do { try await work(); message = "\(what): done" } catch { message = "\(what): \(error.localizedDescription)" }
            await refresh(); busy = false
        }
    }

    // MARK: enrolment and control

    func open(_ url: URL) {
        guard url.scheme == "dragonleap", url.host == "enroll",
              let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        enrolURL = q.first { $0.name == "url" }?.value ?? enrolURL
        enrolCode = q.first { $0.name == "code" }?.value ?? enrolCode
        enroll()
    }

    func enroll() {
        let url = enrolURL.trimmingCharacters(in: .whitespacesAndNewlines), code = enrolCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !url.isEmpty, !code.isEmpty else { message = "Needs the control plane address and the code"; return }
        run("Enrolling") {
            let key = try DeviceKey()
            let cfg = try await ControlClient.enroll(url: url, code: code, label: UIDevice.current.name, key: key)
            Vault.setJSON("control", cfg)
            self.enrolCode = ""
            await self.syncOnce()
        }
    }

    func forget() {
        Vault.delete("control"); DeviceKey.forget(); Vault.delete("profile"); Vault.delete("profile-rev")
        load(); message = "Forgot this control plane"
    }

    private func currentStatus() -> Status? { Vault.getJSON("status") }

    /// Push our state and pull the profile (and any queued commands) once, without waiting.
    func syncOnce() async {
        guard let cfg = control, let key = try? DeviceKey() else { return }
        let rev = Int(String(data: Vault.get("profile-rev") ?? Data(), encoding: .utf8) ?? "") ?? 0
        do {
            let reply = try await ControlClient(config: cfg, key: key).sync(status: currentStatus(), profileRev: rev, wait: 0)
            if let p = reply.profile { Vault.setJSON("profile", p); Vault.set("profile-rev", Data(String(reply.profileRev).utf8)); notifyTunnel() }
            var s = settings
            for c in reply.commands {
                // The tunnel is not running, so these only change settings; it picks them up when it starts.
                let r = Commands.apply(c.op, c.args, to: &s, profile: Vault.getJSON("profile"))
                Vault.setJSON("settings", s)
                try? await ControlClient(config: cfg, key: key).ack(c.id, ok: r.ok, result: r.result, status: currentStatus())
            }
            settings = s
        } catch { message = "Control plane: \(error.localizedDescription)" }
    }

    private func pollStatus() async {
        guard let m = manager else { return }
        vpn = describe(m)
    }

    func notifyTunnel() {
        guard let s = manager?.connection as? NETunnelProviderSession, s.status == .connected || s.status == .connecting else { return }
        try? s.sendProviderMessage(Data([DL.msgReload])) { _ in }
    }

    // MARK: settings from the screen (the same ones the control plane changes)

    func set(_ change: (inout Settings) -> Void) {
        var s = settings; change(&s); settings = s
        Vault.setJSON("settings", s)
        notifyTunnel()
    }

    // MARK: background refresh: the extension polls while it runs; this covers a phone whose tunnel is not running

    nonisolated static func saveCPU() {
        var cpu: AppCPU = Vault.getJSON("app-cpu") ?? AppCPU()
        cpu.total = cpu.launchBase + ProcessCPU.seconds()
        Vault.setJSON("app-cpu", cpu)
    }

    nonisolated static func scheduleRefresh() {
        let r = BGAppRefreshTaskRequest(identifier: DL.refreshTask)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    nonisolated static func backgroundRefresh() async {
        guard let cfg: ControlConfig = Vault.getJSON("control"), let key = try? DeviceKey() else { return }
        let rev = Int(String(data: Vault.get("profile-rev") ?? Data(), encoding: .utf8) ?? "") ?? 0
        let client = ControlClient(config: cfg, key: key)
        guard let reply = try? await client.sync(status: Vault.getJSON("status"), profileRev: rev, wait: 0) else { return }
        if let p = reply.profile { Vault.setJSON("profile", p); Vault.set("profile-rev", Data(String(reply.profileRev).utf8)) }
        var s: Settings = Vault.getJSON("settings") ?? Settings()
        for c in reply.commands {
            let r = Commands.apply(c.op, c.args, to: &s, profile: Vault.getJSON("profile"))
            Vault.setJSON("settings", s)
            try? await client.ack(c.id, ok: r.ok, result: r.result, status: Vault.getJSON("status"))
        }
    }
}
