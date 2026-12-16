import AVFoundation
import ScreenCaptureKit

/// Records system audio (ScreenCaptureKit) to the LEFT channel and the default
/// microphone (AVAudioEngine) to the RIGHT channel of a stereo AAC .m4a file.
///
/// The microphone is the master clock: every mic buffer produces exactly that many
/// output frames, and the left channel is filled from a small FIFO of system audio
/// (primed with a short jitter buffer, zero-padded if system audio stops).
final class AudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    static let sampleRate: Double = 48_000

    /// Called on the capture queue with normalized (0...1) levels: (system, mic).
    var onLevels: ((Float, Float) -> Void)?
    /// Called when capture stops unexpectedly (e.g. permission revoked, display gone).
    var onError: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "cvstudio.recorder.audio")
    private let screenQueue = DispatchQueue(label: "cvstudio.recorder.screen-discard")
    private let engine = AVAudioEngine()
    private var stream: SCStream?
    private var configObserver: NSObjectProtocol?

    // Accessed only on `queue`.
    private var file: AVAudioFile?
    private var systemFIFO: [Float] = []
    private var systemPrimed = false
    private var systemResampler: MonoResampler?
    private var micResampler: MonoResampler?
    private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    private let primeFrames = Int(sampleRate * 0.15)
    private let maxFIFOFrames = Int(sampleRate * 0.5)

    // MARK: - Start / stop

    func start(writingTo url: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw RecorderError.noDisplay }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        queue.sync {
            self.file = file
            systemFIFO.removeAll()
            systemPrimed = false
            systemResampler = nil
            micResampler = nil
        }

        do {
            try startMicrophone()

            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = Int(Self.sampleRate)
            config.channelCount = 2
            // We only want audio; keep the mandatory video stream as cheap as possible.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: screenQueue)
            try await stream.startCapture()
            self.stream = stream
        } catch {
            _ = await stop()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Stops capture and finalizes the file. Returns the file URL if anything was recorded.
    func stop() async -> URL? {
        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
        }
        stopMicrophone()
        return queue.sync {
            let url = file?.url
            let hadAudio = (file?.length ?? 0) > 0
            file = nil  // releasing the AVAudioFile finalizes the container
            systemFIFO.removeAll()
            return hadAudio ? url : nil
        }
    }

    // MARK: - Microphone

    private func startMicrophone() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noMicrophone }

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            // Process synchronously: the tap buffer isn't guaranteed to outlive this call.
            self?.queue.sync { self?.handleMic(buffer) }
        }
        engine.prepare()
        try engine.start()

        if configObserver == nil {
            // Input device changed (AirPods connected, etc.): the engine stops itself; rewire it.
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                guard let self, self.stream != nil else { return }
                self.queue.sync { self.micResampler = nil }
                do { try self.startMicrophone() } catch { self.onError?(error) }
            }
        }
    }

    private func stopMicrophone() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    // MARK: - Sample handling (on `queue`)

    private func handleMic(_ buffer: AVAudioPCMBuffer) {
        guard let file else { return }
        if micResampler?.inputFormat != buffer.format { micResampler = MonoResampler(input: buffer.format) }
        guard let mic = micResampler?.convert(buffer), !mic.isEmpty else { return }

        let n = mic.count
        var left = [Float](repeating: 0, count: n)
        let available = min(n, systemFIFO.count)
        if available > 0 {
            left.replaceSubrange(0..<available, with: systemFIFO[0..<available])
            systemFIFO.removeFirst(available)
        }
        if available < n { systemPrimed = false }  // underrun: re-prime when system audio returns

        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(n)),
              let channels = out.floatChannelData else { return }
        out.frameLength = AVAudioFrameCount(n)
        left.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: n) }
        mic.withUnsafeBufferPointer { channels[1].update(from: $0.baseAddress!, count: n) }
        do {
            try file.write(from: out)
        } catch {
            onError?(error)
        }
        onLevels?(Self.level(left), Self.level(mic))
    }

    private func handleSystem(_ sampleBuffer: CMSampleBuffer) {
        guard file != nil, let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }
        if systemResampler?.inputFormat != pcm.format { systemResampler = MonoResampler(input: pcm.format) }
        guard let mono = systemResampler?.convert(pcm), !mono.isEmpty else { return }

        if !systemPrimed {
            systemFIFO.append(contentsOf: repeatElement(0, count: primeFrames))
            systemPrimed = true
        }
        systemFIFO.append(contentsOf: mono)
        if systemFIFO.count > maxFIFOFrames {
            systemFIFO.removeFirst(systemFIFO.count - maxFIFOFrames)
        }
    }

    // MARK: - SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        handleSystem(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }

    // MARK: - Helpers

    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              var asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }

    /// RMS mapped from -60 dBFS...0 dBFS to 0...1.
    private static func level(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let meanSquare = samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)
        let db = 10 * log10(max(meanSquare, 1e-12))
        return min(1, max(0, (db + 60) / 60))
    }
}

/// Converts any PCM buffer to mono Float32 at 48 kHz.
private final class MonoResampler {
    let inputFormat: AVAudioFormat
    private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: AudioCapture.sampleRate, channels: 1)!
    private let converter: AVAudioConverter

    init?(input: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: input, to: outputFormat) else { return nil }
        converter.downmix = true
        self.inputFormat = input
        self.converter = converter
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let data = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }
}
