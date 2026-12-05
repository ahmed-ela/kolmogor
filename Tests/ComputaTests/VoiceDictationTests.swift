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
            onMaxDuration: @escaping @MainActor () -> Void
        ) throws {
            lock.withLock {
                _startCount += 1
                _onLevel = onLevel
                _onMaxDuration = onMaxDuration
            }
        }

        @MainActor func emitLevel(_ level: Float) {
            let handler = lock.withLock { _onLevel }
            handler?(level)
        }

        @MainActor func triggerMaxDuration() {
            let handler = lock.withLock { _onMaxDuration }
            handler?()
        }

        @MainActor func stop() -> VoiceCapturedAudio? {
            lock.withLock {
                _onLevel = nil
                _onMaxDuration = nil
                return _captured
            }
        }

        @MainActor func cancel() {
            lock.withLock {
                _cancelCount += 1
                _onLevel = nil
                _onMaxDuration = nil
            }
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
