import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

final class CaptureService: NSObject, SCStreamOutput, SCStreamDelegate {
    typealias StatisticsHandler = (
        _ capturedFramesPerSecond: Int,
        _ encodedFramesPerSecond: Int,
        _ kilobitsPerSecond: Int
    ) -> Void

    private let broadcaster: FrameBroadcaster
    private let outputQueue = DispatchQueue(
        label: "second-screen.capture",
        qos: .userInteractive
    )
    private let audioQueue = DispatchQueue(label: "padwire.audio.capture", qos: .userInitiated)
    private let statisticsHandler: StatisticsHandler
    private let metricsQueue = DispatchQueue(label: "second-screen.metrics")

    private var stream: SCStream?
    private var streamConfiguration: SCStreamConfiguration?
    private var audioEnabled = true
    private var encoder: H264Encoder?
    private var capturedSinceReport = 0
    private var encodedSinceReport = 0
    private var bytesSinceReport = 0
    private var lastReport = Date()

    init(
        broadcaster: FrameBroadcaster,
        audioEnabled: Bool,
        statisticsHandler: @escaping StatisticsHandler
    ) {
        self.broadcaster = broadcaster
        self.audioEnabled = audioEnabled
        self.statisticsHandler = statisticsHandler
        super.init()
    }

    func start(
        displayID: CGDirectDisplayID,
        width: Int,
        height: Int,
        framesPerSecond: Int,
        averageBitRate: Int
    ) async throws {
        var selectedDisplay: SCDisplay?
        for attempt in 0..<10 {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            selectedDisplay = content.displays.first(where: { $0.displayID == displayID })
            if selectedDisplay != nil {
                break
            }
            if attempt < 9 {
                try await Task.sleep(nanoseconds: 300_000_000)
            }
        }

        guard let display = selectedDisplay else {
            throw CaptureError.displayNotFound
        }

        let encoder = try H264Encoder(
            width: width,
            height: height,
            framesPerSecond: framesPerSecond,
            averageBitRate: averageBitRate,
            configurationHandler: { [weak broadcaster] configuration in
                broadcaster?.publish(configuration: configuration)
            },
            encodedFrameHandler: { [weak self, weak broadcaster] data, time, keyFrame in
                broadcaster?.publish(
                    frame: data,
                    presentationTimeMicroseconds: time,
                    isKeyFrame: keyFrame
                )
                self?.updateStatistics(frameBytes: data.count)
            }
        )
        self.encoder = encoder

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(
            value: 1,
            timescale: CMTimeScale(framesPerSecond)
        )
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.showsCursor = true
        configuration.capturesAudio = audioEnabled
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.shouldBeOpaque = true

        let stream = SCStream(
            filter: filter,
            configuration: configuration,
            delegate: self
        )
        try stream.addStreamOutput(
            self,
            type: .screen,
            sampleHandlerQueue: outputQueue
        )
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await stream.startCapture()
        self.stream = stream
        self.streamConfiguration = configuration
    }

    func setAudioEnabled(_ enabled: Bool) async {
        audioEnabled = enabled
        guard let stream, let configuration = streamConfiguration else { return }
        configuration.capturesAudio = enabled
        do { try await stream.updateConfiguration(configuration) }
        catch { NSLog("PadWire audio capture update: \(error.localizedDescription)") }
    }

    func stop() async {
        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
        }
        streamConfiguration = nil
        encoder?.invalidate()
        encoder = nil
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard sampleBuffer.isValid else { return }
        if outputType == .audio {
            if audioEnabled { publishAudio(sampleBuffer) }
            return
        }
        guard outputType == .screen, let pixelBuffer = sampleBuffer.imageBuffer else { return }

        metricsQueue.async { self.capturedSinceReport += 1 }

        do {
            try encoder?.encode(
                pixelBuffer,
                presentationTimeStamp: sampleBuffer.presentationTimeStamp
            )
        } catch {
            NSLog("Second Screen H.264 encode error: \(error.localizedDescription)")
        }
    }

    private func publishAudio(_ sampleBuffer: CMSampleBuffer) {
        guard let description = sampleBuffer.formatDescription?.audioStreamBasicDescription,
              description.mSampleRate == 48_000,
              description.mChannelsPerFrame == 2,
              let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
        else { return }
        let time = sampleBuffer.presentationTimeStamp
        let timestamp = time.isValid ? UInt64(max(0, CMTimeGetSeconds(time) * 1_000_000)) : 0
        do {
            try sampleBuffer.withAudioBufferList { buffers, _ in
                guard let pcm = AVAudioPCMBuffer(pcmFormat: format,
                                                 bufferListNoCopy: buffers.unsafePointer),
                      let channels = pcm.floatChannelData else { return }
                let frames = Int(pcm.frameLength)
                guard frames > 0, frames <= 8_192 else { return }
                var audio = Data(count: frames * 4)
                audio.withUnsafeMutableBytes { destination in
                    let output = destination.bindMemory(to: Int16.self)
                    for index in 0..<frames {
                        for channel in 0..<2 {
                            let value = max(-1, min(1, channels[channel][index]))
                            output[index * 2 + channel] = Int16(value * 32767).littleEndian
                        }
                    }
                }
                broadcaster.publish(audio: audio, presentationTimeMicroseconds: timestamp)
            }
        } catch {
            NSLog("PadWire audio conversion: \(error.localizedDescription)")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("Second Screen capture stopped: \(error.localizedDescription)")
    }

    private func updateStatistics(frameBytes: Int) {
        metricsQueue.async {
            self.encodedSinceReport += 1
            self.bytesSinceReport += frameBytes
            self.reportStatisticsIfNeeded()
        }
    }

    private func reportStatisticsIfNeeded() {
        let elapsed = Date().timeIntervalSince(lastReport)

        guard elapsed >= 1 else { return }

        let capturedFps = Int((Double(capturedSinceReport) / elapsed).rounded())
        let encodedFps = Int((Double(encodedSinceReport) / elapsed).rounded())
        let kbps = Int((Double(bytesSinceReport * 8) / elapsed / 1_000).rounded())
        capturedSinceReport = 0
        encodedSinceReport = 0
        bytesSinceReport = 0
        lastReport = Date()

        DispatchQueue.main.async {
            self.statisticsHandler(capturedFps, encodedFps, kbps)
        }
    }

    enum CaptureError: LocalizedError {
        case displayNotFound

        var errorDescription: String? {
            "The virtual display was created but is not available for capture yet."
        }
    }
}
