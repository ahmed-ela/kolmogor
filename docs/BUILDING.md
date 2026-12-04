# Building Kolmogor from source

## Packaging status

The Kolmogor repository is
[`ahmed-ela/kolmogor`](https://github.com/ahmed-ela/kolmogor), with product site
[kolmogor.com](https://kolmogor.com). The shipping Xcode project and scheme are named Kolmogor. The Swift module and its source directory retain their original names.
The earlier Computa release build, signed DMG, mounted-installer migration from
the legacy app, and startup on the existing Mac passed. The checked pre-existing data
remained byte-identical before launch. See [the distribution checkpoint](DISTRIBUTION.md)
for scope and artifact identity; clean-Mac, stream/final-answer and controlled
OS-process Stop validation remain open.

The source-install entry point builds the pinned Rust engine, native app and
WebUI, then prepares app-owned headless MLX serving. Orchestration and rollback
have deterministic tests. **A full clean-machine installation has not yet
been verified.**
This is a source-build workflow, not a notarized prebuilt distribution.
See [the measured packaging validation](SOURCE-INSTALL-VALIDATION.md) for checks
that passed and the remaining clean-machine qualification limits.

## Requirements

- Apple Silicon Mac (arm64), macOS 14 or later. Intel and Linux builds are not
  supported by the pinned agent-runtime packaging route.
- Full Xcode with Swift 6.2 or later, selected with Xcode's command-line tools
  setting. Command Line Tools alone are insufficient. Open Xcode and complete
  its first-launch setup before building.
- Git, XcodeGen, Bun 1.3.5 or later, Rustup with Rust **1.95.0**, and `uv`.
  Install these explicitly through their official installation instructions or
  your preferred package manager. Setup does not run Homebrew, `sudo`, install
  global packages, accept an Xcode license, or change the selected Xcode.
- Internet access for pinned upstream Rust source, Cargo crates, frozen Bun
  dependencies, and the private Python environment. Allow roughly 35–50 GB
  free space for an initial Rust/Xcode build and its caches. This is a planning
  estimate, not a measured clean-machine peak.
- Optional Qwen 3.5 4B MLX 4-bit weights: approximately **3.06 GB** of model
  files, separate from the app and build caches. Runtime RAM requirements are
  larger than the weight size; 16 GB or more unified memory is recommended.

Rust's broader workspace test suite can need additional SDKs. The packaged
`codex-app-server` normal/build dependency graph does **not** require GStreamer;
do not install the full multimedia stack merely to build this application.
The normal pinned arm64 build compiles AWS-LC, SQLite, zstd, bzip2 and lzma from
bundled sources with Xcode's C toolchain; protoc is vendored. External CMake,
pkg-config and system copies of those libraries are not baseline requirements.
Custom Cargo features or environment overrides can change those requirements.

No LM Studio, Node.js, npm, installed Codex application, author signing
certificate, or author account is required for the default local build. Bun builds the
Octane frontend; macOS WebKit renders it. The owned Rust App Server is built
from the exact upstream commit and checksum-locked local patch described in
[`Runtime/README.md`](../Runtime/README.md). Its source is not a prebuilt binary
copied from another app.

## Checkout and setup

```sh
git clone https://github.com/ahmed-ela/kolmogor.git
cd kolmogor
./Scripts/setup.sh --check
./Scripts/setup.sh --download-model
```

This default ad-hoc-signed build supports local chat and native app
Accessibility, subject to normal macOS permissions. No Apple signing account
is required for a local build.

If you already have your own Apple code-signing identity installed, build with:

```sh
./Scripts/setup.sh --download-model --signing-identity 'Apple Development: Your Name (YOURTEAMID)'
```

Replace that entire example certificate name with your exact installed
identity, or use its 40-character SHA-1 fingerprint. Setup validates it before
building, signs the app with it, and verifies the Apple trust
chain before installation. It does not create an Apple account, enroll in a
paid program, import credentials, or approve Keychain prompts. A self-signed
certificate with an Apple-like name is not accepted as that trust anchor.

Review the checked-out source before running the setup script.

`--download-model` is explicit consent to download the pinned Qwen 3.5 4B
weights. Without it, setup prepares the Python environment but downloads no
model weights: an already compatible local model is required for chat.
Optional visual-grounding models are separate and are not downloaded by the
basic source setup.

Python **3.12.13** and the hash-locked MLX serving packages are installed into
`~/Library/Application Support/LocalCodex/MLX/venv`. The serving dependency set
still includes MLX-VLM's upstream vision/audio dependencies (roughly 567 MiB of
installed packages, plus Python and caches); "headless" does not mean no Python packages. Model weights
go into `LocalCodex/MLX/models`. The default model is pinned to
`lmstudio-community/Qwen3.5-4B-MLX-4bit` revision
`c43ee1d65576a5d98de1e8405cac93c371a655c1`; files are verified against the
committed model manifest. Existing supported models under `~/.lmstudio/models`
remain readable without copying or starting LM Studio. The legacy grounding
venv remains a compatibility fallback when no new owned MLX venv is installed.

Other modes:

```sh
./Scripts/setup.sh --check                 # Read-only; no build/install/download
./Scripts/setup.sh --build-only            # Only build a signed app in .build
./Scripts/setup.sh --no-launch             # Install without opening Kolmogor
./Scripts/setup.sh --download-model --no-launch
bun test Scripts/setup.test.ts             # Mocked commands and temporary homes
```

The build-only artifact is:

```text
.build/SourceInstall/Build/Products/Release/Kolmogor.app
```

The source build sequence is pinned Rust App Server, `bun install
--frozen-lockfile`, WebUI production compilation, `xcodegen generate`, and a
Release arm64 Xcode build. Setup overrides the author's development-team
setting and applies an **ad-hoc signature** to the helper and app by default,
or the explicitly selected Apple identity with `--signing-identity`. The runtime
builder signs and hashes its own executable; setup does not re-sign it and
invalidate that integrity manifest. Ad-hoc signing is local-build integrity,
not a Developer ID distribution signature or notarization.

## Installation, data, and permissions

Local Xcode builds and `Scripts/setup.sh` use the display name **Kolmogor Dev** and the bundle identifier `com.ahmedelamin.LocalCodex.dev`. Setup installs to `~/Applications/Kolmogor Dev.app`. It verifies and backs up an existing development installation before replacement and restores it if the move fails. Earlier installs named Kolmogor, Computa or Mactopus stay at their existing paths. The source installer retains existing chat files. Local ad-hoc rebuilds may need a fresh macOS grant.

Public downloads and Sparkle updates use **Kolmogor** and its original bundle identifier `com.ahmedelamin.LocalCodex`. macOS checks the app’s signing identity when applying an Accessibility grant. An enabled entry from an earlier Apple Development build can therefore appear in System Settings while the installed Developer ID copy is denied.

If that happens, open **Kolmogor Settings → Computer use → Show in Finder** to locate the running app. In **System Settings → Privacy & Security → Accessibility**, remove the old entry and add the selected app. Return to Kolmogor to see the refreshed permission status, then retry the inspection.

### Running agents across a restart

Starting with 0.21.0, quitting Kolmogor or choosing **Install and Relaunch** saves which active turns the app interrupted. On the next launch, an eligible agent continues in the same chat, with the same model and the original tool restrictions. It receives a continuation request with the existing conversation history. Finished chats and tasks the user stopped stay idle.

The app checks the saved turn and tool outcomes before continuing. Pending approvals, unconfirmed actions, broader permissions, and CLI sessions that cannot acknowledge cancellation and reload their conversation require manual continuation. The first update from an older build can only restore what that build saved.

Queued follow-ups are separate from the interrupted turn. After relaunch they start paused. If the same chat accepts its continuation and its queue was running before quit, the queue can send its next message after that turn finishes. A manually paused queue, a queue with a failed or uncertain send, or a queue without a confirmed continuation stays paused for review. A “running” status by itself is not confirmation.

During restart checks and while the recovered turn is thinking, neither **Start queued messages** nor an individual **Send now** can jump ahead of it. If the runtime confirms a safe interruption but no automatic handoff was saved, **Continue current request** resumes that request in the same conversation. If Kolmogor cannot verify the last action, it holds the follow-ups for review instead of sending one as a substitute. **Keep current request stopped** leaves the queue paused; it sends nothing.

Website and API models using the bundled engine save a checkpoint while waiting for a model reply. Kolmogor removes it from disk before passing the reply to the engine for execution. After an unexpected exit, an eligible agent can continue from its last confirmed step, including after a model switch.

For installed Codex CLI and reloadable ACP sessions (such as Claude Code or Antigravity), Kolmogor checks that the old process group is gone. Codex must corroborate the latest unfinished turn and settled tool results. ACP must replay the matching request and the same confirmed tool IDs; missing history, a possibly final reply, or an uncertain action leaves continuation to you. Pending approvals and host-tool invocations are not replayed.

On macOS 27 and later, a scheduled update announces itself with a Dock badge and an update item in the Kolmogor menu instead of opening Sparkle’s update window unprompted. Choose the menu item to install.

## Test fixture portability

TypeScript App Server fixtures use Bun. In Debug tests the runtime resolves an
explicit interpreter at the current user's `~/.bun/bin/bun` or standard
Homebrew locations, rather than adding arbitrary directories to the isolated
engine's PATH. For a custom trusted installation:

```sh
MACTOPUS_TEST_BUN=/absolute/path/to/bun swift test
```

The override exists only for Debug fixtures. Release builds cannot launch those
fixtures. Production uses a fixed PATH containing system command directories,
`/opt/homebrew/bin`, and `/usr/local/bin`; it does not import the launching
shell's PATH. Owned HOME/configuration isolation remains unchanged. The
`MACTOPUS_*` fixture variables retain their compatibility names. The fixture resolver checks for an executable regular file that is
not group/world writable; it does not claim to authenticate the Bun publisher.

Provisioning and
synthetic downloader tests are not evidence of a fresh multi-gigabyte model
download; that end-to-end download has not been repeated during packaging.

### Tiled window placement

The detach regression uses real AppKit frames without ordering any desktop
windows. It exercises both sides of the handoff: the manager can assign a tile
before the scene attaches or between attach and the deferred tab transfer.
To replay the right-hand tile exported from AeroSpace `v0.21.3-Beta`'s
`layoutWorkspace()` on its 1920×1080 test monitor (two windows, horizontal
accordion switched to horizontal tiles), run:

```sh
KOLMOGOR_TEST_WINDOW_MANAGER_TILE='[960,1,960,1079]' swift test --filter testDetachingTabDoesNotOverwriteWindowManagerPlacement
```

The array is an AppKit frame in points: x, y, width, height. This checks
Kolmogor's handling of a manager-assigned frame, not live macOS Accessibility
permissions, window discovery, or the user's key bindings.

## Limits of this release

A successful build is not proof that every computer-use task succeeds. The
native Messages window-binding issue and live end-to-end task reliability have
separate validation gates. Background-only operations stay background-only;
unsupported or unverified actions must fail without stealing focus or guessing
an answer. Source installation does not relax those boundaries.
