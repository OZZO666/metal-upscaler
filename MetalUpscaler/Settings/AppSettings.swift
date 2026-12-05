import Foundation

/// What the user picked in the Input menu.
enum SourceSelection: Hashable, Sendable {
    case device(id: String)
    case window(id: UInt32)
    case display(id: UInt32)

    var storageString: String {
        switch self {
        case .device(let id): "device:\(id)"
        case .window(let id): "window:\(id)"
        case .display(let id): "display:\(id)"
        }
    }

    init?(storageString: String) {
        guard let colon = storageString.firstIndex(of: ":") else { return nil }
        let kind = storageString[..<colon]
        let value = String(storageString[storageString.index(after: colon)...])
        switch kind {
        case "device": self = .device(id: value)
        case "window": guard let id = UInt32(value) else { return nil }; self = .window(id: id)
        case "display": guard let id = UInt32(value) else { return nil }; self = .display(id: id)
        default: return nil
        }
    }
}

/// Thin typed wrapper over `UserDefaults`.
struct AppSettings {
    private enum Key {
        static let source = "source"
        static let formatByDevice = "formatByDevice"
        static let frameGeneration = "frameGenerationEnabled"
        static let frameMultiplier = "frameMultiplier"
        static let showStats = "showStats"
        static let hideCursor = "hideCursor"
        static let audioEnabled = "audioEnabled"
        static let audioDevice = "audioDevice"
        static let windowBundleID = "windowBundleID"
        static let windowTitle = "windowTitle"
    }

    /// Window IDs change across launches, so the owning app and title are
    /// stored to find the window again.
    var windowMatch: (bundleID: String, title: String)? {
        get {
            guard let bundleID = defaults.string(forKey: Key.windowBundleID) else { return nil }
            return (bundleID, defaults.string(forKey: Key.windowTitle) ?? "")
        }
        nonmutating set {
            defaults.set(newValue?.bundleID, forKey: Key.windowBundleID)
            defaults.set(newValue?.title, forKey: Key.windowTitle)
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [Key.hideCursor: true, Key.frameMultiplier: 2])
    }

    var source: SourceSelection? {
        get { defaults.string(forKey: Key.source).flatMap(SourceSelection.init(storageString:)) }
        nonmutating set { defaults.set(newValue?.storageString, forKey: Key.source) }
    }

    /// deviceID -> CaptureFormatOption.id
    var formatByDevice: [String: String] {
        get { defaults.dictionary(forKey: Key.formatByDevice) as? [String: String] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Key.formatByDevice) }
    }

    var frameGenerationEnabled: Bool {
        get { defaults.bool(forKey: Key.frameGeneration) }
        nonmutating set { defaults.set(newValue, forKey: Key.frameGeneration) }
    }

    var frameMultiplier: Int {
        get { defaults.integer(forKey: Key.frameMultiplier) }
        nonmutating set { defaults.set(newValue, forKey: Key.frameMultiplier) }
    }

    var showStats: Bool {
        get { defaults.bool(forKey: Key.showStats) }
        nonmutating set { defaults.set(newValue, forKey: Key.showStats) }
    }

    var audioEnabled: Bool {
        get { defaults.bool(forKey: Key.audioEnabled) }
        nonmutating set { defaults.set(newValue, forKey: Key.audioEnabled) }
    }

    var audioDeviceID: String? {
        get { defaults.string(forKey: Key.audioDevice) }
        nonmutating set { defaults.set(newValue, forKey: Key.audioDevice) }
    }

    var hideCursor: Bool {
        get { defaults.bool(forKey: Key.hideCursor) }
        nonmutating set { defaults.set(newValue, forKey: Key.hideCursor) }
    }
}
