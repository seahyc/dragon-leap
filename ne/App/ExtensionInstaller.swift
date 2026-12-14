// Installs or updates the DragonLeapTunnel system extension embedded in this app.
import Foundation
import SystemExtensions

final class ExtensionInstaller: NSObject, OSSystemExtensionRequestDelegate {
    /// Empty when the extension is ready; otherwise one line for the menu.
    private(set) var problem = "正在安装隧道…"
    var onChange: (() -> Void)?

    func activate() {
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: DragonLeap.tunnelBundleID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        set("请在 系统设置 › 通用 › 登录项与扩展 中允许DragonLeap")
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        set(result == .completed ? "" : "重启 Mac 以完成隧道安装")
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        set("隧道未安装：\(error.localizedDescription)")
    }

    private func set(_ text: String) {
        problem = text
        onChange?()
    }
}
