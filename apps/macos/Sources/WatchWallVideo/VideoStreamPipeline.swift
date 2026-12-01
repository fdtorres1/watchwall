import CoreMedia
import WatchWallProtocol

public struct VideoDecoderStats: Sendable, Equatable {
    public fileprivate(set) var codec: MediaCodec?
    public fileprivate(set) var dimensions: VideoDimensions?
    public fileprivate(set) var framesDecoded: UInt64 = 0
    public fileprivate(set) var keyframesDecoded: UInt64 = 0
    public fileprivate(set) var droppedBeforeKeyframe: UInt64 = 0
    public fileprivate(set) var droppedForBackpressure: UInt64 = 0
    public fileprivate(set) var rendererRecoveries: UInt64 = 0
    public fileprivate(set) var parameterSetUpdates: UInt64 = 0
    public fileprivate(set) var lastPtsUs: UInt64?
    public fileprivate(set) var measuredFps: Double?
    public fileprivate(set) var isEnded = false

    public init() {}
}

public enum KeyframeRecoveryReason: Sendable, Equatable {
    case backpressure
    case rendererFailure
}

public enum VideoPlaybackTimingMode: Sendable, Equatable {
    case liveImmediate
    case timedPresentation
}

public enum PipelineOutput {
    case enqueue(sampleBuffer: CMSampleBuffer, flushFirst: Bool, dimensions: VideoDimensions)
    case formatUpdated(VideoDimensions)
    case flush
    case droppedAwaitingKeyframe
    case ignoredAudio
    case endOfStream
}

/// Keep each pipeline and its sample buffers on the caller's isolation domain.
public final class VideoStreamPipeline {
    public let timingMode: VideoPlaybackTimingMode
    public private(set) var stats = VideoDecoderStats()

    private var h264Sets: H264ParameterSets?
    private var h265Sets: H265ParameterSets?
    private var pendingH264Sets: H264ParameterSets?
    private var pendingH265Sets: H265ParameterSets?
    private var formatDescription: CMVideoFormatDescription?
    private var awaitingKeyframe = true
    private var pendingFlush = false
    private var frameTimestamps: [UInt64] = []
    private static let fpsWindowSize = 30

    public init(timingMode: VideoPlaybackTimingMode = .liveImmediate) {
        self.timingMode = timingMode
    }

    public func process(frame: MediaFrame) throws -> PipelineOutput {
        let codec = frame.header.codec
        let flags = frame.header.flags
        if flags.isEndOfStream {
            clearFormat()
            pendingFlush = false
            stats.isEnded = true
            return .endOfStream
        }
        if codec == .aac { return .ignoredAudio }

        if let previousCodec = stats.codec, previousCodec != codec {
            clearFormat()
            pendingFlush = true
        }
        stats.codec = codec
        stats.isEnded = false

        if flags.isDiscontinuity {
            resetFpsWindow()
            awaitingKeyframe = true
            pendingFlush = true
            if frame.payload.isEmpty { return .flush }
        }

        let units = AnnexBParser.split(frame.payload)
        let hasKeyframeNAL = AnnexBParser.containsKeyframeNAL(units, codec: codec)
        let isKeyframe = flags.isKeyframe || hasKeyframeNAL
        let didUpdateFormat = if flags.isParamSet || isKeyframe {
            try updateFormat(from: units, codec: codec)
        } else {
            false
        }

        let accessUnit = AnnexBParser.stripParameterSetNALs(units, codec: codec)
        if flags.isParamSet && !hasPictureNAL(accessUnit, codec: codec) || accessUnit.isEmpty && !units.isEmpty {
            if flags.isDiscontinuity { return .flush }
            if didUpdateFormat || (accessUnit.count < units.count && hasPendingParameterSets(for: codec)) {
                return stats.dimensions.map(PipelineOutput.formatUpdated) ?? .droppedAwaitingKeyframe
            }
            guard let dimensions = stats.dimensions else { throw VideoDecoderError.missingParameterSets }
            return .formatUpdated(dimensions)
        }
        guard !accessUnit.isEmpty else { throw VideoDecoderError.emptyAccessUnit }

        if awaitingKeyframe && !isKeyframe {
            stats.droppedBeforeKeyframe += 1
            return .droppedAwaitingKeyframe
        }
        guard let formatDescription, let dimensions = stats.dimensions else {
            throw VideoDecoderError.missingParameterSets
        }

        let sample = try SampleBufferBuilder.makeSampleBuffer(
            from: AnnexBParser.convertToLengthPrefixed(accessUnit),
            formatDescription: formatDescription,
            ptsUs: frame.header.ptsUs,
            isKeyframe: isKeyframe,
            displayImmediately: timingMode == .liveImmediate
        )
        let output = PipelineOutput.enqueue(sampleBuffer: sample, flushFirst: pendingFlush, dimensions: dimensions)
        awaitingKeyframe = false
        pendingFlush = false
        stats.framesDecoded += 1
        if isKeyframe { stats.keyframesDecoded += 1 }
        stats.lastPtsUs = frame.header.ptsUs
        recordFrameTimestamp(frame.header.ptsUs)
        return output
    }

    public func requestKeyframeRecovery(reason: KeyframeRecoveryReason) {
        awaitingKeyframe = true
        pendingFlush = true
        switch reason {
        case .backpressure:
            stats.droppedForBackpressure += 1
        case .rendererFailure:
            stats.rendererRecoveries += 1
        }
    }

    public func reset() {
        clearFormat()
        pendingFlush = false
        stats = VideoDecoderStats()
    }

    private func clearFormat() {
        h264Sets = nil
        h265Sets = nil
        pendingH264Sets = nil
        pendingH265Sets = nil
        formatDescription = nil
        stats.dimensions = nil
        awaitingKeyframe = true
        resetFpsWindow()
    }

    private func resetFpsWindow() {
        frameTimestamps.removeAll(keepingCapacity: true)
        stats.measuredFps = nil
    }

    private func recordFrameTimestamp(_ ptsUs: UInt64) {
        if let last = frameTimestamps.last, ptsUs <= last {
            resetFpsWindow()
        }
        if frameTimestamps.count == Self.fpsWindowSize {
            frameTimestamps.removeFirst()
        }
        frameTimestamps.append(ptsUs)
        guard let first = frameTimestamps.first, ptsUs > first else { return }
        let fps = Double(frameTimestamps.count - 1) * 1_000_000.0 / Double(ptsUs - first)
        if fps.isFinite, fps > 0 { stats.measuredFps = fps }
    }

    private func updateFormat(from units: [Data], codec: MediaCodec) throws -> Bool {
        let description: CMVideoFormatDescription
        switch codec {
        case .h264:
            let incoming = AnnexBParser.extractH264ParameterSets(from: units)
            guard !incoming.sps.isEmpty || !incoming.pps.isEmpty else { return false }
            let base = pendingH264Sets ?? h264Sets
            let merged = H264ParameterSets(
                sps: incoming.sps.isEmpty ? base?.sps ?? [] : incoming.sps,
                pps: incoming.pps.isEmpty ? base?.pps ?? [] : incoming.pps
            )
            pendingH264Sets = merged
            guard !merged.sps.isEmpty, !merged.pps.isEmpty, merged != h264Sets else { return false }
            description = try FormatDescriptionBuilder.makeH264FormatDescription(from: merged)
            h264Sets = merged
        case .h265:
            let incoming = AnnexBParser.extractH265ParameterSets(from: units)
            guard !incoming.vps.isEmpty || !incoming.sps.isEmpty || !incoming.pps.isEmpty else { return false }
            let base = pendingH265Sets ?? h265Sets
            let merged = H265ParameterSets(
                vps: incoming.vps.isEmpty ? base?.vps ?? [] : incoming.vps,
                sps: incoming.sps.isEmpty ? base?.sps ?? [] : incoming.sps,
                pps: incoming.pps.isEmpty ? base?.pps ?? [] : incoming.pps
            )
            pendingH265Sets = merged
            guard !merged.vps.isEmpty, !merged.sps.isEmpty, !merged.pps.isEmpty, merged != h265Sets else { return false }
            description = try FormatDescriptionBuilder.makeH265FormatDescription(from: merged)
            h265Sets = merged
        case .aac:
            throw VideoDecoderError.unsupportedCodec
        }

        if formatDescription != nil { pendingFlush = true }
        awaitingKeyframe = true
        formatDescription = description
        stats.dimensions = FormatDescriptionBuilder.dimensions(of: description)
        stats.parameterSetUpdates += 1
        return true
    }

    private func hasPendingParameterSets(for codec: MediaCodec) -> Bool {
        switch codec {
        case .h264: pendingH264Sets != nil
        case .h265: pendingH265Sets != nil
        case .aac: false
        }
    }

    private func hasPictureNAL(_ units: [Data], codec: MediaCodec) -> Bool {
        switch codec {
        case .h264: units.contains { (1...5).contains(AnnexBParser.h264NALType($0) ?? .max) }
        case .h265: units.contains { (0...31).contains(AnnexBParser.h265NALType($0) ?? .max) }
        case .aac: false
        }
    }
}
