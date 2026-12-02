import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// 取り込みを作り直したあとの時刻を、重ね合わせの原点に合わせる。
/// 同じ時計が数秒以内で続いているときは隙間を残し、時計が飛んだときは直前の末尾に繋ぐ。
struct CaptureTimeline {
    static let continuousSlack = 5.0

    private var shift: Double = 0
    private var lastEnd: Double?
    private var pendingRebase = false

    mutating func reset() {
        shift = 0
        lastEnd = nil
        pendingRebase = false
    }

    mutating func beginStream() {
        pendingRebase = lastEnd != nil
    }

    mutating func place(start: CMTime, duration: CMTime) -> (CMTime, CMTime) {
        guard let raw = Self.seconds(start) else { return (start, duration) }
        if pendingRebase, let lastEnd {
            let delta = raw + shift - lastEnd
            if delta < 0 || delta > Self.continuousSlack {
                shift = lastEnd - raw
            }
            pendingRebase = false
        }
        let span = Self.seconds(duration) ?? 0
        let placed = raw + shift
        let end = placed + max(span, 0)
        if let lastEnd {
            self.lastEnd = max(lastEnd, end)
        } else {
            self.lastEnd = end
        }
        if shift == 0 {
            return (start, duration)
        }
        return (CMTime(seconds: placed, preferredTimescale: 1_000_000), duration)
    }

    private static func seconds(_ time: CMTime) -> Double? {
        guard time.isValid, !time.isIndefinite, !time.isNegativeInfinity, !time.isPositiveInfinity else { return nil }
        let seconds = time.seconds
        guard seconds.isFinite else { return nil }
        return seconds
    }
}

final class SystemCapture: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    var onBuffer: ((Speaker, AVAudioPCMBuffer?, CMTime, CMTime) -> Void)?
    var onStopped: ((String) -> Void)?

    private let audioQueue = DispatchQueue(label: "local-transcription.system")
    private let microphoneQueue = DispatchQueue(label: "local-transcription.microphone")
    private var stream: SCStream?
    private var systemConverter: FormatConverter?
    private var microphoneConverter: FormatConverter?
    private var loggedMicrophoneFormat = false
    private let flagLock = NSLock()
    private var decimateMicrophone = false
    private var accepting = false
    private var intentionalStop = false
    private var startGeneration = 0
    private var timeline = CaptureTimeline()

    func preferDecimation() {
        flagLock.lock()
        decimateMicrophone = true
        flagLock.unlock()
        microphoneConverter?.preferDecimation()
    }

    private func claimStart() -> (generation: Int, decimate: Bool) {
        flagLock.lock()
        startGeneration += 1
        let generation = startGeneration
        let decimate = decimateMicrophone
        flagLock.unlock()
        return (generation, decimate)
    }

    private func adopt(
        _ stream: SCStream,
        generation: Int,
        system: FormatConverter,
        microphone: FormatConverter
    ) -> Bool {
        flagLock.lock()
        let allowed = startGeneration == generation
        if allowed {
            systemConverter = system
            microphoneConverter = microphone
            self.stream = stream
            accepting = true
            intentionalStop = false
            loggedMicrophoneFormat = false
            timeline.beginStream()
        }
        flagLock.unlock()
        return allowed
    }

    private func abandon(_ stream: SCStream) {
        flagLock.lock()
        if self.stream === stream {
            self.stream = nil
            accepting = false
        }
        flagLock.unlock()
    }

    private func stillOwns(_ stream: SCStream, generation: Int) -> Bool {
        flagLock.lock()
        let still = startGeneration == generation && self.stream === stream
        flagLock.unlock()
        return still
    }

    private func beginStop() -> SCStream? {
        flagLock.lock()
        startGeneration += 1
        accepting = false
        intentionalStop = true
        decimateMicrophone = false
        timeline.reset()
        let stopped = stream
        stream = nil
        flagLock.unlock()
        return stopped
    }

    func start(captureRate: Int, channels: Int, output: AVAudioFormat) async throws {
        let claim = claimStart()
        let generation = claim.generation
        let decimate = claim.decimate

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw EngineError.noDisplay
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.captureMicrophone = true
        configuration.sampleRate = captureRate
        configuration.channelCount = channels
        configuration.excludesCurrentProcessAudio = true
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false
        configuration.queueDepth = 3

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: microphoneQueue)
        let systemConverter = FormatConverter(output: output)
        let microphoneConverter = FormatConverter(output: output)
        if decimate {
            microphoneConverter.preferDecimation()
        }

        guard adopt(stream, generation: generation, system: systemConverter, microphone: microphoneConverter) else {
            throw EngineError.captureFailed("停止しました")
        }

        do {
            try await stream.startCapture()
        } catch {
            abandon(stream)
            throw EngineError.captureFailed(error.localizedDescription)
        }

        if !stillOwns(stream, generation: generation) {
            try? await stream.stopCapture()
            throw EngineError.captureFailed("停止しました")
        }
    }

    func stop() async {
        if let stopped = beginStop() {
            try? await stopped.stopCapture()
        }
        audioQueue.sync {}
        microphoneQueue.sync {}
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        flagLock.lock()
        let open = accepting
        flagLock.unlock()
        guard open, let input = AudioBuffers.pcmBuffer(from: sampleBuffer) else { return }
        let rawStart = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let rawDuration = Self.duration(of: sampleBuffer, input: input)
        flagLock.lock()
        guard accepting else {
            flagLock.unlock()
            return
        }
        let placed = timeline.place(start: rawStart, duration: rawDuration)
        let decimate = decimateMicrophone
        let logMicrophone = type == .microphone && !loggedMicrophoneFormat
        if logMicrophone {
            loggedMicrophoneFormat = true
        }
        flagLock.unlock()
        switch type {
        case .audio:
            let output = systemConverter?.convert(input)
            onBuffer?(.system, output, placed.0, placed.1)
        case .microphone:
            if logMicrophone {
                fputs("マイクの形式: \(input.format)\n", stderr)
            }
            if decimate {
                microphoneConverter?.preferDecimation()
            }
            let output = microphoneConverter?.convert(input)
            onBuffer?(.microphone, output, placed.0, placed.1)
        default:
            break
        }
    }

    private static func duration(of sampleBuffer: CMSampleBuffer, input: AVAudioPCMBuffer) -> CMTime {
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        if duration.isValid, !duration.isIndefinite, !duration.isNegativeInfinity, !duration.isPositiveInfinity, duration.seconds > 0 {
            return duration
        }
        let rate = input.format.sampleRate
        let seconds = rate > 0 ? Double(input.frameLength) / rate : 0
        return CMTime(seconds: seconds, preferredTimescale: 1_000_000)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        flagLock.lock()
        let intentional = intentionalStop
        let current = self.stream
        if !intentional, current === stream {
            self.stream = nil
            accepting = false
        }
        flagLock.unlock()
        guard !intentional, current === stream else { return }
        onStopped?("音の取り込みが止まりました。\(error.localizedDescription)")
    }
}
