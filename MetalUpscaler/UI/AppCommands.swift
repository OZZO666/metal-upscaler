import AppKit
import SwiftUI

/// Every control lives in the menu bar; the window shows only video.
struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        // Edit > Find ("Find Next" is ⌘G) would steal our ⌘G shortcut.
        CommandGroup(replacing: .textEditing) {}

        CommandMenu("Input") {
            Section("Devices") {
                if model.devices.isEmpty {
                    Text("No devices found")
                }
                ForEach(model.devices) { device in
                    Toggle(device.name, isOn: Binding(
                        get: { model.selection == .device(id: device.id) },
                        set: { _ in model.selectDevice(device.id) }))
                }
            }

            Menu("Source Format") {
                if let device = model.selectedDevice {
                    ForEach(device.formats) { option in
                        Toggle(option.title, isOn: Binding(
                            get: { model.activeFormat == option },
                            set: { _ in model.selectFormat(option) }))
                    }
                }
            }
            .disabled(model.selectedDevice == nil)

            Divider()

            Menu("Windows") {
                if !model.screens.hasPermission {
                    Button("Grant Screen Recording Permission…") { model.screens.requestPermission() }
                } else if model.screens.windows.isEmpty {
                    Text("No windows found")
                }
                ForEach(model.screens.windows) { window in
                    Toggle(window.menuTitle, isOn: Binding(
                        get: { model.selection == .window(id: window.id) },
                        set: { _ in model.selectWindow(window) }))
                }
            }
            Menu("Displays") {
                if !model.screens.hasPermission {
                    Button("Grant Screen Recording Permission…") { model.screens.requestPermission() }
                }
                ForEach(model.screens.displays) { display in
                    Toggle(display.menuTitle, isOn: Binding(
                        get: { model.selection == .display(id: display.id) },
                        set: { _ in model.selectDisplay(display) }))
                }
            }

            Divider()

            Button("Refresh List") { model.refreshSources() }
                .keyboardShortcut("r", modifiers: .command)
        }

        CommandMenu("Frame Generation") {
            Toggle("Frame Generation On", isOn: Binding(
                get: { model.frameGenerationEnabled },
                set: { _ in model.toggleFrameGeneration() }))
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!model.frameGenerationSupported)
            Section("Multiplier") {
                ForEach(FrameInterpolator.supportedMultipliers, id: \.self) { multiplier in
                    Toggle("\(multiplier)x", isOn: Binding(
                        get: { model.frameMultiplier == multiplier },
                        set: { _ in model.frameMultiplier = multiplier }))
                        .keyboardShortcut(KeyEquivalent(Character("\(multiplier)")), modifiers: [.option, .command])
                }
            }
            .disabled(!model.frameGenerationSupported)
            Divider()
            Text(model.frameGenerationStatus)
        }

        CommandMenu("Audio") {
            Toggle("Listen to Audio", isOn: Binding(
                get: { model.audioEnabled },
                set: { model.audioEnabled = $0 }))
                .keyboardShortcut("l", modifiers: [.shift, .command])
            Section("Audio Input") {
                if model.audioDevices.isEmpty {
                    Text("No audio inputs found")
                }
                ForEach(model.audioDevices) { device in
                    Toggle(device.name, isOn: Binding(
                        get: { model.audioDeviceID == device.id },
                        set: { _ in model.selectAudioDevice(device.id) }))
                }
            }
            Divider()
            Text(model.audioStatus)
            if model.audioEnabled, model.audioDelayMs > 0 {
                Text(String(format: "Audio delay: ~%.0f ms", model.audioDelayMs))
            }
            Text("OBS Sync Offset (card audio direct): \(model.obsOffsetMs) ms")
        }

        // Our items go into the standard View menu. The system's own
        // "Enter Full Screen" item is suppressed in AppDelegate.
        CommandGroup(replacing: .toolbar) {
            Button("Full Screen") { MainWindow.toggleFullScreen() }
                .keyboardShortcut("f", modifiers: [.control, .command])
            Toggle("Show Stats", isOn: Binding(
                get: { model.showStats },
                set: { model.showStats = $0 }))
                .keyboardShortcut("i", modifiers: .command)
            Toggle("Hide Cursor", isOn: Binding(
                get: { model.hideCursor },
                set: { model.hideCursor = $0 }))
        }
    }
}

@MainActor
enum MainWindow {
    static var window: NSWindow? {
        NSApp.windows.first { $0.title == "Metal Upscaler" && $0.canBecomeMain }
            ?? NSApp.mainWindow
    }

    static func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }
}
