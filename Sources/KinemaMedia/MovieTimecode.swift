@preconcurrency import AVFoundation
import KinemaCore

/// One big-endian frame counter covers the duration of the associated video track.
struct MovieTimecode {
    private let receiver: AVAssetWriterInput.SampleBufferReceiver
    private let format: CMTimeCodeFormatDescription
    private let number: Int64

    init(_ writer: AVAssetWriter, video: AVAssetWriterInput, rate: FrameRate, start: MediaTime) throws {
        var format: CMTimeCodeFormatDescription?
        let duration = CMTime(value: Int64(rate.denominator), timescale: Int32(clamping: rate.numerator))
        let flags = rate == .fps29_97 || rate == .fps59_94 ? kCMTimeCodeFlag_DropFrame : 0
        guard CMTimeCodeFormatDescriptionCreate(allocator: nil, timeCodeFormatType: kCMTimeCodeFormatType_TimeCode64,
              frameDuration: duration, frameQuanta: UInt32(clamping: Int(rate.fps.rounded())), flags: flags,
              extensions: nil, formatDescriptionOut: &format) == noErr, let format else { throw KinemaError("The timecode format is invalid.") }
        self.format = format
        number = Int64(rate.frameIndex(at: start))
        let input = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: format)
        input.mediaDataLocation = .sparselyInterleavedWithMainMediaData
        guard writer.canAdd(input) else { throw KinemaError("The movie cannot contain a timecode track.") }
        receiver = writer.inputReceiver(for: input)
        video.addTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.timecode.rawValue)
    }

    func finish(duration: CMTime) async throws {
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        var value = number.bigEndian, size = 8
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
              customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block) == noErr, let block,
              CMBlockBufferReplaceDataBytes(with: &value, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) == noErr,
              CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
              sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
              sampleBufferOut: &sample) == noErr, let sample else { throw KinemaError("The timecode track could not be written.") }
        try await receiver.append(CMReadySampleBuffer(unsafeBuffer: sample))
        receiver.finish()
    }
}
