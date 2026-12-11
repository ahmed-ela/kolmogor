"""Embed the verified Chromium components before Developer ID signing, or build a local preview."""
import argparse
import plistlib
import shutil
import subprocess
import tempfile
from pathlib import Path

repo = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser()
parser.add_argument("work", type=Path)
parser.add_argument("destination", type=Path)
mode = parser.add_mutually_exclusive_group()
mode.add_argument("--probe", action="store_true")
mode.add_argument("--release-input", action="store_true", help="Stage a freshly built Xcode product for re-signing")
args = parser.parse_args()
name = "Kolmogor Passkey Probe" if args.probe else "Kolmogor Passkey Preview"
bundle_id = "com.ahmedelamin.Kolmogor." + ("PhoneProbe" if args.probe else "PhonePreview")
app = args.destination / (name + ".app")
if args.release_input:
    name = "Kolmogor"
    app = args.destination / "Kolmogor.app"
    bundle_id = "com.ahmedelamin.LocalCodex"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if (info["CFBundleIdentifier"] != bundle_id or info["CFBundleExecutable"] != name
            or not info.get("NSBluetoothAlwaysUsageDescription")):
        raise ValueError("Expected the public Kolmogor Xcode product with Bluetooth usage text")
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
    metadata = subprocess.check_output(["codesign", "-dv", app], stderr=subprocess.STDOUT)
    if b"Signature=adhoc" not in metadata:
        raise ValueError("Refusing to change an installed or distribution-signed app")
sdk = args.work / "sdk"
products = repo / ".build/debug"


def sign(path, role=None):
    options = []
    if args.release_input:
        options += ["--options", "runtime"]
        if role in ("Renderer", "GPU"):
            options += ["--entitlements", repo / "Config/ChromiumJIT.entitlements"]
        elif path == app:
            options += ["--entitlements", repo / "Config/Kolmogor.entitlements"]
    subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", *options, path], check=True)


def bundle(path, label, identifier, binary, **more):
    item = path / "Contents"
    (item / "MacOS").mkdir(parents=True)
    shutil.copy2(binary, item / "MacOS" / label)
    data = dict(CFBundleName=label, CFBundleDisplayName=label, CFBundleExecutable=label,
                CFBundleInfoDictionaryVersion="6.0", CFBundleIdentifier=identifier,
                CFBundleShortVersionString="0.1.0", CFBundleVersion="1", CFBundlePackageType="APPL",
                LSMinimumSystemVersion="14.0", LSFileQuarantineEnabled=True,
                LSEnvironment={"MallocNanoZone": "0"}, NSSupportsAutomaticGraphicsSwitching=True, **more)
    (item / "Info.plist").write_bytes(plistlib.dumps(data))
    return item


if args.release_input:
    contents = app / "Contents"
    resources = contents / "Resources"
    helpers = contents / "Helpers"
    helpers.mkdir(exist_ok=True)
    binary = "kolmogor-phone-passkeys"
    shutil.copy2(args.work / binary, helpers / binary)
    sign(helpers / binary)
    source = resources / "PhonePasskeys"
    source.mkdir()
    for item in ("NOTICE", "transport.crate", "transport.patch", "hybrid-test.rs", "prepare.py"):
        shutil.copy2(repo / "Runtime/PhonePasskeys" / item, source / item)
else:
    contents = bundle(app, name, bundle_id, products / "Kolmogor",
                      NSPrincipalClass="KPApplication", NSHighResolutionCapable=True,
                      CFBundleIconFile="AppIcon.icns",
                      NSBluetoothAlwaysUsageDescription="Use Bluetooth to confirm your phone is nearby during passkey sign-in.")
    resources = contents / "Resources"
    resources.mkdir()
    with tempfile.TemporaryDirectory(dir=args.work) as tmp:
        icons = Path(tmp) / "AppIcon.iconset"
        icons.mkdir()
        for png in (repo / "Sources/Computa/Assets.xcassets/AppIcon.appiconset").glob("*.png"):
            shutil.copy2(png, icons)
        subprocess.run(["iconutil", "-c", "icns", icons, "-o", resources / "AppIcon.icns"], check=True)
    shutil.copytree(products / "Kolmogor_Computa.bundle", resources / "Kolmogor_Computa.bundle")
shutil.copy2(sdk / "CREDITS.html", resources / "Chromium-CREDITS.html")
shutil.copy2(sdk / "LICENSE.txt", resources / "CEF-LICENSE.txt")
frameworks = contents / "Frameworks"
framework = frameworks / "Chromium Embedded Framework.framework"
shutil.copytree(sdk / "Release" / framework.name, framework, symlinks=True)
for library in (framework / "Libraries").glob("*.dylib"):
    sign(library)
sign(framework)
for role in ("", "Alerts", "Renderer", "GPU"):
    label = name + " Helper" + (f" ({role})" if role else "")
    identifier = bundle_id + ".helper" + (f".{role.lower()}" if role else "")
    helper = frameworks / (label + ".app")
    bundle(helper, label, identifier, args.work / "Helper", LSUIElement=True)
    sign(helper, role)
sign(app)
subprocess.run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", app], check=True)
print(app)
