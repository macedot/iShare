import SwiftUI

@main
struct IShareApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("iShare") {
            ContentView()
                .frame(minWidth: 720, minHeight: 460)
        }
    }
}
