import CoreMedia
import Foundation

public enum SampleBufferBuilder {
    public static func makeSampleBuffer(
        from accessUnit: Data,
        formatDescription: CMVideoFormatDescription,
        ptsUs: UInt64,
        isKeyframe: Bool,
        displayImmediately: Bool
    ) throws -> CMSampleBuffer {
        guard !accessUnit.isEmpty else { throw VideoDecoderError.emptyAccessUnit }

        var block: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: accessUnit.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: accessUnit.count,
            flags: 0,
            blockBufferOut: &block
        )
        guard blockStatus == noErr, let block else {
            throw VideoDecoderError.blockBufferCreationFailed(blockStatus)
        }

        let copyStatus = try accessUnit.withUnsafeBytes { bytes in
            guard let source = bytes.baseAddress else { throw VideoDecoderError.emptyAccessUnit }
            return CMBlockBufferReplaceDataBytes(
                with: source, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count
            )
        }
        guard copyStatus == noErr else { throw VideoDecoderError.blockBufferCreationFailed(copyStatus) }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(clamping: ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = accessUnit.count
        var sample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        guard sampleStatus == noErr, let sample else {
            throw VideoDecoderError.sampleBufferCreationFailed(sampleStatus)
        }

        if !isKeyframe || displayImmediately {
            guard let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
                  CFArrayGetCount(array) > 0, let entry = CFArrayGetValueAtIndex(array, 0) else {
                throw VideoDecoderError.sampleBufferCreationFailed(kCMSampleBufferError_AllocationFailed)
            }
            let attachments = Unmanaged<CFMutableDictionary>.fromOpaque(entry).takeUnretainedValue()
            let trueValue = Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            if !isKeyframe {
                let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
                CFDictionarySetValue(attachments, key, trueValue)
            }
            if displayImmediately {
                let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()
                CFDictionarySetValue(attachments, key, trueValue)
            }
        }
        return sample
    }
}
