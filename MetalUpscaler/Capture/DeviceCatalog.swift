import AVFoundation
import Observation

struct CaptureDeviceInfo: Identifiable, Hashable, Sendable {
    let id: String          // AVCaptureDevice.uniqueID
    let name: String
    let formats: [CaptureFormatOption]
}

struct AudioDeviceInfo: Identifiable, Hashable, Sendable {
    let id: String          // AVCaptureDevice.uniqueID
    let name: String
}

/// Lists cameras / capture cards and audio inputs, and keeps the lists
/// current on hot-plug.
@MainActor
@Observable
final class DeviceCatalog {
    private(set) var devices: [CaptureDeviceInfo] = []
    private(set) var audioDevices: [AudioDeviceInfo] = []

    /// Called with the uniqueID of a device that was just connected / disconnected.
    @ObservationIgnored var onDeviceConnected: ((String) -> Void)?
    @ObservationIgnored var onDeviceDisconnected: ((String) -> Void)?

    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureDevice.wasConnectedNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let id = (note.object as? AVCaptureDevice)?.uniqueID
            MainActor.assumeIsolated {
                self?.reload()
                if let id { self?.onDeviceConnected?(id) }
            }
        })
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let id = (note.object as? AVCaptureDevice)?.uniqueID
            MainActor.assumeIsolated {
                self?.reload()
                if let id { self?.onDeviceDisconnected?(id) }
            }
        })
        reload()
    }

    func reload() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video,
            position: .unspecified)
        devices = session.devices
            .filter { $0.isConnected && !$0.isSuspended }
            .map { CaptureDeviceInfo(id: $0.uniqueID, name: $0.localizedName,
                                     formats: DeviceFormats.options(for: $0)) }

        let audioSession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        var seen = Set<String>()
        audioDevices = audioSession.devices
            .filter { $0.isConnected && seen.insert($0.uniqueID).inserted }
            .map { AudioDeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    func audioDevice(withID id: String) -> AudioDeviceInfo? {
        audioDevices.first { $0.id == id }
    }

    /// Best guess for the audio input that belongs to a capture device: same
    /// name, or the video device's name inside the audio device's ID
    /// (e.g. "USB3 Video" ↔ "AppleUSBAudioEngine:UltraSemi:USB3 Video:…").
    func matchingAudioDevice(forVideoDeviceID videoID: String) -> AudioDeviceInfo? {
        guard let video = device(withID: videoID) else { return nil }
        return audioDevices.first { $0.name == video.name }
            ?? audioDevices.first { $0.id.contains(video.name) }
    }

    func device(withID id: String) -> CaptureDeviceInfo? {
        devices.first { $0.id == id }
    }
}
