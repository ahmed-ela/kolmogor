#!/usr/bin/env python3
"""Loopback real-time English streaming ASR WebSocket service backed by NVIDIA Nemotron Speech Streaming 0.6B (INT8)."""

from __future__ import annotations

import asyncio
import concurrent.futures
import http
import ipaddress
import json
import os
import signal
import sys
import threading
import time
from pathlib import Path
from typing import Protocol

import numpy as np
import websockets
from websockets.asyncio.server import ServerConnection, serve
from websockets.datastructures import Headers
from websockets.http11 import Request, Response

MODEL_ID = "nemotron-speech-streaming-en-0.6b-560ms-int8"
TARGET_SAMPLE_RATE = 16000
CHUNK_MS = 560
TAIL_PAD_SECONDS = 0.56
DEFAULT_MAX_DURATION_SEC = 300.0
DEFAULT_IDLE_TIMEOUT_SEC = 20.0
DEFAULT_MAX_SESSIONS = 4
DEFAULT_MAX_FRAME_BYTES = 128 * 1024


class StreamingSessionHandle(Protocol):
    def accept_pcm16(self, pcm16_bytes: bytes) -> str: ...
    def finish(self) -> str: ...


class NemotronStreamingEngine:
    """Thread-safe factory around sherpa-onnx OnlineRecognizer for Nemotron 0.6B INT8."""

    def __init__(self, model_dir: Path, num_threads: int = 4) -> None:
        import sherpa_onnx

        encoder = next(model_dir.glob("encoder*.onnx"))
        decoder = next(model_dir.glob("decoder*.onnx"))
        joiner = next(model_dir.glob("joiner*.onnx"))
        tokens = model_dir / "tokens.txt"
        if not tokens.is_file():
            raise FileNotFoundError(f"Missing tokens.txt in {model_dir}")

        self._recognizer = sherpa_onnx.OnlineRecognizer.from_transducer(
            tokens=str(tokens),
            encoder=str(encoder),
            decoder=str(decoder),
            joiner=str(joiner),
            num_threads=num_threads,
            sample_rate=TARGET_SAMPLE_RATE,
            feature_dim=80,
            decoding_method="greedy_search",
            enable_endpoint_detection=False,
        )

    def create_session(self) -> StreamingSessionHandle:
        stream = self._recognizer.create_stream()
        recognizer = self._recognizer
        lock = threading.Lock()

        class _Session:
            def __init__(self) -> None:
                self._finished = False

            def accept_pcm16(self, pcm16_bytes: bytes) -> str:
                if not pcm16_bytes:
                    return ""
                samples = np.frombuffer(pcm16_bytes, dtype="<i2").astype(np.float32) / 32768.0
                with lock:
                    if self._finished:
                        return recognizer.get_result(stream).strip()
                    stream.accept_waveform(TARGET_SAMPLE_RATE, samples)
                    while recognizer.is_ready(stream):
                        recognizer.decode_stream(stream)
                    return recognizer.get_result(stream).strip()

            def finish(self) -> str:
                with lock:
                    if not self._finished:
                        self._finished = True
                        tail = np.zeros(int(TAIL_PAD_SECONDS * TARGET_SAMPLE_RATE), dtype=np.float32)
                        stream.accept_waveform(TARGET_SAMPLE_RATE, tail)
                        stream.input_finished()
                        while recognizer.is_ready(stream):
                            recognizer.decode_stream(stream)
                    return recognizer.get_result(stream).strip()

        return _Session()


class StreamASRServer:
    def __init__(
        self,
        session_factory,
        *,
        model_id: str = MODEL_ID,
        max_duration_sec: float = DEFAULT_MAX_DURATION_SEC,
        idle_timeout_sec: float = DEFAULT_IDLE_TIMEOUT_SEC,
        max_sessions: int = DEFAULT_MAX_SESSIONS,
        executor_workers: int = 2,
    ) -> None:
        self.session_factory = session_factory
        self.model_id = model_id
        self.max_duration_sec = max_duration_sec
        self.max_pcm_bytes = int(max_duration_sec * TARGET_SAMPLE_RATE * 2)
        self.idle_timeout_sec = idle_timeout_sec
        self.max_sessions = max_sessions
        self.active_sessions = 0
        self._executor = concurrent.futures.ThreadPoolExecutor(
            max_workers=executor_workers,
            thread_name_prefix="asr-stream",
        )

    def shutdown_executor(self) -> None:
        self._executor.shutdown(wait=False, cancel_futures=True)

    def health_payload(self) -> dict:
        return {
            "ready": True,
            "streaming": True,
            "model": self.model_id,
            "language": "en",
            "sampleRate": TARGET_SAMPLE_RATE,
            "chunkMs": CHUNK_MS,
            "maxDurationSeconds": int(self.max_duration_sec),
            "activeSessions": self.active_sessions,
        }

    def process_request(self, _connection: ServerConnection, request: Request) -> Response | None:
        path = request.path.split("?", 1)[0]
        if path == "/health":
            body = (json.dumps(self.health_payload()) + "\n").encode("utf-8")
            return Response(
                http.HTTPStatus.OK,
                "OK",
                Headers({
                    "Content-Type": "application/json",
                    "Cache-Control": "no-store",
                    "Content-Length": str(len(body)),
                }),
                body,
            )
        if path != "/stream":
            body = b"{\"error\":\"Not found.\"}\n"
            return Response(
                http.HTTPStatus.NOT_FOUND,
                "Not Found",
                Headers({
                    "Content-Type": "application/json",
                    "Content-Length": str(len(body)),
                }),
                body,
            )
        return None

    async def handle_stream(self, websocket: ServerConnection) -> None:
        if self.active_sessions >= self.max_sessions:
            await websocket.send(json.dumps({"type": "error", "error": "Streaming server is busy. Try again shortly."}))
            await websocket.close(code=1013, reason="busy")
            return

        self.active_sessions += 1
        loop = asyncio.get_running_loop()
        pending_pcm = bytearray()
        leftover_byte = bytearray()
        has_work = asyncio.Event()
        finish_requested = False
        cancelled = False
        total_pcm_bytes = 0
        last_text = ""
        seq = 0
        session = self.session_factory()

        async def _send_json(payload: dict) -> bool:
            try:
                await websocket.send(json.dumps(payload))
                return True
            except Exception:
                return False

        async def _decoder_loop() -> None:
            nonlocal last_text, seq
            while True:
                await has_work.wait()
                has_work.clear()
                if cancelled:
                    return

                if pending_pcm:
                    chunk = bytes(pending_pcm)
                    pending_pcm.clear()
                    try:
                        text = await loop.run_in_executor(self._executor, session.accept_pcm16, chunk)
                    except Exception as exc:  # noqa: BLE001
                        sys.stderr.write(f"[kolmogor-asr-stream] decode error={type(exc).__name__}\n")
                        await _send_json({"type": "error", "error": "Streaming transcription failed."})
                        await websocket.close(code=1011, reason="decode_error")
                        return
                    if cancelled:
                        return
                    if text and text != last_text:
                        last_text = text
                        seq += 1
                        duration_ms = int(round((total_pcm_bytes / 2.0 / TARGET_SAMPLE_RATE) * 1000.0))
                        ok = await _send_json({
                            "type": "partial",
                            "text": text,
                            "seq": seq,
                            "durationMs": duration_ms,
                        })
                        if not ok:
                            return

                if finish_requested and not pending_pcm:
                    started = time.perf_counter()
                    try:
                        final_text = await loop.run_in_executor(self._executor, session.finish)
                    except Exception as exc:  # noqa: BLE001
                        sys.stderr.write(f"[kolmogor-asr-stream] finish error={type(exc).__name__}\n")
                        await _send_json({"type": "error", "error": "Streaming transcription failed."})
                        await websocket.close(code=1011, reason="finish_error")
                        return
                    if cancelled:
                        return
                    flush_ms = int(round((time.perf_counter() - started) * 1000.0))
                    duration_ms = int(round((total_pcm_bytes / 2.0 / TARGET_SAMPLE_RATE) * 1000.0))
                    sys.stderr.write(
                        f"[kolmogor-asr-stream] completed duration_ms={duration_ms} flush_ms={flush_ms} partials={seq} chars={len(final_text)}\n"
                    )
                    await _send_json({
                        "type": "final",
                        "text": final_text,
                        "durationMs": duration_ms,
                        "inferenceMs": flush_ms,
                        "model": self.model_id,
                        "language": "en",
                    })
                    await websocket.close(code=1000, reason="done")
                    return

        decoder_task = asyncio.create_task(_decoder_loop())
        try:
            await _send_json({
                "type": "ready",
                "model": self.model_id,
                "language": "en",
                "sampleRate": TARGET_SAMPLE_RATE,
                "chunkMs": CHUNK_MS,
            })

            while not finish_requested:
                try:
                    message = await asyncio.wait_for(websocket.recv(), timeout=self.idle_timeout_sec)
                except asyncio.TimeoutError:
                    await _send_json({"type": "error", "error": "Dictation stream timed out."})
                    await websocket.close(code=1000, reason="timeout")
                    cancelled = True
                    has_work.set()
                    break
                except websockets.exceptions.ConnectionClosed:
                    cancelled = True
                    has_work.set()
                    break

                if isinstance(message, (bytes, bytearray)):
                    if not message:
                        continue
                    buf = bytes(leftover_byte) + bytes(message)
                    leftover_byte.clear()
                    if len(buf) % 2 == 1:
                        leftover_byte.append(buf[-1])
                        buf = buf[:-1]
                    if not buf:
                        continue

                    remaining = self.max_pcm_bytes - total_pcm_bytes
                    if remaining <= 0:
                        finish_requested = True
                        has_work.set()
                        break
                    if len(buf) >= remaining:
                        usable = remaining - (remaining % 2)
                        if usable > 0:
                            pending_pcm.extend(buf[:usable])
                            total_pcm_bytes += usable
                        finish_requested = True
                        has_work.set()
                        break

                    pending_pcm.extend(buf)
                    total_pcm_bytes += len(buf)
                    has_work.set()
                else:
                    try:
                        control = json.loads(message)
                    except json.JSONDecodeError:
                        await _send_json({"type": "error", "error": "Invalid control message."})
                        await websocket.close(code=1003, reason="invalid_json")
                        cancelled = True
                        has_work.set()
                        break
                    msg_type = control.get("type") if isinstance(control, dict) else None
                    if msg_type == "finish":
                        finish_requested = True
                        has_work.set()
                        break
                    if msg_type == "cancel":
                        cancelled = True
                        has_work.set()
                        await websocket.close(code=1000, reason="cancelled")
                        break
                    if msg_type == "ping":
                        await _send_json({"type": "pong"})

            await decoder_task
        finally:
            cancelled = True
            has_work.set()
            if not decoder_task.done():
                decoder_task.cancel()
                try:
                    await decoder_task
                except BaseException:
                    pass
            self.active_sessions = max(0, self.active_sessions - 1)


async def run_server(host: str, port: int, app: StreamASRServer, *, allow_non_loopback: bool = False) -> None:
    address = ipaddress.ip_address(host)
    if not allow_non_loopback and not address.is_loopback:
        raise ValueError("kolmogor-asr-stream must bind to a loopback address only.")

    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, stop_event.set)
        except NotImplementedError:
            pass

    async with serve(
        app.handle_stream,
        host,
        port,
        process_request=app.process_request,
        max_size=DEFAULT_MAX_FRAME_BYTES,
        ping_interval=15,
        ping_timeout=15,
        compression=None,
    ):
        sys.stderr.write(
            f"[kolmogor-asr-stream] listening=ws://{host}:{port}/stream model={app.model_id}\n"
        )
        await stop_event.wait()


def main() -> None:
    host = os.environ.get("ASR_STREAM_HOST", "127.0.0.1")
    port = int(os.environ.get("ASR_STREAM_PORT", "8788"))
    model_dir = Path(
        os.environ.get(
            "ASR_STREAM_MODEL_DIR",
            "/opt/kolmogor-asr/models/sherpa-onnx-nemotron-speech-streaming-en-0.6b-560ms-int8-2026-04-25",
        )
    )
    num_threads = int(os.environ.get("ASR_STREAM_NUM_THREADS", "4"))
    max_duration_sec = float(os.environ.get("ASR_STREAM_MAX_DURATION_SEC", str(DEFAULT_MAX_DURATION_SEC)))
    max_sessions = int(os.environ.get("ASR_STREAM_MAX_SESSIONS", str(DEFAULT_MAX_SESSIONS)))

    t0 = time.perf_counter()
    engine = NemotronStreamingEngine(model_dir=model_dir, num_threads=num_threads)
    load_ms = int(round((time.perf_counter() - t0) * 1000.0))
    sys.stderr.write(
        f"[kolmogor-asr-stream] loaded {MODEL_ID} threads={num_threads} load_ms={load_ms}\n"
    )
    app = StreamASRServer(
        engine.create_session,
        max_duration_sec=max_duration_sec,
        max_sessions=max_sessions,
    )
    allow_non_loopback = os.environ.get("ASR_ALLOW_NON_LOOPBACK", "0") == "1"
    try:
        asyncio.run(run_server(host, port, app, allow_non_loopback=allow_non_loopback))
    finally:
        app.shutdown_executor()


if __name__ == "__main__":
    main()
