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
                            {"prompt": "hi"}, {"thread": None, "prompt": "x" * 262145}):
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

    def test_chat_images_validation_and_forwarding(self):
        import base64
        ns = "kolmogor-ws-u-" + "c" * 40
        png_b64 = base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"\x00" * 16).decode()
        jpg_b64 = base64.b64encode(b"\xff\xd8\xff\xe0" + b"\x00" * 16).decode()
        valid_images = [
            {"id": "11111111-1111-4111-8111-111111111111", "mimeType": "image/png", "data": png_b64, "filename": "shot.png"},
            {"id": "22222222-2222-4222-8222-222222222222", "mimeType": "image/jpeg", "data": jpg_b64, "filename": "photo.jpg"},
        ]
        cleaned = broker.validate_turn_images(valid_images)
        self.assertEqual(len(cleaned), 2)
        self.assertEqual(cleaned[0]["mimeType"], "image/png")

        # Reject mismatched magic bytes, unsupported mime, >4 images, or empty list
        for bad in (
            [],
            [{"id": "11111111-1111-4111-8111-111111111111", "mimeType": "image/jpeg", "data": png_b64, "filename": "fake.jpg"}],
            [{"id": "11111111-1111-4111-8111-111111111111", "mimeType": "image/svg+xml", "data": png_b64, "filename": "x.svg"}],
            valid_images * 3,
        ):
            with self.assertRaises(ValueError):
                broker.validate_turn_images(bad)

        with patch.object(broker, "allocation", return_value=True), patch.object(broker, "provider_state", return_value=True), patch.object(broker.subprocess, "Popen") as launch:
            proc = launch.return_value.__enter__.return_value
            proc.stdout = io.BytesIO(b'{"status":"completed","thread":"33333333-3333-4333-8333-333333333333","reply":"ok","model":"gemini-4-neon-xhigh"}\n')
            proc.wait.return_value = 0
            turn = {"thread": None, "prompt": "Describe", "model": "gemini/gemini-4-neon-xhigh", "images": valid_images}
            out = broker.dispatch(ns, "chat", turn=turn)
            self.assertEqual(out["status"], "completed")
            sent = broker.json.loads(proc.stdin.write.call_args.args[0])
            self.assertEqual(len(sent["images"]), 2)

    def test_dev_runner_isolation_fails_closed(self):
        ns = "kolmogor-ws-u-" + "d" * 40
        good_policy = {
            "podSelector": {"matchLabels": {"app": "workspace-dev-terminal"}},
            "policyTypes": ["Ingress", "Egress"],
            "egress": [
                {
                    "to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}}, "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}}}],
                    "ports": [{"port": 53, "protocol": "UDP"}, {"port": 53, "protocol": "TCP"}],
                },
                {
                    "to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": sorted(broker.tool_runner.DEV_EGRESS_EXCEPT)}}],
                    "ports": [{"port": 443, "protocol": "TCP"}],
                },
            ],
        }
        self.assertTrue(broker.tool_runner._valid_dev_egress_policy(good_policy))
        # Weakening egress (removing 10.0.0.0/8 block or allowing port 22 or adding ingress) must fail closed
        weak = broker.json.loads(broker.json.dumps(good_policy))
        weak["egress"][1]["to"][0]["ipBlock"]["except"].remove("10.0.0.0/8")
        self.assertFalse(broker.tool_runner._valid_dev_egress_policy(weak))
        ssh_allowed = broker.json.loads(broker.json.dumps(good_policy))
        ssh_allowed["egress"][1]["ports"].append({"port": 22, "protocol": "TCP"})
        self.assertFalse(broker.tool_runner._valid_dev_egress_policy(ssh_allowed))
        # Unenrolled namespace is refused cleanly
        with patch.object(broker.tool_runner, "dev_runner_enabled", return_value=False):
            res = broker.tool_runner.dev_terminal(ns, "git status", broker.kubectl, broker.run)
            self.assertEqual(res["ok"], False)

    def test_auto_deploy_component_classification(self):
        auto_path = Path(__file__).resolve().parents[2] / "k3s" / "auto-deploy" / "kolmogor-u01-auto-deploy.py"
        if not auto_path.is_file():
            self.skipTest("auto-deploy script outside broker container")
        spec = importlib.util.spec_from_file_location("auto_deploy", auto_path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        self.assertEqual(mod.affected_components(["README.md", "Mobile/Kolmogor/Info.plist", "Sources/Computa/App.swift"]), [])
        self.assertEqual(mod.affected_components(["deploy/remote-workspace/accounts/web/chat.js"]), ["accounts"])
        self.assertEqual(mod.affected_components(["deploy/remote-workspace/accounts/gemini-chat.cjs"]), ["broker"])
        self.assertEqual(mod.affected_components(["deploy/remote-workspace/Dockerfile.dev"]), ["dev"])
        self.assertEqual(
            mod.affected_components([
                "deploy/remote-workspace/accounts/chats.mjs",
                "deploy/remote-workspace/accounts/broker.py",
                "deploy/remote-workspace/Dockerfile.dev",
            ]),
            ["accounts", "broker", "dev"],
        )

    def test_macos_runner_flag_validation_and_forwarding(self):
        ns = "kolmogor-ws-u-" + "3" * 40
        with patch.object(broker, "provider_state", return_value=True):
            # macosRunner without workspaceTools must fail closed
            with self.assertRaises(ValueError):
                broker.chat_reply(
                    ns,
                    {"thread": None, "prompt": "hi", "model": "gemini/gemini-4-neon-xhigh", "macosRunner": True},
                    lambda _: None,
                )
            proc = MagicMock()
            proc.__enter__.return_value = proc
            proc.stdin = io.BytesIO()
            proc.stdout = io.BytesIO(
                b'{"status":"completed","thread":"44444444-4444-4444-4444-444444444444","reply":"ok","model":"gemini-4-neon-xhigh"}\n'
            )
            proc.wait.return_value = 0
            proc.poll.return_value = 0
            with patch.object(broker.tool_runner, "dev_runner_enabled", return_value=True), \
                 patch.object(broker.subprocess, "Popen", return_value=proc):
                res = broker.chat_reply(
                    ns,
                    {
                        "thread": None,
                        "prompt": "run swift",
                        "model": "gemini/gemini-4-neon-xhigh",
                        "workspaceTools": True,
                        "macosRunner": True,
                    },
                    lambda _: None,
                )
            self.assertEqual(res["status"], "completed")
            sent_turn = broker.json.loads(proc.stdin.getvalue().decode())
            self.assertTrue(sent_turn["tools"].get("macosRunner"))
            self.assertTrue(sent_turn["tools"].get("devRunner"))

    def test_desktop_parity_large_prompts_replies_and_job_cancellation(self):
        import socket as sockmod
        ns = "kolmogor-ws-u-" + "4" * 40
        large_prompt = "P" * 20_000
        large_reply = "R" * 150_000
        with patch.object(broker, "allocation", return_value=True), patch.object(broker, "provider_state", return_value=True), patch.object(broker.subprocess, "Popen") as launch:
            proc = launch.return_value.__enter__.return_value
            proc.stdin = io.BytesIO()
            proc.stdout = io.BytesIO(
                (broker.json.dumps({"delta": large_reply}) + "\n" +
                 broker.json.dumps({"status": "completed", "thread": "55555555-5555-4555-8555-555555555555", "reply": large_reply}) + "\n").encode()
            )
            proc.wait.return_value = 0
            proc.poll.return_value = 0
            deltas = []
            res = broker.dispatch(ns, "chat", turn={"thread": None, "prompt": large_prompt}, on_delta=deltas.append)
            self.assertEqual(res["status"], "completed")
            self.assertEqual(res["reply"], large_reply)
            self.assertEqual("".join(deltas), large_reply)

        # Tool runner accepts >4KB commands, creates jobs without activeDeadlineSeconds, and cancels cleanly on peer EOF.
        created_jobs = []
        deleted_jobs = []
        big_cmd = "echo " + "z" * 12_000
        def fake_run(args, *, data=None, check=True, timeout=25):
            proc = MagicMock(returncode=0, stdout="")
            if "networkpolicy" in args:
                proc.stdout = broker.json.dumps({"spec": {"podSelector": {"matchLabels": {"app": "workspace-terminal"}}, "policyTypes": ["Ingress", "Egress"]}})
            elif "create" in args:
                created_jobs.append(broker.json.loads(data))
                proc.stdout = "job.batch/chat-command-123\n"
            elif "delete" in args:
                deleted_jobs.append(args)
            elif "logs" in args:
                proc.stdout = broker.json.dumps({"ok": True, "output": "ok"})
            return proc

        with patch.object(broker.tool_runner, "_wait_job", return_value="complete"):
            out = broker.tool_runner.terminal(ns, big_cmd, broker.kubectl, fake_run)
        self.assertEqual(out, {"ok": True, "output": "ok"})
        self.assertEqual(len(created_jobs), 1)
        self.assertNotIn("activeDeadlineSeconds", created_jobs[0]["spec"])
        self.assertEqual(len(deleted_jobs), 1)

        # _wait_job cancels immediately when peer socket closes.
        a, b = sockmod.socketpair()
        try:
            b.close()
            fake_wait = MagicMock()
            fake_wait.poll.return_value = None
            with patch.object(broker.tool_runner.subprocess, "Popen", return_value=fake_wait):
                outcome = broker.tool_runner._wait_job(ns, "job.batch/chat-command-123", broker.kubectl, peer=a)
            self.assertEqual(outcome, "cancelled")
            self.assertTrue(fake_wait.kill.called)
        finally:
            a.close()

    def test_browser_tools_allow_navigation_and_return_structured_failure_on_timeout_or_exit(self):
        ns = "kolmogor-ws-u-" + "5" * 40
        for tool_name, payload in (
            ("browser_navigate", {"tool": "browser_navigate", "tab": "A" * 32, "url": "https://calendar.google.com"}),
            ("browser_scroll", {"tool": "browser_scroll", "tab": "A" * 32, "url": "https://mail.google.com", "direction": "down"}),
            ("browser_wait", {"tool": "browser_wait", "tab": "A" * 32, "url": "https://mail.google.com", "text": "medical"}),
            ("browser_close", {"tool": "browser_close", "tab": "A" * 32}),
        ):
            ok_proc = MagicMock(returncode=0, stdout=broker.json.dumps({"ok": True, "output": f"{tool_name}-ok"}), stderr="")
            with patch.object(broker.tool_runner.subprocess, "run", return_value=ok_proc):
                res = broker.tool_runner.execute(
                    ns, payload, kubectl=broker.kubectl, run=broker.run, container=broker.container, status=lambda: {"providers": {}}
                )
            self.assertEqual(res, {"ok": True, "output": f"{tool_name}-ok"})

        # Timeout returns structured {ok: False, output: ...} instead of raising CalledProcessError/TimeoutExpired.
        with patch.object(broker.tool_runner.subprocess, "run", side_effect=broker.subprocess.TimeoutExpired(cmd=["kubectl"], timeout=90)):
            res = broker.tool_runner.execute(
                ns,
                {"tool": "browser_open", "url": "https://mail.google.com"},
                kubectl=broker.kubectl,
                run=broker.run,
                container=broker.container,
                status=lambda: {"providers": {}},
            )
        self.assertEqual(res["ok"], False)
        self.assertIn("timed out", res["output"])

        # Non-zero exit without JSON stdout also returns structured failure receipt.
        fail_proc = MagicMock(returncode=1, stdout="", stderr="CDP connection refused\n")
        with patch.object(broker.tool_runner.subprocess, "run", return_value=fail_proc):
            res = broker.tool_runner.execute(
                ns,
                {"tool": "browser_read", "tab": "A" * 32, "url": "https://mail.google.com"},
                kubectl=broker.kubectl,
                run=broker.run,
                container=broker.container,
                status=lambda: {"providers": {}},
            )
        self.assertEqual(res["ok"], False)
        self.assertIn("CDP connection refused", res["output"])
