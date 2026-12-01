import CoreMedia
import CoreVideo
import Foundation

public struct VideoDimensions: Sendable, Equatable, Hashable {
    public let width: Int32
    public let height: Int32

    public init(width: Int32, height: Int32) {
        self.width = width
        self.height = height
    }
}

public enum VideoDecoderError: Error, Sendable, Equatable {
    case unsupportedCodec
    case missingParameterSets
    case formatDescriptionCreationFailed(OSStatus)
    case blockBufferCreationFailed(OSStatus)
    case sampleBufferCreationFailed(OSStatus)
    case emptyAccessUnit
    case encoderCreationFailed(OSStatus)
    case pixelBufferCreationFailed(CVReturn)
}

public enum FormatDescriptionBuilder {
    public static func makeH264FormatDescription(from sets: H264ParameterSets) throws -> CMVideoFormatDescription {
        guard !sets.sps.isEmpty, !sets.pps.isEmpty else { throw VideoDecoderError.missingParameterSets }
        return try makeFormatDescription(from: sets.sps + sets.pps) { pointers, sizes, description in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: sizes.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &description
            )
        }
    }

    public static func makeH265FormatDescription(from sets: H265ParameterSets) throws -> CMVideoFormatDescription {
        guard !sets.vps.isEmpty, !sets.sps.isEmpty, !sets.pps.isEmpty else {
            throw VideoDecoderError.missingParameterSets
        }
        return try makeFormatDescription(from: sets.vps + sets.sps + sets.pps) { pointers, sizes, description in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: sizes.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &description
            )
        }
    }

    public static func dimensions(of formatDescription: CMVideoFormatDescription) -> VideoDimensions {
        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        return VideoDimensions(width: dimensions.width, height: dimensions.height)
    }

    private static func makeFormatDescription(
        from units: [Data],
        create: ([UnsafePointer<UInt8>], [Int], inout CMVideoFormatDescription?) -> OSStatus
    ) throws -> CMVideoFormatDescription {
        var bytes: [UInt8] = []
        var ranges: [(offset: Int, length: Int)] = []
        for unit in units {
            guard !unit.isEmpty else { throw VideoDecoderError.missingParameterSets }
            ranges.append((offset: bytes.count, length: unit.count))
            bytes.append(contentsOf: unit)
        }

        return try bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw VideoDecoderError.missingParameterSets }
            let pointers = ranges.map { base.advanced(by: $0.offset) }
            let sizes = ranges.map(\.length)
            var description: CMVideoFormatDescription?
            let status = create(pointers, sizes, &description)
            guard status == noErr, let description else {
                throw VideoDecoderError.formatDescriptionCreationFailed(status)
            }
            return description
        }
    }
}
