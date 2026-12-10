#!/bin/bash
# Build an isolated preview, or the verified components for the Mac release.
set -euo pipefail
cd "$(dirname "$0")/../.."
src="$PWD/Scripts/PhonePasskeyPreview"
release=0
if [[ "${1:-}" == --release-components ]]; then
  [[ $# == 3 && -z "${KP_LOOPBACK_PORT:-}" ]] || exit 2
  release=1
  shift
fi
work="${1:-$PWD/.build/phone-passkey-sdk}"
dest="${2:-$PWD/.build/phone-preview}"
mkdir -p "$work" "$dest" Sources/Computa/Resources/AgentRuntime
work=$(cd "$work" && pwd)
dest=$(cd "$dest" && pwd)
[[ "$(uname -m)" == arm64 ]] || { echo "Requires Apple Silicon" >&2; exit 1; }
sdk="$work/sdk"
archive="$work/cef-minimal.tar.xz"
sha=f291e1b93b4ed514fb44882061d5f68082bb6e45eedb3e99767120d859df8331
if (( release )); then
  # Rebuild from a checked archive, never from a previous job's extracted files.
  archive="$dest/$sha.tar.xz"
  [[ ! -e "$sdk" && ! -e "$work/wrapper" ]] || exit 2
fi
if [[ ! -f "$archive" ]]; then
  url='https://cef-builds.spotifycdn.com/cef_binary_156.0.34%2Bg69a489b%2Bchromium-156.0.8078.129_macosarm64_minimal.tar.xz'
  curl --fail --retry 3 --location --proto '=https' --proto-redir '=https' "$url" -o "$archive.part"
  mv "$archive.part" "$archive"
fi
echo "$sha  $archive" | shasum -a 256 --check
if [[ ! -f "$sdk/README.txt" ]]; then
  mkdir -p "$sdk"
  tar -xJf "$archive" --strip-components=1 -C "$sdk"
fi
if (( release )); then
  # The launch agent may store large archives on removable storage. Build
  # tools and ephemeral test executables should only need a local directory.
  staging="$work"
  local_build=$(mktemp -d /private/tmp/kolmogor-cef.XXXXXXXX)
  trap 'rm -rf -- "$local_build"' EXIT
  mkdir -p "$local_build/sdk/Release"
  cp -R "$sdk"/{CMakeLists.txt,cmake,include,libcef_dll} "$local_build/sdk/"
  cp -R "$src" "$local_build/source"
  cd "$local_build"
  src="$local_build/source"
  work="$local_build"
  sdk="$local_build/sdk"
fi
cmake -S "$sdk" -B "$work/wrapper" -DCMAKE_BUILD_TYPE=Release -DPROJECT_ARCH=arm64 \
  -DUSE_SANDBOX=ON -DCMAKE_OSX_ARCHITECTURES=arm64
cmake --build "$work/wrapper" --target libcef_dll_wrapper --parallel 6
lib="$work/wrapper/libcef_dll_wrapper/libcef_dll_wrapper.a"
flags=(-std=c++20 -DNDEBUG -DCEF_USE_SANDBOX -fno-rtti -fno-exceptions -mmacosx-version-min=14.0 -O2 -I"$sdk")
clang++ "${flags[@]}" "$src/Helper.cc" "$lib" -framework Cocoa -framework IOSurface -o "$work/Helper"
pack=("$work" "$dest")
mode=site
if (( release )); then
  flags+=(-DKP_RELEASE)
  mode=release
fi
if [[ -n "${KP_LOOPBACK_PORT:-}" ]]; then
  [[ "$KP_LOOPBACK_PORT" =~ ^[1-9][0-9]{3,4}$ ]] && (( KP_LOOPBACK_PORT >= 1024 && KP_LOOPBACK_PORT <= 65535 )) || exit 2
  flags+=("-DKP_LOOPBACK_PORT=$KP_LOOPBACK_PORT")
  pack+=(--probe)
  mode="probe-$KP_LOOPBACK_PORT"
fi
clang++ "${flags[@]}" -fobjc-arc "$src/NavigationTests.mm" "$lib" -framework Cocoa -framework IOSurface \
  -o "$work/NavigationTests-$mode"
if (( release )); then
  # Use a local copy for the parser test. Keep the verified distribution
  # untouched in staging for packaging and Developer ID signing.
  cp -R "$staging/sdk/Release/Chromium Embedded Framework.framework" "$sdk/Release/"
fi
"$work/NavigationTests-$mode" "$sdk/Release/Chromium Embedded Framework.framework/Chromium Embedded Framework"
# Content-address the external object so SwiftPM relinks even on an incremental build.
obj="$work/$mode-$(cat "$src/PhoneBrowser.mm" "$src/PhoneBrowser.h" | shasum -a 256 | cut -c1-20).o"
clang++ "${flags[@]}" -fobjc-arc -c "$src/PhoneBrowser.mm" -o "$obj"
if (( release )); then
  mkdir -p "$staging/wrapper/libcef_dll_wrapper"
  cp "$lib" "$staging/wrapper/libcef_dll_wrapper/"
  cp "$work/Helper" "$staging/"
  cp "$obj" "$staging/PhoneBrowser.o"
  exit 0
fi
swift build --jobs 6 -Xswiftc -DKOLMOGOR_PHONE_PASSKEYS -Xswiftc -I -Xswiftc "$src" \
  -Xlinker "$obj" -Xlinker "$lib" -Xlinker -lc++ -Xlinker -framework -Xlinker IOSurface
python3 "$src/package.py" "${pack[@]}"
