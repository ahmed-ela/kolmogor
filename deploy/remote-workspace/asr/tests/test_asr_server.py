"""Unit and HTTP tests for kolmogor-asr loopback server."""

from __future__ import annotations

import http.client
import io
import json
import sys
import threading
import unittest
import wave
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import asr_server  # noqa: E402


def make_wav_bytes(
    samples: np.ndarray,
    *,
    sample_rate: int = 16000,
    channels: int = 1,
) -> bytes:
    pcm16 = np.clip(samples * 32767.0, -32768, 32767).astype("<i2")
    if channels == 2:
        pcm16 = np.column_stack([pcm16, pcm16]).reshape(-1)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as writer:
        writer.setnchannels(channels)
        writer.setsampwidth(2)
        writer.setframerate(sample_rate)
        writer.writeframes(pcm16.tobytes())
    return buf.getvalue()


class ASRServerTests(unittest.TestCase):
    def test_parse_wav_pcm16_mono_stereo_and_resample(self) -> None:
        t = np.linspace(0, 0.5, 8000, endpoint=False, dtype=np.float32)
        tone = 0.25 * np.sin(2 * np.pi * 440.0 * t)
        sr, decoded = asr_server.parse_wav_pcm16(make_wav_bytes(tone, sample_rate=16000, channels=1))
        self.assertEqual(sr, 16000)
        self.assertEqual(len(decoded), 8000)

        sr2, decoded2 = asr_server.parse_wav_pcm16(make_wav_bytes(tone, sample_rate=48000, channels=2))
        self.assertEqual(sr2, 16000)
        self.assertAlmostEqual(len(decoded2), round(8000 * 16000 / 48000), delta=2)

    def test_parse_wav_rejects_invalid_and_oversized_duration(self) -> None:
        with self.assertRaises(asr_server.WavFormatError):
            asr_server.parse_wav_pcm16(b"not a wav")
        long_audio = np.zeros(16000 * 5, dtype=np.float32)
        with self.assertRaises(asr_server.WavFormatError):
            asr_server.parse_wav_pcm16(make_wav_bytes(long_audio), max_duration_sec=2.0)

    def test_segment_audio_prefers_quiet_valley(self) -> None:
        sr = 16000
        # 40s loud tone with a quiet gap around 28.0s..28.5s.
        samples = np.full(sr * 40, 0.4, dtype=np.float32)
        samples[int(28.0 * sr) : int(28.5 * sr)] = 0.0
        segments = asr_server.segment_audio(samples, sample_rate=sr, max_segment_sec=30.0)
        self.assertEqual(len(segments), 2)
        first_sec = len(segments[0]) / float(sr)
        self.assertGreaterEqual(first_sec, 27.9)
        self.assertLessEqual(first_sec, 28.6)
        self.assertEqual(sum(len(s) for s in segments), len(samples))

    def test_http_health_transcribe_silence_and_limits(self) -> None:
        seen = []

        def fake_transcribe(sr: int, samples: np.ndarray) -> str:
            seen.append((sr, len(samples)))
            return "Hello from Parakeet."

        server = asr_server.create_server(
            "127.0.0.1",
            0,
            fake_transcribe,
            max_bytes=64 * 1024,
            max_duration_sec=10.0,
        )
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(lambda: (server.shutdown(), server.server_close()))
        port = server.server_address[1]

        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        conn.request("GET", "/health")
        resp = conn.getresponse()
        health = json.loads(resp.read())
        self.assertEqual(resp.status, 200)
        self.assertTrue(health["ready"])
        self.assertEqual(health["language"], "en")

        # Non-silent WAV transcribes via model.
        t = np.linspace(0, 0.25, 4000, endpoint=False, dtype=np.float32)
        tone_wav = make_wav_bytes(0.2 * np.sin(2 * np.pi * 300.0 * t))
        conn.request("POST", "/transcribe", body=tone_wav, headers={"Content-Type": "audio/wav"})
        resp = conn.getresponse()
        body = json.loads(resp.read())
        self.assertEqual(resp.status, 200)
        self.assertEqual(body["text"], "Hello from Parakeet.")
        self.assertEqual(len(seen), 1)

        # Silent WAV short-circuits to empty text without invoking model.
        silent_wav = make_wav_bytes(np.zeros(4000, dtype=np.float32))
        conn.request("POST", "/transcribe", body=silent_wav, headers={"Content-Type": "audio/wav"})
        resp = conn.getresponse()
        body = json.loads(resp.read())
        self.assertEqual(resp.status, 200)
        self.assertEqual(body["text"], "")
        self.assertEqual(len(seen), 1)

        # Unsupported content type -> 415 (server closes connection without reading unread body).
        conn.request("POST", "/transcribe", body=tone_wav, headers={"Content-Type": "text/plain"})
        resp = conn.getresponse()
        resp.read()
        self.assertEqual(resp.status, 415)
        conn.close()

        # Oversized payload -> 413.
        conn2 = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        conn2.request(
            "POST",
            "/transcribe",
            body=b"0" * (65 * 1024),
            headers={"Content-Type": "audio/wav"},
        )
        resp = conn2.getresponse()
        resp.read()
        self.assertEqual(resp.status, 413)
        conn2.close()

    def test_refuses_non_loopback_bind(self) -> None:
        with self.assertRaises(ValueError):
            asr_server.create_server("0.0.0.0", 0, lambda _sr, _s: "")


if __name__ == "__main__":
    unittest.main()
