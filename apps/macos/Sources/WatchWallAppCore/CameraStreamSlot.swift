import Foundation
import Observation
import WatchWallProtocol
import WatchWallVideo

public enum BatteryWakeReason: Sendable, Equatable {
    case manualClick
    case motionEvent(EventKind, occurredAtMs: UInt64)

    public var label: String {
        switch self {
        case .manualClick: "Manual wake"
        case let .motionEvent(kind, _): "\(kind.rawValue.replacingOccurrences(of: "_", with: " ").capitalized) detected"
        }
    }
}

public struct PtzFeedback: Sendable, Equatable {
    public let accepted: Bool
    public let message: String
    public let timestamp: Date

    public init(accepted: Bool, message: String, timestamp: Date = .now) {
        self.accepted = accepted
        self.message = message
        self.timestamp = timestamp
    }
}

@MainActor
@Observable
public final class CameraStreamSlot {
    public let cameraId: CameraId
    public let videoController = VideoLayerController()
    public private(set) var decoderStats = VideoDecoderStats()
    public var activeStream: WatchWallAppModel.ActiveStream?
    public var desiredProfile: StreamProfile
    public var isHdZoomActive: Bool {
        (isMockPreview ? desiredProfile : activeStream?.profile) == .p2pHd
    }
    private let isMockPreview: Bool
    private var zoomScale: CGFloat = 1
    public var digitalZoomScale: CGFloat {
        get { zoomScale }
        set { zoomScale = newValue.isNaN ? 1 : min(max(newValue, 1), 3) }
    }
    public var digitalZoomOffset: CGSize = .zero
    public var isMockStreaming = false
    public var cachedSnapshotData: Data?
    public var cachedSnapshotCapturedAtMs: UInt64?
    public var isRefreshingSnapshot = false
    public var isBatteryAwake = false
    public var batteryWakeReason: BatteryWakeReason?
    public var batterySleepDeadline: Date?
    public var batteryRemainingSleepSeconds: Int?
    public var lastPtzFeedback: PtzFeedback?
    private var panDegrees: Double = 0
    public var mockPanDegrees: Double {
        get { panDegrees }
        set { panDegrees = newValue.isNaN ? 0 : min(max(newValue, -180), 180) }
    }
    private var tiltDegrees: Double = 0
    public var mockTiltDegrees: Double {
        get { tiltDegrees }
        set { tiltDegrees = newValue.isNaN ? 0 : min(max(newValue, -35), 90) }
    }
    public var mockActivePresetId: String?
    public var isMockSweeping = false

    public init(cameraId: CameraId, desiredProfile: StreamProfile = .rtsp, isMockPreview: Bool = false) {
        self.cameraId = cameraId
        self.desiredProfile = desiredProfile
        self.isMockPreview = isMockPreview
        videoController.onStatsUpdate = { [weak self] stats in
            self?.decoderStats = stats
        }
    }

    public func effectiveFps(telemetry: StreamTelemetry) -> Double? {
        decoderStats.measuredFps ?? telemetry.fps.map(Double.init)
    }

    public func effectiveCodec(telemetry: StreamTelemetry) -> MediaCodec? {
        decoderStats.codec ?? telemetry.videoCodec
    }

    public func resetVideo(removingDisplayedImage: Bool = true) {
        videoController.flushAndReset(removingDisplayedImage: removingDisplayedImage)
    }

    public func resetDigitalZoom() {
        digitalZoomScale = 1
        digitalZoomOffset = .zero
    }
}
