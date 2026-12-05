import AppKit

@MainActor
enum PermissionAlert {
    static func showCameraDenied() {
        show(message: "Kamera erişimi gerekli",
             info: "Capture card ve kameralar macOS'ta kamera izni ile korunur. System Settings > Privacy & Security > Camera bölümünden Metal Upscaler'a izin verin.",
             settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
    }

    static func showMicrophoneDenied() {
        show(message: "Ses girişi izni gerekli",
             info: "Capture card sesini dinlemek için System Settings > Privacy & Security > Microphone bölümünden Metal Upscaler'a izin verin.",
             settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    static func showScreenRecordingDenied() {
        show(message: "Ekran kaydı izni gerekli",
             info: "Pencere ve ekran yakalamak için System Settings > Privacy & Security > Screen & System Audio Recording bölümünden Metal Upscaler'a izin verin, sonra uygulamayı yeniden başlatın.",
             settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    private static func show(message: String, info: String, settingsURL: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: "System Settings'i Aç")
        alert.addButton(withTitle: "İptal")
        if alert.runModal() == .alertFirstButtonReturn, let url = URL(string: settingsURL) {
            NSWorkspace.shared.open(url)
        }
    }
}
