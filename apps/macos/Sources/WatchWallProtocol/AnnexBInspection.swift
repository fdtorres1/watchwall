import Foundation

public struct AnnexBInspectionResult: Sendable, Equatable {
    public let hasStartCodes: Bool
    /// Parameter-set NALs in stream order, each prefixed with a four-byte start code.
    public let parameterSetPayload: Data?
    public let containsPictureNAL: Bool
    /// `true` when the payload itself carries a complete set of parameter sets for its codec
    /// (SPS + PPS for H.264; VPS + SPS + PPS for H.265).
    public let hasCompleteParameterSets: Bool
    /// Parameter-set NALs grouped by kind, each prefixed with a four-byte start code.
    public let vpsNALs: [Data]
    public let spsNALs: [Data]
    public let ppsNALs: [Data]

    public init(
        hasStartCodes: Bool,
        parameterSetPayload: Data?,
        containsPictureNAL: Bool,
        hasCompleteParameterSets: Bool = false,
        vpsNALs: [Data] = [],
        spsNALs: [Data] = [],
        ppsNALs: [Data] = []
    ) {
        self.hasStartCodes = hasStartCodes
        self.parameterSetPayload = parameterSetPayload
        self.containsPictureNAL = containsPictureNAL
        self.hasCompleteParameterSets = hasCompleteParameterSets
        self.vpsNALs = vpsNALs
        self.spsNALs = spsNALs
        self.ppsNALs = ppsNALs
    }
}

public struct AnnexBParameterSetCache: Sendable, Equatable {
    public private(set) var codec: MediaCodec?
    public private(set) var vpsNALs: [Data] = []
    public private(set) var spsNALs: [Data] = []
    public private(set) var ppsNALs: [Data] = []
    public private(set) var vpsPtsUs: UInt64?
    public private(set) var spsPtsUs: UInt64?
    public private(set) var ppsPtsUs: UInt64?

    public init() {}

    public var isEmpty: Bool { vpsNALs.isEmpty && spsNALs.isEmpty && ppsNALs.isEmpty }

    public mutating func clear() {
        self = Self()
    }

    public mutating func merge(_ inspection: AnnexBInspectionResult, codec: MediaCodec, ptsUs: UInt64) {
        guard codec.isVideo, inspection.hasStartCodes else { return }
        if let previousCodec = self.codec, previousCodec != codec { clear() }
        self.codec = codec

        // Repeated in-band sets keep the timestamp of the last change to that kind.
        if !inspection.vpsNALs.isEmpty, inspection.vpsNALs != vpsNALs {
            vpsNALs = inspection.vpsNALs
            vpsPtsUs = ptsUs
        }
        if !inspection.spsNALs.isEmpty, inspection.spsNALs != spsNALs {
            spsNALs = inspection.spsNALs
            spsPtsUs = ptsUs
        }
        if !inspection.ppsNALs.isEmpty, inspection.ppsNALs != ppsNALs {
            ppsNALs = inspection.ppsNALs
            ppsPtsUs = ptsUs
        }
    }

    public func makeRecoveryFrame(
        streamId: UInt32,
        codec targetCodec: MediaCodec,
        omitting inspection: AnnexBInspectionResult? = nil
    ) -> MediaFrame? {
        guard targetCodec.isVideo, codec == nil || codec == targetCodec else { return nil }

        var payload = Data()
        var latestPtsUs: UInt64 = 0

        func append(_ nals: [Data], ptsUs: UInt64?) {
            guard let ptsUs else { return }
            for nal in nals { payload.append(nal) }
            latestPtsUs = max(latestPtsUs, ptsUs)
        }

        if targetCodec == .h265, inspection?.vpsNALs.isEmpty ?? true {
            append(vpsNALs, ptsUs: vpsPtsUs)
        }
        if inspection?.spsNALs.isEmpty ?? true {
            append(spsNALs, ptsUs: spsPtsUs)
        }
        if inspection?.ppsNALs.isEmpty ?? true {
            append(ppsNALs, ptsUs: ppsPtsUs)
        }

        guard !payload.isEmpty else { return nil }
        return try? MediaFrame(
            streamId: streamId, codec: targetCodec, flags: .paramSet, ptsUs: latestPtsUs, payload: payload
        )
    }
}

public enum AnnexBInspection {
    private enum ParameterSetKind: UInt8 {
        case vps = 32
        case sps = 33
        case pps = 34
    }

    private static let startCode: [UInt8] = [0, 0, 0, 1]

    public static func inspect(_ payload: Data, codec: MediaCodec) -> AnnexBInspectionResult {
        guard codec.isVideo else {
            return AnnexBInspectionResult(
                hasStartCodes: false,
                parameterSetPayload: nil,
                containsPictureNAL: false,
                hasCompleteParameterSets: false
            )
        }

        return payload.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var unitStart: Int?
            var zeroCount = 0
            var parameterSets = Data()
            var containsPictureNAL = false
            var vpsNALs: [Data] = []
            var spsNALs: [Data] = []
            var ppsNALs: [Data] = []

            func inspectUnit(endingAt unitEnd: Int) {
                guard let unitStart, unitStart < unitEnd else { return }
                let header = bytes[unitStart]
                let kind: ParameterSetKind?
                switch codec {
                case .h264:
                    let type = header & 0x1F
                    kind = switch type {
                    case 7: .sps
                    case 8: .pps
                    default: nil
                    }
                    containsPictureNAL = containsPictureNAL || (1...5).contains(type)
                case .h265:
                    let type = (header >> 1) & 0x3F
                    kind = ParameterSetKind(rawValue: type)
                    containsPictureNAL = containsPictureNAL || (0...31).contains(type)
                case .aac:
                    return
                }
                guard let kind else { return }
                var nal = Data(startCode)
                nal.append(contentsOf: bytes[unitStart..<unitEnd])
                parameterSets.append(nal)
                switch kind {
                case .vps: vpsNALs.append(nal)
                case .sps: spsNALs.append(nal)
                case .pps: ppsNALs.append(nal)
                }
            }

            for index in bytes.indices {
                let byte = bytes[index]
                if byte == 0 {
                    zeroCount += 1
                    continue
                }
                if byte == 1, zeroCount >= 2 {
                    // As in AnnexBParser.split, exclude the entire run of zeros before a start code.
                    inspectUnit(endingAt: index - zeroCount)
                    unitStart = index + 1
                    zeroCount = 0
                    continue
                }
                if unitStart == nil {
                    // Non-zero bytes before the first Annex-B start code mean this is opaque/non-Annex-B data.
                    return AnnexBInspectionResult(
                        hasStartCodes: false,
                        parameterSetPayload: nil,
                        containsPictureNAL: false,
                        hasCompleteParameterSets: false
                    )
                }
                zeroCount = 0
            }

            inspectUnit(endingAt: bytes.count - zeroCount)
            let completeSets = switch codec {
            case .h264: !spsNALs.isEmpty && !ppsNALs.isEmpty
            case .h265: !vpsNALs.isEmpty && !spsNALs.isEmpty && !ppsNALs.isEmpty
            case .aac: false
            }
            return AnnexBInspectionResult(
                hasStartCodes: unitStart != nil,
                parameterSetPayload: parameterSets.isEmpty ? nil : parameterSets,
                containsPictureNAL: containsPictureNAL,
                hasCompleteParameterSets: completeSets,
                vpsNALs: vpsNALs,
                spsNALs: spsNALs,
                ppsNALs: ppsNALs
            )
        }
    }
}
