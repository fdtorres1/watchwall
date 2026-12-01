import AppKit
import SwiftUI
import WatchWallProtocol
import WatchWallVideo

// MARK: - Snapshot

/// Value snapshot of everything a camera tile overlay needs to render.
/// Pure data so it can be diffed cheaply and built from any model layer.
struct CameraBadgeSnapshot: Equatable {
    let cameraName: String
    let powerMode: PowerMode
    let streamState: StreamState
    let activeProfile: StreamProfile?
    let codec: MediaCodec?
    let fps: Double?
    let dimensions: VideoDimensions?
    let bitrateKbps: UInt32?
    let droppedFrames: UInt64
    let batterySolar: BatterySolarTelemetry?
    let isHdZoomActive: Bool
    let isSleepingBatteryTile: Bool
    let batteryWakeCountdownSecs: Int?
    let batteryWakeReasonLabel: String?

    init(
        cameraName: String,
        powerMode: PowerMode = .wired,
        streamState: StreamState = .idle,
        activeProfile: StreamProfile? = nil,
        codec: MediaCodec? = nil,
        fps: Double? = nil,
        dimensions: VideoDimensions? = nil,
        bitrateKbps: UInt32? = nil,
        droppedFrames: UInt64 = 0,
        batterySolar: BatterySolarTelemetry? = nil,
        isHdZoomActive: Bool = false,
        isSleepingBatteryTile: Bool = false,
        batteryWakeCountdownSecs: Int? = nil,
        batteryWakeReasonLabel: String? = nil
    ) {
        self.cameraName = cameraName
        self.powerMode = powerMode
        self.streamState = streamState
        self.activeProfile = activeProfile
        self.codec = codec
        self.fps = fps
        self.dimensions = dimensions
        self.bitrateKbps = bitrateKbps
        self.droppedFrames = droppedFrames
        self.batterySolar = batterySolar
        self.isHdZoomActive = isHdZoomActive
        self.isSleepingBatteryTile = isSleepingBatteryTile
        self.batteryWakeCountdownSecs = batteryWakeCountdownSecs
        self.batteryWakeReasonLabel = batteryWakeReasonLabel
    }
}

// MARK: - Shared styling

private enum BadgePalette {
    static let pillFill = Color.black.opacity(0.62)
    static let pillStroke = Color.white.opacity(0.14)
    static let amber = Color(red: 1.0, green: 0.78, blue: 0.22)
    static let accent = Color(red: 0.42, green: 0.86, blue: 0.78)
    static let live = Color(red: 0.35, green: 0.88, blue: 0.46)
    static let danger = Color(red: 1.0, green: 0.42, blue: 0.40)
}

private struct BadgePill<Content: View>: View {
    let compact: Bool
    @ViewBuilder var content: Content

    init(compact: Bool = false, @ViewBuilder content: () -> Content) {
        self.compact = compact
        self.content = content()
    }

    var body: some View {
        content
            .font(.system(size: compact ? 10 : 11, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, compact ? 6 : 8)
            .padding(.vertical, compact ? 2 : 3)
            .background(BadgePalette.pillFill, in: Capsule())
            .overlay(Capsule().strokeBorder(BadgePalette.pillStroke, lineWidth: 0.5))
    }
}

// MARK: - Stream state

struct StreamStateBadge: View {
    let state: StreamState
    var isSleepingBatteryTile: Bool = false
    var compact: Bool = false

    var body: some View {
        BadgePill(compact: compact) {
            HStack(spacing: compact ? 4 : 5) {
                indicator
                Text(label)
                    .foregroundStyle(.white)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stream \(label)")
        .help("Stream state: \(label)")
    }

    @ViewBuilder
    private var indicator: some View {
        if isSleepingBatteryTile {
            Image(systemName: "moon.zzz.fill")
                .foregroundStyle(Color(red: 0.62, green: 0.70, blue: 1.0))
                .font(.system(size: compact ? 9 : 10, weight: .bold))
        } else {
            switch state {
            case .waking, .connecting, .reconnecting:
                Image(systemName: state == .waking ? "sun.horizon.fill" : "arrow.triangle.2.circlepath")
                    .foregroundStyle(BadgePalette.amber)
                    .font(.system(size: compact ? 9 : 10, weight: .bold))
            default:
                Circle()
                    .fill(dotColor)
                    .frame(width: compact ? 6 : 7, height: compact ? 6 : 7)
                    .shadow(color: dotColor.opacity(state == .live ? 0.8 : 0), radius: 3)
            }
        }
    }

    private var dotColor: Color {
        switch state {
        case .live: BadgePalette.live
        case .offline: BadgePalette.danger
        case .idle: Color.white.opacity(0.55)
        case .waking, .connecting, .reconnecting: BadgePalette.amber
        }
    }

    private var label: String {
        if isSleepingBatteryTile { return "Sleeping" }
        switch state {
        case .live: return "Live"
        case .waking: return "Waking"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .offline: return "Offline"
        case .idle: return "Idle"
        }
    }
}

// MARK: - Battery / solar

struct BatterySolarBadge: View {
    let telemetry: BatterySolarTelemetry

    var body: some View {
        BadgePill {
            HStack(spacing: 5) {
                Image(systemName: batterySymbol)
                    .foregroundStyle(batteryColor)
                    .symbolRenderingMode(.hierarchical)
                if let percent = telemetry.batteryPercent {
                    Text("\(percent)%")
                        .monospacedDigit()
                        .foregroundStyle(.white)
                } else {
                    Text("—")
                        .foregroundStyle(.white.opacity(0.7))
                }
                if isSolar {
                    Image(systemName: "sun.max.fill")
                        .foregroundStyle(BadgePalette.amber)
                }
            }
        }
        .help(tooltip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var isSolar: Bool {
        telemetry.chargingStatus == .solarCharging || telemetry.solarPanelConnected == true
    }

    private var isCharging: Bool {
        telemetry.chargingStatus == .charging || telemetry.chargingStatus == .solarCharging
    }

    private var batterySymbol: String {
        if isCharging { return "battery.100percent.bolt" }
        guard let percent = telemetry.batteryPercent else { return "battery.50percent" }
        switch percent {
        case 88...: return "battery.100percent"
        case 63...: return "battery.75percent"
        case 38...: return "battery.50percent"
        case 13...: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    private var batteryColor: Color {
        if isCharging { return BadgePalette.live }
        guard let percent = telemetry.batteryPercent else { return .white.opacity(0.7) }
        switch percent {
        case ..<15: return BadgePalette.danger
        case ..<35: return BadgePalette.amber
        default: return .white
        }
    }

    private var chargingLabel: String {
        switch telemetry.chargingStatus {
        case .some(.notCharging): "Not charging"
        case .some(.charging): "Charging"
        case .some(.solarCharging): "Solar charging"
        case .some(.full): "Fully charged"
        case .some(.unknown), .none: "Unknown"
        }
    }

    private var tooltipLines: [String] {
        var lines: [String] = []
        if let percent = telemetry.batteryPercent { lines.append("Battery: \(percent)%") }
        lines.append("Charging: \(chargingLabel)")
        if let panel = telemetry.solarPanelConnected {
            lines.append("Solar panel: \(panel ? "connected" : "not connected")")
        }
        if let mw = telemetry.solarChargingMw { lines.append("Solar input: \(mw) mW") }
        if let temp = telemetry.temperatureC { lines.append("Temperature: \(temp) °C") }
        if let rssi = telemetry.wifiRssiDbm { lines.append("Wi-Fi signal: \(rssi) dBm") }
        return lines
    }

    private var tooltip: String { tooltipLines.joined(separator: "\n") }

    private var accessibilityText: String {
        "Battery " + tooltipLines.joined(separator: ", ")
    }
}

// MARK: - Telemetry row

struct TelemetryBadgesRow: View {
    let snapshot: CameraBadgeSnapshot
    var showDetailedResolution: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if let codec = snapshot.codec, codec != .aac {
                BadgePill(compact: true) {
                    Text(codecName(codec)).foregroundStyle(.white.opacity(0.92))
                }
            }
            if let fps = snapshot.fps, fps > 0 {
                BadgePill(compact: true) {
                    Text(String(format: "%.1f fps", fps)).foregroundStyle(.white.opacity(0.92))
                }
            }
            if let profile = profileLabel {
                BadgePill(compact: true) {
                    Text(profile.text)
                        .foregroundStyle(profile.isAccent ? BadgePalette.accent : .white.opacity(0.92))
                }
                .overlay(
                    Capsule().strokeBorder(
                        profile.isAccent ? BadgePalette.accent.opacity(0.7) : .clear,
                        lineWidth: 1
                    )
                )
            }
            if showDetailedResolution, let dimensions = snapshot.dimensions {
                BadgePill(compact: true) {
                    Text("\(dimensions.width)x\(dimensions.height)").foregroundStyle(.white.opacity(0.92))
                }
            }
            if hasWarning {
                BadgePill(compact: true) {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(warningText)
                    }
                    .foregroundStyle(BadgePalette.amber)
                }
                .help(warningHelp)
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }

    private var hasWarning: Bool {
        snapshot.droppedFrames > 0 || snapshot.streamState == .reconnecting
    }

    private var warningText: String {
        if snapshot.streamState == .reconnecting { return "Reconnecting" }
        return "\(snapshot.droppedFrames) dropped"
    }

    private var warningHelp: String {
        var parts: [String] = []
        if snapshot.streamState == .reconnecting { parts.append("Stream is reconnecting") }
        if snapshot.droppedFrames > 0 { parts.append("\(snapshot.droppedFrames) frames dropped") }
        if let bitrate = snapshot.bitrateKbps { parts.append("Bitrate \(bitrate) kbps") }
        return parts.joined(separator: "\n")
    }

    private var profileLabel: (text: String, isAccent: Bool)? {
        if snapshot.isHdZoomActive || snapshot.activeProfile == .p2pHd {
            return ("2K P2P", true)
        }
        switch snapshot.activeProfile {
        case .rtsp: return ("RTSP", false)
        case .p2p: return ("P2P", false)
        case .sdPlayback: return ("SD", false)
        case .p2pHd, .none: return nil
        }
    }

    private func codecName(_ codec: MediaCodec) -> String {
        switch codec {
        case .h264: "H.264"
        case .h265: "H.265"
        case .aac: "AAC"
        }
    }
}

// MARK: - Tile top bar

struct CameraTileTopBar: View {
    let snapshot: CameraBadgeSnapshot
    var showTelemetryBadges: Bool = true
    var showDetailedResolution: Bool = false
    /// Narrow tiles drop the FPS/profile pills and the wake countdown so the camera name never truncates.
    var compactMode: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            HStack(spacing: 6) {
                Text(snapshot.cameraName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                    // Clicks on the name fall through to the tile's select/focus gestures.
                    .allowsHitTesting(false)
                StreamStateBadge(
                    state: snapshot.streamState,
                    isSleepingBatteryTile: snapshot.isSleepingBatteryTile,
                    compact: true
                )
                if !compactMode { wakeBadge }
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                if let battery = snapshot.batterySolar {
                    BatterySolarBadge(telemetry: battery)
                }
                if showTelemetryBadges && !compactMode {
                    TelemetryBadgesRow(snapshot: snapshot, showDetailedResolution: showDetailedResolution)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .top)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.62), .black.opacity(0.28), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var wakeBadge: some View {
        let countdown = snapshot.batteryWakeCountdownSecs
        let reason = snapshot.batteryWakeReasonLabel
        if countdown != nil || reason != nil {
            BadgePill(compact: true) {
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                        .foregroundStyle(BadgePalette.amber)
                    if let countdown {
                        Text("Sleeps in \(max(countdown, 0))s")
                            .monospacedDigit()
                            .foregroundStyle(.white)
                    }
                    if let reason {
                        Text(reason)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
            .help(wakeHelp(countdown: countdown, reason: reason))
        }
    }

    private func wakeHelp(countdown: Int?, reason: String?) -> String {
        var parts: [String] = []
        if let countdown { parts.append("Sleeps in \(max(countdown, 0)) seconds") }
        if let reason { parts.append("Reason: \(reason)") }
        return parts.joined(separator: "\n")
    }
}
