#!/usr/bin/env python3
"""Git-polled automated control-plane deployer for t5810-u01.

Mirrors the Mac mini merge-release architecture: walks first-parent history on
origin/kolmogor, detects changed remote-workspace components (accounts, broker,
dev), builds and runs containerized unit tests via kolmogor-accounts-deploy,
rolls out control-plane on success, and publishes non-secret status to both
/var/lib/kolmogor-auto-deploy/status.json and ConfigMap
kolmogor-control/kolmogor-auto-deploy-status.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time

REPO = "ahmed-ela/kolmogor"
REMOTE = f"https://github.com/{REPO}.git"
BRANCH = "kolmogor"
DEFAULT_STATE = Path("/var/lib/kolmogor-auto-deploy")
DEPLOY_BIN = Path("/usr/local/sbin/kolmogor-accounts-deploy")
RETRY_BACKOFF_SECONDS = 300

BROKER_FILES = {
    "deploy/remote-workspace/Dockerfile.broker",
    "deploy/remote-workspace/accounts/broker.py",
    "deploy/remote-workspace/accounts/tool_runner.py",
    "deploy/remote-workspace/accounts/limits.yaml",
    "deploy/remote-workspace/accounts/tests/test_broker.py",
    "deploy/remote-workspace/k3s/workspace",
    "deploy/remote-workspace/k3s/managed-mcp.json",
}


def affected_components(changed_paths):
    """Return sorted list of components needing rebuild for a set of changed repo paths."""
    comps = set()
    for p in changed_paths:
        if not p:
            continue
        if p == "deploy/remote-workspace/Dockerfile.dev":
            comps.add("dev")
        if p in BROKER_FILES or (
            p.startswith("deploy/remote-workspace/accounts/") and p.endswith(".cjs")
        ) or (
            p.startswith("deploy/remote-workspace/k3s/") and p.endswith(".yaml") and p != "deploy/remote-workspace/k3s/control-plane.yaml"
        ):
            comps.add("broker")
        if (
            p.startswith("deploy/remote-workspace/accounts/web/")
            or p in (
                "deploy/remote-workspace/accounts/Dockerfile",
                "deploy/remote-workspace/accounts/.dockerignore",
                "deploy/remote-workspace/accounts/package.json",
                "deploy/remote-workspace/accounts/package-lock.json",
            )
            or (p.startswith("deploy/remote-workspace/accounts/") and p.endswith(".mjs"))
            or (p.startswith("deploy/remote-workspace/accounts/tests/") and p.endswith(".mjs"))
        ):
            comps.add("accounts")
        if p == "deploy/remote-workspace/k3s/control-plane.yaml":
            # Manifest-only change (or paired with accounts/broker changes).
            comps.add("accounts")
    return sorted(comps)


def output(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def save_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def publish_configmap(status_payload):
    cm = {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": {
            "name": "kolmogor-auto-deploy-status",
            "namespace": "kolmogor-control",
        },
        "data": {
            "status.json": json.dumps(status_payload, indent=2) + "\n",
        },
    }
    subprocess.run(
        ["k3s", "kubectl", "apply", "-f", "-"],
        input=json.dumps(cm),
        text=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )


def run_once(state_dir, *, force=False):
    state_dir = Path(state_dir)
    state_dir.mkdir(parents=True, exist_ok=True)
    lock_path = state_dir / "lock"
    with lock_path.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return

        checkout = state_dir / "source"
        if not checkout.exists():
            subprocess.run(
                ["git", "clone", "--no-checkout", "--single-branch", "-b", BRANCH, REMOTE, str(checkout)],
                check=True,
            )
        if output("git", "remote", "get-url", "origin", cwd=checkout) != REMOTE:
            raise RuntimeError("Unexpected auto-deploy checkout remote")

        git = lambda *args: output("git", *args, cwd=checkout)
        git("fetch", "--quiet", "origin", f"refs/heads/{BRANCH}:refs/remotes/origin/{BRANCH}")
        head = git("rev-parse", f"origin/{BRANCH}")

        checkpoint_path = state_dir / "checkpoint.json"
        status_path = state_dir / "status.json"
        trigger_path = state_dir / "trigger"
        requested = force or trigger_path.exists()
        if trigger_path.exists():
            trigger_path.unlink()

        def set_status(stage, commit, components=None, error=None, built=None):
            payload = {
                "repo": REPO,
                "branch": BRANCH,
                "commit": commit,
                "stage": stage,
                "components": components or [],
                "updatedAt": int(time.time()),
                **({"built": built} if built else {}),
                **({"error": error} if error else {}),
            }
            save_json(status_path, payload)
            publish_configmap(payload)
            return payload

        if not checkpoint_path.exists():
            # First bootstrap: record current origin/kolmogor as baseline without a surprise rebuild.
            save_json(checkpoint_path, {"cursor": head})
            set_status("initialized", head)
            print(f"Initialized checkpoint at {head}", flush=True)
            return

        record = json.loads(checkpoint_path.read_text(encoding="utf-8"))
        cursor = record["cursor"]
        history = git("rev-list", "--first-parent", "--reverse", f"origin/{BRANCH}").splitlines()
        if cursor not in history:
            save_json(checkpoint_path, {"cursor": head})
            set_status("rebased_checkpoint", head)
            return
        pending = history[history.index(cursor) + 1:]
        if not pending:
            if requested:
                set_status("caught_up", cursor)
            return

        target = pending[-1]
        failed_commit = record.get("failedCommit")
        if not requested and failed_commit == target and time.time() < record.get("retryAfter", 0):
            return

        changed = [
            p for p in git("-c", "core.quotepath=false", "diff", "--name-only", cursor, target).splitlines()
            if p
        ]
        components = affected_components(changed)
        if not components:
            save_json(checkpoint_path, {"cursor": target})
            set_status("skipped", target, components=[])
            print(f"Skipped {target} (no remote-workspace control-plane changes)", flush=True)
            return

        set_status("deploying", target, components=components)
        git("checkout", "--quiet", "--force", "--detach", target)
        git("clean", "-fdq")
        log_path = state_dir / f"{target[:12]}.log"
        try:
            proc = subprocess.run(
                [str(DEPLOY_BIN), "sync-repo", str(checkout), "--components", ",".join(components)],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            log_path.write_text(proc.stdout or "", encoding="utf-8")
            if proc.returncode != 0:
                tail = "\n".join((proc.stdout or "").splitlines()[-25:])
                raise RuntimeError(f"sync-repo exited {proc.returncode}:\n{tail}")
            built = None
            for line in (proc.stdout or "").splitlines():
                if line.startswith("SYNC_REPO_OK "):
                    try:
                        built = json.loads(line.split(" ", 1)[1])
                    except Exception:
                        pass
            save_json(checkpoint_path, {"cursor": target})
            set_status("deployed", target, components=components, built=built)
            print(f"Deployed {target} components={components} built={built}", flush=True)
        except Exception as exc:
            err_msg = str(exc)[-2000:]
            save_json(checkpoint_path, {
                "cursor": cursor,
                "failedCommit": target,
                "retryAfter": time.time() + RETRY_BACKOFF_SECONDS,
            })
            set_status("failed", target, components=components, error=err_msg)
            print(f"Auto-deploy failed for {target}: {err_msg}", file=sys.stderr, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", default=str(DEFAULT_STATE))
    parser.add_argument("--force", action="store_true")
    args = parser.parse_args()
    run_once(args.state, force=args.force)


if __name__ == "__main__":
    main()
