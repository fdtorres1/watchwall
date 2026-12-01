import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import VideoToolbox
import WatchWallProtocol

public enum MockCatalog {
    public static let cameras: [CameraInfo] = [
        wiredCamera(id: "cam-living-room", name: "Living Room", streamId: 1, codec: .h264),
        wiredCamera(id: "cam-garage", name: "Garage", streamId: 2, codec: .h264),
        wiredCamera(id: "cam-driveway", name: "Driveway", streamId: 3, codec: .h265),
        CameraInfo(
            id: "cam-porch-solar",
            name: "Porch",
            powerMode: .batterySolar,
            capabilities: [.p2p, .sdPlayback],
            preferredProfile: .p2pHd,
            stream: StreamTelemetry(state: .idle),
            batterySolar: BatterySolarTelemetry(
                batteryPercent: 82, chargingStatus: .solarCharging, solarPanelConnected: true
            ),
            lastSnapshotAtMs: 1_767_225_000_000,
            idleSleepTimeoutSecs: 30
        ),
    ]

    public static func makeSyntheticSnapshotJPEG(
        cameraName: String, subtitle: String = "CACHED SNAPSHOT", width: Int = 640, height: Int = 360
    ) -> Data {
        guard let context = imageContext(width: width, height: height) else { return Data() }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let w = bounds.width
        let h = bounds.height
        context.setFillColor(red: 0.05, green: 0.09, blue: 0.11, alpha: 1)
        context.fill(bounds)
        context.setStrokeColor(red: 0.25, green: 0.49, blue: 0.48, alpha: 0.35)
        for column in 1..<12 {
            let x = w * CGFloat(column) / 12
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: h))
        }
        for row in 1..<8 {
            let y = h * CGFloat(row) / 8
            context.move(to: CGPoint(x: 0, y: y))
            context.addLine(to: CGPoint(x: w, y: y))
        }
        context.strokePath()

        let scale = min(w / 640, h / 360)
        let inset = 24 * scale
        let title = textLine(cameraName, fontSize: 34 * scale, color: CGColor(gray: 0.96, alpha: 1))
        let mutedGreen = CGColor(red: 0.56, green: 0.82, blue: 0.75, alpha: 1)
        context.textPosition = CGPoint(x: inset, y: h / 2)
        CTLineDraw(title, context)
        context.textPosition = CGPoint(x: inset, y: h / 2 - 28 * scale)
        CTLineDraw(textLine(subtitle, fontSize: 16 * scale, color: mutedGreen), context)
        context.textPosition = CGPoint(x: inset, y: inset)
        CTLineDraw(textLine("SYNTHETIC  2025-12-31 23:50:00 UTC", fontSize: 14 * scale, color: mutedGreen), context)
        return encodeImage(context, type: .jpeg)
    }

    public static func makeSyntheticCaptchaPNG(code: String = "W4TCH") -> (base64: String, mimeType: String) {
        let width = 240
        let height = 84
        guard let context = imageContext(width: width, height: height) else { return ("", "image/png") }
        context.setFillColor(red: 0.93, green: 0.96, blue: 0.94, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setStrokeColor(red: 0.34, green: 0.51, blue: 0.49, alpha: 0.18)
        for y in stride(from: 4, to: height, by: 6) {
            context.move(to: CGPoint(x: 0, y: y))
            context.addLine(to: CGPoint(x: width, y: y + 8))
        }
        context.strokePath()

        let fontSize = min(42, 300 / CGFloat(max(code.count, 1)))
        let ink = CGColor(red: 0.13, green: 0.29, blue: 0.31, alpha: 1)
        let line = textLine(code, fontSize: fontSize, color: ink, spacing: 3)
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: -.pi / 32)
        context.textPosition = CGPoint(x: -textWidth / 2, y: -fontSize / 3)
        CTLineDraw(line, context)
        return (encodeImage(context, type: .png).base64EncodedString(), "image/png")
    }

    public static func makeSampleEvents(nowMs: UInt64) -> [EventRecord] {
        sampleClips.prefix(9).enumerated().map { index, clip in
            let id = "evt-\(index + 1)"
            let recording = clip.recording(index: index, nowMs: nowMs)
            return EventRecord(
                id: id, cameraId: clip.cameraId, kind: clip.kind, occurredAtMs: recording.startTimeMs,
                durationMs: recording.durationMs, thumbnailUrl: recording.thumbnailUrl,
                recordingId: recording.recordingId
            )
        }
    }

    public static func makeSampleRecordings(for cameraId: CameraId, nowMs: UInt64) -> [SdRecording] {
        sampleClips.enumerated()
            .filter { $0.element.cameraId == cameraId }
            .map { $0.element.recording(index: $0.offset, nowMs: nowMs) }
    }

    private struct SampleClip {
        let cameraId: CameraId
        let kind: EventKind
        let minutesAgo: UInt64
        let durationSecs: UInt64

        func recording(index: Int, nowMs: UInt64) -> SdRecording {
            let ageMs = minutesAgo * 60_000
            let startMs = nowMs - min(nowMs, ageMs)
            let durationMs = durationSecs * 1_000
            let number = index + 1
            return SdRecording(
                recordingId: "rec-\(number)", cameraId: cameraId,
                startTimeMs: startMs, endTimeMs: startMs + durationMs, durationMs: durationMs,
                triggerKind: kind, thumbnailUrl: "/mock/thumbnails/evt-\(number)",
                sizeBytes: durationSecs * 250_000
            )
        }
    }

    private static let sampleClips: [SampleClip] = [
        .init(cameraId: "cam-porch-solar", kind: .ring, minutesAgo: 2, durationSecs: 25),
        .init(cameraId: "cam-driveway", kind: .vehicle, minutesAgo: 6, durationSecs: 30),
        .init(cameraId: "cam-living-room", kind: .pet, minutesAgo: 14, durationSecs: 20),
        .init(cameraId: "cam-garage", kind: .motion, minutesAgo: 27, durationSecs: 35),
        .init(cameraId: "cam-living-room", kind: .sound, minutesAgo: 45, durationSecs: 15),
        .init(cameraId: "cam-porch-solar", kind: .person, minutesAgo: 72, durationSecs: 40),
        .init(cameraId: "cam-garage", kind: .person, minutesAgo: 95, durationSecs: 30),
        .init(cameraId: "cam-driveway", kind: .motion, minutesAgo: 130, durationSecs: 25),
        .init(cameraId: "cam-porch-solar", kind: .batteryLow, minutesAgo: 210, durationSecs: 15),
        .init(cameraId: "cam-driveway", kind: .vehicle, minutesAgo: 325, durationSecs: 45),
        .init(cameraId: "cam-garage", kind: .sound, minutesAgo: 410, durationSecs: 20),
        .init(cameraId: "cam-living-room", kind: .motion, minutesAgo: 520, durationSecs: 30),
    ]

    private static func imageContext(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
    }

    private static func encodeImage(_ context: CGContext, type: UTType) -> Data {
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return Data() }
        return data as Data
    }

    private static func textLine(_ text: String, fontSize: CGFloat, color: CGColor, spacing: CGFloat = 0) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): spacing,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    private static func wiredCamera(id: CameraId, name: String, streamId: UInt32, codec: MediaCodec) -> CameraInfo {
        CameraInfo(
            id: id,
            name: name,
            powerMode: .wired,
            capabilities: [.rtsp, .p2p, .ptz, .sdPlayback],
            preferredProfile: .rtsp,
            stream: StreamTelemetry(
                state: .live, activeProfile: .rtsp, streamId: streamId,
                videoCodec: codec, width: 640, height: 360, fps: 15
            )
        )
    }
}

/// A synchronous VideoToolbox encoder. Use one encoder on one isolation domain.
public final class SyntheticVideoEncoder {
    public let codec: MediaCodec
    public let dimensions: VideoDimensions

    private let streamId: UInt32
    private let cameraLabel: String
    private let fps: Int
    private let session: VTCompressionSession
    private static let keyframeInterval = 30

    public init(
        codec: MediaCodec = .h264,
        width: Int32 = 640,
        height: Int32 = 360,
        fps: Int = 15,
        streamId: UInt32 = 1,
        cameraLabel: String = "cam-living-room"
    ) throws {
        let codecType: CMVideoCodecType
        switch codec {
        case .h264: codecType = kCMVideoCodecType_H264
        case .h265: codecType = kCMVideoCodecType_HEVC
        case .aac: throw VideoDecoderError.unsupportedCodec
        }
        guard width > 0, height > 0, (1...1_000_000).contains(fps) else {
            throw VideoDecoderError.encoderCreationFailed(kVTParameterErr)
        }

        let attributes = Self.pixelBufferAttributes
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: codecType,
            encoderSpecification: nil,
            imageBufferAttributes: attributes,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else { throw VideoDecoderError.encoderCreationFailed(status) }

        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: Self.keyframeInterval)),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps)),
        ]
        for (property, value) in properties {
            let status = VTSessionSetProperty(session, key: property, value: value)
            guard status == noErr else {
                VTCompressionSessionInvalidate(session)
                throw VideoDecoderError.encoderCreationFailed(status)
            }
        }
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        guard prepareStatus == noErr else {
            VTCompressionSessionInvalidate(session)
            throw VideoDecoderError.encoderCreationFailed(prepareStatus)
        }

        self.codec = codec
        self.dimensions = VideoDimensions(width: width, height: height)
        self.streamId = streamId
        self.cameraLabel = cameraLabel
        self.fps = fps
        self.session = session
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    /// Keyframes carry parameter sets in a preceding packet by default, or in the same packet for atomic delivery.
    public func encodeFrame(
        frameIndex: UInt64,
        ptsUs: UInt64,
        forceKeyframe: Bool = false,
        extraFlags: FrameFlags = [],
        combineParamSetWithKeyframe: Bool = false
    ) throws -> [Data] {
        let pixelBuffer = try makePixelBuffer(frameIndex: frameIndex, ptsUs: ptsUs)
        let pts = CMTime(value: Int64(clamping: ptsUs), timescale: 1_000_000)
        let frameProperties: CFDictionary? = forceKeyframe || frameIndex.isMultiple(of: UInt64(Self.keyframeInterval))
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let codec = self.codec
        let result = OSAllocatedUnfairLock(initialState: Result<EncodedAccessUnit, VideoDecoderError>?.none)
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: Int32(fps)),
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { status, flags, sample in
            let value = Result { () throws(VideoDecoderError) -> EncodedAccessUnit in
                guard status == noErr, !flags.contains(.frameDropped), let sample else {
                    throw .sampleBufferCreationFailed(status == noErr ? kVTVideoEncoderMalfunctionErr : status)
                }
                return try Self.unpack(sample, codec: codec)
            }
            result.withLock { $0 = value }
        }
        guard encodeStatus == noErr else { throw VideoDecoderError.sampleBufferCreationFailed(encodeStatus) }
        let completeStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts)
        guard completeStatus == noErr else { throw VideoDecoderError.sampleBufferCreationFailed(completeStatus) }
        guard let result = result.withLock({ $0 }) else {
            throw VideoDecoderError.sampleBufferCreationFailed(kVTVideoEncoderMalfunctionErr)
        }
        let encoded = try result.get()

        var packets: [Data] = []
        let pictureFlags: FrameFlags
        if let parameterSets = encoded.parameterSets {
            if combineParamSetWithKeyframe {
                return [try MediaFrame(
                    streamId: streamId, codec: codec, flags: extraFlags.union([.paramSet, .keyframe]),
                    ptsUs: ptsUs, payload: parameterSets + encoded.payload
                ).encode()]
            }
            packets.append(try MediaFrame(
                streamId: streamId, codec: codec, flags: extraFlags.union(.paramSet), ptsUs: ptsUs, payload: parameterSets
            ).encode())
            pictureFlags = .keyframe
        } else {
            guard !forceKeyframe else { throw VideoDecoderError.sampleBufferCreationFailed(kVTVideoEncoderMalfunctionErr) }
            pictureFlags = extraFlags
        }
        packets.append(try MediaFrame(
            streamId: streamId, codec: codec, flags: pictureFlags, ptsUs: ptsUs, payload: encoded.payload
        ).encode())
        return packets
    }

    private struct EncodedAccessUnit: Sendable {
        let parameterSets: Data?
        let payload: Data
    }

    private static func unpack(_ sample: CMSampleBuffer, codec: MediaCodec) throws(VideoDecoderError) -> EncodedAccessUnit {
        guard let description = CMSampleBufferGetFormatDescription(sample) else { throw .missingParameterSets }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { throw .emptyAccessUnit }
        let getParameterSet = codec == .h264
            ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex
            : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
        var count = 0
        var headerLength: Int32 = 0
        let headerStatus = getParameterSet(description, 0, nil, nil, &count, &headerLength)
        guard headerStatus == noErr, count > 0, [1, 2, 4].contains(headerLength) else {
            throw .formatDescriptionCreationFailed(headerStatus)
        }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
        let isDelta = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
        var parameterSets: Data?
        if !isDelta {
            var parameterBytes = Data()
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = getParameterSet(description, index, &pointer, &size, nil, nil)
                guard status == noErr, let pointer, size > 0 else { throw .missingParameterSets }
                parameterBytes.append(contentsOf: [0, 0, 0, 1])
                parameterBytes.append(pointer, count: size)
            }
            parameterSets = parameterBytes
        }

        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { throw .emptyAccessUnit }
        var bytes = Data(count: length)
        let copyStatus = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let destination = buffer.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: buffer.count, destination: destination)
        }
        guard copyStatus == noErr else { throw .blockBufferCreationFailed(copyStatus) }

        var annexB = Data()
        var offset = 0
        while offset < bytes.count {
            guard bytes.count - offset >= Int(headerLength) else { throw .emptyAccessUnit }
            var size = 0
            for _ in 0..<headerLength {
                size = (size << 8) | Int(bytes[offset])
                offset += 1
            }
            guard size > 0, size <= bytes.count - offset else { throw .emptyAccessUnit }
            annexB.append(contentsOf: [0, 0, 0, 1])
            annexB.append(bytes[offset..<(offset + size)])
            offset += size
        }
        return EncodedAccessUnit(parameterSets: parameterSets, payload: annexB)
    }

    private static var pixelBufferAttributes: CFDictionary {
        [
            kCVPixelBufferPixelFormatTypeKey: NSNumber(value: kCVPixelFormatType_32BGRA),
            kCVPixelBufferCGBitmapContextCompatibilityKey: kCFBooleanTrue,
            kCVPixelBufferCGImageCompatibilityKey: kCFBooleanTrue,
        ] as CFDictionary
    }

    private func makePixelBuffer(frameIndex: UInt64, ptsUs: UInt64) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status: CVReturn
        if let pool = VTCompressionSessionGetPixelBufferPool(session) {
            status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        } else {
            status = CVPixelBufferCreate(
                kCFAllocatorDefault, Int(dimensions.width), Int(dimensions.height), kCVPixelFormatType_32BGRA,
                Self.pixelBufferAttributes, &pixelBuffer
            )
        }
        guard status == kCVReturnSuccess, let pixelBuffer else { throw VideoDecoderError.pixelBufferCreationFailed(status) }
        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, [])
        guard lockStatus == kCVReturnSuccess else { throw VideoDecoderError.pixelBufferCreationFailed(lockStatus) }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer), let context = CGContext(
            data: base,
            width: Int(dimensions.width),
            height: Int(dimensions.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { throw VideoDecoderError.pixelBufferCreationFailed(kCVReturnAllocationFailed) }

        drawPattern(in: context, frameIndex: frameIndex, ptsUs: ptsUs)
        return pixelBuffer
    }

    private func drawPattern(in context: CGContext, frameIndex: UInt64, ptsUs: UInt64) {
        let width = CGFloat(dimensions.width)
        let height = CGFloat(dimensions.height)
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0),
            (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75),
        ]
        let columnWidth = width / CGFloat(colors.count)
        context.setFillColor(gray: 0.06, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (index, color) in colors.enumerated() {
            let x = floor(CGFloat(index) * columnWidth)
            let right = floor(CGFloat(index + 1) * columnWidth)
            context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
            context.fill(CGRect(x: x, y: height * 0.32, width: right - x, height: height))
            if index.isMultiple(of: 2) {
                let reverse = colors[colors.count - 1 - index]
                context.setFillColor(red: reverse.0, green: reverse.1, blue: reverse.2, alpha: 1)
                context.fill(CGRect(x: x, y: height * 0.23, width: right - x, height: height * 0.09))
            }
        }

        let phase = CGFloat(frameIndex % 120) / 120
        let x = width * phase
        context.setStrokeColor(red: 0.5, green: 1, blue: 0.6, alpha: 1)
        context.setLineWidth(max(1, width / 320))
        context.move(to: CGPoint(x: x, y: height * 0.23))
        context.addLine(to: CGPoint(x: x, y: height))
        context.strokePath()

        let fontSize = max(7, min(22, height / 19))
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, fontSize, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]
        let lines = ["SYNTHETIC  \(cameraLabel)", String(format: "FRAME %06llu  +%.3fs", frameIndex, Double(ptsUs) / 1_000_000)]
        for (index, label) in lines.enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attributes))
            context.textPosition = CGPoint(x: fontSize, y: height * 0.15 - CGFloat(index) * fontSize * 1.2)
            CTLineDraw(line, context)
        }
    }
}

public actor MockVideoStreamPlayer {
    private let cameraId: CameraId
    private let streamId: UInt32
    private let width: Int32
    private let height: Int32
    private let fps: Int
    private let codec: MediaCodec
    private let maxBufferedPackets: Int
    private let maxFrames: UInt64?
    private var task: Task<Void, Never>?
    private var playback: Playback?

    public private(set) var lastError: (any Error)?

    private struct Playback {
        let id: UUID
        let encoder: SyntheticVideoEncoder
        let continuation: AsyncStream<Data>.Continuation
        var nextFrameIndex: UInt64 = 0
        var lastPtsUs: UInt64 = 0
        var needsRecovery = false
    }

    public init(
        cameraId: CameraId = "cam-living-room",
        streamId: UInt32 = 1,
        width: Int32 = 640,
        height: Int32 = 360,
        fps: Int = 15,
        codec: MediaCodec = .h264,
        maxBufferedPackets: Int = 30,
        maxFrames: UInt64? = nil
    ) {
        self.cameraId = cameraId
        self.streamId = streamId
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.maxBufferedPackets = maxBufferedPackets
        self.maxFrames = maxFrames
    }

    deinit { task?.cancel() }

    public func start() throws -> AsyncStream<Data> {
        let encoder = try SyntheticVideoEncoder(
            codec: codec, width: width, height: height, fps: fps, streamId: streamId, cameraLabel: cameraId
        )
        stop()
        lastError = nil

        let capacity = max(maxBufferedPackets, 1)
        // A finite stream retains its EOS packet even when the consumer falls behind.
        let bufferingPolicy: AsyncStream<Data>.Continuation.BufferingPolicy = maxFrames == nil
            ? .bufferingOldest(capacity)
            : .bufferingNewest(capacity)
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: bufferingPolicy)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.finish(id: id) }
        }
        playback = Playback(id: id, encoder: encoder, continuation: continuation)

        let interval = Duration.nanoseconds(1_000_000_000 / Int64(fps))
        task = Task { [weak self] in
            defer { continuation.finish() }
            let clock = ContinuousClock()
            var deadline = clock.now
            while !Task.isCancelled, await self?.emitFrame(id: id) == true {
                deadline += interval
                if deadline < clock.now { deadline = clock.now + interval }
                do { try await clock.sleep(until: deadline) } catch { break }
            }
        }
        return stream
    }

    public func stop() {
        if let id = playback?.id { finish(id: id) }
    }

    private func emitFrame(id: UUID) -> Bool {
        guard var playback, playback.id == id else { return false }
        if let maxFrames, playback.nextFrameIndex >= maxFrames {
            finish(id: id)
            return false
        }
        let ptsUs = playback.nextFrameIndex * 1_000_000 / UInt64(fps)
        do {
            let packets = try playback.encoder.encodeFrame(
                frameIndex: playback.nextFrameIndex,
                ptsUs: ptsUs,
                forceKeyframe: playback.needsRecovery,
                extraFlags: playback.needsRecovery ? .discontinuity : [],
                combineParamSetWithKeyframe: playback.needsRecovery
            )
            var droppedPacket = false
            emitPackets: for packet in packets {
                switch playback.continuation.yield(packet) {
                case .enqueued:
                    continue
                case .dropped:
                    droppedPacket = true
                    break emitPackets
                case .terminated:
                    finish(id: id)
                    return false
                @unknown default:
                    droppedPacket = true
                    break emitPackets
                }
            }
            playback.needsRecovery = droppedPacket
            playback.nextFrameIndex += 1
            playback.lastPtsUs = ptsUs
            self.playback = playback
            return true
        } catch {
            lastError = error
            finish(id: id)
            return false
        }
    }

    private func finish(id: UUID) {
        guard let playback, playback.id == id else { return }
        self.playback = nil
        task?.cancel()
        task = nil
        let end = MediaFrame.endOfStream(streamId: streamId, codec: codec, ptsUs: playback.lastPtsUs)
        do {
            playback.continuation.yield(try end.encode())
        } catch {
            lastError = error
        }
        playback.continuation.finish()
    }
}
