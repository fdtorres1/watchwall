import Foundation
import WatchWallProtocol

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

    public init(
        defaultBatteryIdleTimeoutSecs: UInt32 = 30,
        autoWakeBatteryOnMotion: Bool = true,
        showTelemetryBadges: Bool = true,
        ptzStepDurationMs: UInt32 = 250,
        ptzSpeed: UInt8 = 2,
        presetLabelsByCamera: [CameraId: [String: String]] = [:]
    ) {
        self.defaultBatteryIdleTimeoutSecs = min(max(defaultBatteryIdleTimeoutSecs, 10), 300)
        self.autoWakeBatteryOnMotion = autoWakeBatteryOnMotion
        self.showTelemetryBadges = showTelemetryBadges
        self.ptzStepDurationMs = min(max(ptzStepDurationMs, 50), 2_000)
        self.ptzSpeed = min(max(ptzSpeed, 1), 3)
        self.presetLabelsByCamera = presetLabelsByCamera
    }

    private enum CodingKeys: String, CodingKey {
        case defaultBatteryIdleTimeoutSecs, autoWakeBatteryOnMotion, showTelemetryBadges
        case ptzStepDurationMs, ptzSpeed, presetLabelsByCamera
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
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
                ?? defaults.presetLabelsByCamera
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
