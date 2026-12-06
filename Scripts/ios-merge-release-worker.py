#!/usr/bin/env python3
"""Poll the trusted first-parent branch and release through a GUI LaunchAgent."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import time
import uuid

REPO = "ahmed-ela/kolmogor"
REMOTE = f"https://github.com/{REPO}.git"
BRANCH = "kolmogor"
LABEL = "wtf.computa.ios-merge-release"
SERVICE = Path.home() / "Library/Application Support/ComputaIOSRelease"
HERE = Path(__file__).resolve().parent


def save(path, value):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(value, sort_keys=True) + "\n")
    temp.replace(path)


def report(commit, status, message, url=None):
    args = ["gh", "api", "-X", "POST", f"repos/{REPO}/statuses/{commit}", "-f", f"state={status}",
            "-f", "context=Kolmogor / iOS TestFlight", "-f", f"description={message}"]
    if url:
        args += ["-f", f"target_url={url}"]
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL, timeout=60)


def private(path):
    if path.is_symlink() or not path.is_dir() or path.stat().st_uid != os.getuid() or path.stat().st_mode & 0o077:
        raise RuntimeError(f"Expected a private signing directory: {path}")


def run(state):
    private(state)
    source = state / "source"
    if not (state / "ios-release-service").is_file() or source.is_symlink():
        raise RuntimeError("Expected a dedicated iOS release checkout")
    with (state / "lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        poll(state, source)


def poll(state, source):
    os.umask(0o022)
    job = state / "job"
    if job.exists():
        shutil.rmtree(job)  # abandoned by an interrupted launchd job
    if not source.exists():
        subprocess.run(["git", "clone", "--no-checkout", "--single-branch", "--no-tags", "-b", BRANCH,
                        REMOTE, source], check=True, timeout=900)

    def git(*args):
        return subprocess.check_output(["git", *args], cwd=source, text=True, timeout=300).strip()

    if git("remote", "get-url", "origin") != REMOTE:
        raise RuntimeError("Unexpected release remote")
    git("fetch", "-q", "--no-tags", "origin", f"refs/heads/{BRANCH}:refs/remotes/origin/{BRANCH}")
    tip = git("rev-parse", f"origin/{BRANCH}")
    checkpoint = state / "checkpoint.json"
    record = json.loads(checkpoint.read_text())
    cursor = record["cursor"]
    request = state / "trigger"
    active = state / "requested"
    if request.exists():
        request.replace(active)
        record.pop("retryAfter", None)
    forced = active.exists()
    if cursor == tip and not forced:
        return
    history = git("rev-list", "--first-parent", "--reverse", tip).splitlines()
    pending = history[history.index(cursor) + 1:]
    changed = [sha for sha in pending if git("diff", "--name-only", sha + "^", sha, "--", "Mobile/")]
    if not forced and not changed:
        for sha in pending:
            report(sha, "success", "Skipped iOS TestFlight (no Mobile changes)")
        save(checkpoint, dict(record, cursor=tip))
        save(state / "status.json", dict(commit=tip, stage="skipped", updated=time.time()))
        print("Skipped through", tip, flush=True)
        return
    target = tip if forced else changed[-1]
    if record.get("failedCommit") == target and time.time() < record.get("retryAfter", 0):
        return
    log = state / f"{target}.log"
    status = state / "status.json"
    try:
        print("Starting", target, log, flush=True)
        save(status, dict(commit=target, stage="starting", updated=time.time()))
        save(checkpoint, {"cursor": cursor, "runningCommit": target})
        report(target, "pending", "Checking Kolmogor iOS for TestFlight")
        git("checkout", "-q", "--detach", "--force", target)
        git("clean", "-ffdxq")
        with log.open("a") as stream:
            subprocess.run([sys.executable, "-u", HERE / "release-merged-ios.py", state], cwd=source,
                           check=True, stdout=stream, stderr=subprocess.STDOUT)
        verified = json.loads(status.read_text())
        if verified["commit"] != target or verified["stage"] != "verified":
            raise RuntimeError("No verification receipt for this commit")
        title = f"iOS {verified['version']} ({verified['build']}) in Kolmogor Pilot"
        report(target, "success", title, verified["url"])
        for sha in pending:
            if sha != target:
                if sha in changed:
                    report(sha, "success", "Superseded by " + title, verified["url"])
                else:
                    report(sha, "success", "Skipped iOS TestFlight (no Mobile changes)")
        save(checkpoint, {"cursor": tip, "lastRelease": target})
        active.unlink(missing_ok=True)
        print(title, verified["url"], flush=True)
    except Exception:
        save(checkpoint, {"cursor": cursor, "failedCommit": target, "retryAfter": time.time() + 600})
        previous = json.loads(status.read_text()) if status.exists() else {}
        save(status, dict(previous, stage="failed", failedAt=previous.get("stage"), updated=time.time()))
        report(target, "failure", "iOS TestFlight failed on signing Mac. See per-commit log")
        raise


def install(args):
    config = json.loads(args.config.read_text())
    config["simulator"] = str(uuid.UUID(args.simulator)).upper()
    options = args.options.read_bytes()
    state = args.state.expanduser().absolute()
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    private(state)
    marker = state / "ios-release-service"
    if any(state.iterdir()) and not marker.is_file():
        raise RuntimeError("Choose an empty dedicated iOS release directory")
    SERVICE.mkdir(mode=0o700, parents=True, exist_ok=True)
    private(SERVICE)
    domain = f"gui/{os.getuid()}"
    agent = Path.home() / "Library/LaunchAgents" / (LABEL + ".plist")
    agent.parent.mkdir(exist_ok=True, parents=True)
    if subprocess.run(["launchctl", "print", f"{domain}/{LABEL}"], capture_output=True).returncode == 0:
        raise RuntimeError("Check for active work and bootout the idle service before upgrading")
    marker.touch()
    if not (state / "checkpoint.json").exists():
        save(state / "checkpoint.json", {"cursor": args.cursor})
    for file in ("ios-merge-release-worker.py", "release-merged-ios.py", "testflight-pilot.rb", "release-control.py"):
        shutil.copyfile(HERE / file, SERVICE / file)
    save(SERVICE / "config.json", config)
    (SERVICE / "UploadOptions.plist").write_bytes(options)
    env = {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
           "GIT_TERMINAL_PROMPT": "0", "GH_PROMPT_DISABLED": "1"}
    log = str(SERVICE / "worker.log")
    agent.write_bytes(plistlib.dumps(dict(Label=LABEL, RunAtLoad=True, StartInterval=60, ProcessType="Standard",
        ProgramArguments=["/usr/bin/python3", "-u", str(SERVICE / "ios-merge-release-worker.py"), "run", str(state)],
        EnvironmentVariables=env, StandardOutPath=log, StandardErrorPath=log)))
    if args.trigger:
        (state / "trigger").touch()
    subprocess.run(["launchctl", "bootstrap", domain, agent], check=True)


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("run").add_argument("state", type=Path)
    setup = commands.add_parser("install")
    setup.add_argument("state", type=Path)
    setup.add_argument("--config", type=Path, required=True)
    setup.add_argument("--options", type=Path, required=True)
    setup.add_argument("--simulator", required=True)
    setup.add_argument("--cursor", required=True, help="last processed first-parent SHA")
    setup.add_argument("--trigger", action="store_true", help="release current tip immediately")
    args = parser.parse_args()
    if args.command == "install":
        install(args)
    elif os.environ.get("XPC_SERVICE_NAME") == LABEL:
        run(args.state)
    else:
        sys.exit("Use the GUI LaunchAgent trigger")
