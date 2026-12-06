"""Unit tests for Scripts/verify-swift-safety.py and Scripts/verify-lifecycle-models.py."""
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest

spec = importlib.util.spec_from_file_location(
    "verify_swift_safety", Path(__file__).with_name("verify-swift-safety.py")
)
verifier = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = verifier
spec.loader.exec_module(verifier)

model_spec = importlib.util.spec_from_file_location(
    "verify_lifecycle_models", Path(__file__).with_name("verify-lifecycle-models.py")
)
models = importlib.util.module_from_spec(model_spec)
sys.modules[model_spec.name] = models
model_spec.loader.exec_module(models)


class StaticHazardAuditTests(unittest.TestCase):
    def audit_snippet(self, source: str) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Sample.swift").write_text(source, encoding="utf-8")
            return verifier.run_static_audit(root)

    def test_catches_deinit_lazy_var_and_urlsession_self_delegate(self):
        src = """
final class BadTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    deinit {
        session.invalidateAndCancel()
    }
}
"""
        violations = self.audit_snippet(src)
        joined = "\n".join(violations)
        self.assertIn("deinit accesses `lazy var session`", joined)
        self.assertIn("URLSession retains `delegate: self` strongly", joined)
        self.assertIn("has unsynchronized stored property", joined)

    def test_catches_deinit_task_capturing_self(self):
        src = """
final class BadActorHolder {
    deinit {
        Task { await self.cleanup() }
    }
}
"""
        violations = self.audit_snippet(src)
        self.assertTrue(any("deinit spawns a Task referencing `self`" in v for v in violations))

    def test_catches_non_sendable_auth_session_callback(self):
        src = """
@MainActor final class BadAuth {
    func signIn(_ url: URL) {
        let s = ASWebAuthenticationSession(url: url, callbackURLScheme: "app") { [weak self] cb, _ in
            _ = self; _ = cb
        }
        _ = s
    }
}
"""
        violations = self.audit_snippet(src)
        self.assertTrue(any("ASWebAuthenticationSession completion handler must be `@Sendable`" in v for v in violations))

    def test_allows_sendable_auth_session_callback(self):
        src = """
@MainActor final class GoodAuth {
    func signIn(_ url: URL) {
        let s = ASWebAuthenticationSession(url: url, callbackURLScheme: "app") { @Sendable [weak self] cb, _ in
            Task { @MainActor in _ = self; _ = cb }
        }
        _ = s
    }
}
"""
        self.assertEqual(self.audit_snippet(src), [])

    def test_catches_non_sendable_audio_and_speech_background_callbacks(self):
        src = """
@MainActor final class BadVoice {
    func start(_ inputNode: AVAudioInputNode) {
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputNode.outputFormat(forBus: 0)) { buf, _ in
            _ = buf
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: { buf, _ in
            _ = buf
        })
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            _ = granted
        }
        SFSpeechRecognizer.requestAuthorization { status in
            _ = status
        }
    }
}
"""
        violations = self.audit_snippet(src)
        joined = "\n".join(violations)
        self.assertEqual(len(violations), 4, joined)
        self.assertIn("AVAudioNode.installTap block must be `@Sendable`", joined)
        self.assertIn("AVCaptureDevice.requestAccess completion handler must be `@Sendable`", joined)
        self.assertIn("SFSpeechRecognizer.requestAuthorization handler must be `@Sendable`", joined)

    def test_allows_safe_audio_and_speech_callbacks(self):
        src = """
@MainActor final class GoodVoice {
    func start(_ inputNode: AVAudioInputNode, _ tapBlock: @escaping AVAudioNodeTapBlock) async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputNode.outputFormat(forBus: 0), block: tapBlock)
        SFSpeechRecognizer.requestAuthorization { @Sendable status in
            _ = status
        }
    }
}
"""
        self.assertEqual(self.audit_snippet(src), [])

    def test_catches_banned_runtime_hazards(self):
        src = """
nonisolated(unsafe) var globalState = 0
func hazardous(_ obj: AnyObject) {
    DispatchQueue.main.sync { }
    let _ = { [unowned obj] in _ = obj }
    let _ = withUnsafeContinuation { cont in cont.resume() }
    fatalError("boom")
}
"""
        violations = self.audit_snippet(src)
        joined = "\n".join(violations)
        self.assertIn("nonisolated(unsafe)", joined)
        self.assertIn("DispatchQueue.main.sync", joined)
        self.assertIn("`unowned` reference", joined)
        self.assertIn("withCheckedContinuation", joined)
        self.assertIn("fatalError(", joined)

    def test_allows_safe_synchronized_transport_and_string_mentions(self):
        src = """
final class SafeTransport: @unchecked Sendable {
    private final class Delegate: NSObject, URLSessionTaskDelegate, Sendable {}
    private let lock = NSLock()
    private var _session: URLSession?
    var computedValue: Int { 42 }
    var description: String { "never calls fatalError( or DispatchQueue.main.sync" }
    // unowned let ignoredInComment = true

    func activeSession() -> URLSession {
        lock.withLock {
            if let existing = _session { return existing }
            let created = URLSession(configuration: .ephemeral, delegate: Delegate(), delegateQueue: nil)
            _session = created
            return created
        }
    }

    deinit {
        lock.withLock { _session }?.invalidateAndCancel()
    }
}
"""
        self.assertEqual(self.audit_snippet(src), [])


class CoroutineIRStoreAnalysisTests(unittest.TestCase):
    def test_detects_slp_vectorized_vs_dse_dropped_out_store(self):
        broken_ir = [
            "define internal swifttailcc void @\"$sTestCoroTQ1_\"(ptr swiftasync %0) {",
            "entry:",
            "  %out.addr = getelementptr inbounds nuw i8, ptr %0, i64 24",
            "  %out = load ptr, ptr %out.addr, align 8",
            "  store ptr %a, ptr %out, align 8",
            "  %out.field2 = getelementptr inbounds nuw i8, ptr %out, i64 8",
            "  store ptr %b, ptr %out.field2, align 8",
            "  %resume = load ptr, ptr %0, align 8",
            "  musttail call swifttailcc void %resume(ptr swiftasync %0)",
            "  ret void",
            "}",
        ]
        fixed_ir = [
            "define internal swifttailcc void @\"$sTestCoroTQ1_\"(ptr swiftasync %0) {",
            "entry:",
            "  %out.addr = getelementptr inbounds nuw i8, ptr %0, i64 24",
            "  %out = load ptr, ptr %out.addr, align 8",
            "  store <2 x ptr> %vec, ptr %out, align 8",
            "  %out.field2 = getelementptr inbounds nuw i8, ptr %out, i64 8",
            "  store ptr %b, ptr %out.field2, align 8",
            "  %resume = load ptr, ptr %0, align 8",
            "  musttail call swifttailcc void %resume(ptr swiftasync %0)",
            "  ret void",
            "}",
        ]
        broken_bytes, _ = verifier._analyze_external_return_stores(broken_ir)
        fixed_bytes, _ = verifier._analyze_external_return_stores(fixed_ir)
        self.assertEqual(broken_bytes, 16)
        self.assertEqual(fixed_bytes, 24)
        self.assertLess(broken_bytes, fixed_bytes)


class FormalLifecycleModelTests(unittest.TestCase):
    def test_fixed_models_pass_exhaustively(self):
        for res in models.run_all_models():
            self.assertIsNone(res.violation, f"{res.name} failed: {res.violation}")
            self.assertGreater(res.states_explored, 0)

    def test_mutants_produce_counterexamples(self):
        # 1. LLVM DSE dropping @out.interruptedTurns when issues != []
        r1 = models.check_runtime_shutdown_model(inject_dse_bug=True)
        self.assertIn("ValidReportRepresentation", r1.violation or "")
        self.assertGreater(len(r1.counterexample), 1)

        # 2. Missing shutdownTask coalescing
        r2 = models.check_runtime_shutdown_model(inject_no_coalesce_bug=True)
        self.assertIn("SingleFinishExecution", r2.violation or "")

        # 3. deinit accessing lazy var session (resurrection + UAF)
        r3 = models.check_transport_lifecycle_model(inject_lazy_deinit_bug=True)
        self.assertIn("NoDeinitResurrection", r3.violation or "")

        # 4. URLSession(delegate: self) permanent retain cycle (liveness failure)
        r4 = models.check_transport_lifecycle_model(inject_self_delegate_bug=True)
        self.assertIn("Liveness/termination violation", r4.violation or "")

        # 5. Unsynchronized concurrent session creation race
        r5 = models.check_transport_lifecycle_model(inject_unsync_race_bug=True)
        self.assertIn("SingleSessionInitialization", r5.violation or "")

        # 6. Missing replied guard in applicationShouldTerminate
        r6 = models.check_app_termination_model(inject_missing_guard_bug=True)
        self.assertIn("ReplyOnce", r6.violation or "")


if __name__ == "__main__":
    unittest.main()
