import AVFoundation
import Foundation

enum VoiceMicrophonePermission: Equatable, Sendable {
    case authorized
    case notDetermined
    case denied
}

struct VoiceCapturedAudio: Equatable, Sendable {
    let wavData: Data
    let durationSeconds: Double
    let peakLevel: Float
}

protocol VoiceAudioCapturing: Sendable {
    @MainActor func authorizationStatus() -> VoiceMicrophonePermission
    @MainActor func requestAuthorization() async -> Bool
    @MainActor func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onMaxDuration: @escaping @MainActor () -> Void
    ) throws
    @MainActor func stop() -> VoiceCapturedAudio?
    @MainActor func cancel()
}

/// Captures 16 kHz mono 16-bit PCM audio using AVAudioEngine with smoothed live level reporting.
@MainActor
final class LiveVoiceAudioRecorder: VoiceAudioCapturing {
    enum Failure: LocalizedError {
        case invalidInputFormat
        case converterUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidInputFormat:
                return "No active microphone input was found."
            case .converterUnavailable:
                return "Unable to configure microphone audio conversion."
            }
        }
    }

    private let maxDurationSeconds: Double
    private var engine: AVAudioEngine?
    private var buffer: VoiceAudioBuffer?
    private var levelTimer: Timer?
    private var isRecording = false

    init(maxDurationSeconds: Double = 300) {
        self.maxDurationSeconds = maxDurationSeconds
    }

    func authorizationStatus() -> VoiceMicrophonePermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .denied
        }
    }

    func requestAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onMaxDuration: @escaping @MainActor () -> Void
    ) throws {
        cancel()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw Failure.invalidInputFormat
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(VoiceWAVEncoder.targetSampleRate),
            channels: AVAudioChannelCount(VoiceWAVEncoder.targetChannels),
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw Failure.converterUnavailable
        }

        let audioBuffer = VoiceAudioBuffer(
            sampleRate: VoiceWAVEncoder.targetSampleRate,
            maxDurationSeconds: maxDurationSeconds
        )
        let maxReached = MaxDurationSignal()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { pcmBuffer, _ in
            Self.processTapBuffer(
                pcmBuffer,
                converter: converter,
                targetFormat: targetFormat,
                accumulator: audioBuffer,
                maxReached: maxReached,
                onMaxDuration: onMaxDuration
            )
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            throw error
        }

        self.engine = engine
        self.buffer = audioBuffer
        self.isRecording = true

        let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak audioBuffer] _ in
            guard let audioBuffer else { return }
            let level = audioBuffer.snapshot().latestLevel
            Task { @MainActor in
                onLevel(level)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.levelTimer = timer
    }

    func stop() -> VoiceCapturedAudio? {
        guard isRecording else { return nil }
        teardownEngine()
        guard let snapshot = buffer?.snapshot() else { return nil }
        buffer = nil
        let wav = VoiceWAVEncoder.encode(
            pcm16Data: snapshot.pcm16,
            sampleRate: VoiceWAVEncoder.targetSampleRate,
            channels: VoiceWAVEncoder.targetChannels
        )
        return VoiceCapturedAudio(
            wavData: wav,
            durationSeconds: snapshot.durationSeconds,
            peakLevel: snapshot.peakLevel
        )
    }

    func cancel() {
        teardownEngine()
        buffer?.reset()
        buffer = nil
    }

    private func teardownEngine() {
        isRecording = false
        levelTimer?.invalidate()
        levelTimer = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        engine = nil
    }

    private final class MaxDurationSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false

        func claim() -> Bool {
            lock.withLock {
                if fired { return false }
                fired = true
                return true
            }
        }
    }

    private final class OneShotAudioInput: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: AVAudioPCMBuffer?

        init(_ buffer: AVAudioPCMBuffer) {
            pending = buffer
        }

        func take() -> AVAudioPCMBuffer? {
            lock.withLock {
                defer { pending = nil }
                return pending
            }
        }
    }

    private nonisolated static func processTapBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat,
        accumulator: VoiceAudioBuffer,
        maxReached: MaxDurationSignal,
        onMaxDuration: @escaping @MainActor () -> Void
    ) {
        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let outFrames = AVAudioFrameCount(max(1, Int(ceil(Double(inputBuffer.frameLength) * ratio)) + 16))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
            return
        }

        let oneShot = OneShotAudioInput(inputBuffer)
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            guard let next = oneShot.take() else {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return next
        }
        guard conversionError == nil, status != .error, outputBuffer.frameLength > 0,
              let channelData = outputBuffer.int16ChannelData else {
            return
        }

        let frameCount = Int(outputBuffer.frameLength)
        let samples = channelData[0]
        var sumSquares: Double = 0
        for index in 0..<frameCount {
            let normalized = Double(samples[index]) / 32768.0
            sumSquares += normalized * normalized
        }
        let rms = sqrt(sumSquares / Double(frameCount))
        let decibels = rms > 1e-6 ? 20.0 * log10(rms) : -80.0
        let perceptualLevel = Float(min(1.0, max(0.0, (decibels + 50.0) / 42.0)))

        let pcmData = Data(bytes: samples, count: frameCount * MemoryLayout<Int16>.size)
        let withinCap = accumulator.append(pcm16: pcmData, rmsLevel: perceptualLevel)
        if !withinCap, maxReached.claim() {
            Task { @MainActor in
                onMaxDuration()
            }
        }
    }
}
