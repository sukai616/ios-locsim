// LocSim 应用入口。

import SwiftUI
import AppKit

private final class AppDelegate: NSObject, NSApplicationDelegate {
    var openMainWindow: (() -> Void)?

    // 点击 Dock 图标或外部 `open -a` 重新唤起时，如果没有可见窗口则重新打开主窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openMainWindow?()
        }
        return true
    }
}

@main
struct LocSimApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    private static let mainWindowID = "main"

    var body: some Scene {
        WindowGroup("LocSim 虚拟定位", id: Self.mainWindowID) {
            ContentView()
                .environmentObject(model)
                .onAppear {
                    // 把打开主窗口的闭包交给 AppDelegate，供 reopen 回调调用
                    DispatchQueue.main.async {
                        appDelegate.openMainWindow = { [openWindow] in
                            openWindow(id: Self.mainWindowID)
                            NSApp.activate(ignoringOtherApps: true)
                        }
                    }
                }
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
    }
}
