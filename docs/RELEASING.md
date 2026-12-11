# Alpha releases

Kolmogor uses the alpha channel for new testing releases. The automatic publisher
accepts only `vMAJOR.MINOR.PATCH-alpha.N`, publishes a GitHub prerelease, and
leaves it out of the latest stable release. It does not publish stable tags.
The Apple app keeps the numeric `MAJOR.MINOR.PATCH` version and a separate
increasing build number. Use that build number as `N`.

The production worker builds the Swift app with [the distribution configuration](../Config/Distribution.xcconfig), then verifies its Developer ID identity before notarization. Local Xcode and source builds use a separate identity. The Rust migration introduced in
PR #3 remains incomplete with separate qualification gates; source integration
does not qualify or promote the Rust app. A Developer ID signature, a verified package, and a
successful publication are also separate from notarization and clean-Mac
installation. Record the actual checks and known limitations in the release
notes. See [distribution](DISTRIBUTION.md), [versioning](VERSIONING.md), and
[migration gates](RUST-MIGRATION.md).

## Release on merge

Squash-merge a reviewed PR into `kolmogor`, the default branch. Each new
first-parent commit queues a macOS alpha. The signing Mac checks GitHub every
60 seconds while the release user is logged in. After sleep or downtime it
resumes from its last completed commit. Feature branches and open PRs do not
enter the queue. Review the [app version decision](VERSIONING.md#version-decision-for-each-pr)
when preparing the PR for merge.
`bun Scripts/version.ts alpha-tag` prints the tag for a merged commit.
For a direct install, use the [Mac build number](VERSIONING.md#shared-source)
from `bun Scripts/version.ts mac-build`.

The service builds the exact merged commit in a dedicated clone, runs release
and WebUI tests, signs the app, and submits both the app and DMG to Apple.
It staples both tickets, signs the final DMG for Sparkle, and uploads a draft.
The publisher independently verifies the tagged build number, mounted image,
asset digests and update signature before publication. The public
[download](https://kolmogor.com/download) and [update feed](https://kolmogor.com/appcast.xml)
follow the release. Existing updater-enabled clients discover it on their
next check. The service does not restart an installed app.

### Signing Mac setup

On an Apple Silicon Mac with the [build prerequisites](BUILDING.md#requirements),
sign in to GitHub CLI with release, tag, and commit-status permissions. Configure
a Developer ID Application identity, a `notarytool` profile in the login Keychain,
and the existing Kolmogor Sparkle key. The macOS login session must be able to
use all three unattended. Run once, substituting the local paths and identity:

```sh
/usr/bin/python3 Scripts/merge-release-worker.py install /absolute/path/to/release-state \
  --identity 'Developer ID Application: Your Name (TEAMID)' \
  --notary-profile your-notary-profile
```

An optional `--sparkle-signer /path/to/sign_update` uses an already-authorized
signer when its SHA-256 matches the pinned distribution. The installer captures
the current PATH and Rust toolchain locations. Keep the state directory on a
persistent volume with space for Xcode and a clean runtime build. An unchanged
runtime can be reused after checking its files against a published notarized
release manifest. Re-run the installer after updating the scheduler or moving
the tools. Use one signing service for this repository.

Each commit has a **Kolmogor / macOS release** status on GitHub. Detailed output
is in `STATE/<commit>.log`, and scheduler errors are in
`~/Library/Application Support/ComputaRelease/worker.log`. A failing tip is
retried after ten minutes. When a newer merge arrives, a persistently broken
older build is marked failed and the newer one can ship. Successful releases
are immutable. A retry resumes the same draft from its staged bytes. The previous
public update stays available during a build or failure.

## iOS TestFlight on merge

The signing user's `wtf.computa.ios-merge-release` LaunchAgent polls
`origin/kolmogor` every minute. It compares each first-parent commit with
its parent, reports skips for changes outside `Mobile/`, and builds the latest
pending Mobile change when several arrive together. An explicit request
checks the current branch tip. The request accepts no branch, script or
signing inputs. The signing Mac must be awake with the signing user logged
in, its login keychain accessible to GUI applications and the state volume mounted.

For each upload, [bump the iOS version](VERSIONING.md#ios-and-testflight) and
include an optional `Mobile/TestFlight/VERSION-BUILD.txt` with en-US testing
notes. Without that file the worker uses a short testing prompt, with specific
notes for 0.7.0 (8). A changed Mobile tree that reuses a submitted build
number fails. A repeat of the same tree reconciles its recorded upload with
Apple, including the notes, internal Kolmogor Pilot membership and build state.
It never overwrites an existing binary. Keep the private `upload-*.json`
receipts when upgrading. After an ambiguous export failure the worker waits
30 minutes for an Apple record before attempting another upload.

The worker runs the offline KolmogorTests on a dedicated simulator, makes a
Release device archive, verifies the source version against the archive, and
uses Xcode's App Store Connect upload destination. Temporary build products
are removed on success or failure, with interrupted jobs cleaned on the next
poll. The **Kolmogor / iOS TestFlight** GitHub status succeeds for a release
only after Apple returns `VALID`, the en-US notes match, the build is in the
private internal group and `internalBuildState` is `IN_BETA_TESTING`.
Failures retry after ten minutes. The next Mobile change can supersede a failure.

### SSH operation for either platform

Sign in as the signing user. These commands queue work and observe state.
Keep Xcode, codesign and keychain operations in the GUI LaunchAgents.

```sh
ctl="$HOME/Library/Application Support/ComputaIOSRelease/release-control.py"
/usr/bin/python3 "$ctl" ios trigger
/usr/bin/python3 "$ctl" ios watch
# Ctrl-C stops observation. Use status for a single snapshot.
/usr/bin/python3 "$ctl" mac trigger
/usr/bin/python3 "$ctl" mac status
```

The CLI reads the state path from the relevant LaunchAgent plist. It touches
`STATE/trigger` and asks launchd to wake the service without killing active work.
A file alone works even when an SSH session cannot kickstart a GUI job.
The Mac trigger bypasses failure backoff and reports `caught up` for an already
published tip. Published alphas are immutable. Both commands report
`STATE/status.json`, `STATE/checkpoint.json` and the path to `STATE/<SHA>.log`
for builds. Check the corresponding `worker.log` in
`~/Library/Application Support/ComputaIOSRelease/` or
`~/Library/Application Support/ComputaRelease/` for scheduler errors.

### Install the iOS signing worker

Use a dedicated simulator UDID, full Xcode, Bun, GitHub CLI, system Python 3.9+
and Ruby with OpenSSL. Configure code signing in the GUI session first. Store
the App Store Connect team key in a private file named `AuthKey_KEYID.p8`.
Prepare a local JSON file with `key` (absolute path), `issuer` (issuer UUID)
and `group` (Kolmogor Pilot UUID). Keep both files outside Git. Use an
UploadOptions plist with `method=app-store-connect`, `destination=upload`,
`manageAppVersionAndBuildNumber=false`, the Kolmogor team and its valid
distribution identity and provisioning profile. Refresh these when rotated.

```sh
/usr/bin/python3 Scripts/ios-merge-release-worker.py install "$IOS_STATE" \
  --cursor "$LAST_PROCESSED_FIRST_PARENT_SHA" --config "$PRIVATE_CONFIG" \
  --options "$UPLOAD_OPTIONS" --simulator "$DEDICATED_SIMULATOR_UDID" --trigger
```

Omit `--trigger` to process just the backlog after the cursor. The installer
copies the workers, controller and local configuration into the private service
directory. The original .p8 stays in place. To upgrade, wait until idle,
boot out `gui/$(id -u)/wtf.computa.ios-merge-release` with `launchctl bootout`
and rerun the installer with the existing state, omitting `--trigger`.
Existing checkpoints are preserved. Install the updated Mac worker as described
above for immediate Mac retries and status snapshots. Merging scripts alone
does not update the installed workers.

## Prepare in-app updates

Build 586 and later use the pinned Sparkle framework in the Xcode app. The release publisher verifies the update archive with the public key embedded in that app. The private Ed25519 signing key stays in the release maintainer’s Keychain under the Sparkle account `com.ahmedelamin.LocalCodex.Sparkle`. Keep a secure backup of that key. Use the `sign_update` binary from the pinned Sparkle distribution or Xcode’s resolved `SourcePackages/artifacts/sparkle/Sparkle/bin` directory.

After notarizing and stapling the **app**, package it with `--channel notarized`. Sign the resulting DMG with Developer ID, submit it to Apple notarization, and staple its ticket. Generate the feed and final checksums from those exact bytes:

```sh
bun Scripts/sparkle-appcast.ts "$sparkle_tools/sign_update" "/path/to/Kolmogor-VERSION-alpha.BUILD-arm64.dmg"
```

Upload `appcast.xml` alongside the final DMG, manifest, and `SHA256SUMS` when creating the draft. Use the notarized asset names (without `-signed-test`). The publisher verifies the feed's download URL, version, length, checksum, and Ed25519 signature before it makes the draft public. `https://kolmogor.com/appcast.xml` then points clients at the highest published build with both a notarized DMG and a feed. Publishing future app updates requires no website deploy. A `signed-test` package cannot be offered to an installed client.

## Manual recovery

The **Publish Kolmogor alpha** GitHub Actions workflow can verify and publish an
already prepared draft. Use this if the signed assets are uploaded and only the
final publication step needs intervention. Check the signing service status
and stop it before taking over a draft. From the repository, run:

```sh
gh workflow run release-alpha.yml --ref kolmogor --field tag="$computa_release_tag"
```

The workflow checks out the default branch and verifies the exact tag, draft,
installer files and mounted DMG before publishing a prerelease. A changed
artifact requires a new merge and build. Stable releases and the Rust app
migration have separate qualification gates.

## Updating from Computa

Both `https://computa.wtf/appcast.xml` and `https://kolmogor.com/appcast.xml` serve the signed update feed. The Worker recognizes historical Computa disk images and new Kolmogor images. Keep the old domain registered and routed for installed clients. Existing copies update in place through Sparkle and can retain the filename `Computa.app`. The updated bundle displays Kolmogor. New downloads install as `Kolmogor.app`.

The Apple bundle identifier, signing team, Sparkle public key, saved chat and tab keys, Keychain services, provider protocols and private signing-worker directory retain their existing identifiers for upgrade compatibility.

### Website passkeys on macOS

The Apple Silicon merge worker builds the [ChatGPT workspace tab](../Scripts/PhonePasskeyPreview/README.md) using CMake and a verified CEF archive. Open **File → Open ChatGPT Tab** or use the ChatGPT sign-in notice. The tab reuses the previous phone-passkey window’s profile. It does not grant the WebKit entitlement or transfer sign-in to agents. Verify the Chromium framework, helper signatures, tab switching, and phone sign-in option in the packaged app when updating CEF.

The [regular-tab phone flow](../Runtime/PhonePasskeys/README.md) uses a nearby phone for supported WebAuthn requests in the existing browser profile. Its helper has a separate Developer ID signature. The offline phone fixture never ships. Verify registration, assertion, cancellation and fresh tabs on physical hardware before publishing this change. The upstream hybrid transport has not had a cryptographic review.

Native access to this Mac’s passkeys for arbitrary websites requires the managed macOS browser entitlement. The organization’s Apple Developer Account Holder can request it for bundle ID `com.ahmedelamin.LocalCodex`, team `MSMG8CJLB3`. [Apple’s eligibility criteria](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.web-browser.public-key-credential) · [Apple request form](https://developer.apple.com/contact/request/macos-browsers-passkeys/)

Before submitting, check **Membership details → Enrolled as** in the signed-in Apple Developer account. The request form can be opened with an individual membership. Apple documents eligibility for the Account Holder of an organization. For a team enrolled as Individual, Apple provides a conversion request and asks for organization details including a D‑U‑N‑S Number. [Membership details](https://developer.apple.com/account/#MembershipDetailsCard) · [Apple’s membership conversion instructions](https://developer.apple.com/help/account/membership/updating-your-account-information/)

The **View → Website Passkeys** command checks the running signature before asking AuthenticationServices for permission. With that entitlement WebKit handles registration and authentication. The browser keeps the older ChatGPT account-add flow available as an explicit fallback. On builds without the phone helper the sign-in notice also offers a fresh login in Safari or Chrome. The external session stays in that browser. Kolmogor never forwards an in-flight authorization URL through this action.

Suggested application wording

> Kolmogor is a macOS app with a tabbed web browser built on WKWebView. People can open the new-tab address/search field, enter a website address, follow links, and sign in directly on the site. The browser declares the HTTP and HTTPS URL schemes and opens a requested web address in a visible tab. We request the macOS browser passkeys capability so people can register and sign in to sites they visit using WebKit’s system credential prompt.

After approval, enable the capability on the explicit App ID and issue a Developer ID provisioning profile for the app’s distribution certificate. Keep that file on the signing Mac. Supply its absolute path using `--browser-passkey-profile FILE` on the merge worker’s install command (or on `Scripts/sign-release.ts` for a staged build). The worker uses it on subsequent releases. An expired, mismatched or unavailable configured profile stops signing.

Qualify the first provisioned build before publishing. Check the outer signature and its embedded profile, then use **View → Website Passkeys** and grant permission. Run `node Scripts/qualify-browser-passkeys.cjs` on the same Mac. Open the printed localhost URL in a visible Kolmogor tab. Use **Register** with a disposable credential, then reload and choose **Sign in**. Both operations require user verification. The test server checks the origin, one-time challenge, relying party, user, and signature. The expected result is “Authenticated and verified the signature”. Test cancellation separately. No credential should be returned. The server keeps one public key in memory until exit. Stop it with Control-C, then remove the test passkey from the credential provider.

Repeat on [WebAuthn.io](https://webauthn.io/) to check a third-party HTTPS origin. Record the build, OS, signing status, and outcomes. Neither a Chrome virtual authenticator test nor a profile fixture qualifies the Mac app for release.

Test an existing passkey through an identity-provider redirect. In ChatGPT, use **Add account → Continue with Google**, select the designated test account, then choose **Continue with passkey** on OpenAI’s verification page. Confirm macOS presents its credential sheet, have the account owner authorize it, and verify ChatGPT opens the intended account. Reaching the Google chooser or the website challenge alone does not establish authentication.
