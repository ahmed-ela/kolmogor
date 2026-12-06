#!/usr/bin/env python3
"""Request or inspect GUI releases from the signing user's SSH session."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import subprocess
import time

LABELS = {"ios": "wtf.computa.ios-merge-release", "mac": "wtf.computa.merge-release"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=LABELS)
    parser.add_argument("action", choices=["trigger", "status", "watch"])
    opts = parser.parse_args()
    label = LABELS[opts.platform]
    plist = Path.home() / "Library/LaunchAgents" / (label + ".plist")
    config = plistlib.loads(plist.read_bytes())
    state = Path(config["ProgramArguments"][-1])
    marker = "ios-release-service" if opts.platform == "ios" else "release-service"
    if not (state / marker).is_file() or state.stat().st_uid != os.getuid():
        raise SystemExit("Signing state unavailable. Check the mounted release volume and SSH account.")
    trigger = state / "trigger"
    if opts.action == "trigger":
        trigger.touch(mode=0o600)
        # SSH may lack GUI bootstrap access. The durable request is sufficient.
        subprocess.run(["launchctl", "kickstart", f"gui/{os.getuid()}/{label}"], capture_output=True)
        print(f"Queued {trigger}. The GUI worker checks every minute.")
        return
    print(f"Service: {label}\nState: {state}\nWorker log: {config['StandardOutPath']}", flush=True)
    prior = None
    while True:
        result = {"queued": trigger.exists()}
        for name in ("checkpoint", "status"):
            path = state / (name + ".json")
            if path.exists():
                result[name] = json.loads(path.read_text())
        commit = result.get("status", {}).get("commit")
        if commit and result["status"].get("stage") != "skipped":
            result["log"] = str(state / (commit + ".log"))
        if result != prior:
            print(json.dumps(result, indent=2), flush=True)
            prior = result
        if opts.action == "status":
            return
        time.sleep(3)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
