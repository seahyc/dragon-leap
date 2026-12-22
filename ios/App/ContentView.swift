import SwiftUI

struct ContentView: View {
    @EnvironmentObject var m: Model

    var body: some View {
        NavigationStack {
            List {
                Section("Tunnel") {
                    row("VPN configuration", m.vpn)
                    row("State", m.status.map { $0.state + ($0.parkReason.map { " (\($0))" } ?? "") } ?? "unknown")
                    row("Network", m.status?.network ?? "unknown")
                    row("Mode", m.settings.mode)
                    if let s = m.status, let hs = s.handshakeAgeS { row("Last handshake", "\(hs) s ago") }
                }
                Section("Set up") {
                    Button("Allow VPN configuration") { m.installConfiguration() }.disabled(m.busy)
                    Button("Take over from the WireGuard app") { m.takeOver() }.disabled(m.busy)
                    Button("Release the phone's VPN", role: .destructive) { m.release() }.disabled(m.busy)
                    Text("Taking over starts the Dragon Leap tunnel and turns on connect-on-demand. iOS runs one VPN at a time, so the WireGuard app's tunnel stops; leave that app's tunnel off afterwards.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Routing") {
                    Picker("Mode", selection: Binding(get: { m.settings.mode }, set: { v in m.set { $0.mode = v } })) {
                        Text("Split").tag("split"); Text("Full").tag("full")
                    }.pickerStyle(.segmented)
                    Toggle("On-demand on cellular", isOn: Binding(get: { m.settings.cellular }, set: { v in m.set { $0.cellular = v } }))
                    Toggle("On-demand on Wi-Fi", isOn: Binding(get: { m.settings.wifi }, set: { v in m.set { $0.wifi = v } }))
                    Toggle("Tunnel enabled", isOn: Binding(get: { m.settings.enabled }, set: { v in m.set { $0.enabled = v } }))
                }
                Section("Battery") {
                    Picker("Power", selection: Binding(get: { m.settings.power }, set: { v in m.set { $0.power = v } })) {
                        Text("Saver").tag("saver"); Text("Baseline").tag("baseline")
                    }.pickerStyle(.segmented)
                    Toggle("Report battery and wake counts", isOn: Binding(get: { m.settings.telemetry }, set: { v in m.set { $0.telemetry = v } }))
                    Text("Saver checks in with the control plane every five minutes when idle and sends no keepalives on cellular, so the radio can sleep. Commands still arrive at once. The report has counters and the battery level, no networks or places.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Control plane") {
                    if let c = m.control {
                        row("Enrolled as", c.name)
                        Button("Sync now") { Task { await m.syncOnce() } }
                        Button("Forget this control plane", role: .destructive) { m.forget() }
                    } else {
                        TextField("Control plane address", text: $m.enrolURL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("One-time code", text: $m.enrolCode).textInputAutocapitalization(.characters).autocorrectionDisabled()
                        Button("Enrol this phone") { m.enroll() }.disabled(m.busy)
                    }
                }
                Section("This phone's WireGuard public key") {
                    Text(m.publicKey).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }
                if !m.message.isEmpty { Section("Last action") { Text(m.message).font(.footnote) } }
            }
            .navigationTitle("Dragon Leap")
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
            .accessibilityElement(children: .combine)
    }
}
