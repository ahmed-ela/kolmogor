# Phone passkeys in regular Mac tabs

Choose the passkey sign-in button on a compatible HTTPS site. In the popup, check the site and passkey domain, scan the code with a nearby phone and approve there. Both devices need Bluetooth and internet access. Press Escape or choose **Cancel** to dismiss the popup. If the site starts sign-in automatically or asks to save a new passkey, choose **Show QR code** first.

The site receives its WebAuthn response in the same tab and manages the session using the regular profile. A site can still require another login. The normal browser tool policy resumes when the request ends.

## Scope and trust

- When Apple’s browser entitlement is available Kolmogor leaves WebAuthn to WebKit. Otherwise a signed helper enables the standard public-key create and get calls in foreground human tabs. No site-specific redirect, exported session, private key, stored password, browser extension or remote Kolmogor server is involved.
- The page script adapts BufferSource and JSON representations. Treat all of its data as untrusted. The native host obtains the main frame’s origin from WebKit, checks the active tab, committed document, TLS state and regular profile, and delivers exactly one reply. The Rust client checks the origin, RP ID and public suffix list, constructs the client data, and requires presence and user verification in the response. The site verifies the signature and challenge.
- A trusted button or link activation observed in a separate WebKit content world allows one sign-in request in that foreground document and origin within three seconds to open the sheet directly. This is a presentation hint. It never approves a credential. Only the active native sheet starts the QR and Bluetooth exchange. The phone still requires user verification.
- The QR contains transient pairing material. Keep it private. Each request creates a fresh encrypted hybrid tunnel through the phone’s FIDO relay. No pairing is saved. Cancel, abort, timeout, closing or leaving the tab end the request. The helper uses anonymous pipes. Never log or persist their contents.
- Excludes private, automated, inspected, model and provider setup tabs, embedded frames, silent or conditional requests, platform-only creation, non-ES256 creation, enterprise attestation, legacy AppID, PRF and required extensions this client cannot provide. Sites relying on browser-specific capabilities or native object identity may also decline. Website support is independent of local iCloud Keychain access.
- The ChatGPT account-add command retains its original opt-in fallback. Its redirect checks are unchanged.

## Verification

From this directory run the following commands on Apple Silicon with Xcode and Rust installed.

```sh
python3 prepare.py
cargo test --locked -p kolmogor-phone-passkeys
cargo build --release --locked -p kolmogor-phone-passkeys
KOLMOGOR_TEST_OFFLINE_PHONE="$PWD/target/debug/examples/offline" \
  swift test --package-path ../.. --filter 'PhonePasskeyTests|BrowserPasskeyTests'
```

The test-only example uses disposable keys for two reserved example domains. It exercises QR parsing, matching and mismatched Bluetooth advertisements, encryption, replay rejection, CTAP parsing and the response bridge in isolated WebKit profiles. The simulated site verifies the signature and writes a fixture cookie. No real account or radio is used. Only the release executable is packaged. The standard Mac release runs these checks and signs the helper before signing the app.

Before public distribution verify the signed helper, Bluetooth authorization and cancellation, then register and sign in with a test phone on independent test sites. Reopen the same site in a new regular tab and confirm the session. Check that a private tab remains isolated. The [upstream transport](https://docs.rs/webauthn-authenticator-rs/0.6.3/webauthn_authenticator_rs/cable/index.html) describes incomplete support and no cryptographic review. Treat this as experimental pending hardware qualification and security review.
