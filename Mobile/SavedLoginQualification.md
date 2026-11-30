# Workspace Chrome sign-in qualification

The normal iPhone app reviews one Microsoft account and one original browser document. The password lives in the selected workspace Chrome profile. The iPhone signs a short-lived approval with a Secure Enclave key constrained to its current Face ID enrollment. Its confirmation posts to the same account workspace that issued the challenge. The server rechecks the form before submission.

Development enrollment uses an independently paired phone. Launch the debug app, copy its public key from `tmp/workspace-login-public-key` over the trusted device connection, and pin it to the intended workspace as described in the accounts service README. Recheck the pinned key after changing the enrolled biometrics or reinstalling. Never replace an existing pin implicitly.

The physical test runs the production native signing function. Its in-memory web transport supplies a challenge from a separate disposable Chrome profile. The browser test adds one generated dummy password in Chrome Password Manager. HTTPS requests are intercepted locally. The mobile test accepts only `demo@example.invalid` in the fixture workspace.

1. Build the iOS app and tests for the paired iPhone. Launch it once to create the public key.
2. In the development app container, write the exact text `isolated-dummy-login` (no newline) to `tmp/saved-login-qualification-opt-in`. Without this opt-in, the interactive test skips.
3. Run `KolmogorTests/SavedLoginDeviceFixtureTests` on that device and run `KOLMOGOR_FIXTURE_DEVICE=<device identifier> node tests/saved-login-browser.mjs` in the hosted accounts checkout. Approve the clearly labeled demo request on the iPhone.
4. Require both the physical test and the browser-side verifier to pass. The browser checks the signature against the previously copied public key, consumes it once and verifies one submission in the original tab. The physical test alone verifies only the phone side.
