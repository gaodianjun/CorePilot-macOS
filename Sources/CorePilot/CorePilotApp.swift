import SwiftUI

@main
struct CorePilotApp: App {
    @NSApplicationDelegateAdaptor(CorePilotAppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @AppStorage("showMenuBarItem") private var showMenuBarItem = true

    init() {
        guard CommandLine.arguments.contains("--repair-helper") else { return }
        Task {
            do {
                try await LegacyHelperInstaller.installWithAdministratorAuthorization()
                print("芯控后台服务已安装并启动。")
            } catch {
                print("芯控后台服务安装失败：\(error.localizedDescription)")
            }
            await MainActor.run { NSApplication.shared.terminate(nil) }
        }
    }

    var body: some Scene {
        Window("芯控", id: "main") {
            MainWindowContent(appDelegate: appDelegate)
                .environmentObject(model)
                .frame(minWidth: 980, minHeight: 650)
        }
        .defaultSize(width: 1120, height: 720)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于芯控") {
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [
                        .applicationName: "芯控",
                        .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版",
                        .credits: NSAttributedString(string: "Apple Silicon 应用调度管理工具")
                    ])
                }
            }
        }

        MenuBarExtra("芯控", systemImage: "cpu", isInserted: $showMenuBarItem) {
            MenuBarView()
                .environmentObject(model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environmentObject(model)
                .frame(width: 560, height: 480)
        }
    }
}

@MainActor
final class CorePilotAppDelegate: NSObject, NSApplicationDelegate {
    var reopenMainWindow: (() -> Void)?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Closing the window keeps the menu-bar app alive; recreate it through SwiftUI.
        reopenMainWindow?()
        sender.activate(ignoringOtherApps: true)
        return false
    }
}

private struct MainWindowContent: View {
    let appDelegate: CorePilotAppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MainView()
            .onAppear {
                appDelegate.reopenMainWindow = { openWindow(id: "main") }
            }
    }
}
