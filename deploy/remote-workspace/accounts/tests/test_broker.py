import importlib.util
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

path = Path(__file__).resolve().parents[1] / "broker.py"
module = importlib.util.spec_from_file_location("broker", path)
broker = importlib.util.module_from_spec(module)
module.loader.exec_module(broker)


class BrokerTests(unittest.TestCase):
    def test_native_channel_forwards_a_split_receipt_and_pauses_on_disconnect(self):
        import os
        import socket
        import uuid
        from types import SimpleNamespace

        read_fd, write_fd = os.pipe()
        with os.fdopen(read_fd, "rb") as reader, os.fdopen(write_fd, "wb") as writer:
            peer, client = socket.socketpair()
            with peer, client, broker.watch_chat_peer(peer, SimpleNamespace(stdin=writer), native=True):
                receipt = {"id": str(uuid.uuid4()), "toolResult": {"tool": "connections", "ok": True, "output": "connected"}}
                line = broker.json.dumps(receipt).encode() + b"\n"
                client.sendall(line[:10])
                client.sendall(line[10:])
                client.shutdown(socket.SHUT_WR)
                self.assertTrue(broker.select.select([reader], [], [], 2)[0])
                self.assertEqual(broker.json.loads(reader.readline()), receipt)
                self.assertEqual(reader.readline(), b"pause\n")

    def test_chat_sign_in_focus_checks_the_recorded_tab_before_returning_a_viewer(self):
        ns = "kolmogor-ws-u-" + "d" * 40
        target = {"tab": "fixture", "url": "https://example.org/login"}
        with patch.object(broker, "allocation", return_value=True), patch.object(broker, "run") as run, patch.object(broker, "viewer") as viewer:
            run.return_value.stdout = '{"ok":false}'
            self.assertFalse(broker.dispatch(ns, "browser-sign-in", turn=target)["ready"])
            viewer.assert_not_called()
            run.return_value.stdout = '{"ok":true}'
            viewer.return_value = {"password": "viewer-fixture"}
            self.assertTrue(broker.dispatch(ns, "browser-sign-in", turn=target)["ready"])
            self.assertEqual(broker.json.loads(run.call_args.kwargs["data"]), {"tool": "focus_sign_in", **target})
            viewer.assert_called_once_with(ns)
            with self.assertRaisesRegex(ValueError, "Unknown workspace tool"):
                broker.dispatch(ns, "tool", turn={"tool": "focus_sign_in", **target})

    def test_chat_sheet_reads_step_without_requesting_display_credentials(self):
        ns = "kolmogor-ws-u-" + "e" * 40
        target = {"tab": "fixture", "url": "https://github.com/login"}
        with patch.object(broker, "allocation", return_value=True), patch.object(broker, "run") as run, patch.object(broker, "viewer") as viewer:
            run.return_value.stdout = '{"ok":true,"status":{"step":"github-passkey","host":"github.com"}}'
            self.assertEqual(broker.dispatch(ns, "browser-sign-in-status", turn=target),
                             {"ready": True, "status": {"step": "github-passkey", "host": "github.com"}})
            self.assertEqual(broker.json.loads(run.call_args.kwargs["data"]), {"tool": "inspect_sign_in", **target})
            viewer.assert_not_called()
            with self.assertRaisesRegex(ValueError, "Unknown workspace tool"):
                broker.dispatch(ns, "tool", turn={"tool": "inspect_sign_in", **target})

    def test_profile_authorization_uses_only_the_selected_live_provider_login(self):
        a, b = "kolmogor-ws-u-" + "a" * 40, "kolmogor-ws-u-" + "b" * 40
        login = MagicMock()
        login.proc.poll.return_value = None
        url = "https://claude.ai/oauth/authorize?fixture"
        login.details.return_value = {"url": url}
        with patch.object(broker, "allocation", return_value=True), patch.dict(broker.logins, {(a, "claude"): login}, clear=True), patch.object(broker, "run") as run, patch.object(broker, "viewer", return_value={"password": "fixture"}) as view:
            for ns, provider in [(a, "codex"), (b, "claude"), (a, "chrome")]:
                with self.assertRaises(ValueError):
                    broker.dispatch(ns, "authorize", provider)
            run.assert_not_called()
            self.assertEqual(broker.dispatch(a, "authorize", "claude", code="https://ignored.invalid"), {"password": "fixture"})
            self.assertEqual(run.call_args.kwargs["data"], broker.json.dumps(url))
            self.assertIn(a, run.call_args.args[0])
            self.assertNotIn(url, run.call_args.args[0])
            view.assert_called_once_with(a)
            login.proc.poll.return_value = 1
            with self.assertRaises(ValueError):
                broker.dispatch(a, "authorize", "claude")

    def test_namespace_validation_happens_before_any_work(self):
        with patch.object(broker, "allocation") as allocation:
            for ns in ("kolmogor", "kube-system", "kolmogor-ws-u-deadbeef", "", None):
                with self.assertRaises(ValueError):
                    broker.dispatch(ns, "ensure")
            allocation.assert_not_called()

    def test_capacity_and_existing_workspaces_survive_a_broker_restart(self):
        a, b = "kolmogor-ws-u-" + "a" * 40, "kolmogor-ws-u-" + "b" * 40
        with tempfile.TemporaryDirectory() as root, patch.object(broker, "STATE", Path(root)), patch.object(broker, "MAX_WORKSPACES", 1):
            (Path(root) / a).mkdir()
            (Path(root) / a / broker.READY_MARKER).touch()
            self.assertTrue(broker.allocation(a, ensure=True))
            with self.assertRaises(ValueError):
                broker.allocation(b, ensure=True)
            with self.assertRaises(ValueError):
                broker.dispatch(b, "display")

    def test_chat_runs_only_in_the_owned_pod_with_structured_stdin(self):
        ns = "kolmogor-ws-u-" + "b" * 40
        with patch.object(broker, "allocation", return_value=True), patch.object(broker, "provider_state", return_value=True), patch.object(broker.subprocess, "Popen") as launch:
            message = {"thread": None, "prompt": "A literal chat message"}
            for invalid in ({"thread": "--last", "prompt": "hi"}, dict(message, command="arbitrary"),
                            dict(message, model=["bad"]), dict(message, model="--config override"),
                            {"prompt": "hi"}, {"thread": None, "prompt": "x" * 8193}):
                with self.assertRaises(ValueError):
                    broker.dispatch(ns, "chat", turn=invalid)
            launch.assert_not_called()
            proc = launch.return_value.__enter__.return_value
            proc.stdout = io.BytesIO(b'{"delta":"first"}\n{"status":"interrupted"}\n')
            proc.wait.return_value = 0
            seen = []
            self.assertEqual(broker.dispatch(ns, "chat", turn=message, on_delta=seen.append), {"status": "interrupted"})
            self.assertEqual(seen, ["first"])
            self.assertEqual(launch.call_args.args[0], broker.container(ns, "codex", "node", "-e", broker.CHAT_WORKER + "\n" + broker.TURN_INPUT, "workspace-chat", interactive=True))
            self.assertEqual(broker.json.loads(proc.stdin.write.call_args.args[0]), message)

    def test_user_text_and_context_reach_each_cli_separately(self):
        ns = "kolmogor-ws-u-" + "b" * 40
        message = "  Exact message\nsecond line  "
        context = '{"partial":false,"turns":[{"prompt":"first","reply":"prior answer"}]}'
        for model in ("gpt-a", "claude/claude-a", "gemini/gemini-a"):
            with self.subTest(model=model), patch.object(broker, "provider_state", return_value=True), patch.object(broker.subprocess, "Popen") as launch:
                proc = launch.return_value.__enter__.return_value
                proc.stdout = io.BytesIO(b'{"status":"interrupted"}\n')
                proc.wait.return_value = 0
                broker.chat_reply(ns, {"thread":None,"prompt":message,"model":model,
                                     "workspaceTools":True,"context":context}, lambda _text: None)
                worker_input = broker.json.loads(proc.stdin.write.call_args.args[0])
                self.assertEqual(worker_input["prompt"], message)
                self.assertEqual(worker_input["context"], context)
                self.assertEqual(worker_input["tools"], {"imessage":False,"contacts":False})

    def test_catalog_uses_only_the_authenticated_workspace_codex_worker(self):
        ns = "kolmogor-ws-u-" + "b" * 40
        with patch.object(broker, "allocation", return_value=True), patch.object(broker, "provider_state") as signed, patch.object(broker, "run") as run:
            signed.return_value = False
            self.assertEqual(broker.dispatch(ns, "chat-models")["status"], "disconnected")
            run.assert_not_called()
            signed.return_value = True
            run.return_value.stdout = '{"models":[]}'
            self.assertEqual(broker.dispatch(ns, "chat-models"), {"models":[]})
            signed.assert_called_with(ns, "codex")
            self.assertEqual(run.call_args.args[0], broker.container(ns, "codex", "node", "-e", broker.CHAT_WORKER, interactive=True))
            self.assertEqual(broker.json.loads(run.call_args.kwargs["data"]), {"operation":"models"})

    def test_gemini_lists_only_google_models_and_account_switch_is_codex_only(self):
        ns = "kolmogor-ws-u-" + "b" * 40
        with patch.object(broker, "allocation", return_value=True), patch.object(broker, "run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = "gemini-a-high\tA High\nclaude-test\tClaude\ngemini-a-low\tA Low\n"
            result = broker.dispatch(ns, "chat-models", "gemini")
            self.assertEqual([r["id"] for r in result["models"]], ["gemini/gemini-a-high", "gemini/gemini-a-low"])
            self.assertEqual(run.call_args.args[0], broker.container(ns, "antigravity", "agy", "models"))
            with self.assertRaises(ValueError):
                broker.dispatch(ns, "switch", "chrome")

    def test_previous_workspace_is_upgraded_in_place(self):
        ns = "kolmogor-ws-u-" + "1" * 40
        with tempfile.TemporaryDirectory() as root, patch.object(broker, "STATE", Path(root)), \
                patch.object(broker, "run") as run, patch.dict(broker.preparing, {}, clear=True):
            workspace = Path(root, ns)
            workspace.mkdir()
            (workspace / "ready").touch()
            self.assertFalse(broker.allocation(ns))
            self.assertFalse(broker.allocation(ns, ensure=True))
            broker.preparing[ns].result(timeout=3)
            self.assertTrue(broker.allocation(ns))
            self.assertTrue((workspace / "ready").exists())
            self.assertEqual(run.call_args_list[-1].args[0], [str(broker.WORKSPACE), ns, "provision"])

    def test_only_official_provider_authorization_links_are_forwarded(self):
        actual = "https://claude.ai/oauth/authorize?opaque_request"
        results = broker.sign_in_details("claude", "Open " + actual + "\nPaste code here")
        self.assertEqual(results["url"], actual)
        for foreign in ("https://elsewhere.invalid/oauth/authorize", "https://claude.ai/other",
                        "https://unrelated@claude.ai/oauth/authorize", "https://claude.ai:9443/oauth/authorize"):
            self.assertNotIn("url", broker.sign_in_details("claude", foreign))
        self.assertNotIn("url", broker.sign_in_details("claude", actual))
        self.assertNotIn("url", broker.sign_in_details("codex", "Visit https://auth.openai.com/codex/device\n"))
        device = broker.sign_in_details("codex", "Visit https://auth.openai.com/codex/device\nABCD-EFGH")
        self.assertEqual(device["userCode"], "ABCD-EFGH")
        self.assertNotIn("ABCD", device["url"])
        self.assertIn("ABCD-EFGH", device["message"])

    def test_antigravity_code_only_goes_to_its_registered_google_client(self):
        from urllib.parse import urlencode
        query = dict(client_id="1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com",
                     redirect_uri="https://antigravity.google/oauth-callback", response_type="code",
                     code_challenge_method="S256", code_challenge="fixture", state="fixture")
        def offer(**changes):
            url = "https://accounts.google.com/o/oauth2/auth?" + urlencode(query | changes)
            return broker.sign_in_details("antigravity", url + "\n")
        self.assertTrue(offer()["acceptsCode"])
        for invalid in ({"redirect_uri": "https://example.invalid/"}, {"client_id": "another-app"},
                        {"code_challenge_method": "plain"}, {"state": ""}):
            self.assertNotIn("url", offer(**invalid))

    def test_no_generic_exec_or_operations_for_the_display(self):
        ns = "kolmogor-ws-u-" + "f" * 40
        with patch.object(broker, "allocation", return_value=True), patch.object(broker, "run") as run:
            for op in ("run", "exec", "proxy", "delete"):
                with self.assertRaises(ValueError):
                    broker.dispatch(ns, op, "codex")
            with self.assertRaises(ValueError):
                broker.dispatch(ns, "code", "chrome", "abcdef012")
            run.assert_not_called()
