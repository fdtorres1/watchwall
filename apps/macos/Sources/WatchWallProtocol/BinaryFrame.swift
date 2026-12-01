import Foundation

public enum WatchWallBinaryProtocol: Sendable, Hashable {
    public static let magic: [UInt8] = [0x57, 0x57]
    public static let version: UInt8 = 1
    public static let headerLength: Int = 24
    public static let maxPayloadBytes: UInt32 = 16 * 1024 * 1024
}

public enum MediaCodec: String, Codable, Sendable, Hashable, CaseIterable {
    case h264, h265, aac

    public var wireByte: UInt8 {
        switch self {
        case .h264: 1
        case .h265: 2
        case .aac: 3
        }
    }

    public init(wireByte: UInt8) throws {
        switch wireByte {
        case 1: self = .h264
        case 2: self = .h265
        case 3: self = .aac
        default: throw FrameError.unknownCodec(wireByte)
        }
    }

    public var isVideo: Bool { self == .h264 || self == .h265 }
    public var isAudio: Bool { self == .aac }
}

public struct FrameFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt16

    public static let keyframe = Self(rawValue: 0x0001)
    public static let paramSet = Self(rawValue: 0x0002)
    public static let endOfStream = Self(rawValue: 0x0004)
    public static let discontinuity = Self(rawValue: 0x0008)
    public static let allKnown: Self = [.keyframe, .paramSet, .endOfStream, .discontinuity]

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public init(validatedBits: UInt16) throws {
        guard validatedBits & ~Self.allKnown.rawValue == 0 else {
            throw FrameError.unknownFlags(validatedBits)
        }
        self.init(rawValue: validatedBits)
    }

    public var isKeyframe: Bool { contains(.keyframe) }
    public var isParamSet: Bool { contains(.paramSet) }
    public var isEndOfStream: Bool { contains(.endOfStream) }
    public var isDiscontinuity: Bool { contains(.discontinuity) }
}

public enum FrameError: Error, Sendable, Hashable {
    case truncatedHeader(actual: Int, expected: Int)
    case invalidMagic(UInt8, UInt8)
    case unsupportedVersion(UInt8)
    case unknownCodec(UInt8)
    case unknownFlags(UInt16)
    case nonZeroReserved(UInt16)
    case payloadTooLarge(length: UInt32, max: UInt32)
    case payloadLengthMismatch(headerLength: UInt32, actualLength: Int)
    case truncatedPayload(expected: Int, actual: Int)
    case trailingBytes(expected: Int, actual: Int)
}

public struct MediaFrameHeader: Sendable, Hashable {
    public let version: UInt8
    public let streamId: UInt32
    public let codec: MediaCodec
    public let flags: FrameFlags
    public let ptsUs: UInt64
    public let payloadLength: UInt32

    public init(
        version: UInt8 = WatchWallBinaryProtocol.version,
        streamId: UInt32,
        codec: MediaCodec,
        flags: FrameFlags,
        ptsUs: UInt64,
        payloadLength: UInt32
    ) throws {
        guard version == WatchWallBinaryProtocol.version else {
            throw FrameError.unsupportedVersion(version)
        }
        let max = WatchWallBinaryProtocol.maxPayloadBytes
        guard payloadLength <= max else {
            throw FrameError.payloadTooLarge(length: payloadLength, max: max)
        }
        self.version = version
        self.streamId = streamId
        self.codec = codec
        self.flags = try FrameFlags(validatedBits: flags.rawValue)
        self.ptsUs = ptsUs
        self.payloadLength = payloadLength
    }

    fileprivate init(endOfStream streamId: UInt32, codec: MediaCodec, ptsUs: UInt64) {
        self.version = WatchWallBinaryProtocol.version
        self.streamId = streamId
        self.codec = codec
        self.flags = .endOfStream
        self.ptsUs = ptsUs
        self.payloadLength = 0
    }

    public func encode() throws -> Data {
        var data = Data()
        data.reserveCapacity(WatchWallBinaryProtocol.headerLength)
        data.append(contentsOf: WatchWallBinaryProtocol.magic)
        data.append(version)
        data.append(codec.wireByte)
        data.appendBigEndian(flags.rawValue)
        data.appendBigEndian(UInt16(0))
        data.appendBigEndian(streamId)
        data.appendBigEndian(payloadLength)
        data.appendBigEndian(ptsUs)
        return data
    }

    public static func decode(_ data: Data) throws -> Self {
        let headerLength = WatchWallBinaryProtocol.headerLength
        guard data.count >= headerLength else {
            throw FrameError.truncatedHeader(actual: data.count, expected: headerLength)
        }
        let start = data.startIndex
        let first = data[start]
        let second = data[start + 1]
        let magic = WatchWallBinaryProtocol.magic
        guard first == magic[0], second == magic[1] else {
            throw FrameError.invalidMagic(first, second)
        }
        let version = data[start + 2]
        guard version == WatchWallBinaryProtocol.version else {
            throw FrameError.unsupportedVersion(version)
        }
        let codec = try MediaCodec(wireByte: data[start + 3])
        let flags = try FrameFlags(validatedBits: data.readBigEndian(at: 4))
        let reserved: UInt16 = data.readBigEndian(at: 6)
        guard reserved == 0 else {
            throw FrameError.nonZeroReserved(reserved)
        }
        return try Self(
            version: version,
            streamId: data.readBigEndian(at: 8),
            codec: codec,
            flags: flags,
            ptsUs: data.readBigEndian(at: 16),
            payloadLength: data.readBigEndian(at: 12)
        )
    }
}

public struct MediaFrame: Sendable, Hashable {
    public let header: MediaFrameHeader
    public let payload: Data

    public init(streamId: UInt32, codec: MediaCodec, flags: FrameFlags, ptsUs: UInt64, payload: Data) throws {
        let length = UInt32(clamping: payload.count)
        let header = try MediaFrameHeader(
            streamId: streamId, codec: codec, flags: flags, ptsUs: ptsUs, payloadLength: length
        )
        self.init(header: header, payload: payload)
    }

    /// Associates a caller-supplied header with payload bytes. Encoding checks their lengths agree.
    public init(header: MediaFrameHeader, payload: Data) {
        self.header = header
        self.payload = payload.startIndex == 0 ? payload : Data(payload)
    }

    public static func endOfStream(streamId: UInt32, codec: MediaCodec, ptsUs: UInt64) -> Self {
        Self(header: MediaFrameHeader(endOfStream: streamId, codec: codec, ptsUs: ptsUs), payload: Data())
    }

    public func encode() throws -> Data {
        guard payload.count == Int(header.payloadLength) else {
            throw FrameError.payloadLengthMismatch(headerLength: header.payloadLength, actualLength: payload.count)
        }
        var data = try header.encode()
        data.append(payload)
        return data
    }

    public static func decode(_ data: Data) throws -> Self {
        let header = try MediaFrameHeader.decode(data)
        let headerLength = WatchWallBinaryProtocol.headerLength
        let payloadLength = Int(header.payloadLength)
        let (expected, overflow) = headerLength.addingReportingOverflow(payloadLength)
        guard !overflow, data.count >= expected else {
            throw FrameError.truncatedPayload(expected: payloadLength, actual: data.count - headerLength)
        }
        guard data.count == expected else {
            throw FrameError.trailingBytes(expected: expected, actual: data.count)
        }
        return Self(header: header, payload: data[(data.startIndex + headerLength)..<data.endIndex])
    }
}

private extension Data {
    func readBigEndian<T: FixedWidthInteger & UnsignedInteger>(at offset: Int) -> T {
        let start = startIndex + offset
        var value: T = 0
        for index in start..<(start + T.bitWidth / 8) {
            value = (value << 8) | T(self[index])
        }
        return value
    }

    mutating func appendBigEndian<T: FixedWidthInteger & UnsignedInteger>(_ value: T) {
        for shift in stride(from: T.bitWidth - 8, through: 0, by: -8) {
            append(UInt8(truncatingIfNeeded: value >> shift))
        }
    }
}
