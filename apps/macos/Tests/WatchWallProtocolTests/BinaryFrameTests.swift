import Foundation
import WatchWallProtocol
import XCTest

final class BinaryFrameTests: XCTestCase {
    private let goldenHeader = Data([0x57, 0x57, 1, 1, 0, 11, 0, 0, 1, 2, 3, 4, 0, 0, 0, 2, 1, 2, 3, 4, 5, 6, 7, 8])

    func testRustGoldenHeader() throws {
        let header = try MediaFrameHeader(
            streamId: 0x0102_0304,
            codec: .h264,
            flags: [.keyframe, .paramSet, .discontinuity],
            ptsUs: 0x0102_0304_0506_0708,
            payloadLength: 2
        )
        XCTAssertEqual(try header.encode(), goldenHeader)
        XCTAssertEqual(try MediaFrameHeader.decode(goldenHeader), header)
    }

    func testAllCodecsAndFlagCombinations() throws {
        for codec in MediaCodec.allCases {
            XCTAssertEqual(try MediaCodec(wireByte: codec.wireByte), codec)
            XCTAssertEqual(codec.isAudio, codec == .aac)
            XCTAssertEqual(codec.isVideo, codec != .aac)

            for bits in UInt16(0)...0x000F {
                let flags = try FrameFlags(validatedBits: bits)
                XCTAssertEqual(flags.isKeyframe, bits & 1 != 0)
                XCTAssertEqual(flags.isParamSet, bits & 2 != 0)
                XCTAssertEqual(flags.isEndOfStream, bits & 4 != 0)
                XCTAssertEqual(flags.isDiscontinuity, bits & 8 != 0)

                let frame = try MediaFrame(
                    streamId: .max, codec: codec, flags: flags, ptsUs: .max, payload: Data([0xAA, 0x55])
                )
                XCTAssertEqual(try MediaFrame.decode(frame.encode()), frame)
            }
        }
    }

    func testEmptyEndOfStream() throws {
        let frame = MediaFrame.endOfStream(streamId: 42, codec: .h265, ptsUs: 53)
        let encoded = try frame.encode()
        XCTAssertEqual(encoded.count, WatchWallBinaryProtocol.headerLength)
        XCTAssertEqual(frame.header.flags, .endOfStream)
        XCTAssertEqual(frame.header.payloadLength, 0)
        XCTAssertTrue(frame.payload.isEmpty)
        XCTAssertEqual(try MediaFrame.decode(encoded), frame)
    }

    func testNonZeroDataSlice() throws {
        let payload = Data([0x12, 0x34])
        let data = Data([0xA0, 0xB0, 0xC0]) + goldenHeader + payload
        let slice = data.dropFirst(3)
        XCTAssertEqual(slice.startIndex, 3)
        let decoded = try MediaFrame.decode(slice)
        XCTAssertEqual(decoded.header, try MediaFrameHeader.decode(goldenHeader))
        XCTAssertEqual(decoded.payload, payload)
        XCTAssertEqual(decoded.payload.startIndex, 0)
        XCTAssertEqual(try decoded.encode(), Data(slice))
    }

    func testEveryTruncatedHeaderLength() {
        for length in 0..<24 {
            assertFrameError(.truncatedHeader(actual: length, expected: 24)) {
                try MediaFrame.decode(goldenHeader.prefix(length))
            }
        }
    }

    func testInvalidHeaderFields() {
        let corruptions: [(offset: Int, byte: UInt8, error: FrameError)] = [
            (0, 0x56, .invalidMagic(0x56, 0x57)),
            (2, 2, .unsupportedVersion(2)),
            (3, 4, .unknownCodec(4)),
            (4, 0x80, .unknownFlags(0x800B)),
            (6, 1, .nonZeroReserved(0x0100))
        ]
        for (offset, byte, error) in corruptions {
            var data = goldenHeader
            data[offset] = byte
            assertFrameError(error) { try MediaFrame.decode(data) }
        }
    }

    func testOversizedPayloadIsRejectedFromHeaderAlone() throws {
        let maximum = WatchWallBinaryProtocol.maxPayloadBytes
        var data = goldenHeader
        data.replaceSubrange(12..<16, with: [1, 0, 0, 1])
        assertFrameError(.payloadTooLarge(length: maximum + 1, max: maximum)) {
            try MediaFrame.decode(data)
        }

        data[15] = 0
        XCTAssertEqual(try MediaFrameHeader.decode(data).payloadLength, maximum)
        assertFrameError(.truncatedPayload(expected: Int(maximum), actual: 0)) {
            try MediaFrame.decode(data)
        }
    }

    func testUnexpectedPayloadLengths() throws {
        assertFrameError(.truncatedPayload(expected: 2, actual: 1)) {
            try MediaFrame.decode(goldenHeader + Data([0x12]))
        }
        assertFrameError(.trailingBytes(expected: 26, actual: 27)) {
            try MediaFrame.decode(goldenHeader + Data([0x12, 0x34, 0x56]))
        }
        let header = try MediaFrameHeader.decode(goldenHeader)
        let frame = MediaFrame(header: header, payload: Data([0x12]))
        assertFrameError(.payloadLengthMismatch(headerLength: 2, actualLength: 1)) {
            try frame.encode()
        }
    }

    func testHeaderInitializerRejectsInvalidValues() {
        assertFrameError(.unsupportedVersion(0)) {
            try MediaFrameHeader(version: 0, streamId: 1, codec: .h264, flags: [], ptsUs: 0, payloadLength: 0)
        }
        assertFrameError(.unknownFlags(0x0010)) {
            try MediaFrameHeader(
                streamId: 1, codec: .h264, flags: FrameFlags(rawValue: 0x0010), ptsUs: 0, payloadLength: 0
            )
        }
    }

    private func assertFrameError<T>(
        _ expected: FrameError, file: StaticString = #filePath, line: UInt = #line, _ operation: () throws -> T
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual(error as? FrameError, expected, file: file, line: line)
        }
    }
}
