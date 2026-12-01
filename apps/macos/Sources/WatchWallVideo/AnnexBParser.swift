import Foundation
import WatchWallProtocol

public struct H264ParameterSets: Sendable, Equatable {
    public let sps: [Data]
    public let pps: [Data]

    public init(sps: [Data], pps: [Data]) {
        self.sps = uniqueNALs(sps)
        self.pps = uniqueNALs(pps)
    }
}

public struct H265ParameterSets: Sendable, Equatable {
    public let vps: [Data]
    public let sps: [Data]
    public let pps: [Data]

    public init(vps: [Data], sps: [Data], pps: [Data]) {
        self.vps = uniqueNALs(vps)
        self.sps = uniqueNALs(sps)
        self.pps = uniqueNALs(pps)
    }
}

private func uniqueNALs(_ nalUnits: [Data]) -> [Data] {
    var seen = Set<Data>()
    return nalUnits.filter { seen.insert($0).inserted }
}

public enum AnnexBParser {
    /// Excludes start codes, leading/trailing byte-stream zeros, and empty units.
    public static func split(_ data: Data) -> [Data] {
        var units: [Data] = []
        var unitStart: Data.Index?
        var zeroCount = 0

        for index in data.indices {
            let byte = data[index]
            if byte == 0 {
                zeroCount += 1
                continue
            }
            if byte == 1, zeroCount >= 2 {
                let unitEnd = index - zeroCount
                if let unitStart, unitStart < unitEnd {
                    units.append(data[unitStart..<unitEnd])
                }
                unitStart = index + 1
            }
            zeroCount = 0
        }

        let unitEnd = data.endIndex - zeroCount
        if let unitStart, unitStart < unitEnd {
            units.append(data[unitStart..<unitEnd])
        }
        return units
    }

    public static func h264NALType(_ nal: Data) -> UInt8? {
        nal.first.map { $0 & 0x1F }
    }

    public static func h265NALType(_ nal: Data) -> UInt8? {
        nal.first.map { ($0 >> 1) & 0x3F }
    }

    public static func extractH264ParameterSets(from nalUnits: [Data]) -> H264ParameterSets {
        H264ParameterSets(
            sps: nalUnits.filter { h264NALType($0) == 7 },
            pps: nalUnits.filter { h264NALType($0) == 8 }
        )
    }

    public static func extractH265ParameterSets(from nalUnits: [Data]) -> H265ParameterSets {
        H265ParameterSets(
            vps: nalUnits.filter { h265NALType($0) == 32 },
            sps: nalUnits.filter { h265NALType($0) == 33 },
            pps: nalUnits.filter { h265NALType($0) == 34 }
        )
    }

    public static func stripParameterSetNALs(_ nalUnits: [Data], codec: MediaCodec) -> [Data] {
        switch codec {
        case .h264: nalUnits.filter { h264NALType($0) != 7 && h264NALType($0) != 8 }
        case .h265: nalUnits.filter { !(32...34).contains(h265NALType($0) ?? .max) }
        case .aac: nalUnits
        }
    }

    public static func containsKeyframeNAL(_ nalUnits: [Data], codec: MediaCodec) -> Bool {
        switch codec {
        case .h264: nalUnits.contains { h264NALType($0) == 5 }
        case .h265: nalUnits.contains { (19...21).contains(h265NALType($0) ?? .max) }
        case .aac: false
        }
    }

    public static func convertToLengthPrefixed(_ nalUnits: [Data]) throws -> Data {
        guard !nalUnits.isEmpty else { throw VideoDecoderError.emptyAccessUnit }
        var output = Data()
        for nal in nalUnits {
            guard !nal.isEmpty else { throw VideoDecoderError.emptyAccessUnit }
            guard let length = UInt32(exactly: nal.count) else {
                throw FrameError.payloadTooLarge(length: .max, max: WatchWallBinaryProtocol.maxPayloadBytes)
            }
            var bigEndianLength = length.bigEndian
            withUnsafeBytes(of: &bigEndianLength) { output.append(contentsOf: $0) }
            output.append(nal)
        }
        return output
    }
}
