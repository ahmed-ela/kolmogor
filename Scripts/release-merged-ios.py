#!/usr/bin/env python3
"""Release the checked-out Mobile tree. Called only by the GUI signing worker."""
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
PROJECT = ["xcodebuild", "-project", "Mobile/KolmogorMobile.xcodeproj", "-scheme", "Kolmogor", "-jobs", "2"]


def save(path, value):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(value, sort_keys=True) + "\n")
    tmp.replace(path)


def read(*args):
    return subprocess.check_output(args, text=True, timeout=120).strip()


def apple(config, version, number, notes="", expected_id=""):
    return json.loads(subprocess.check_output(
        ["/usr/bin/ruby", HERE / "testflight-pilot.rb", config, version, number, expected_id],
        input=notes, text=True, timeout=180))


def notes_for(version, number):
    # Optional release copy belongs to the merged source, never to an SSH request.
    file = Path("Mobile/TestFlight") / f"{version}-{number}.txt"
    if file.is_file() and file.resolve().is_relative_to(Path("Mobile").resolve()):
        notes = file.read_text().strip()
        if not 1 <= len(notes) <= 4000:
            raise ValueError("TestFlight notes must be 1–4000 characters")
        return notes
    if (version, number) == ("0.7.0", "8"):
        return ("Try live voice dictation with the microphone button. You can take a photo or choose one "
                "from your library for an agent’s profile. Approve a saved login with Face ID and play "
                "media inline. The keyboard toolbar is gone, leaving more room for your conversation.")
    return f"Please test Kolmogor {version} ({number}) on your device and report any issues through TestFlight."


def ready(result):
    return (result.get("processing") == "VALID" and result.get("expired") is False
            and result.get("internalBuildState") == "IN_BETA_TESTING"
            and result.get("group") == "Kolmogor Pilot" and result.get("notesVerified") is True)


def check_build(result, receipt, tree, number):
    if receipt and receipt["tree"] != tree:
        raise RuntimeError("Mobile changed since upload. Bump the iOS build number before releasing")
    if result.get("id"):
        if not receipt or (receipt.get("id") and receipt["id"] != result["id"]):
            raise RuntimeError("Apple build has no matching local upload receipt. Check provenance and bump the build")
        if result["expired"] or result["processing"] in ("FAILED", "INVALID"):
            raise RuntimeError(f"Apple rejected or expired this build: {result}. Bump the iOS build")
    elif not receipt and result["highest"] >= int(number):
        raise RuntimeError("Use an iOS build number higher than the last TestFlight upload")


def build_and_upload(config, job, receipt_path, receipt, stage):
    settings = json.loads(config.read_text())
    key = Path(settings["key"])
    kid = re.fullmatch(r"AuthKey_([A-Z0-9]+)\.p8", key.name)[1]
    options = config.with_name("UploadOptions.plist")
    export = plistlib.loads(options.read_bytes())
    if (export.get("destination") != "upload" or export.get("method") != "app-store-connect"
            or export.get("manageAppVersionAndBuildNumber") is not False or export.get("teamID") != "MSMG8CJLB3"):
        raise ValueError("Expected Kolmogor App Store Connect upload with version management disabled")
    device = settings["simulator"]
    stage("testing")
    try:
        subprocess.run([*PROJECT, "-destination", "platform=iOS Simulator,id=" + device,
                        "-derivedDataPath", job / "tests", "-parallel-testing-enabled", "NO",
                        "-only-testing:KolmogorTests", "test"], check=True, timeout=1200)
    finally:
        stopped = subprocess.run(["xcrun", "simctl", "shutdown", device], timeout=60, capture_output=True, text=True)
        if stopped.returncode and "current state: Shutdown" not in stopped.stderr:
            print("Simulator shutdown warning:", stopped.stderr, flush=True)
    shutil.rmtree(job / "tests")
    stage("archiving")
    archive = job / "Kolmogor.xcarchive"
    subprocess.run([*PROJECT, "-configuration", "Release", "-destination", "generic/platform=iOS",
                    "-archivePath", archive, "-derivedDataPath", job / "archive-dd", "archive"],
                   check=True, timeout=1800)
    stage("verifying archive")
    subprocess.run(["bun", "Scripts/version.ts", "ios", "verify-archive", archive], check=True, timeout=60)
    stage("uploading")
    # Record the attempt before Xcode can send bytes. A lost response must reconcile with Apple first.
    receipt.update(attempt=time.time(), uploaded=False)
    save(receipt_path, receipt)
    subprocess.run(["xcodebuild", "-exportArchive", "-archivePath", archive, "-exportOptionsPlist", options,
                    "-exportPath", job / "distribution", "-allowProvisioningUpdates",
                    "-authenticationKeyPath", key, "-authenticationKeyID", kid,
                    "-authenticationKeyIssuerID", settings["issuer"]], check=True, timeout=2700)
    receipt["uploaded"] = True
    save(receipt_path, receipt)


def release(state, config):
    commit = read("git", "rev-parse", "HEAD")
    tree = read("git", "rev-parse", "HEAD:Mobile")
    version, number = re.fullmatch(r"Kolmogor iOS (\d+\.\d+\.\d+) \((\d+)\)",
                                   read("bun", "Scripts/version.ts", "ios", "check")).groups()
    notes = notes_for(version, number)
    info = dict(commit=commit, tree=tree, version=version, build=number)

    def stage(name):
        print(time.strftime("%Y-%m-%d %H:%M:%S"), version, number, name, flush=True)
        save(state / "status.json", dict(info, stage=name, updated=time.time()))

    stage("checking App Store Connect")
    path = state / f"upload-{version}-{number}.json"
    receipt = json.loads(path.read_text()) if path.exists() else {}
    result = apple(config, version, number)
    check_build(result, receipt, tree, number)
    if not result.get("id") and not receipt.get("uploaded") and time.time() - receipt.get("attempt", 0) >= 1800:
        job = state / "job"
        job.mkdir()
        receipt = info.copy()
        try:
            build_and_upload(config, job, path, receipt, stage)
        finally:
            shutil.rmtree(job)
    stage("waiting for Apple processing and Pilot")
    deadline = time.monotonic() + 3600
    while time.monotonic() < deadline:
        result = apple(config, version, number, notes, receipt.get("id", ""))
        print(time.strftime("%H:%M:%S"), result, flush=True)
        check_build(result, receipt, tree, number)
        if result.get("id"):
            receipt.update(id=result["id"], uploaded=True)
            save(path, receipt)
        if ready(result):
            info.update(result)
            stage("verified")
            return
        if not result.get("id") and not receipt.get("uploaded") and time.time() - receipt["attempt"] >= 1800:
            raise RuntimeError("No Apple record after interrupted export. Retry will rebuild")
        time.sleep(30)
    raise TimeoutError("Apple did not confirm TestFlight availability within an hour. Retry will reconcile")


if __name__ == "__main__":
    if read("launchctl", "managername") != "Aqua":
        sys.exit("Use the GUI LaunchAgent trigger")
    release(Path(sys.argv[1]), HERE / "config.json")
