import AppKit

@MainActor
enum PermissionAlert {
    static func showCameraDenied() {
        show(message: "Camera access required",
             info: "macOS protects capture cards and cameras with the camera permission. Allow Metal Upscaler in System Settings > Privacy & Security > Camera.",
             settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
    }

    static func showMicrophoneDenied() {
        show(message: "Audio input access required",
             info: "To listen to the capture card's audio, allow Metal Upscaler in System Settings > Privacy & Security > Microphone.",
             settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    static func showScreenRecordingDenied() {
        show(message: "Screen recording access required",
             info: "To capture windows and displays, allow Metal Upscaler in System Settings > Privacy & Security > Screen & System Audio Recording, then restart the app.",
             settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    private static func show(message: String, info: String, settingsURL: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn, let url = URL(string: settingsURL) {
            NSWorkspace.shared.open(url)
        }
    }
}
