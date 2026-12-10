# ChatGPT workspace tab and phone passkeys

Open **File → Open ChatGPT Tab** (⌥⌘P) or choose **Open ChatGPT tab** on a ChatGPT sign-in notice. Kolmogor opens a tab in the current workspace using the same persistent Chromium profile as the previous phone-passkey window. If you are already signed in, your account and chats should appear there. Otherwise select **Log in** and follow the site’s instructions. For a passkey you can choose a nearby phone or tablet.

The tab keeps its page when you switch tabs. Closing and reopening it or restoring the workspace starts at the ChatGPT home page. Use ChatGPT’s own sign-out action to end the session. Ordinary WebKit tabs and agent accounts stay separate. Kolmogor does not copy cookies or send the tab’s address or content to browser tools. The app never receives the passkey. This does not grant Apple’s browser entitlement for native iCloud Keychain support in WKWebView.

## Release build

The Mac merge worker verifies a pinned CEF archive, builds the sandboxed helper, tests Chromium’s URL parser and links the adapter only for distribution. The app loads the Chromium framework before AppKit starts other work. It waits until the first ChatGPT tab appears to initialize the browser and open the profile. A clean job extracts the verified archive into staging, and the release signer signs libraries and helpers before the app. Only renderer and GPU helpers get the JIT entitlement. The app and disk image go through notarization.

When updating Chromium, review the official CEF distribution, its security fixes, licensing, helper list and [macOS signing guidance](https://github.com/chromiumembedded/cef/blob/master/docs/code_signing.md). Update the version and SHA-256 in build.sh together. Recheck the URL tests, QR challenge, switching, closing and reopening the workspace tab, the Google flow and the signed app before shipping. Treat changes to the nested library list as a review requirement.

## Isolated test build

Run `Scripts/PhonePasskeyPreview/build.sh` in the repository root with Xcode, CMake and Python 3 installed. The optional positional arguments are the CEF work directory and an empty destination directory. The script checks the pinned archive hash, compiles the sandbox helper, runs the navigation tests and verifies an ad hoc signed app. Use a new destination directory for subsequent builds. The SwiftPM build is local and has no release or update integration.

Open **Kolmogor Passkey Preview** and select **Continue with Google** in the ChatGPT tab. Complete authentication directly on the page or on the device you select. If Google finishes verification but the tab stops on a redirect, select **Start over** and **Continue with Google** again. The preview reuses its own browser profile. There is no need to copy a callback URL, password or cookie. If a site is blocked again, report only the hostname the tab shows. A new sign-in may still be required if the provider invalidates the previous attempt.

Switch between **Workspace** and **ChatGPT** to keep the current page loaded. Closing the ChatGPT tab removes the page. Reopening it starts at the fixed ChatGPT login entry point. Closing a tab does not sign out of the website. Use the website's own sign-out action to end a session.

## Boundaries

- The preview uses a separate bundle ID and a dedicated persistent CEF profile in Application Support. It leaves session-only cookies at Chromium's default lifetime. The regular app's browser and agent model providers do not share the login.
- The preview has no agent runtime or remote sync. It uses a nonpersistent WebKit session and separate workspace preferences. Only the browser engine handles the account's login flow. The native adapter exposes navigation actions, a hostname or status and whether Back is available.
- Top-level browsing is restricted to HTTPS on chatgpt.com, auth.openai.com and accounts.google.com. Page subresources are separate. Pop-ups and downloads are disabled. Other sign-in providers and links to outside sites may be unavailable.
- The current archive is pinned to CEF 156.0.34 with Chromium 156.0.8078.129. Third-party notices ship in Resources.

## Reproduce the QR prompt without using an account

1. Run `node Scripts/PhonePasskeyPreview/check.cjs`. It binds a random port on IPv4 loopback and prints the build variable.
2. Prefix the build command with the printed `KP_LOOPBACK_PORT=...` assignment, using a fresh output directory. This compiles a separate **Kolmogor Passkey Probe** whose only permitted main page is that localhost origin. The live preview has no loopback switch at runtime.
3. Choose **Check sign-in options** and check for the phone or tablet QR prompt. Cancel without scanning. Switch to Workspace and back. Check that the test page remains loaded. Click **Test navigation block** and verify that the page stays local.
4. Quit the probe with Command-Q and stop the local server with Control-C.

The navigation test uses Chromium's URL parser against both legitimate and adversarial inputs. The Swift regression checks for ordinary builds are `swift test --filter 'BrowserPasskeyTests|ComputaLaunchModeTests'`. The preview and normal Swift builds use different flags. Do not launch a regular Kolmogor binary with the preview's framework or profile.
