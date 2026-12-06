import asyncio
import json
import sys
import unittest
import urllib.request
from pathlib import Path

import websockets
from websockets.asyncio.server import serve

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import asr_stream_server as srv


class FakeSession:
    def __init__(self) -> None:
        self.total_bytes = 0
        self.finished = False

    def accept_pcm16(self, pcm16_bytes: bytes) -> str:
        self.total_bytes += len(pcm16_bytes)
        words = ["Hello", "live", "world"]
        count = min(len(words), max(1, self.total_bytes // 1000))
        return " ".join(words[:count])

    def finish(self) -> str:
        self.finished = True
        return "Hello live world."


class StreamASRServerTests(unittest.IsolatedAsyncioTestCase):
    async def test_health_and_streaming_happy_path_and_odd_alignment(self) -> None:
        app = srv.StreamASRServer(FakeSession, max_duration_sec=5.0, idle_timeout_sec=5.0)
        try:
            async with serve(
                app.handle_stream,
                "127.0.0.1",
                0,
                process_request=app.process_request,
                compression=None,
            ) as server:
                port = server.sockets[0].getsockname()[1]

                # 1. /health returns ready JSON (run blocking HTTP client off the event loop)
                def _fetch_health():
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=3) as resp:
                        return resp.status, json.loads(resp.read().decode("utf-8"))
                status, health = await asyncio.to_thread(_fetch_health)
                self.assertEqual(status, 200)
                self.assertTrue(health["ready"])
                self.assertTrue(health["streaming"])

                # 2. Stream odd-length chunks and verify partials + final
                async with websockets.connect(f"ws://127.0.0.1:{port}/stream") as ws:
                    ready = json.loads(await ws.recv())
                    self.assertEqual(ready["type"], "ready")
                    self.assertEqual(ready["sampleRate"], 16000)

                    await ws.send(b"\x01\x00" * 500 + b"\x02")  # 1001 bytes (odd tail)
                    p1 = json.loads(await ws.recv())
                    self.assertEqual(p1["type"], "partial")
                    self.assertEqual(p1["text"], "Hello")

                    await ws.send(b"\x00" + b"\x01\x00" * 1000)  # completes pair + 2000 bytes
                    p2 = json.loads(await ws.recv())
                    self.assertEqual(p2["type"], "partial")
                    self.assertIn("live", p2["text"])

                    await ws.send(json.dumps({"type": "finish"}))
                    final = json.loads(await ws.recv())
                    self.assertEqual(final["type"], "final")
                    self.assertEqual(final["text"], "Hello live world.")

                await asyncio.sleep(0.05)
                self.assertEqual(app.active_sessions, 0)
        finally:
            app.shutdown_executor()

    async def test_rejects_non_loopback_bind(self) -> None:
        app = srv.StreamASRServer(FakeSession)
        try:
            with self.assertRaises(ValueError):
                await srv.run_server("0.0.0.0", 8788, app)
        finally:
            app.shutdown_executor()

    async def test_enforces_max_sessions_and_cleans_up_cancel(self) -> None:
        app = srv.StreamASRServer(FakeSession, max_sessions=1, idle_timeout_sec=5.0)
        try:
            async with serve(
                app.handle_stream,
                "127.0.0.1",
                0,
                process_request=app.process_request,
                compression=None,
            ) as server:
                port = server.sockets[0].getsockname()[1]
                async with websockets.connect(f"ws://127.0.0.1:{port}/stream") as ws1:
                    ready = json.loads(await ws1.recv())
                    self.assertEqual(ready["type"], "ready")

                    async with websockets.connect(f"ws://127.0.0.1:{port}/stream") as ws2:
                        err = json.loads(await ws2.recv())
                        self.assertEqual(err["type"], "error")

                    await ws1.send(json.dumps({"type": "cancel"}))
                await asyncio.sleep(0.05)
                self.assertEqual(app.active_sessions, 0)
        finally:
            app.shutdown_executor()


if __name__ == "__main__":
    unittest.main()
