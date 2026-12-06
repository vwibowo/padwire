import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

final class CaptureService: NSObject, SCStreamOutput, SCStreamDelegate {
    typealias StatisticsHandler = (
        _ capturedFramesPerSecond: Int,
        _ encodedFramesPerSecond: Int,
        _ kilobitsPerSecond: Int,
        _ encodeLatency: String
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
    private var duplicateTimer: DispatchSourceTimer?
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastCaptureNanoseconds: UInt64 = 0
    private var duplicatesSinceCapture = 0
    private var audioEnabled = true
    private var encoder: H264Encoder?
    private var capturedSinceReport = 0
    private var encodedSinceReport = 0
    private var bytesSinceReport = 0
    private var encodeLatencies: [Double] = []
    private var lastReport = Date()
    private var lastCaptureTime: CMTime?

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
            encodedFrameHandler: { [weak self, weak broadcaster] data, time, keyFrame, latency in
                broadcaster?.publish(
                    frame: data,
                    presentationTimeMicroseconds: time,
                    isKeyFrame: keyFrame
                )
                self?.updateStatistics(frameBytes: data.count, encodeMilliseconds: latency)
            }
        )
        self.encoder = encoder
        broadcaster.setKeyFrameRequestHandler { [weak encoder] in
            encoder?.requestKeyFrame()
        }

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
        let timer = DispatchSource.makeTimerSource(queue: outputQueue)
        timer.schedule(deadline: .distantFuture)
        timer.setEventHandler { [weak self] in self?.sendDuplicateIfNeeded() }
        duplicateTimer = timer
        timer.resume()
        do {
            try await stream.startCapture()
        } catch {
            outputQueue.sync {
                timer.cancel()
                duplicateTimer = nil
            }
            throw error
        }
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
        outputQueue.sync {
            duplicateTimer?.cancel()
            duplicateTimer = nil
            lastPixelBuffer = nil
            lastCaptureNanoseconds = 0
            duplicatesSinceCapture = 0
        }
        streamConfiguration = nil
        lastCaptureTime = nil
        broadcaster.setKeyFrameRequestHandler(nil)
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

        let now = DispatchTime.now().uptimeNanoseconds
        let presentationTime = sampleBuffer.presentationTimeStamp
        if let previous = lastCaptureTime,
           presentationTime.isValid,
           previous.isValid,
           CMTimeGetSeconds(CMTimeSubtract(presentationTime, previous)) > 0.15 {
            // Sparse desktop updates can otherwise remain inside a decoder
            // until later P frames arrive. An IDR after an idle gap makes a
            // typed character independently decodable.
            encoder?.requestKeyFrame()
        }
        lastCaptureTime = presentationTime
        lastCaptureNanoseconds = now
        duplicatesSinceCapture = 0
        lastPixelBuffer = pixelBuffer

        metricsQueue.async { self.capturedSinceReport += 1 }

        do {
            try encoder?.encode(
                pixelBuffer,
                presentationTimeStamp: CMTime(value: Int64(now), timescale: 1_000_000_000)
            )
            duplicateTimer?.schedule(
                deadline: .now() + .milliseconds(22), leeway: .milliseconds(2)
            )
        } catch {
            lastPixelBuffer = nil
            NSLog("Second Screen H.264 encode error: \(error.localizedDescription)")
        }
    }

    private func sendDuplicateIfNeeded() {
        guard let pixelBuffer = lastPixelBuffer,
              let encoder,
              duplicatesSinceCapture < 1 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now > lastCaptureNanoseconds + 20_000_000 else { return }
        do {
            encoder.requestKeyFrame()
            try encoder.encode(
                pixelBuffer,
                presentationTimeStamp: CMTime(value: Int64(now), timescale: 1_000_000_000)
            )
            duplicatesSinceCapture += 1
        } catch {
            NSLog("PadWire duplicate frame encode error: \(error.localizedDescription)")
            duplicatesSinceCapture = 1
        }
        lastPixelBuffer = nil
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

    private func updateStatistics(frameBytes: Int, encodeMilliseconds: Double?) {
        metricsQueue.async {
            self.encodedSinceReport += 1
            self.bytesSinceReport += frameBytes
            if let encodeMilliseconds { self.encodeLatencies.append(encodeMilliseconds) }
            self.reportStatisticsIfNeeded()
        }
    }

    private func reportStatisticsIfNeeded() {
        let elapsed = Date().timeIntervalSince(lastReport)

        guard elapsed >= 1 else { return }

        let capturedFps = Int((Double(capturedSinceReport) / elapsed).rounded())
        let encodedFps = Int((Double(encodedSinceReport) / elapsed).rounded())
        let kbps = Int((Double(bytesSinceReport * 8) / elapsed / 1_000).rounded())
        let sortedLatencies = encodeLatencies.sorted()
        let encodeLatency: String
        if sortedLatencies.isEmpty {
            encodeLatency = "encode delay measuring"
        } else {
            let median = Int(sortedLatencies[(sortedLatencies.count - 1) / 2].rounded())
            let p95 = Int(sortedLatencies[Int(ceil(Double(sortedLatencies.count) * 0.95)) - 1].rounded())
            encodeLatency = "encode \(median)/\(p95) ms p50/p95"
        }
        capturedSinceReport = 0
        encodedSinceReport = 0
        bytesSinceReport = 0
        encodeLatencies.removeAll(keepingCapacity: true)
        lastReport = Date()

        DispatchQueue.main.async {
            self.statisticsHandler(capturedFps, encodedFps, kbps, encodeLatency)
        }
    }

    enum CaptureError: LocalizedError {
        case displayNotFound

        var errorDescription: String? {
            "The virtual display was created but is not available for capture yet."
        }
    }
}
