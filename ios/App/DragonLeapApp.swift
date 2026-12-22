import SwiftUI
import BackgroundTasks

@main
struct DragonLeapApp: App {
    @StateObject private var model = Model()
    @Environment(\.scenePhase) private var phase

    init() {
        // The app's CPU time for telemetry: this launch counts from what earlier launches used.
        var cpu: AppCPU = Vault.getJSON("app-cpu") ?? AppCPU()
        cpu.launchBase = cpu.total
        Vault.setJSON("app-cpu", cpu)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: DL.refreshTask, using: nil) { task in
            Task {
                await Model.backgroundRefresh()
                Model.scheduleRefresh()
                task.setTaskCompleted(success: true)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onOpenURL { model.open($0) }
                .onChange(of: phase) { _, p in if p == .background { Model.scheduleRefresh(); Model.saveCPU() } else if p == .active { Task { await model.refresh() } } }
        }
    }
}
