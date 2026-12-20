import AVFoundation
import CoreImage

/// Writes one video file. Either feed it composed CIImages (`append(image:)`)
/// or camera sample buffers as they are (`append(video:)`), plus shared audio.
final class Recorder {
    let url: URL
    let size: CGSize
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private(set) var started = false
    private var lastVideo = CMTime.negativeInfinity
    private var lastAudio = CMTime.negativeInfinity
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init(url: URL, size: CGSize, fps: Int, audio: Bool) throws {
        self.url = url
        self.size = size
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let w = Int(size.width), h = Int(size.height)
        let bitrate = max(2_000_000, w * h * 4)   // about 8 Mbps at 1080p
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ])
        videoInput.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])
        guard writer.canAdd(videoInput) else { throw RecorderError.setup }
        writer.add(videoInput)

        if audio {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 44_100,
                AVEncoderBitRateKey: 128_000
            ])
            a.expectsMediaDataInRealTime = true
            if writer.canAdd(a) { writer.add(a); audioInput = a } else { audioInput = nil }
        } else {
            audioInput = nil
        }
    }

    private func startIfNeeded(_ time: CMTime) -> Bool {
        if started { return true }
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: time)
        started = true
        return true
    }

    func append(image: CIImage, at time: CMTime, context: CIContext) {
        guard time > lastVideo, startIfNeeded(time), videoInput.isReadyForMoreMediaData,
              let pool = adaptor.pixelBufferPool else { return }
        lastVideo = time
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        context.render(image, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
        adaptor.append(buffer, withPresentationTime: time)
    }

    func append(video sample: CMSampleBuffer) {
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        guard time > lastVideo, startIfNeeded(time), videoInput.isReadyForMoreMediaData else { return }
        lastVideo = time
        videoInput.append(sample)
    }

    func append(audio sample: CMSampleBuffer) {
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        guard started, time > lastAudio, let audioInput, audioInput.isReadyForMoreMediaData else { return }
        lastAudio = time
        audioInput.append(sample)
    }

    /// Finishes the file. Returns nil if nothing was written.
    func finish(completion: @escaping (URL?) -> Void) {
        guard started else {
            writer.cancelWriting()
            completion(nil)
            return
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting { [writer = self.writer, url = self.url] in
            completion(writer.status == .completed ? url : nil)
        }
    }

    enum RecorderError: Error { case setup }
}

extension CMSampleBuffer {
    /// A copy with every timestamp moved earlier by `offset` (used to close pause gaps).
    func shifted(by offset: CMTime) -> CMSampleBuffer? {
        if offset == .zero { return self }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(self, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(self, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in 0..<count {
            timing[i].presentationTimeStamp = timing[i].presentationTimeStamp - offset
            if timing[i].decodeTimeStamp.isValid {
                timing[i].decodeTimeStamp = timing[i].decodeTimeStamp - offset
            }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: self,
                                              sampleTimingEntryCount: count, sampleTimingArray: &timing,
                                              sampleBufferOut: &out)
        return out
    }
}
