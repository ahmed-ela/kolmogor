"""Materialize a digest-checked transport in ignored build storage, never edit Cargo's cache."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent
VERSION = "webauthn-authenticator-rs-0.6.3"
SHA256 = "5851f452b05ff00143879f4bd637277675163efe8fd7685b0743b62039f7b5b4"
ARCHIVE = ROOT / "transport.crate"
if not ARCHIVE.exists():
    with tempfile.NamedTemporaryFile(dir=ROOT) as download:
        subprocess.run(["curl", "--proto", "=https", "--fail", "--retry", "3", "--silent", "--show-error",
                    f"https://static.crates.io/crates/webauthn-authenticator-rs/{VERSION}.crate",
                    "--output", download.name], check=True)
        if hashlib.sha256(download.read()).hexdigest() != SHA256:
            raise SystemExit("Unexpected phone transport archive")
        shutil.copyfile(download.name, ARCHIVE)
if hashlib.sha256(ARCHIVE.read_bytes()).hexdigest() != SHA256:
    raise SystemExit("Unexpected phone transport archive")
with tempfile.TemporaryDirectory(dir=ROOT) as directory:
    with tarfile.open(ARCHIVE) as bundle:
        for item in bundle:
            if not item.isfile() or not item.name.startswith(VERSION + "/") or ".." in Path(item.name).parts:
                raise SystemExit("Unexpected archive layout")
            bundle.extract(item, directory)
    source = Path(directory) / VERSION
    subprocess.run(["/usr/bin/patch", "-p1", "-F0", "-i", ROOT / "transport.patch"], cwd=source, check=True)
    # Only Cargo dev-dependencies enable this offline transport test.
    manifest = source / "Cargo.toml"
    manifest.write_text(manifest.read_text().replace("[features]\n", "[features]\nkolmogor-tests = []\n", 1))
    with (source / "src/cable/mod.rs").open("a") as module:
        module.write("\n" + (ROOT / "hybrid-test.rs").read_text())
    destination = ROOT / "transport"
    if destination.exists():
        shutil.rmtree(destination)
    source.rename(destination)
