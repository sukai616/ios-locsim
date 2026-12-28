// LocSim 应用入口。

import SwiftUI

@main
struct LocSimApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("LocSim 虚拟定位") {
            ContentView()
                .environmentObject(model)
        }
        .defaultSize(width: 1120, height: 720)
        .windowResizability(.contentMinSize)
    }
}
