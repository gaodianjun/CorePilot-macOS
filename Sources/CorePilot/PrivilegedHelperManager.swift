import Foundation

@MainActor
final class PrivilegedHelperManager: ObservableObject {
    @Published private(set) var isEnabled = false
    @Published private(set) var isInstalling = false
    @Published private(set) var requiresUpdate = false
    @Published var lastError: String?

    init() {
        refresh()
        Task { await verify() }
    }

    var statusTitle: String {
        if isInstalling { return "正在安装后台服务…" }
        if isEnabled { return "后台规则服务运行正常" }
        if requiresUpdate { return "后台服务版本较旧，需要更新" }
        if LegacyHelperInstaller.isInstalled { return "后台服务需要更新或重新启动" }
        return LegacyHelperInstaller.hasInstalledArtifacts ? "后台服务安装不完整，需要修复或移除" : "后台规则服务未安装"
    }

    var actionTitle: String {
        if isInstalling { return "正在处理…" }
        if requiresUpdate { return "更新后台服务" }
        if isEnabled { return "更新后台服务" }
        return LegacyHelperInstaller.hasInstalledArtifacts ? "修复后台服务" : "安装后台服务"
    }

    func refresh() {
        if !LegacyHelperInstaller.isInstalled {
            isEnabled = false
            requiresUpdate = false
        }
    }

    func verify() async {
        guard LegacyHelperInstaller.isInstalled else {
            isEnabled = false
            requiresUpdate = false
            return
        }
        requiresUpdate = !LegacyHelperInstaller.installedFilesMatchBundledVersion()
        guard !requiresUpdate else {
            isEnabled = false
            return
        }
        isEnabled = (try? await CoreMonitorService.ping()) == true
    }

    @discardableResult
    func register() async -> Bool {
        guard !isInstalling else { return false }
        isInstalling = true
        lastError = nil
        var commandSucceeded = true
        do {
            try await LegacyHelperInstaller.installWithAdministratorAuthorization()
        } catch {
            commandSucceeded = false
            lastError = error.localizedDescription
        }
        await verify()
        isInstalling = false
        return commandSucceeded && isEnabled
    }

    @discardableResult
    func unregister() async -> Bool {
        guard !isInstalling else { return false }
        isInstalling = true
        lastError = nil
        var commandSucceeded = true
        do {
            try await LegacyHelperInstaller.uninstallWithAdministratorAuthorization()
        } catch {
            commandSucceeded = false
            lastError = error.localizedDescription
        }
        await verify()
        isInstalling = false
        return commandSucceeded && !LegacyHelperInstaller.isInstalled && !isEnabled
    }
}
