import AVFoundation
import Combine
import Foundation
import Observation
import OSLog
import Speech

struct VoiceDictationSnapshot: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Equatable, Sendable {
        case idle
        case recording
        case transcribing
    }

    enum EngineSource: String, Codable, Equatable, Sendable {
        case server
        case onDevice
    }

    struct Delivery: Codable, Equatable, Sendable {
        let id: UUID
        let taskID: String
        let text: String
        let source: EngineSource
        let durationMs: Int
        let inferenceMs: Int
    }

    var phase: Phase = .idle
    var taskID: String? = nil
    var startedAt: Double? = nil
    var error: String? = nil
    var needsMicrophoneSettings: Bool = false
    var needsAccountSignIn: Bool = false
    var delivery: Delivery? = nil
}

struct VoiceTranscriptionResult: Equatable, Sendable {
    let text: String
    let source: VoiceDictationSnapshot.EngineSource
    let durationMs: Int
    let inferenceMs: Int
}

enum VoiceTranscriptionError: Error, LocalizedError, Equatable {
    case signedOut
    case unavailable(String)
    case rejected(String)
    case speechPermissionDenied

    var errorDescription: String? {
        switch self {
        case .signedOut:
            return "Sign in to your Kolmogor account in Settings to use hosted Parakeet dictation."
        case .unavailable(let detail):
            return detail
        case .rejected(let detail):
            return detail
        case .speechPermissionDenied:
            return "Speech Recognition permission is denied. Enable it in System Settings or sign in to your Kolmogor account for server dictation."
        }
    }
}

protocol VoiceTranscriptionTransport: Sendable {
    func transcribe(wavData: Data) async throws -> VoiceTranscriptionResult
}

/// Calls the authenticated T5810 Parakeet TDT 0.6B v2 dictation endpoint behind accounts.kolmogor.com.
final class HostedVoiceTranscriptionTransport: VoiceTranscriptionTransport, @unchecked Sendable {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private struct WireResponse: Decodable {
        let text: String?
        let durationMs: Int?
        let inferenceMs: Int?
        let error: String?
    }

    private let origin: URL
    private let cookieProvider: @Sendable () async -> String?
    private let sessionLock = NSLock()
    private var _session: URLSession?

    init(
        origin: URL = WorkspaceAccountWindow.defaultOrigin,
        cookieProvider: @escaping @Sendable () async -> String? = {
            await WorkspaceAccountWindow.sessionCookieHeader()
        }
    ) {
        self.origin = origin
        self.cookieProvider = cookieProvider
    }

    deinit {
        sessionLock.withLock { _session }?.invalidateAndCancel()
    }

    private func activeSession() -> URLSession {
        sessionLock.withLock {
            if let _session { return _session }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 60
            let created = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
            _session = created
            return created
        }
    }

    private func originHeader() -> String {
        var components = URLComponents()
        components.scheme = origin.scheme
        components.host = origin.host
        components.port = origin.port
        return components.string ?? origin.absoluteString
    }

    func transcribe(wavData: Data) async throws -> VoiceTranscriptionResult {
        guard let cookie = await cookieProvider(), !cookie.isEmpty else {
            throw VoiceTranscriptionError.signedOut
        }

        var request = URLRequest(url: origin.appending(path: "api/dictation/transcribe"))
        request.httpMethod = "POST"
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(originHeader(), forHTTPHeaderField: "Origin")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.httpBody = wavData

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await activeSession().data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VoiceTranscriptionError.unavailable("Couldn’t reach the dictation server.")
        }

        guard let http = response as? HTTPURLResponse else {
            throw VoiceTranscriptionError.unavailable("Unexpected response from the dictation server.")
        }

        let wire = try? JSONDecoder().decode(WireResponse.self, from: data)
        switch http.statusCode {
        case 200:
            return VoiceTranscriptionResult(
                text: (wire?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                source: .server,
                durationMs: wire?.durationMs ?? 0,
                inferenceMs: wire?.inferenceMs ?? 0
            )
        case 401, 403:
            throw VoiceTranscriptionError.signedOut
        case 400, 413, 415, 429:
            throw VoiceTranscriptionError.rejected(
                wire?.error ?? "Audio recording could not be transcribed."
            )
        default:
            throw VoiceTranscriptionError.unavailable(
                wire?.error ?? "Voice dictation server is currently unavailable."
            )
        }
    }
}

/// Offline/signed-out on-device English speech fallback using Apple SpeechAnalyzer (macOS 26+) or SFSpeechRecognizer.
struct OnDeviceEnglishSpeechTranscriber: VoiceTranscriptionTransport {
    func transcribe(wavData: Data) async throws -> VoiceTranscriptionResult {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kolmogor-dictation-\(UUID().uuidString).wav")
        try wavData.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let started = ContinuousClock.now
        let text: String
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            text = try await transcribeWithSpeechAnalyzer(fileURL: tempURL)
        } else {
            text = try await transcribeWithLegacyRecognizer(fileURL: tempURL)
        }
        let elapsed = ContinuousClock.now - started
        let inferenceMs = Int(
            elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        )
        let durationMs = max(0, Int(Double(max(0, wavData.count - 44)) / 32.0))
        return VoiceTranscriptionResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            source: .onDevice,
            durationMs: durationMs,
            inferenceMs: max(0, inferenceMs)
        )
    }

    @available(macOS 26.0, *)
    private func transcribeWithSpeechAnalyzer(fileURL: URL) async throws -> String {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US")) else {
            return try await transcribeWithLegacyRecognizer(fileURL: fileURL)
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        let audioFile = try AVAudioFile(forReading: fileURL)
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let collectTask = Task<String, Error> {
            var chunks: [String] = []
            for try await result in transcriber.results {
                let segment = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !segment.isEmpty {
                    chunks.append(segment)
                }
            }
            return chunks.joined(separator: " ")
        }

        do {
            _ = try await analyzer.analyzeSequence(from: audioFile)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            return try await collectTask.value
        } catch {
            collectTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private func transcribeWithLegacyRecognizer(fileURL: URL) async throws -> String {
        let authStatus = await requestSpeechAuthorizationIfNeeded()
        guard authStatus == .authorized else {
            throw VoiceTranscriptionError.speechPermissionDenied
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            throw VoiceTranscriptionError.unavailable("On-device English speech recognition is not available on this Mac.")
        }

        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true

        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.withLock {
                    if done { return false }
                    done = true
                    return true
                }
            }
        }

        let once = OnceFlag()
        return try await withCheckedThrowingContinuation { continuation in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    if once.claim() {
                        continuation.resume(throwing: VoiceTranscriptionError.unavailable(error.localizedDescription))
                    }
                    return
                }
                if let result, result.isFinal {
                    if once.claim() {
                        continuation.resume(returning: result.bestTranscription.formattedString)
                    }
                }
            }
            _ = task
        }
    }

    private func requestSpeechAuthorizationIfNeeded() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status)
            }
        }
    }
}

@MainActor
@Observable
final class VoiceDictationController {
    private static let log = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "VoiceDictation")
    private static let minimumDurationSeconds: Double = 0.2
    private static let minimumPeakLevel: Float = 0.008

    private(set) var snapshot = VoiceDictationSnapshot()
    @ObservationIgnored let levels = PassthroughSubject<Double, Never>()
    @ObservationIgnored private let recorder: any VoiceAudioCapturing
    @ObservationIgnored private let primaryTransport: any VoiceTranscriptionTransport
    @ObservationIgnored private let fallbackTransport: (any VoiceTranscriptionTransport)?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeGeneration = UUID()

    init(
        recorder: any VoiceAudioCapturing = LiveVoiceAudioRecorder(),
        primaryTransport: any VoiceTranscriptionTransport = HostedVoiceTranscriptionTransport(),
        fallbackTransport: (any VoiceTranscriptionTransport)? = OnDeviceEnglishSpeechTranscriber()
    ) {
        self.recorder = recorder
        self.primaryTransport = primaryTransport
        self.fallbackTransport = fallbackTransport
    }

    func toggle(taskID: String) {
        switch snapshot.phase {
        case .idle:
            start(taskID: taskID)
        case .recording:
            stopAndTranscribe()
        case .transcribing:
            break
        }
    }

    func start(taskID: String) {
        guard snapshot.phase == .idle else { return }
        let generation = UUID()
        activeGeneration = generation
        snapshot.error = nil
        snapshot.needsMicrophoneSettings = false
        snapshot.needsAccountSignIn = false

        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            let permission = self.recorder.authorizationStatus()
            switch permission {
            case .denied:
                self.snapshot.error = "Microphone access is denied. Enable Kolmogor in System Settings → Privacy & Security → Microphone."
                self.snapshot.needsMicrophoneSettings = true
                return
            case .notDetermined:
                let granted = await self.recorder.requestAuthorization()
                guard self.activeGeneration == generation else { return }
                if !granted {
                    self.snapshot.error = "Microphone access was not granted. Enable Kolmogor in Microphone settings to dictate."
                    self.snapshot.needsMicrophoneSettings = true
                    return
                }
            case .authorized:
                break
            }

            do {
                try self.recorder.start(
                    onLevel: { [weak self] level in
                        guard let self, self.activeGeneration == generation, self.snapshot.phase == .recording else { return }
                        self.levels.send(Double(level))
                    },
                    onMaxDuration: { [weak self] in
                        guard let self, self.activeGeneration == generation, self.snapshot.phase == .recording else { return }
                        self.stopAndTranscribe()
                    }
                )
                self.snapshot.phase = .recording
                self.snapshot.taskID = taskID
                self.snapshot.startedAt = Date().timeIntervalSince1970
                self.levels.send(0)
            } catch {
                self.snapshot.phase = .idle
                self.snapshot.taskID = nil
                self.snapshot.startedAt = nil
                self.snapshot.error = error.localizedDescription
            }
        }
    }

    func stopAndTranscribe() {
        guard snapshot.phase == .recording, let targetTaskID = snapshot.taskID else { return }
        let generation = UUID()
        activeGeneration = generation
        activeTask?.cancel()

        guard let captured = recorder.stop() else {
            resetToIdle()
            return
        }

        if captured.durationSeconds < Self.minimumDurationSeconds || captured.peakLevel < Self.minimumPeakLevel {
            resetToIdle(error: "No speech detected.")
            return
        }

        snapshot.phase = .transcribing
        snapshot.error = nil
        snapshot.needsMicrophoneSettings = false
        snapshot.needsAccountSignIn = false
        levels.send(0)

        let primary = primaryTransport
        let fallback = fallbackTransport
        activeTask = Task { @MainActor [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            do {
                let result = try await Self.transcribeWithFallback(
                    wavData: captured.wavData,
                    primary: primary,
                    fallback: fallback
                )
                guard !Task.isCancelled, self.activeGeneration == generation else { return }
                if result.text.isEmpty {
                    self.resetToIdle(error: "No speech detected.")
                    return
                }
                Self.log.notice(
                    "dictation completed source=\(result.source.rawValue, privacy: .public) duration_ms=\(result.durationMs) inference_ms=\(result.inferenceMs) chars=\(result.text.count)"
                )
                self.snapshot.phase = .idle
                self.snapshot.taskID = nil
                self.snapshot.startedAt = nil
                self.snapshot.error = nil
                self.snapshot.needsMicrophoneSettings = false
                self.snapshot.needsAccountSignIn = false
                self.snapshot.delivery = VoiceDictationSnapshot.Delivery(
                    id: UUID(),
                    taskID: targetTaskID,
                    text: result.text,
                    source: result.source,
                    durationMs: result.durationMs,
                    inferenceMs: result.inferenceMs
                )
            } catch is CancellationError {
                return
            } catch let error as VoiceTranscriptionError {
                guard self.activeGeneration == generation else { return }
                self.resetToIdle(
                    error: error.localizedDescription,
                    needsAccountSignIn: error == .signedOut
                )
            } catch {
                guard self.activeGeneration == generation else { return }
                self.resetToIdle(error: error.localizedDescription)
            }
        }
    }

    func cancel() {
        activeGeneration = UUID()
        activeTask?.cancel()
        activeTask = nil
        recorder.cancel()
        resetToIdle()
    }

    func acknowledgeDelivery(id: UUID) {
        if snapshot.delivery?.id == id {
            snapshot.delivery = nil
        }
    }

    func clearError() {
        snapshot.error = nil
        snapshot.needsMicrophoneSettings = false
        snapshot.needsAccountSignIn = false
    }

    private func resetToIdle(error: String? = nil, needsAccountSignIn: Bool = false) {
        snapshot.phase = .idle
        snapshot.taskID = nil
        snapshot.startedAt = nil
        snapshot.error = error
        snapshot.needsMicrophoneSettings = false
        snapshot.needsAccountSignIn = needsAccountSignIn
        levels.send(0)
    }

    private nonisolated static func transcribeWithFallback(
        wavData: Data,
        primary: any VoiceTranscriptionTransport,
        fallback: (any VoiceTranscriptionTransport)?
    ) async throws -> VoiceTranscriptionResult {
        do {
            return try await primary.transcribe(wavData: wavData)
        } catch is CancellationError {
            throw CancellationError()
        } catch let primaryError as VoiceTranscriptionError {
            guard let fallback else { throw primaryError }
            switch primaryError {
            case .signedOut, .unavailable:
                do {
                    return try await fallback.transcribe(wavData: wavData)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Surface the original actionable server error if offline fallback also fails.
                    throw primaryError
                }
            case .rejected, .speechPermissionDenied:
                throw primaryError
            }
        }
    }
}
