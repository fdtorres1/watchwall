import CoreMedia
import Foundation
import WatchWallProtocol
import WatchWallVideo
import XCTest

final class AnnexBAndFormatDescriptionTests: XCTestCase {
    func testSplitsThreeAndFourByteStartCodes() {
        let units = [Data([0x67, 0x42]), Data([0x68, 0xCE]), Data([0x65, 0x12])]
        for codes in [[3, 3, 3], [4, 4, 4], [3, 4, 3]] {
            var stream = Data()
            for (codeLength, unit) in zip(codes, units) {
                stream.append(contentsOf: Array(repeating: 0, count: codeLength - 1))
                stream.append(1)
                stream.append(unit)
            }
            XCTAssertEqual(AnnexBParser.split(stream), units)
        }
    }

    func testSplitsDataSliceAndExcludesLeadingAndTrailingZeros() {
        let packet = Data([
            0xFF, 0xFF, 0, 0, 0, 0, 1, 0x67, 0x42,
            0, 0, 0, 1, 0x68, 0, 0x06, 0, 0, 0, 0, 0, 1, 0x65, 0, 0,
        ])
        let slice = packet.dropFirst(2)
        XCTAssertNotEqual(slice.startIndex, 0)
        XCTAssertEqual(AnnexBParser.split(slice), [Data([0x67, 0x42]), Data([0x68, 0, 0x06]), Data([0x65])])
        XCTAssertEqual(AnnexBParser.split(Data([0, 0, 1, 0, 0, 0, 1])), [])
        XCTAssertEqual(AnnexBParser.split(Data([0x65, 0x12])), [])
    }

    func testClassifiesAndStripsH264NALs() {
        let sps = Data([0x67, 0x42])
        let secondSPS = Data([0x67, 0x64])
        let pps = Data([0x68, 0x27])
        let idr = Data([0x65, 0x43])
        let sei = Data([0x06, 0x13])
        let aud = Data([0x09, 0x10])
        let delta = Data([0x41, 0x11])
        XCTAssertEqual([sps, pps, idr, sei, aud, delta].compactMap(AnnexBParser.h264NALType), [7, 8, 5, 6, 9, 1])

        let units = [sps, secondSPS, sps, pps, aud, pps, sei, idr]
        let sets = AnnexBParser.extractH264ParameterSets(from: units)
        XCTAssertEqual(sets.sps, [sps, secondSPS])
        XCTAssertEqual(sets.pps, [pps])
        XCTAssertEqual(AnnexBParser.stripParameterSetNALs(units, codec: .h264), [aud, sei, idr])
        XCTAssertTrue(AnnexBParser.containsKeyframeNAL(units, codec: .h264))
        XCTAssertFalse(AnnexBParser.containsKeyframeNAL([aud, sei, delta], codec: .h264))
    }

    func testClassifiesAndStripsH265NALs() {
        let vps = Data([0x40, 0x01, 0x0C])
        let sps = Data([0x42, 0x01, 0x0E])
        let secondSPS = Data([0x42, 0x01, 0x15])
        let pps = Data([0x44, 0x01, 0x0F])
        let aud = Data([0x46, 0x01, 0x10])
        let delta = Data([0x02, 0x01, 0x11])
        let irap = [Data([0x26, 0x01]), Data([0x28, 0x01]), Data([0x2A, 0x01])]
        XCTAssertEqual(([vps, sps, pps, aud, delta] + irap).compactMap(AnnexBParser.h265NALType), [32, 33, 34, 35, 1, 19, 20, 21])

        let units = [vps, sps, vps, secondSPS, pps, aud, pps, sps, delta] + irap
        let sets = AnnexBParser.extractH265ParameterSets(from: units)
        XCTAssertEqual(sets.vps, [vps])
        XCTAssertEqual(sets.sps, [sps, secondSPS])
        XCTAssertEqual(sets.pps, [pps])
        XCTAssertEqual(AnnexBParser.stripParameterSetNALs(units, codec: .h265), [aud, delta] + irap)
        for keyframe in irap {
            XCTAssertTrue(AnnexBParser.containsKeyframeNAL([keyframe], codec: .h265))
        }
        XCTAssertFalse(AnnexBParser.containsKeyframeNAL([vps, aud, delta], codec: .h265))
    }

    func testConvertsNALsToFourByteBigEndianLengths() throws {
        let h264 = Data([0x65, 0x12])
        let h265 = Data([0x26, 0x01]) + Data(repeating: 0x55, count: 256)
        let output = try AnnexBParser.convertToLengthPrefixed([h264, h265])
        XCTAssertEqual(output, Data([0, 0, 0, 2]) + h264 + Data([0, 0, 1, 2]) + h265)
    }

    func testBuildsH264FormatFromFixedSyntheticParameterSets() throws {
        let description = try FormatDescriptionBuilder.makeH264FormatDescription(from: Self.h264Sets)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), kCMVideoCodecType_H264)
        XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: description), VideoDimensions(width: 160, height: 96))
    }

    func testBuildsH265FormatFromFixedSyntheticParameterSets() throws {
        let description = try FormatDescriptionBuilder.makeH265FormatDescription(from: Self.h265Sets)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), kCMVideoCodecType_HEVC)
        XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: description), VideoDimensions(width: 160, height: 96))
    }

    func testBuildsH264FormatFromVideoToolboxOutput() throws {
        try checkEncodedFormat(codec: .h264, expectedSubtype: kCMVideoCodecType_H264)
    }

    func testBuildsH265FormatFromVideoToolboxOutput() throws {
        try checkEncodedFormat(codec: .h265, expectedSubtype: kCMVideoCodecType_HEVC)
    }

    func testRejectsMissingParameterSets() {
        XCTAssertThrowsError(try FormatDescriptionBuilder.makeH264FormatDescription(from: H264ParameterSets(sps: [], pps: Self.h264Sets.pps))) {
            XCTAssertEqual($0 as? VideoDecoderError, .missingParameterSets)
        }
        XCTAssertThrowsError(try FormatDescriptionBuilder.makeH265FormatDescription(from: H265ParameterSets(vps: [], sps: Self.h265Sets.sps, pps: Self.h265Sets.pps))) {
            XCTAssertEqual($0 as? VideoDecoderError, .missingParameterSets)
        }
    }

    func testRejectsUnsupportedEncoderCodec() {
        XCTAssertThrowsError(try SyntheticVideoEncoder(codec: .aac)) {
            XCTAssertEqual($0 as? VideoDecoderError, .unsupportedCodec)
        }
    }

    func testRejectsEmptyAccessUnits() throws {
        XCTAssertThrowsError(try AnnexBParser.convertToLengthPrefixed([])) {
            XCTAssertEqual($0 as? VideoDecoderError, .emptyAccessUnit)
        }
        XCTAssertThrowsError(try AnnexBParser.convertToLengthPrefixed([Data()])) {
            XCTAssertEqual($0 as? VideoDecoderError, .emptyAccessUnit)
        }
        let format = try FormatDescriptionBuilder.makeH264FormatDescription(from: Self.h264Sets)
        XCTAssertThrowsError(try SampleBufferBuilder.makeSampleBuffer(
            from: Data(), formatDescription: format, ptsUs: 0, isKeyframe: true, displayImmediately: false
        )) {
            XCTAssertEqual($0 as? VideoDecoderError, .emptyAccessUnit)
        }
    }

    private func checkEncodedFormat(codec: MediaCodec, expectedSubtype: FourCharCode) throws {
        let encoder = try SyntheticVideoEncoder(codec: codec, width: 320, height: 192)
        let packets = try encoder.encodeFrame(frameIndex: 0, ptsUs: 0).map(MediaFrame.decode)
        XCTAssertEqual(packets.map(\.header.flags), [.paramSet, .keyframe])
        let units = AnnexBParser.split(try XCTUnwrap(packets.first).payload)
        let description = try codec == .h264
            ? FormatDescriptionBuilder.makeH264FormatDescription(from: AnnexBParser.extractH264ParameterSets(from: units))
            : FormatDescriptionBuilder.makeH265FormatDescription(from: AnnexBParser.extractH265ParameterSets(from: units))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), expectedSubtype)
        XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: description), VideoDimensions(width: 320, height: 192))
    }

    // SPS/PPS and VPS/SPS/PPS from libx264/libx265 encoding a generated 160×96 solid-color frame.
    private static let h264Sets = H264ParameterSets(
        sps: [Data([
            0x67, 0x64, 0x00, 0x0A, 0xAC, 0xD9, 0x42, 0x8D, 0xB0, 0x11, 0x00, 0x00,
            0x03, 0x00, 0x01, 0x00, 0x00, 0x03, 0x00, 0x1E, 0x0F, 0x12, 0x25, 0x96,
        ])],
        pps: [Data([0x68, 0xEB, 0xE3, 0xCB, 0x22, 0xC0])]
    )

    private static let h265Sets = H265ParameterSets(
        vps: [Data([
            0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00,
            0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x1E, 0x95, 0x98, 0x09,
        ])],
        sps: [Data([
            0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x03, 0x00, 0x1E, 0xA0, 0x14, 0x20, 0x61, 0x65, 0x95,
            0x9A, 0x49, 0x32, 0xBC, 0x05, 0xA0, 0x20, 0x00, 0x00, 0x03, 0x00, 0x20,
            0x00, 0x00, 0x03, 0x01, 0xE1,
        ])],
        pps: [Data([0x44, 0x01, 0xC1, 0x72, 0xB4, 0x62, 0x40])]
    )
}
