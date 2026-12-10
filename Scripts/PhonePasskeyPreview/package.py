"""Assemble an Apple Silicon, ad hoc local preview from a fresh SwiftPM build."""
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
parser.add_argument("--probe", action="store_true")
args = parser.parse_args()
name = "Kolmogor Passkey Probe" if args.probe else "Kolmogor Passkey Preview"
bundle_id = "com.ahmedelamin.Kolmogor." + ("PhoneProbe" if args.probe else "PhonePreview")
app = args.destination / (name + ".app")
sdk = args.work / "sdk"
products = repo / ".build/debug"


def sign(path):
    subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", path], check=True)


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
    sign(helper)
sign(app)
subprocess.run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", app], check=True)
print(app)
