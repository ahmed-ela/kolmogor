import AVFoundation
import Combine
import Foundation
import XCTest
@testable import Computa

final class VoiceDictationTests: XCTestCase {
    private final class MockRecorder: VoiceAudioCapturing, @unchecked Sendable {
        private let lock = NSLock()
        private var _permission: VoiceMicrophonePermission
        private var _requestGrant: Bool
        private var _captured: VoiceCapturedAudio?
        private var _startCount = 0
        private var _cancelCount = 0
        private var _onLevel: (@MainActor (Float) -> Void)?
        private var _onPCMChunk: (@Sendable (Data) -> Void)?
        private var _onMaxDuration: (@MainActor () -> Void)?

        init(
            permission: VoiceMicrophonePermission = .authorized,
            requestGrant: Bool = true,
            captured: VoiceCapturedAudio? = VoiceCapturedAudio(
                wavData: VoiceWAVEncoder.encode(pcm16Data: Data(repeating: 0x10, count: 32_000)),
                durationSeconds: 1.0,
                peakLevel: 0.45
            )
        ) {
            _permission = permission
            _requestGrant = requestGrant
            _captured = captured
        }

        var startCount: Int { lock.withLock { _startCount } }
        var cancelCount: Int { lock.withLock { _cancelCount } }

        @MainActor func authorizationStatus() -> VoiceMicrophonePermission {
            lock.withLock { _permission }
        }

        @MainActor func requestAuthorization() async -> Bool {
            let granted = lock.withLock { _requestGrant }
            if granted { lock.withLock { _permission = .authorized } }
            return granted
        }

        @MainActor func start(
            onLevel: @escaping @MainActor (Float) -> Void,
            onPCMChunk: (@Sendable (Data) -> Void)?,
            onMaxDuration: @escaping @MainActor () -> Void
        ) throws {
            lock.withLock {
                _startCount += 1
                _onLevel = onLevel
                _onPCMChunk = onPCMChunk
                _onMaxDuration = onMaxDuration
            }
        }

        @MainActor func emitLevel(_ level: Float) {
            let handler = lock.withLock { _onLevel }
            handler?(level)
        }

        func emitPCMChunk(_ chunk: Data) {
            let handler = lock.withLock { _onPCMChunk }
            handler?(chunk)
        }

        @MainActor func triggerMaxDuration() {
            let handler = lock.withLock { _onMaxDuration }
            handler?()
        }

        @MainActor func stop() -> VoiceCapturedAudio? {
            lock.withLock {
                _onLevel = nil
                _onPCMChunk = nil
                _onMaxDuration = nil
                return _captured
            }
        }

        @MainActor func cancel() {
            lock.withLock {
                _cancelCount += 1
                _onLevel = nil
                _onPCMChunk = nil
                _onMaxDuration = nil
            }
        }
    }

    private final class MockStreamingSession: VoiceStreamingSession, @unchecked Sendable {
        private let lock = NSLock()
        private let onPartial: @Sendable (String) -> Void
        private let finishHandler: @Sendable ([Data]) async throws -> VoiceTranscriptionResult
        private var _chunks: [Data] = []
        private var _cancelled = false

        init(
            onPartial: @escaping @Sendable (String) -> Void,
            finishHandler: @escaping @Sendable ([Data]) async throws -> VoiceTranscriptionResult
        ) {
            self.onPartial = onPartial
            self.finishHandler = finishHandler
        }

        var chunks: [Data] { lock.withLock { _chunks } }
        var cancelled: Bool { lock.withLock { _cancelled } }

        func sendPCM16(_ data: Data) {
            lock.withLock { _chunks.append(data) }
        }

        func emitPartial(_ text: String) {
            onPartial(text)
        }

        func finish() async throws -> VoiceTranscriptionResult {
            let snapshot = lock.withLock { _chunks }
            return try await finishHandler(snapshot)
        }

        func cancel() {
            lock.withLock { _cancelled = true }
        }
    }

    private final class MockStreamingTransport: VoiceStreamingTransport, @unchecked Sendable {
        private let handler: @Sendable (@escaping @Sendable (String) -> Void) async throws -> any VoiceStreamingSession

        init(
            handler: @escaping @Sendable (@escaping @Sendable (String) -> Void) async throws -> any VoiceStreamingSession
        ) {
            self.handler = handler
        }

        func openSession(
            onPartial: @escaping @Sendable (String) -> Void
        ) async throws -> any VoiceStreamingSession {
            try await handler(onPartial)
        }
    }

    private final class MockTransport: VoiceTranscriptionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let handler: @Sendable (Data) async throws -> VoiceTranscriptionResult
        private var _callCount = 0

        init(handler: @escaping @Sendable (Data) async throws -> VoiceTranscriptionResult) {
            self.handler = handler
        }

        var callCount: Int { lock.withLock { _callCount } }

        func transcribe(wavData: Data) async throws -> VoiceTranscriptionResult {
            lock.withLock { _callCount += 1 }
            return try await handler(wavData)
        }
    }

    func testWAVEncoderProducesCanonical16kMonoHeader() {
        let pcm = Data(repeating: 0x2A, count: 641) // odd trailing byte must be aligned to 640
        let wav = VoiceWAVEncoder.encode(pcm16Data: pcm, sampleRate: 16_000, channels: 1)
        XCTAssertEqual(wav.count, 44 + 640)
        XCTAssertEqual(String(decoding: wav[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: wav[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(String(decoding: wav[36..<40], as: UTF8.self), "data")

        func readUInt16(_ offset: Int) -> UInt16 {
            UInt16(wav[offset]) | (UInt16(wav[offset + 1]) << 8)
        }
        func readUInt32(_ offset: Int) -> UInt32 {
            UInt32(wav[offset])
                | (UInt32(wav[offset + 1]) << 8)
                | (UInt32(wav[offset + 2]) << 16)
                | (UInt32(wav[offset + 3]) << 24)
        }
        XCTAssertEqual(readUInt32(4), 36 + 640)
        XCTAssertEqual(readUInt16(20), 1)      // PCM
        XCTAssertEqual(readUInt16(22), 1)      // Mono
        XCTAssertEqual(readUInt32(24), 16_000) // Sample rate
        XCTAssertEqual(readUInt32(28), 32_000) // Byte rate
        XCTAssertEqual(readUInt16(32), 2)      // Block align
        XCTAssertEqual(readUInt16(34), 16)     // Bits per sample
        XCTAssertEqual(readUInt32(40), 640)    // Data size
    }

    func testVoiceAudioBufferEnforcesDurationCapAndTracksPeak() {
        let buffer = VoiceAudioBuffer(sampleRate: 16_000, maxDurationSeconds: 1.0)
        let halfSecond = Data(repeating: 0x01, count: 16_000) // 0.5s of 16-bit mono
        XCTAssertTrue(buffer.append(pcm16: halfSecond, rmsLevel: 0.3))
        XCTAssertFalse(buffer.append(pcm16: Data(repeating: 0x02, count: 24_000), rmsLevel: 0.8))

        let snap = buffer.snapshot()
        XCTAssertEqual(snap.pcm16.count, 32_000)
        XCTAssertEqual(snap.durationSeconds, 1.0, accuracy: 0.001)
        XCTAssertEqual(snap.peakLevel, 0.8, accuracy: 0.001)

        buffer.reset()
        XCTAssertTrue(buffer.snapshot().pcm16.isEmpty)
    }

    @MainActor
    func testDictationHappyPathUsesHostedServerStreamsLevelsAndAcknowledgesDelivery() async {
        let recorder = MockRecorder()
        let primary = MockTransport { wav in
            XCTAssertGreaterThan(wav.count, 44)
            return VoiceTranscriptionResult(
                text: "Deploy the Parakeet dictation service.",
                source: .server,
                durationMs: 1_000,
                inferenceMs: 92
            )
        }
        let fallback = MockTransport { _ in
            XCTFail("Fallback should not run when hosted server succeeds")
            return VoiceTranscriptionResult(text: "", source: .onDevice, durationMs: 0, inferenceMs: 0)
        }
        let controller = VoiceDictationController(
            recorder: recorder,
            primaryTransport: primary,
            streamingTransport: nil,
            fallbackTransport: fallback
        )

        var observedLevels: [Double] = []
        let cancellable = controller.levels.sink { observedLevels.append($0) }
        defer { cancellable.cancel() }

        controller.toggle(taskID: "task-1")
        await waitUntil { controller.snapshot.phase == .recording }
        XCTAssertEqual(controller.snapshot.taskID, "task-1")
        XCTAssertEqual(recorder.startCount, 1)

        recorder.emitLevel(0.62)
        XCTAssertTrue(observedLevels.contains(where: { abs($0 - 0.62) < 0.01 }))

        controller.toggle(taskID: "task-1")
        await waitUntil { controller.snapshot.phase == .idle && controller.snapshot.delivery != nil }

        let delivery = try? XCTUnwrap(controller.snapshot.delivery)
        XCTAssertEqual(delivery?.taskID, "task-1")
        XCTAssertEqual(delivery?.text, "Deploy the Parakeet dictation service.")
        XCTAssertEqual(delivery?.source, .server)
        XCTAssertEqual(primary.callCount, 1)
        XCTAssertEqual(fallback.callCount, 0)

        if let id = delivery?.id {
            controller.acknowledgeDelivery(id: id)
        }
        XCTAssertNil(controller.snapshot.delivery)
    }

    @MainActor
    func testSignedOutOrUnavailableServerFallsBackToOnDeviceEnglish() async {
        let recorder = MockRecorder()
        let primary = MockTransport { _ in throw VoiceTranscriptionError.signedOut }
        let fallback = MockTransport { _ in
            VoiceTranscriptionResult(
                text: "Offline transcript.",
                source: .onDevice,
                durationMs: 1_000,
                inferenceMs: 110
            )
        }
        let controller = VoiceDictationController(
            recorder: recorder,
            primaryTransport: primary,
            streamingTransport: nil,
            fallbackTransport: fallback
        )

        controller.toggle(taskID: "task-2")
        await waitUntil { controller.snapshot.phase == .recording }
        controller.stopAndTranscribe()
        await waitUntil { controller.snapshot.phase == .idle && controller.snapshot.delivery != nil }

        XCTAssertEqual(controller.snapshot.delivery?.text, "Offline transcript.")
        XCTAssertEqual(controller.snapshot.delivery?.source, .onDevice)
        XCTAssertEqual(primary.callCount, 1)
        XCTAssertEqual(fallback.callCount, 1)
    }

    @MainActor
    func testSignedOutWithoutFallbackPromptsAccountSignIn() async {
        let recorder = MockRecorder()
        let primary = MockTransport { _ in throw VoiceTranscriptionError.signedOut }
        let controller = VoiceDictationController(
            recorder: recorder,
            primaryTransport: primary,
            streamingTransport: nil,
            fallbackTransport: nil
        )

        controller.toggle(taskID: "task-3")
        await waitUntil { controller.snapshot.phase == .recording }
        controller.stopAndTranscribe()
        await waitUntil { controller.snapshot.phase == .idle && controller.snapshot.error != nil }

        XCTAssertTrue(controller.snapshot.needsAccountSignIn)
        XCTAssertNil(controller.snapshot.delivery)
    }

    @MainActor
    func testMicrophoneDeniedSurfacesSettingsRecovery() async {
        let recorder = MockRecorder(permission: .denied)
        let primary = MockTransport { _ in
            VoiceTranscriptionResult(text: "unused", source: .server, durationMs: 0, inferenceMs: 0)
        }
        let controller = VoiceDictationController(
            recorder: recorder,
            primaryTransport: primary,
            streamingTransport: nil,
            fallbackTransport: nil
        )

        controller.toggle(taskID: "task-4")
        await waitUntil { controller.snapshot.error != nil }

        XCTAssertEqual(controller.snapshot.phase, .idle)
        XCTAssertTrue(controller.snapshot.needsMicrophoneSettings)
        XCTAssertEqual(recorder.startCount, 0)
    }

    @MainActor
    func testSilentOrTooShortCaptureSkipsServerRoundTrip() async {
        let silentRecorder = MockRecorder(
            captured: VoiceCapturedAudio(
                wavData: VoiceWAVEncoder.encode(pcm16Data: Data(repeating: 0, count: 32_000)),
                durationSeconds: 1.0,
                peakLevel: 0.001
            )
        )
        let primary = MockTransport { _ in
            XCTFail("Silent capture must not hit server")
            return VoiceTranscriptionResult(text: "", source: .server, durationMs: 0, inferenceMs: 0)
        }
        let controller = VoiceDictationController(
            recorder: silentRecorder,
            primaryTransport: primary,
            streamingTransport: nil,
            fallbackTransport: nil
        )

        controller.toggle(taskID: "task-5")
        await waitUntil { controller.snapshot.phase == .recording }
        controller.stopAndTranscribe()

        XCTAssertEqual(controller.snapshot.phase, .idle)
        XCTAssertEqual(controller.snapshot.error, "No speech detected.")
        XCTAssertEqual(primary.callCount, 0)
    }

    @MainActor
    func testCancelDuringTranscriptionDiscardsLateDelivery() async {
        let recorder = MockRecorder()
        let primary = MockTransport { _ in
            try await Task.sleep(for: .milliseconds(300))
            return VoiceTranscriptionResult(text: "Stale text", source: .server, durationMs: 1_000, inferenceMs: 300)
        }
        let controller = VoiceDictationController(
            recorder: recorder,
            primaryTransport: primary,
            streamingTransport: nil,
            fallbackTransport: nil
        )

        controller.toggle(taskID: "task-6")
        await waitUntil { controller.snapshot.phase == .recording }
        controller.stopAndTranscribe()
        XCTAssertEqual(controller.snapshot.phase, .transcribing)

        controller.cancel()
        XCTAssertEqual(controller.snapshot.phase, .idle)
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertNil(controller.snapshot.delivery)
        XCTAssertEqual(controller.snapshot.phase, .idle)
    }

    @MainActor
    func testLiveTapBlockRunsSafelyOnBackgroundAudioQueueAndTriggersMaxDurationOnMainActor() async throws {
        // Exercises the exact production AVAudioNodeTapBlock returned to a @MainActor caller
        // on a non-main serial queue (matching AVFAudio's RealtimeMessenger.mServiceQueue).
        // Under Swift 6, any @MainActor-isolated tap closure traps immediately with SIGTRAP.
        for channelCount in [AVAudioChannelCount(1), AVAudioChannelCount(2), AVAudioChannelCount(4)] {
            let inputFormat: AVAudioFormat
            if channelCount > 2 {
                let layout = try XCTUnwrap(AVAudioChannelLayout(
                    layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channelCount
                ))
                inputFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: 48_000,
                    interleaved: false,
                    channelLayout: layout
                )
            } else {
                inputFormat = try XCTUnwrap(AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: 48_000,
                    channels: channelCount,
                    interleaved: false
                ))
            }
            let accumulator = VoiceAudioBuffer(sampleRate: 16_000, maxDurationSeconds: 1.0)
            let chunkFramer = LiveVoiceAudioRecorder.PCMChunkFramer(chunkBytes: 5_120)
            final class ChunkLog: @unchecked Sendable {
                private let lock = NSLock()
                private var chunks: [Data] = []
                func append(_ data: Data) { lock.withLock { chunks.append(data) } }
                func all() -> [Data] { lock.withLock { chunks } }
            }
            let chunkLog = ChunkLog()
            var maxDurationCalls = 0
            var deliveredOnMainThread = false

            let tapBlock = try LiveVoiceAudioRecorder.makeTapBlock(
                inputFormat: inputFormat,
                accumulator: accumulator,
                chunkFramer: chunkFramer,
                onPCMChunk: { chunk in
                    chunkLog.append(chunk)
                },
                onMaxDuration: {
                    maxDurationCalls += 1
                    deliveredOnMainThread = Thread.isMainThread
                }
            )

            let frameCount: AVAudioFrameCount = 12_000 // 0.25s per callback at 48 kHz
            let pcmBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount))
            pcmBuffer.frameLength = frameCount
            let floatChannels = try XCTUnwrap(pcmBuffer.floatChannelData)
            for ch in 0..<Int(channelCount) {
                for frame in 0..<Int(frameCount) {
                    let phase = 2.0 * Double.pi * 440.0 * Double(frame) / 48_000.0
                    floatChannels[ch][frame] = Float(sin(phase) * 0.5)
                }
            }
            let audioTime = AVAudioTime(sampleTime: 0, atRate: 48_000)

            let audioQueue = DispatchQueue(label: "test.avfaudio.realtime-messenger.\(channelCount)")
            final class Box: @unchecked Sendable {
                let block: AVAudioNodeTapBlock
                let buffer: AVAudioPCMBuffer
                let time: AVAudioTime
                init(block: @escaping AVAudioNodeTapBlock, buffer: AVAudioPCMBuffer, time: AVAudioTime) {
                    self.block = block
                    self.buffer = buffer
                    self.time = time
                }
            }
            let box = Box(block: tapBlock, buffer: pcmBuffer, time: audioTime)

            await withCheckedContinuation { continuation in
                audioQueue.async {
                    XCTAssertFalse(Thread.isMainThread)
                    // 5 × 0.25s = 1.25s > 1.0s maxDuration cap; must trigger onMaxDuration once.
                    for _ in 0..<5 {
                        box.block(box.buffer, box.time)
                    }
                    continuation.resume()
                }
            }

            await waitUntil { maxDurationCalls == 1 }
            XCTAssertTrue(deliveredOnMainThread)
            XCTAssertEqual(maxDurationCalls, 1)

            let snapshot = accumulator.snapshot()
            XCTAssertEqual(snapshot.pcm16.count, 32_000, "Expected 1.0s cap at 16 kHz mono PCM16 for \(channelCount)ch")
            XCTAssertGreaterThan(snapshot.peakLevel, 0.2, "Expected non-silent signal for \(channelCount)ch")
            let wav = VoiceWAVEncoder.encode(pcm16Data: snapshot.pcm16)
            XCTAssertEqual(wav.count, 44 + 32_000)

            let emittedChunks = chunkLog.all()
            XCTAssertGreaterThanOrEqual(emittedChunks.count, 6, "Expected 160ms PCM chunks for \(channelCount)ch")
            XCTAssertTrue(emittedChunks.allSatisfy { $0.count == 5_120 })
            _ = chunkFramer.drainRemaining()
        }
    }

    @MainActor
    func testLiveStreamingBuffersEarlyChunksStreamsPartialsAndCommitsWithMatchingSessionID() async throws {
        let recorder = MockRecorder()
        let primary = MockTransport { _ in
            XCTFail("Batch transport should not run when streaming finishes cleanly")
            return VoiceTranscriptionResult(text: "", source: .server, durationMs: 0, inferenceMs: 0)
        }

        final class SessionHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var _session: MockStreamingSession?
            func set(_ s: MockStreamingSession) { lock.withLock { _session = s } }
            func get() -> MockStreamingSession? { lock.withLock { _session } }
        }
        let holder = SessionHolder()
        let streaming = MockStreamingTransport { onPartial in
            // Simulate realistic ~60ms WebSocket handshake delay while user already started talking.
            try await Task.sleep(for: .milliseconds(60))
            let session = MockStreamingSession(onPartial: onPartial) { chunks in
                XCTAssertEqual(chunks.count, 2)
                return VoiceTranscriptionResult(
                    text: "Ship real time streaming now.",
                    source: .server,
                    durationMs: 1_120,
                    inferenceMs: 180
                )
            }
            holder.set(session)
            return session
        }

        let controller = VoiceDictationController(
            recorder: recorder,
            primaryTransport: primary,
            streamingTransport: streaming,
            fallbackTransport: nil
        )

        var events: [VoiceDictationLiveEvent] = []
        let sub = controller.liveEvents.sink { events.append($0) }
        defer { sub.cancel() }

        controller.toggle(taskID: "task-stream-1")
        await waitUntil { controller.snapshot.phase == .recording }
        let sessionID = try XCTUnwrap(controller.snapshot.liveSessionID)

        // Emit early chunk BEFORE WebSocket handshake completes — must be buffered and flushed in order!
        recorder.emitPCMChunk(Data(repeating: 0x11, count: 5_120))
        await waitUntil { holder.get() != nil }
        let session = try XCTUnwrap(holder.get())

        recorder.emitPCMChunk(Data(repeating: 0x22, count: 5_120))
        session.emitPartial("Ship real")
        session.emitPartial("Ship real") // duplicate must be suppressed
        session.emitPartial("Ship real time streaming")
        await waitUntil { events.filter { $0.kind == .partial }.count == 2 }

        controller.stopAndTranscribe()
        await waitUntil { controller.snapshot.phase == .idle && controller.snapshot.delivery != nil }

        let delivery = try XCTUnwrap(controller.snapshot.delivery)
        XCTAssertEqual(delivery.sessionID, sessionID)
        XCTAssertEqual(delivery.taskID, "task-stream-1")
        XCTAssertEqual(delivery.text, "Ship real time streaming now.")
        XCTAssertEqual(primary.callCount, 0)
        XCTAssertEqual(events.map(\.kind), [.start, .partial, .partial])
        XCTAssertEqual(events.compactMap(\.text), ["Ship real", "Ship real time streaming"])
    }

    @MainActor
    func testLiveStreamingFailureFallsBackToBatchTransportPreservingSessionID() async throws {
        let recorder = MockRecorder()
        let primary = MockTransport { _ in
            VoiceTranscriptionResult(
                text: "Recovered via batch Parakeet.",
                source: .server,
                durationMs: 1_000,
                inferenceMs: 120
            )
        }
        let streaming = MockStreamingTransport { onPartial in
            MockStreamingSession(onPartial: onPartial) { _ in
                throw VoiceTranscriptionError.unavailable("Socket dropped mid-utterance")
            }
        }
        let controller = VoiceDictationController(
            recorder: recorder,
            primaryTransport: primary,
            streamingTransport: streaming,
            fallbackTransport: nil
        )

        controller.toggle(taskID: "task-stream-fallback")
        await waitUntil { controller.snapshot.phase == .recording }
        let sessionID = try XCTUnwrap(controller.snapshot.liveSessionID)
        try? await Task.sleep(for: .milliseconds(25))

        controller.stopAndTranscribe()
        await waitUntil { controller.snapshot.phase == .idle && controller.snapshot.delivery != nil }

        let delivery = try XCTUnwrap(controller.snapshot.delivery)
        XCTAssertEqual(delivery.sessionID, sessionID)
        XCTAssertEqual(delivery.text, "Recovered via batch Parakeet.")
        XCTAssertEqual(primary.callCount, 1)
    }

    @MainActor
    func testCancelDuringLiveStreamingCancelsSessionAndEmitsCancelEvent() async throws {
        let recorder = MockRecorder()
        let primary = MockTransport { _ in
            VoiceTranscriptionResult(text: "", source: .server, durationMs: 0, inferenceMs: 0)
        }
        final class SessionHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var _session: MockStreamingSession?
            func set(_ s: MockStreamingSession) { lock.withLock { _session = s } }
            func get() -> MockStreamingSession? { lock.withLock { _session } }
        }
        let holder = SessionHolder()
        let streaming = MockStreamingTransport { onPartial in
            let session = MockStreamingSession(onPartial: onPartial) { _ in
                VoiceTranscriptionResult(text: "unused", source: .server, durationMs: 0, inferenceMs: 0)
            }
            holder.set(session)
            return session
        }
        let controller = VoiceDictationController(
            recorder: recorder,
            primaryTransport: primary,
            streamingTransport: streaming,
            fallbackTransport: nil
        )

        var events: [VoiceDictationLiveEvent] = []
        let sub = controller.liveEvents.sink { events.append($0) }
        defer { sub.cancel() }

        controller.toggle(taskID: "task-stream-cancel")
        await waitUntil { controller.snapshot.phase == .recording && holder.get() != nil }
        let sessionID = try XCTUnwrap(controller.snapshot.liveSessionID)
        let session = try XCTUnwrap(holder.get())

        session.emitPartial("Draft words")
        await waitUntil { events.contains(where: { $0.kind == .partial }) }

        controller.cancel()
        XCTAssertTrue(session.cancelled)
        XCTAssertEqual(controller.snapshot.phase, .idle)
        XCTAssertNil(controller.snapshot.liveSessionID)
        XCTAssertEqual(events.last?.kind, .cancel)
        XCTAssertEqual(events.last?.sessionID, sessionID)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Condition timed out")
    }
}
