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
        onPCMChunk: (@Sendable (Data) -> Void)?,
        onMaxDuration: @escaping @MainActor () -> Void
    ) throws
    @MainActor func stop() -> VoiceCapturedAudio?
    @MainActor func cancel()
}

extension VoiceAudioCapturing {
    @MainActor func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onMaxDuration: @escaping @MainActor () -> Void
    ) throws {
        try start(onLevel: onLevel, onPCMChunk: nil, onMaxDuration: onMaxDuration)
    }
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
    private var chunkFramer: PCMChunkFramer?
    private var pcmChunkCallback: (@Sendable (Data) -> Void)?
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
        await Self.requestMicrophoneAccess()
    }

    nonisolated static func requestMicrophoneAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    func start(
        onLevel: @escaping @MainActor (Float) -> Void,
        onPCMChunk: (@Sendable (Data) -> Void)?,
        onMaxDuration: @escaping @MainActor () -> Void
    ) throws {
        cancel()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw Failure.invalidInputFormat
        }

        let audioBuffer = VoiceAudioBuffer(
            sampleRate: VoiceWAVEncoder.targetSampleRate,
            maxDurationSeconds: maxDurationSeconds
        )
        let framer = onPCMChunk != nil ? PCMChunkFramer() : nil
        let tapBlock = try Self.makeTapBlock(
            inputFormat: inputFormat,
            accumulator: audioBuffer,
            chunkFramer: framer,
            onPCMChunk: onPCMChunk,
            onMaxDuration: onMaxDuration
        )
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat, block: tapBlock)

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
        self.chunkFramer = framer
        self.pcmChunkCallback = onPCMChunk
        self.isRecording = true

        let timer = Timer(timeInterval: 0.05, repeats: true) { @Sendable [weak audioBuffer] _ in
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
        if let tail = chunkFramer?.drainRemaining(), !tail.isEmpty {
            pcmChunkCallback?(tail)
        }
        chunkFramer = nil
        pcmChunkCallback = nil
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
        chunkFramer?.reset()
        chunkFramer = nil
        pcmChunkCallback = nil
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

    private final class TapAudioConverter: @unchecked Sendable {
        private let lock = NSLock()
        private let converter: AVAudioConverter
        private let targetFormat: AVAudioFormat
        private let downmixToMonoFloatFormat: AVAudioFormat?

        init?(inputFormat: AVAudioFormat, targetFormat: AVAudioFormat) {
            // CoreAudio's default channel matrix for >2-channel discrete layouts (USB audio
            // interfaces, aggregate devices) outputs silence when converting straight to mono.
            // Mix >2-channel float streams down to a standard mono float buffer before resampling.
            if inputFormat.channelCount > 2,
               inputFormat.commonFormat == .pcmFormatFloat32,
               let monoFloat = AVAudioFormat(
                   commonFormat: .pcmFormatFloat32,
                   sampleRate: inputFormat.sampleRate,
                   channels: 1,
                   interleaved: false
               ),
               let monoConverter = AVAudioConverter(from: monoFloat, to: targetFormat) {
                self.converter = monoConverter
                self.targetFormat = targetFormat
                self.downmixToMonoFloatFormat = monoFloat
                return
            }
            if let direct = AVAudioConverter(from: inputFormat, to: targetFormat) {
                self.converter = direct
                self.targetFormat = targetFormat
                self.downmixToMonoFloatFormat = nil
                return
            }
            guard inputFormat.commonFormat == .pcmFormatFloat32,
                  inputFormat.channelCount > 1,
                  let monoFloat = AVAudioFormat(
                      commonFormat: .pcmFormatFloat32,
                      sampleRate: inputFormat.sampleRate,
                      channels: 1,
                      interleaved: false
                  ),
                  let monoConverter = AVAudioConverter(from: monoFloat, to: targetFormat) else {
                return nil
            }
            self.converter = monoConverter
            self.targetFormat = targetFormat
            self.downmixToMonoFloatFormat = monoFloat
        }

        func convertToPCM16(_ inputBuffer: AVAudioPCMBuffer) -> (data: Data, perceptualLevel: Float)? {
            lock.withLock {
                guard inputBuffer.format.sampleRate > 0, inputBuffer.frameLength > 0 else {
                    return nil
                }
                let sourceBuffer: AVAudioPCMBuffer
                if let monoFormat = downmixToMonoFloatFormat {
                    guard let channelData = inputBuffer.floatChannelData,
                          let monoBuffer = AVAudioPCMBuffer(
                              pcmFormat: monoFormat,
                              frameCapacity: inputBuffer.frameLength
                          ),
                          let monoDst = monoBuffer.floatChannelData?[0] else {
                        return nil
                    }
                    let count = Int(inputBuffer.frameLength)
                    let channels = Int(inputBuffer.format.channelCount)
                    let scale = 1.0 / Float(max(1, channels))
                    if inputBuffer.format.isInterleaved {
                        let src = channelData[0]
                        for frame in 0..<count {
                            var sum: Float = 0
                            let base = frame * channels
                            for ch in 0..<channels {
                                sum += src[base + ch]
                            }
                            monoDst[frame] = sum * scale
                        }
                    } else {
                        for frame in 0..<count {
                            var sum: Float = 0
                            for ch in 0..<channels {
                                sum += channelData[ch][frame]
                            }
                            monoDst[frame] = sum * scale
                        }
                    }
                    monoBuffer.frameLength = inputBuffer.frameLength
                    sourceBuffer = monoBuffer
                } else {
                    sourceBuffer = inputBuffer
                }

                let ratio = targetFormat.sampleRate / sourceBuffer.format.sampleRate
                let outFrames = AVAudioFrameCount(max(1, Int(ceil(Double(sourceBuffer.frameLength) * ratio)) + 16))
                guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
                    return nil
                }

                let oneShot = OneShotAudioInput(sourceBuffer)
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
                    return nil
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
                return (pcmData, perceptualLevel)
            }
        }
    }

    /// Thread-safe PCM16 packetizer that emits fixed-size chunks (~160 ms = 5,120 bytes at 16 kHz)
    /// for low-jitter WebSocket streaming and drains any final partial chunk on stop.
    final class PCMChunkFramer: @unchecked Sendable {
        static let defaultChunkBytes = 5_120 // 160 ms of 16 kHz mono Int16 PCM

        private let lock = NSLock()
        private let chunkBytes: Int
        private var pending = Data()

        init(chunkBytes: Int = defaultChunkBytes) {
            self.chunkBytes = max(320, chunkBytes - (chunkBytes % 2))
        }

        func append(_ pcm16: Data) -> [Data] {
            guard !pcm16.isEmpty else { return [] }
            return lock.withLock {
                pending.append(pcm16)
                var ready: [Data] = []
                while pending.count >= chunkBytes {
                    ready.append(Data(pending.prefix(chunkBytes)))
                    pending.removeFirst(chunkBytes)
                }
                return ready
            }
        }

        func drainRemaining() -> Data? {
            lock.withLock {
                let even = pending.count - (pending.count % 2)
                guard even > 0 else {
                    pending.removeAll(keepingCapacity: false)
                    return nil
                }
                let tail = Data(pending.prefix(even))
                pending.removeAll(keepingCapacity: false)
                return tail
            }
        }

        func reset() {
            lock.withLock {
                pending.removeAll(keepingCapacity: false)
            }
        }
    }

    /// Builds the AVAudioEngine tap closure completely outside `@MainActor` isolation.
    /// AVFAudio invokes `AVAudioNodeTapBlock` on `RealtimeMessenger.mServiceQueue`; any
    /// closure formed inside `@MainActor` for this non-`@Sendable` ObjC block traps with SIGTRAP.
    nonisolated static func makeTapBlock(
        inputFormat: AVAudioFormat,
        accumulator: VoiceAudioBuffer,
        chunkFramer: PCMChunkFramer? = nil,
        onPCMChunk: (@Sendable (Data) -> Void)? = nil,
        onMaxDuration: @escaping @MainActor () -> Void
    ) throws -> AVAudioNodeTapBlock {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw Failure.invalidInputFormat
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(VoiceWAVEncoder.targetSampleRate),
            channels: AVAudioChannelCount(VoiceWAVEncoder.targetChannels),
            interleaved: true
        ), let converter = TapAudioConverter(inputFormat: inputFormat, targetFormat: targetFormat) else {
            throw Failure.converterUnavailable
        }

        let maxReached = MaxDurationSignal()
        let sendableTap: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { pcmBuffer, _ in
            guard let converted = converter.convertToPCM16(pcmBuffer) else { return }
            let withinCap = accumulator.append(
                pcm16: converted.data,
                rmsLevel: converted.perceptualLevel
            )
            if let onPCMChunk {
                if let chunkFramer {
                    for chunk in chunkFramer.append(converted.data) {
                        onPCMChunk(chunk)
                    }
                } else if !converted.data.isEmpty {
                    onPCMChunk(converted.data)
                }
            }
            if !withinCap, maxReached.claim() {
                Task { @MainActor in
                    onMaxDuration()
                }
            }
        }
        return sendableTap
    }
}
