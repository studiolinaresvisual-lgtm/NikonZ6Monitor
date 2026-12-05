import SwiftUI
import UIKit

@main
struct NikonZ6MonitorApp: App {
    init() {
        // Mantiene la pantalla del iPhone encendida continuamente mientras se usa como monitor.
        UIApplication.shared.isIdleTimerDisabled = true
    }

    var body: some Scene {
        WindowGroup {
            MonitorView()
                .preferredColorScheme(.dark)
        }
    }
}
