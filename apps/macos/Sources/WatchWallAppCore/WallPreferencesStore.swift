import Foundation
import WatchWallProtocol

public struct GlobalHotkeyShortcut: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var keyCode: UInt32
    /// Carbon's event modifier masks, as accepted by `RegisterEventHotKey`.
    public var modifiers: UInt32
    public var displayString: String
    public var id: String { "\(modifiers):\(keyCode)" }

    public init(keyCode: UInt32, modifiers: UInt32, displayString: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.displayString = displayString
    }

    private static let shift: UInt32 = 1 << 9
    private static let option: UInt32 = 1 << 11
    private static let control: UInt32 = 1 << 12

    public static let defaultQuickPeek = Self(keyCode: 13, modifiers: control | option, displayString: "⌃⌥W")
    public static let presets: [Self] = [
        defaultQuickPeek,
        Self(keyCode: 35, modifiers: control | option, displayString: "⌃⌥P"),
        Self(keyCode: 40, modifiers: control | option, displayString: "⌃⌥K"),
        Self(keyCode: 13, modifiers: control | shift, displayString: "⌃⇧W"),
        Self(keyCode: 13, modifiers: option | shift, displayString: "⌥⇧W"),
    ]
}

public struct WallPreferences: Codable, Sendable, Equatable {
    public var defaultBatteryIdleTimeoutSecs: UInt32 {
        didSet { defaultBatteryIdleTimeoutSecs = min(max(defaultBatteryIdleTimeoutSecs, 10), 300) }
    }
    public var autoWakeBatteryOnMotion: Bool
    public var showTelemetryBadges: Bool
    public var ptzStepDurationMs: UInt32 {
        didSet { ptzStepDurationMs = min(max(ptzStepDurationMs, 50), 2_000) }
    }
    public var ptzSpeed: UInt8 {
        didSet { ptzSpeed = min(max(ptzSpeed, 1), 3) }
    }
    public var presetLabelsByCamera: [CameraId: [String: String]]
    public var notificationsEnabled: Bool
    public var notificationSoundEnabled: Bool
    public var notificationIncludeSnapshots: Bool
    public var notificationCooldownSecs: UInt32 {
        didSet { notificationCooldownSecs = min(notificationCooldownSecs, 300) }
    }
    public var notifiedEventKinds: [EventKind]
    public var globalHotkeyEnabled: Bool
    public var globalHotkey: GlobalHotkeyShortcut
    public var pipAlwaysOnTop: Bool

    public init(
        defaultBatteryIdleTimeoutSecs: UInt32 = 30,
        autoWakeBatteryOnMotion: Bool = true,
        showTelemetryBadges: Bool = true,
        ptzStepDurationMs: UInt32 = 250,
        ptzSpeed: UInt8 = 2,
        presetLabelsByCamera: [CameraId: [String: String]] = [:],
        notificationsEnabled: Bool = true,
        notificationSoundEnabled: Bool = true,
        notificationIncludeSnapshots: Bool = true,
        notificationCooldownSecs: UInt32 = 15,
        notifiedEventKinds: [EventKind] = [.person, .ring, .motion, .pet, .vehicle, .crying, .batteryLow, .cameraOffline],
        globalHotkeyEnabled: Bool = true,
        globalHotkey: GlobalHotkeyShortcut = .defaultQuickPeek,
        pipAlwaysOnTop: Bool = true
    ) {
        self.defaultBatteryIdleTimeoutSecs = min(max(defaultBatteryIdleTimeoutSecs, 10), 300)
        self.autoWakeBatteryOnMotion = autoWakeBatteryOnMotion
        self.showTelemetryBadges = showTelemetryBadges
        self.ptzStepDurationMs = min(max(ptzStepDurationMs, 50), 2_000)
        self.ptzSpeed = min(max(ptzSpeed, 1), 3)
        self.presetLabelsByCamera = presetLabelsByCamera
        self.notificationsEnabled = notificationsEnabled
        self.notificationSoundEnabled = notificationSoundEnabled
        self.notificationIncludeSnapshots = notificationIncludeSnapshots
        self.notificationCooldownSecs = min(notificationCooldownSecs, 300)
        self.notifiedEventKinds = notifiedEventKinds
        self.globalHotkeyEnabled = globalHotkeyEnabled
        self.globalHotkey = globalHotkey
        self.pipAlwaysOnTop = pipAlwaysOnTop
    }

    private enum CodingKeys: String, CodingKey {
        case defaultBatteryIdleTimeoutSecs, autoWakeBatteryOnMotion, showTelemetryBadges
        case ptzStepDurationMs, ptzSpeed, presetLabelsByCamera
        case notificationsEnabled, notificationSoundEnabled, notificationIncludeSnapshots
        case notificationCooldownSecs, notifiedEventKinds, globalHotkeyEnabled, globalHotkey, pipAlwaysOnTop
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        let cooldown = try values.decodeIfPresent(Int64.self, forKey: .notificationCooldownSecs)
        self.init(
            defaultBatteryIdleTimeoutSecs: try values.decodeIfPresent(UInt32.self, forKey: .defaultBatteryIdleTimeoutSecs)
                ?? defaults.defaultBatteryIdleTimeoutSecs,
            autoWakeBatteryOnMotion: try values.decodeIfPresent(Bool.self, forKey: .autoWakeBatteryOnMotion)
                ?? defaults.autoWakeBatteryOnMotion,
            showTelemetryBadges: try values.decodeIfPresent(Bool.self, forKey: .showTelemetryBadges)
                ?? defaults.showTelemetryBadges,
            ptzStepDurationMs: try values.decodeIfPresent(UInt32.self, forKey: .ptzStepDurationMs)
                ?? defaults.ptzStepDurationMs,
            ptzSpeed: try values.decodeIfPresent(UInt8.self, forKey: .ptzSpeed) ?? defaults.ptzSpeed,
            presetLabelsByCamera: try values.decodeIfPresent([CameraId: [String: String]].self, forKey: .presetLabelsByCamera)
                ?? defaults.presetLabelsByCamera,
            notificationsEnabled: try values.decodeIfPresent(Bool.self, forKey: .notificationsEnabled)
                ?? defaults.notificationsEnabled,
            notificationSoundEnabled: try values.decodeIfPresent(Bool.self, forKey: .notificationSoundEnabled)
                ?? defaults.notificationSoundEnabled,
            notificationIncludeSnapshots: try values.decodeIfPresent(Bool.self, forKey: .notificationIncludeSnapshots)
                ?? defaults.notificationIncludeSnapshots,
            notificationCooldownSecs: cooldown.map { UInt32(clamping: $0) } ?? defaults.notificationCooldownSecs,
            notifiedEventKinds: try values.decodeIfPresent([EventKind].self, forKey: .notifiedEventKinds)
                ?? defaults.notifiedEventKinds,
            globalHotkeyEnabled: try values.decodeIfPresent(Bool.self, forKey: .globalHotkeyEnabled)
                ?? defaults.globalHotkeyEnabled,
            globalHotkey: try values.decodeIfPresent(GlobalHotkeyShortcut.self, forKey: .globalHotkey)
                ?? defaults.globalHotkey,
            pipAlwaysOnTop: try values.decodeIfPresent(Bool.self, forKey: .pipAlwaysOnTop)
                ?? defaults.pipAlwaysOnTop
        )
    }
}

public struct WallPreferencesStore: Sendable {
    public static let defaultKey = "com.watchwall.app.preferences"

    private let suiteName: String?
    private let key: String

    public init(suiteName: String? = nil, key: String = Self.defaultKey) {
        self.suiteName = suiteName
        self.key = key
    }

    private var defaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    public func load() -> WallPreferences {
        guard let data = defaults.data(forKey: key) else { return WallPreferences() }
        return (try? JSONDecoder().decode(WallPreferences.self, from: data)) ?? WallPreferences()
    }

    public func save(_ preferences: WallPreferences) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        defaults.set(data, forKey: key)
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }
}
