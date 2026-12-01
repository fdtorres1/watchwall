import CoreMedia
import Foundation
import WatchWallProtocol
import WatchWallVideo
import XCTest

final class VideoStreamPipelineTests: XCTestCase {
    private struct Frames {
        let parameterSets: MediaFrame
        let keyframe: MediaFrame
        let delta: MediaFrame
    }

    func testH264VideoToolboxWireRoundTrip() throws {
        try checkWireRoundTrip(codec: .h264)
    }

    func testH265VideoToolboxWireRoundTrip() throws {
        try checkWireRoundTrip(codec: .h265)
    }

    func testAccumulatesSplitH264ParameterSets() throws {
        try checkSplitParameterSets(codec: .h264)
    }

    func testAccumulatesSplitH265ParameterSets() throws {
        try checkSplitParameterSets(codec: .h265)
    }

    func testDropsDeltaBeforeFirstKeyframe() throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected a delta without a format to be dropped")
        }
        _ = try pipeline.process(frame: frames.parameterSets)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected a delta without a keyframe to be dropped")
        }
        XCTAssertEqual(pipeline.stats.droppedBeforeKeyframe, 2)
        XCTAssertEqual(pipeline.stats.framesDecoded, 0)
        XCTAssertNil(pipeline.stats.lastPtsUs)
    }

    func testDiscontinuityFlushesAndWaitsForNextKeyframe() throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        let discontinuity = try MediaFrame(streamId: 7, codec: .h264, flags: .discontinuity, ptsUs: 100_000, payload: Data())

        guard case .flush = try pipeline.process(frame: discontinuity) else {
            return XCTFail("Expected an empty discontinuity to flush immediately")
        }
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected to drop a delta following a discontinuity")
        }
        XCTAssertEqual(pipeline.stats.droppedBeforeKeyframe, 1)
        guard case .enqueue(_, let flushFirst, _) = try pipeline.process(frame: frames.keyframe) else {
            return XCTFail("Expected the next keyframe to resume decoding")
        }
        XCTAssertTrue(flushFirst)
        guard case .enqueue(_, let flushAgain, _) = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected delta frames following the keyframe to resume")
        }
        XCTAssertFalse(flushAgain)

        let seekKeyframe = try MediaFrame(
            streamId: 7, codec: .h264, flags: [.discontinuity, .keyframe], ptsUs: 6_000_000, payload: frames.keyframe.payload
        )
        guard case .enqueue(let sample, let flushOnSeek, _) = try pipeline.process(frame: seekKeyframe) else {
            return XCTFail("Expected a discontinuity with a keyframe to enqueue immediately")
        }
        XCTAssertTrue(flushOnSeek)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).value, 6_000_000)
    }

    func testBackpressureRecoveryWaitsForKeyframeAndFlushes() throws {
        try checkKeyframeRecovery(reason: .backpressure, expectedBackpressureDrops: 1, expectedRendererRecoveries: 0)
    }

    func testRendererFailureRecoveryWaitsForKeyframeAndFlushes() throws {
        try checkKeyframeRecovery(reason: .rendererFailure, expectedBackpressureDrops: 0, expectedRendererRecoveries: 1)
    }

    func testEndOfStreamIgnoresPayloadAndClearsFormat() throws {
        let frames = try encodedFrames(codec: .h265)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        let encodedEnd = try MediaFrame(
            streamId: 7, codec: .h265, flags: [.endOfStream, .paramSet], ptsUs: 100_000, payload: Data([0xFF])
        ).encode()

        guard case .endOfStream = try pipeline.process(frame: MediaFrame.decode(encodedEnd)) else {
            return XCTFail("Expected EOS to take precedence over payload and parameter-set flags")
        }
        XCTAssertTrue(pipeline.stats.isEnded)
        XCTAssertNil(pipeline.stats.dimensions)
        XCTAssertEqual(pipeline.stats.framesDecoded, 1)
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected a fresh keyframe after EOS")
        }
        XCTAssertThrowsError(try pipeline.process(frame: frames.keyframe)) {
            XCTAssertEqual($0 as? VideoDecoderError, .missingParameterSets)
        }
        pipeline.reset()
        XCTAssertEqual(pipeline.stats, VideoDecoderStats())
    }

    func testIgnoresAACWithoutChangingVideoState() throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        let previousStats = pipeline.stats
        let audio = try MediaFrame(streamId: 7, codec: .aac, flags: [], ptsUs: 10, payload: Data([0xFF, 0xF1]))
        guard case .ignoredAudio = try pipeline.process(frame: audio) else { return XCTFail("Expected AAC to be ignored") }
        XCTAssertEqual(pipeline.stats, previousStats)
    }

    func testParameterSetChangeRebuildsFormatAndDuplicatesDoNot() throws {
        let original = try encodedFrames(codec: .h264, width: 320, height: 192)
        let resized = try encodedFrames(codec: .h264, width: 640, height: 360)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: original.parameterSets)
        _ = try pipeline.process(frame: original.keyframe)
        _ = try pipeline.process(frame: original.parameterSets)
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
        guard case .enqueue(_, let duplicateFlush, _) = try pipeline.process(frame: original.delta) else {
            return XCTFail("Expected a duplicate parameter set to preserve decoding state")
        }
        XCTAssertFalse(duplicateFlush)

        guard case .formatUpdated(let newDimensions) = try pipeline.process(frame: resized.parameterSets) else {
            return XCTFail("Expected new parameter sets to rebuild the format")
        }
        XCTAssertEqual(newDimensions, VideoDimensions(width: 640, height: 360))
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 2)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: resized.delta) else {
            return XCTFail("Expected to re-sync after the format changes")
        }
        guard case .enqueue(let sample, let flushFirst, let dimensions) = try pipeline.process(frame: resized.keyframe) else {
            return XCTFail("Expected to enqueue a keyframe in the new format")
        }
        XCTAssertTrue(flushFirst)
        XCTAssertEqual(dimensions, newDimensions)
        XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))), newDimensions)
    }

    func testInBandParameterSetsAreUsedAndStrippedForBothCodecs() throws {
        for codec in [MediaCodec.h264, .h265] {
            let frames = try encodedFrames(codec: codec)
            let inBand = try MediaFrame(
                streamId: 7, codec: codec, flags: [], ptsUs: 12_345, payload: frames.parameterSets.payload + frames.keyframe.payload
            )
            let pipeline = VideoStreamPipeline()
            guard case .enqueue(let sample, let flushFirst, _) = try pipeline.process(frame: inBand) else {
                return XCTFail("Expected an in-band \(codec) keyframe to establish its format")
            }
            XCTAssertFalse(flushFirst)
            XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
            XCTAssertEqual(pipeline.stats.keyframesDecoded, 1)

            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var sampleBytes = Data(count: CMBlockBufferGetDataLength(block))
            let status = try sampleBytes.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: try XCTUnwrap(bytes.baseAddress))
            }
            XCTAssertEqual(status, noErr)
            let expected = AnnexBParser.stripParameterSetNALs(AnnexBParser.split(frames.keyframe.payload), codec: codec)
            XCTAssertEqual(sampleBytes, try AnnexBParser.convertToLengthPrefixed(expected))
        }
    }

    func testCodecSwitchRequiresAFormatForTheNewCodec() throws {
        let h264 = try encodedFrames(codec: .h264)
        let h265 = try encodedFrames(codec: .h265)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: h264.parameterSets)
        _ = try pipeline.process(frame: h264.keyframe)

        XCTAssertThrowsError(try pipeline.process(frame: h265.keyframe)) {
            XCTAssertEqual($0 as? VideoDecoderError, .missingParameterSets)
        }
        XCTAssertEqual(pipeline.stats.codec, .h265)
        XCTAssertNil(pipeline.stats.dimensions)
        _ = try pipeline.process(frame: h265.parameterSets)
        guard case .enqueue(_, let flushFirst, _) = try pipeline.process(frame: h265.keyframe) else {
            return XCTFail("Expected the first keyframe with the new codec to enqueue")
        }
        XCTAssertTrue(flushFirst)
    }

    func testPresentationTimeClampsToSignedMicroseconds() throws {
        let frames = try encodedFrames(codec: .h264)
        let saturated = try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: UInt64.max, payload: frames.keyframe.payload
        )
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        guard case .enqueue(let sample, _, _) = try pipeline.process(frame: saturated) else {
            return XCTFail("Expected a keyframe with a large timestamp to enqueue")
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        XCTAssertEqual(pts.value, Int64.max)
        XCTAssertEqual(pts.timescale, 1_000_000)
        XCTAssertEqual(pipeline.stats.lastPtsUs, UInt64.max)
    }

    @MainActor
    func testMockStreamEmitsWirePacketsAndEndOfStreamOnStop() async throws {
        let player = MockVideoStreamPlayer(cameraId: "cam-garage", streamId: 7, width: 320, height: 192)
        let stream = try await player.start()
        var iterator = stream.makeAsyncIterator()
        let parameterPacket = await iterator.next()
        let keyframePacket = await iterator.next()
        let parameters = try MediaFrame.decode(XCTUnwrap(parameterPacket))
        let keyframe = try MediaFrame.decode(XCTUnwrap(keyframePacket))
        XCTAssertEqual(parameters.header.flags, .paramSet)
        XCTAssertEqual(keyframe.header.flags, .keyframe)
        XCTAssertEqual(keyframe.header.streamId, 7)

        await player.stop()
        var finalPacket: Data?
        while let packet = await iterator.next() { finalPacket = packet }
        let end = try XCTUnwrap(finalPacket)
        XCTAssertEqual(end.count, WatchWallBinaryProtocol.headerLength)
        XCTAssertEqual(try MediaFrame.decode(end).header.flags, .endOfStream)
    }

    @MainActor
    func testMockStreamOverflowTriggersDiscontinuityKeyframeRecovery() async throws {
        try await checkMockStreamOverflowRecovery(maxBufferedPackets: 2)
    }

    @MainActor
    func testMockStreamOneSlotOverflowRecoversAtomically() async throws {
        try await checkMockStreamOverflowRecovery(maxBufferedPackets: 1)
    }

    @MainActor
    private func checkMockStreamOverflowRecovery(maxBufferedPackets: Int) async throws {
        let player = MockVideoStreamPlayer(width: 320, height: 192, fps: 30, maxBufferedPackets: maxBufferedPackets)
        let stream = try await player.start()
        // Leave the startup packets unread so the queue overflows before consumption begins.
        try await Task.sleep(for: .milliseconds(250))

        let timeout = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await player.stop()
        }
        defer { timeout.cancel() }

        let pipeline = VideoStreamPipeline()
        var resumedPTS: UInt64?
        for await packet in stream {
            let frame = try MediaFrame.decode(packet)
            if frame.header.flags.isDiscontinuity {
                XCTAssertEqual(frame.header.flags, [.paramSet, .keyframe, .discontinuity])
                XCTAssertGreaterThan(frame.header.ptsUs, 0)
            }

            guard case .enqueue(let sample, let flushFirst, let dimensions) = try pipeline.process(frame: frame) else {
                XCTAssertFalse(frame.header.flags.isDiscontinuity, "A recovery packet must enqueue its own keyframe")
                continue
            }
            XCTAssertTrue(CMSampleBufferIsValid(sample))
            XCTAssertTrue(CMSampleBufferDataIsReady(sample))
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).value, Int64(frame.header.ptsUs))
            XCTAssertEqual(dimensions, VideoDimensions(width: 320, height: 192))

            if frame.header.flags.isDiscontinuity {
                XCTAssertTrue(flushFirst)
                resumedPTS = frame.header.ptsUs
            } else if let resumedPTS, frame.header.flags.isEmpty {
                XCTAssertFalse(flushFirst)
                XCTAssertGreaterThan(frame.header.ptsUs, resumedPTS)
                await player.stop()
                return
            }
        }
        XCTFail("Expected a discontinuity, a recovery keyframe, and a subsequent delta sample")
    }

    private func checkKeyframeRecovery(
        reason: KeyframeRecoveryReason,
        expectedBackpressureDrops: UInt64,
        expectedRendererRecoveries: UInt64
    ) throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        pipeline.requestKeyframeRecovery(reason: reason)

        XCTAssertEqual(pipeline.stats.droppedForBackpressure, expectedBackpressureDrops)
        XCTAssertEqual(pipeline.stats.rendererRecoveries, expectedRendererRecoveries)
        XCTAssertEqual(pipeline.stats.droppedBeforeKeyframe, 0)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected a delta to be dropped while recovering")
        }
        XCTAssertEqual(pipeline.stats.droppedBeforeKeyframe, 1)
        guard case .enqueue(_, let flushFirst, _) = try pipeline.process(frame: frames.keyframe) else {
            return XCTFail("Expected the next keyframe to resume decoding")
        }
        XCTAssertTrue(flushFirst)
        guard case .enqueue(_, let flushAgain, _) = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected delta frames following recovery to resume")
        }
        XCTAssertFalse(flushAgain)
    }

    private func checkWireRoundTrip(codec: MediaCodec) throws {
        let frames = try encodedFrames(codec: codec)
        let pipeline = VideoStreamPipeline()
        let expected = VideoDimensions(width: 320, height: 192)
        guard case .formatUpdated(let formatDimensions) = try pipeline.process(frame: frames.parameterSets) else {
            return XCTFail("Expected parameter sets to install the \(codec) format")
        }
        XCTAssertEqual(formatDimensions, expected)
        for frame in [frames.keyframe, frames.delta] {
            guard case .enqueue(let sample, let flushFirst, let dimensions) = try pipeline.process(frame: frame) else {
                return XCTFail("Expected a \(codec) sample buffer for flags \(frame.header.flags.rawValue)")
            }
            XCTAssertFalse(flushFirst)
            XCTAssertEqual(dimensions, expected)
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: description), expected)
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC)
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            XCTAssertEqual(pts.value, Int64(frame.header.ptsUs))
            XCTAssertEqual(pts.timescale, 1_000_000)
            XCTAssertFalse(CMSampleBufferGetDuration(sample).isValid)
            XCTAssertFalse(CMSampleBufferGetDecodeTimeStamp(sample).isValid)
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
            let values = try XCTUnwrap(attachments?.first)
            XCTAssertEqual(values[kCMSampleAttachmentKey_DisplayImmediately as String] as? Bool, true)
            XCTAssertEqual(values[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false, !frame.header.flags.isKeyframe)
        }
        XCTAssertEqual(pipeline.stats.codec, codec)
        XCTAssertEqual(pipeline.stats.dimensions, expected)
        XCTAssertEqual(pipeline.stats.framesDecoded, 2)
        XCTAssertEqual(pipeline.stats.keyframesDecoded, 1)
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
        XCTAssertEqual(pipeline.stats.lastPtsUs, frames.delta.header.ptsUs)
    }

    private func checkSplitParameterSets(codec: MediaCodec) throws {
        let frames = try encodedFrames(codec: codec)
        let parameterUnits = AnnexBParser.split(frames.parameterSets.payload)
        let keyframeUnits = AnnexBParser.split(frames.keyframe.payload)
        let parameterGroups: [[Data]]
        let idrUnits: [Data]
        switch codec {
        case .h264:
            let sets = AnnexBParser.extractH264ParameterSets(from: parameterUnits)
            parameterGroups = [sets.sps, sets.pps]
            idrUnits = keyframeUnits.filter { AnnexBParser.h264NALType($0) == 5 }
        case .h265:
            let sets = AnnexBParser.extractH265ParameterSets(from: parameterUnits)
            parameterGroups = [sets.vps, sets.sps, sets.pps]
            idrUnits = keyframeUnits.filter { (19...20).contains(AnnexBParser.h265NALType($0) ?? .max) }
        case .aac:
            throw VideoDecoderError.unsupportedCodec
        }
        XCTAssertFalse(idrUnits.isEmpty)

        let expected = VideoDimensions(width: 320, height: 192)
        let pipeline = VideoStreamPipeline()
        for (index, units) in parameterGroups.enumerated() {
            XCTAssertFalse(units.isEmpty)
            let frame = try MediaFrame(
                streamId: 7, codec: codec, flags: .paramSet, ptsUs: frames.parameterSets.header.ptsUs,
                payload: annexBPayload(units)
            )
            let output = try pipeline.process(frame: MediaFrame.decode(frame.encode()))
            if index < parameterGroups.count - 1 {
                guard case .droppedAwaitingKeyframe = output else {
                    return XCTFail("Expected incomplete \(codec) parameter sets to wait for the remaining packets")
                }
                XCTAssertNil(pipeline.stats.dimensions)
                XCTAssertEqual(pipeline.stats.parameterSetUpdates, 0)
            } else {
                guard case .formatUpdated(let dimensions) = output else {
                    return XCTFail("Expected the final \(codec) parameter-set packet to establish the format")
                }
                XCTAssertEqual(dimensions, expected)
                XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
            }
        }

        let keyframe = try MediaFrame(
            streamId: 7, codec: codec, flags: .keyframe, ptsUs: frames.keyframe.header.ptsUs,
            payload: annexBPayload(idrUnits)
        )
        guard case .enqueue(let sample, let flushFirst, let dimensions) = try pipeline.process(
            frame: MediaFrame.decode(keyframe.encode())
        ) else {
            return XCTFail("Expected an IDR-only \(codec) keyframe to enqueue using the accumulated parameter sets")
        }
        XCTAssertFalse(flushFirst)
        XCTAssertTrue(CMSampleBufferIsValid(sample))
        XCTAssertTrue(CMSampleBufferDataIsReady(sample))
        XCTAssertEqual(dimensions, expected)
        let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: description), expected)
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
    }

    private func annexBPayload(_ units: [Data]) -> Data {
        units.reduce(into: Data()) { payload, unit in
            payload.append(contentsOf: [0, 0, 0, 1])
            payload.append(unit)
        }
    }

    private func encodedFrames(codec: MediaCodec, width: Int32 = 320, height: Int32 = 192) throws -> Frames {
        let encoder = try SyntheticVideoEncoder(
            codec: codec, width: width, height: height, streamId: 7, cameraLabel: "cam-driveway"
        )
        let start = try encoder.encodeFrame(frameIndex: 0, ptsUs: 10_000)
        let next = try encoder.encodeFrame(frameIndex: 1, ptsUs: 76_667)
        let startFrames = try start.map(MediaFrame.decode)
        let nextFrames = try next.map(MediaFrame.decode)
        XCTAssertEqual(startFrames.map(\.header.flags), [.paramSet, .keyframe])
        XCTAssertEqual(nextFrames.map(\.header.flags), [[]])
        let parameterSets = try XCTUnwrap(startFrames.first)
        let keyframe = try XCTUnwrap(startFrames.last)
        let delta = try XCTUnwrap(nextFrames.first)
        for (packet, frame) in zip(start + next, startFrames + nextFrames) {
            XCTAssertEqual(packet.count, WatchWallBinaryProtocol.headerLength + frame.payload.count)
            XCTAssertEqual(try frame.encode(), packet)
            XCTAssertEqual(frame.header.streamId, 7)
            XCTAssertEqual(frame.header.codec, codec)
        }
        return Frames(parameterSets: parameterSets, keyframe: keyframe, delta: delta)
    }
}
