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
    @ObservationIgnored private var gopCache = LiveGopReplayCache()
    @ObservationIgnored private var mirrorControllers: [UUID: VideoLayerController] = [:]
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

    public func enqueue(frame: MediaFrame) {
        videoController.enqueue(frame: frame)
        gopCache.record(frame)
        for mirror in mirrorControllers.values { mirror.enqueue(frame: frame) }
    }

    public func attachMirror(id: UUID) -> VideoLayerController {
        if let mirror = mirrorControllers[id] { return mirror }
        let mirror = VideoLayerController(timingMode: .liveImmediate)
        mirrorControllers[id] = mirror
        gopCache.replay(on: mirror)
        return mirror
    }

    public func detachMirror(id: UUID) {
        mirrorControllers.removeValue(forKey: id)?.flushAndReset(removingDisplayedImage: true)
    }

    public func requestKeyframeRecovery() {
        gopCache.overflowed = true
        videoController.requestKeyframeRecovery()
        for mirror in mirrorControllers.values { mirror.requestKeyframeRecovery() }
    }

    public func resetVideo(removingDisplayedImage: Bool = true) {
        gopCache = LiveGopReplayCache()
        videoController.flushAndReset(removingDisplayedImage: removingDisplayedImage)
        for mirror in mirrorControllers.values { mirror.flushAndReset(removingDisplayedImage: removingDisplayedImage) }
    }

    public func resetDigitalZoom() {
        digitalZoomScale = 1
        digitalZoomOffset = .zero
    }
}

private struct LiveGopReplayCache {
    private static let maxFrames = 90
    private static let maxPayloadBytes = 4 * 1024 * 1024
    private static let maxParameterSetUpdateBytes = 64 * 1024

    private var streamId: UInt32?
    private var codec: MediaCodec?
    private var parameterSets = AnnexBParameterSetCache()
    private var replayedParameterSets = AnnexBParameterSetCache()
    private var prefix: MediaFrame?
    private var frames: [MediaFrame] = []
    private var payloadBytes = 0
    var overflowed = false

    mutating func record(_ frame: MediaFrame) {
        let header = frame.header
        let flags = header.flags
        if flags.isEndOfStream {
            self = Self()
            return
        }
        guard header.codec.isVideo else { return }
        if codec != header.codec || streamId != header.streamId || (flags.isDiscontinuity && frame.payload.isEmpty) {
            self = Self()
        } else if flags.isDiscontinuity {
            clearGop()
        }
        streamId = header.streamId
        codec = header.codec
        guard !frame.payload.isEmpty else { return }

        let isKeyframe = flags.isKeyframe || AnnexBParser.containsKeyframeNAL(
            AnnexBParser.split(frame.payload), codec: header.codec
        )
        let inspection: AnnexBInspectionResult? = if isKeyframe || flags.isParamSet {
            AnnexBInspection.inspect(frame.payload, codec: header.codec)
        } else {
            nil
        }
        if isKeyframe {
            clearGop()
            prefix = parameterSets.makeRecoveryFrame(streamId: header.streamId, codec: header.codec, omitting: inspection)
        }

        // Merge standalone parameter-set frames and parameter sets embedded in pictures by NAL kind.
        if let inspection, let parameterPayload = inspection.parameterSetPayload,
           parameterPayload.count <= Self.maxParameterSetUpdateBytes {
            parameterSets.merge(inspection, codec: header.codec, ptsUs: header.ptsUs)
        }

        guard !overflowed, isKeyframe || !frames.isEmpty else { return }
        let bytes = payloadBytes + frame.payload.count
        guard frames.count < Self.maxFrames, bytes <= Self.maxPayloadBytes else {
            overflowed = true
            return
        }
        frames.append(frame)
        payloadBytes = bytes
        replayedParameterSets = parameterSets
    }

    @MainActor
    func replay(on mirror: VideoLayerController) {
        if !frames.isEmpty {
            if let prefix { mirror.enqueue(frame: prefix) }
            for frame in frames { mirror.enqueue(frame: frame) }
        }
        if frames.isEmpty || replayedParameterSets != parameterSets,
           let streamId, let codec,
           let recovery = parameterSets.makeRecoveryFrame(streamId: streamId, codec: codec) {
            mirror.enqueue(frame: recovery)
        }
        if overflowed { mirror.requestKeyframeRecovery() }
    }

    private mutating func clearGop() {
        replayedParameterSets.clear()
        prefix = nil
        frames.removeAll()
        payloadBytes = 0
        overflowed = false
    }
}
