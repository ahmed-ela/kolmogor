#!/usr/bin/env python3
"""Loopback English speech-to-text service backed by NVIDIA Parakeet TDT 0.6B v2 (INT8 ONNX)."""

from __future__ import annotations

import io
import ipaddress
import json
import os
import signal
import sys
import threading
import time
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable

import numpy as np

MODEL_ID = "parakeet-tdt-0.6b-v2-int8"
TARGET_SAMPLE_RATE = 16000
DEFAULT_MAX_BYTES = 10 * 1024 * 1024  # 10 MiB (~5.4 min of 16 kHz mono 16-bit PCM)
DEFAULT_MAX_DURATION_SEC = 300.0
DEFAULT_SEGMENT_SEC = 30.0
DEFAULT_MAX_INFLIGHT = 8


class WavFormatError(ValueError):
    """Raised when uploaded audio is not a supported PCM WAV payload."""


def parse_wav_pcm16(
    payload: bytes,
    max_duration_sec: float = DEFAULT_MAX_DURATION_SEC,
) -> tuple[int, np.ndarray]:
    """Validate and decode a 16-bit PCM WAV payload into 16 kHz mono float32 samples."""
    if not payload:
        raise WavFormatError("Audio payload is empty.")
    try:
        with wave.open(io.BytesIO(payload), "rb") as reader:
            channels = reader.getnchannels()
            sample_width = reader.getsampwidth()
            sample_rate = reader.getframerate()
            frame_count = reader.getnframes()
            comp_type = reader.getcomptype()
            raw_frames = reader.readframes(frame_count)
    except (wave.Error, EOFError) as exc:
        raise WavFormatError("Audio payload must be a valid PCM WAV file.") from exc

    if comp_type != "NONE" or sample_width != 2:
        raise WavFormatError("Only uncompressed 16-bit PCM WAV audio is supported.")
    if channels not in (1, 2):
        raise WavFormatError("Only mono or stereo WAV audio is supported.")
    if sample_rate < 8000 or sample_rate > 96000:
        raise WavFormatError("Audio sample rate must be between 8 kHz and 96 kHz.")

    bytes_per_frame = channels * sample_width
    actual_frames = len(raw_frames) // bytes_per_frame
    if actual_frames == 0:
        raise WavFormatError("Audio recording contains no samples.")
    duration_sec = actual_frames / float(sample_rate)
    if duration_sec > max_duration_sec:
        raise WavFormatError(
            f"Audio exceeds the {int(max_duration_sec)}-second dictation limit."
        )

    trimmed = raw_frames[: actual_frames * bytes_per_frame]
    pcm = np.frombuffer(trimmed, dtype="<i2").astype(np.float32) / 32768.0
    if channels == 2:
        pcm = pcm.reshape(-1, 2).mean(axis=1)

    if sample_rate != TARGET_SAMPLE_RATE:
        target_length = max(1, int(round(len(pcm) * TARGET_SAMPLE_RATE / float(sample_rate))))
        src_positions = np.linspace(0.0, len(pcm) - 1, num=len(pcm), dtype=np.float64)
        dst_positions = np.linspace(0.0, len(pcm) - 1, num=target_length, dtype=np.float64)
        pcm = np.interp(dst_positions, src_positions, pcm).astype(np.float32)

    return TARGET_SAMPLE_RATE, np.ascontiguousarray(pcm, dtype=np.float32)


def segment_audio(
    samples: np.ndarray,
    sample_rate: int = TARGET_SAMPLE_RATE,
    max_segment_sec: float = DEFAULT_SEGMENT_SEC,
) -> list[np.ndarray]:
    """Split long audio near quiet valleys so single-pass RAM stays flat without cutting mid-word."""
    max_samples = int(max_segment_sec * sample_rate)
    if len(samples) <= max_samples:
        return [samples]

    window = max(1, int(0.1 * sample_rate))  # 100 ms energy window
    search_back = int(4.0 * sample_rate)
    search_forward = int(1.0 * sample_rate)
    min_advance = int(5.0 * sample_rate)

    segments: list[np.ndarray] = []
    start = 0
    total = len(samples)
    while start < total:
        remaining = total - start
        if remaining <= max_samples:
            segments.append(samples[start:total])
            break

        target = start + max_samples
        lo = max(start + min_advance, target - search_back)
        hi = min(total - window, target + search_forward)
        if lo >= hi:
            split_at = target
        else:
            # Find the 100 ms window with minimum RMS energy inside [lo, hi].
            step = max(1, window // 2)
            best_pos = target
            best_energy = float("inf")
            for pos in range(lo, hi, step):
                chunk = samples[pos : pos + window]
                energy = float(np.dot(chunk, chunk))
                if energy < best_energy:
                    best_energy = energy
                    best_pos = pos + window // 2
            split_at = best_pos

        segments.append(samples[start:split_at])
        start = split_at

    return segments


class ParakeetRecognizer:
    """Thread-safe wrapper around sherpa-onnx Parakeet TDT 0.6B v2 (INT8)."""

    def __init__(self, model_dir: Path, num_threads: int = 4) -> None:
        import sherpa_onnx  # Deferred so unit tests can run without sherpa_onnx installed.

        encoder = model_dir / "encoder.int8.onnx"
        decoder = model_dir / "decoder.int8.onnx"
        joiner = model_dir / "joiner.int8.onnx"
        tokens = model_dir / "tokens.txt"
        for required in (encoder, decoder, joiner, tokens):
            if not required.is_file():
                raise FileNotFoundError(f"Missing Parakeet model file: {required}")

        self._recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
            encoder=str(encoder),
            decoder=str(decoder),
            joiner=str(joiner),
            tokens=str(tokens),
            model_type="nemo_transducer",
            decoding_method="greedy_search",
            num_threads=max(1, num_threads),
        )
        self._decode_lock = threading.Lock()

    def transcribe(self, sample_rate: int, samples: np.ndarray) -> str:
        segments = segment_audio(samples, sample_rate=sample_rate)
        parts: list[str] = []
        with self._decode_lock:
            for segment in segments:
                if len(segment) == 0:
                    continue
                stream = self._recognizer.create_stream()
                stream.accept_waveform(sample_rate, segment)
                self._recognizer.decode_stream(stream)
                piece = (stream.result.text or "").strip()
                if piece:
                    parts.append(piece)
        return " ".join(parts).strip()


def make_handler(
    transcribe_fn: Callable[[int, np.ndarray], str],
    *,
    max_bytes: int = DEFAULT_MAX_BYTES,
    max_duration_sec: float = DEFAULT_MAX_DURATION_SEC,
    max_inflight: int = DEFAULT_MAX_INFLIGHT,
    model_id: str = MODEL_ID,
):
    gate = threading.BoundedSemaphore(max(1, max_inflight))

    class ASRHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            # Never log request contents or transcripts; keep operational stderr concise.
            sys.stderr.write(f"[kolmogor-asr] {format % args}\n")

        def _send_json(self, status: int, body: dict, *, close: bool = False) -> None:
            encoded = json.dumps(body).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(encoded)))
            self.send_header("Cache-Control", "no-store")
            if close:
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()
            self.wfile.write(encoded)

        def do_GET(self) -> None:  # noqa: N802
            if self.path == "/health":
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "ready": True,
                        "model": model_id,
                        "language": "en",
                        "maxBytes": max_bytes,
                        "maxDurationSeconds": int(max_duration_sec),
                    },
                )
                return
            self._send_json(404, {"error": "Not found."})

        def do_POST(self) -> None:  # noqa: N802
            if self.path != "/transcribe":
                self._send_json(404, {"error": "Not found."})
                return

            content_type = (self.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
            if content_type not in ("audio/wav", "audio/wave", "audio/x-wav"):
                self._send_json(415, {"error": "Unsupported media type. Send audio/wav."}, close=True)
                return

            raw_length = self.headers.get("Content-Length")
            try:
                content_length = int(raw_length) if raw_length is not None else -1
            except ValueError:
                content_length = -1
            if content_length <= 0:
                self._send_json(400, {"error": "A positive Content-Length header is required."}, close=True)
                return
            if content_length > max_bytes:
                self._send_json(413, {"error": "Audio recording is too large."}, close=True)
                return

            if not gate.acquire(blocking=False):
                self._send_json(503, {"error": "Transcription server is busy. Try again shortly."}, close=True)
                return

            try:
                payload = self.rfile.read(content_length)
                if len(payload) != content_length:
                    self._send_json(400, {"error": "Incomplete audio upload."})
                    return

                sample_rate, samples = parse_wav_pcm16(payload, max_duration_sec=max_duration_sec)
                duration_ms = int(round((len(samples) / float(sample_rate)) * 1000.0))

                # Short-circuit near-silent captures quickly without running the neural model.
                rms = float(np.sqrt(np.mean(np.square(samples))))
                if rms < 1e-4:
                    self._send_json(
                        200,
                        {
                            "text": "",
                            "model": model_id,
                            "language": "en",
                            "durationMs": duration_ms,
                            "inferenceMs": 0,
                        },
                    )
                    return

                started = time.perf_counter()
                text = transcribe_fn(sample_rate, samples)
                inference_ms = int(round((time.perf_counter() - started) * 1000.0))
                self.log_message(
                    "transcribed duration_ms=%d inference_ms=%d chars=%d",
                    duration_ms,
                    inference_ms,
                    len(text),
                )
                self._send_json(
                    200,
                    {
                        "text": text,
                        "model": model_id,
                        "language": "en",
                        "durationMs": duration_ms,
                        "inferenceMs": inference_ms,
                    },
                )
            except WavFormatError as exc:
                self._send_json(400, {"error": str(exc)})
            except Exception as exc:  # noqa: BLE001
                self.log_message("transcription error=%s", type(exc).__name__)
                self._send_json(500, {"error": "Transcription failed."})
            finally:
                gate.release()

    return ASRHandler


def create_server(
    host: str,
    port: int,
    transcribe_fn: Callable[[int, np.ndarray], str],
    *,
    max_bytes: int = DEFAULT_MAX_BYTES,
    max_duration_sec: float = DEFAULT_MAX_DURATION_SEC,
    max_inflight: int = DEFAULT_MAX_INFLIGHT,
    allow_non_loopback: bool = False,
) -> ThreadingHTTPServer:
    address = ipaddress.ip_address(host)
    if not allow_non_loopback and not address.is_loopback:
        raise ValueError("kolmogor-asr must bind to a loopback address only.")

    handler = make_handler(
        transcribe_fn,
        max_bytes=max_bytes,
        max_duration_sec=max_duration_sec,
        max_inflight=max_inflight,
    )
    server = ThreadingHTTPServer((host, port), handler)
    server.daemon_threads = True
    return server


def main() -> None:
    host = os.environ.get("ASR_HOST", "127.0.0.1")
    port = int(os.environ.get("ASR_PORT", "8787"))
    model_dir = Path(
        os.environ.get(
            "ASR_MODEL_DIR",
            "/opt/kolmogor-asr/models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8",
        )
    )
    num_threads = int(os.environ.get("ASR_NUM_THREADS", "4"))
    max_bytes = int(os.environ.get("ASR_MAX_BYTES", str(DEFAULT_MAX_BYTES)))
    max_duration_sec = float(os.environ.get("ASR_MAX_DURATION_SEC", str(DEFAULT_MAX_DURATION_SEC)))

    t0 = time.perf_counter()
    engine = ParakeetRecognizer(model_dir=model_dir, num_threads=num_threads)
    load_ms = int(round((time.perf_counter() - t0) * 1000.0))
    sys.stderr.write(
        f"[kolmogor-asr] loaded {MODEL_ID} threads={num_threads} load_ms={load_ms} listening={host}:{port}\n"
    )

    allow_non_loopback = os.environ.get("ASR_ALLOW_NON_LOOPBACK", "0") == "1"
    server = create_server(
        host,
        port,
        engine.transcribe,
        max_bytes=max_bytes,
        max_duration_sec=max_duration_sec,
        allow_non_loopback=allow_non_loopback,
    )

    def _shutdown(_signum, _frame) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)
    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
