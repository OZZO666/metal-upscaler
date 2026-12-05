import AppKit
import SwiftUI

@main
struct MetalUpscalerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        // Fixed title "Metal Upscaler" so OBS Window Capture keeps matching it.
        Window("Metal Upscaler", id: "main") {
            ContentView(model: model)
        }
        .defaultSize(width: 1280, height: 720)
        .commands { AppCommands(model: model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // We provide our own "Full Screen" item in the View menu.
        UserDefaults.standard.set(false, forKey: "NSFullScreenMenuItemEverywhere")
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
