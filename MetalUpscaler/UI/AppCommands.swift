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
            Section("Cihazlar") {
                if model.devices.isEmpty {
                    Text("Cihaz bulunamadı")
                }
                ForEach(model.devices) { device in
                    Toggle(device.name, isOn: Binding(
                        get: { model.selection == .device(id: device.id) },
                        set: { _ in model.selectDevice(device.id) }))
                }
            }

            Menu("Kaynak Formatı") {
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

            Menu("Pencereler") {
                if !model.screens.hasPermission {
                    Button("Ekran Kaydı İzni Ver…") { model.screens.requestPermission() }
                } else if model.screens.windows.isEmpty {
                    Text("Pencere bulunamadı")
                }
                ForEach(model.screens.windows) { window in
                    Toggle(window.menuTitle, isOn: Binding(
                        get: { model.selection == .window(id: window.id) },
                        set: { _ in model.selectWindow(window) }))
                }
            }
            Menu("Ekranlar") {
                if !model.screens.hasPermission {
                    Button("Ekran Kaydı İzni Ver…") { model.screens.requestPermission() }
                }
                ForEach(model.screens.displays) { display in
                    Toggle(display.menuTitle, isOn: Binding(
                        get: { model.selection == .display(id: display.id) },
                        set: { _ in model.selectDisplay(display) }))
                }
            }

            Divider()

            Button("Listeyi Yenile") { model.refreshSources() }
                .keyboardShortcut("r", modifiers: .command)
        }

        CommandMenu("Frame Generation") {
            Toggle("Frame Generation Açık", isOn: Binding(
                get: { model.frameGenerationEnabled },
                set: { _ in model.toggleFrameGeneration() }))
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!model.frameGenerationSupported)
            Section("Çarpan") {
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
            Toggle("Sesi Dinle", isOn: Binding(
                get: { model.audioEnabled },
                set: { model.audioEnabled = $0 }))
                .keyboardShortcut("l", modifiers: [.shift, .command])
            Section("Ses Girişi") {
                if model.audioDevices.isEmpty {
                    Text("Ses girişi bulunamadı")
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
                Text(String(format: "Ses gecikmesi: ~%.0f ms", model.audioDelayMs))
            }
            Text("OBS Sync Offset (kart sesi doğrudan): \(model.obsOffsetMs) ms")
        }

        // Our items go into the standard View menu. The system's own
        // "Enter Full Screen" item is suppressed in AppDelegate.
        CommandGroup(replacing: .toolbar) {
            Button("Tam Ekran") { MainWindow.toggleFullScreen() }
                .keyboardShortcut("f", modifiers: [.control, .command])
            Toggle("İstatistikleri Göster", isOn: Binding(
                get: { model.showStats },
                set: { model.showStats = $0 }))
                .keyboardShortcut("i", modifiers: .command)
            Toggle("İmleci Gizle", isOn: Binding(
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
