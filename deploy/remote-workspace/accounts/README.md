# Google workspace accounts

In the Mac app, open **Settings → Account → Manage account**. Google signs you in through the system browser. **Connect all accounts** walks through Codex CLI, Claude Code, Antigravity CLI, and Google in your remote Chrome profile. You can also open each connection individually. Provider subscriptions, device approvals, and two-factor authentication belong to the provider.

Codex CLI uses OpenAI’s device-code flow. If OpenAI reports that it is disabled, the account owner can enable device-code sign-in in ChatGPT’s Security settings, then return to **Connect**. Claude Code uses its own authorization page. Antigravity CLI opens Google’s personal-account consent flow. Enter the code from Google’s Antigravity confirmation page in the account window. Its worker checks the authenticated model catalog and keeps its credentials in its own persistent home. Remote Chrome opens Google’s sign-in page in the workspace and preserves the current verification step when reopened. Kolmogor shows Chrome as connected after it sees the signed-in Google Account menu.

In the signed-in workspace, **Settings → Provider → Gemini → Connect another Google account** opens Google’s account chooser. Returning from Google adds its verified email to your workspace. Choosing the same Google account again reopens its existing profile. In **Connections**, choose that profile and connect each service you use. **Open sign-in page** uses the device browser. **Sign in with workspace Chrome** opens the provider’s current authorization page in that profile’s private Chrome. Google can offer an account already signed in to the chosen browser. Each provider still requires its own authorization. Adding a Google identity requests only identity and email scopes. It does not grant provider subscriptions or create another workspace login.

For OpenAI and Claude, choose the provider in **Settings**, tap **Connect another account**, and enter the email you use with that provider. Complete the provider's sign-in in Connections. A profile is ready for chat when the CLI reports that email. The catalog and the sending CLI both check the provider identity. A mismatched login cannot receive a prompt.

A fresh chat offers provider, account, and model selection. Each provider has its own default for new chats. A chat keeps its account when reopened, including after a default change. Existing chats and connections start under **Primary**. Each additional provisioned profile consumes one broker allocation and has separate provider homes, Chrome storage and display credentials. The workspace owner shares chat history, access settings, and the terminal tool’s files across their profiles.

## Account and workspace boundaries

The gateway verifies Google's signed ID token, audience, nonce, verified email and browser-bound, single-use state. The Google subject identifies the workspace. The email is used for display and pilot admission. The Mac exchanges a one-minute, single-use ticket with a per-attempt PKCE verifier. Its dedicated WebKit store receives an HTTP-only, Secure, SameSite session cookie. The account window has no agent bridge. Signing out revokes that session. Existing provider connections belong to the remote workspace and persist across Kolmogor sign-ins.

U01 hosts the account process under its own unprivileged system user. A restricted Unix socket accepts the fixed workspace operations in [broker.py](broker.py). Only the broker operates Kubernetes. It chooses the CLI executable, arguments, pod, display endpoint and provisioning templates. Each workspace receives a separate namespace, PVCs for the two CLI accounts and browser profile, a display credential, network policies and quotas. The capacity default is four workspaces on one node. Set `MAX_WORKSPACES` on the broker when the host has sufficient backing resources. PVC storage requests track allocations. Enforce filesystem quotas on the backing storage before offering untrusted tenants a hard disk usage guarantee.

Codex uses its device approval flow. Claude opens its official sign-in page and accepts its authorization code. Chrome runs with a real X display. Its viewer requires the owner's current Kolmogor session and an exact-origin WebSocket request. Viewer connections expire after 15 minutes and recheck the session after logout. Signing in to a Google website in that browser is independent of Kolmogor authentication. Chrome browser Sync is a separate product capability.

## Workspace chats

The **Chats** section in the iOS workspace and the Mac **Manage account** window opens the same account-owned history. Choose **New chat**, send a message, and open it again from **All chats**. The first message creates the chat. A workspace starts with an empty list. From the Mac app, **Import all to workspace** copies local official Codex Desktop chats into `workspace_chats` and `workspace_turns` once per `(owner, source_owner, source_thread)`. The first reply on an imported chat transfers bounded completed history into the selected Codex, Gemini, or Claude worker session.

U01 runs one account service and one private SQLite database in WAL mode on durable node storage. The `workspace_chats` and `workspace_turns` tables use the server-derived workspace identity. Reads, pagination, and continuation check ownership. Store the chat title, prompts, replies, send receipts and provider-thread binding there. Each connected provider runs in its own isolated CLI worker. Its persistent volume holds its credentials and provider sessions. Keep backing up both the SQLite file using an online SQLite backup and the workspace PVC. Stopping a phone or refreshing the page does not cancel an accepted turn.

On iPhone, type a follow-up while a reply is running and tap **Queue**. Once it appears under **Queued**, U01 has saved it in SQLite. The server runs queued prompts in order within each chat, up to two chats at a time per workspace, even while every client is disconnected. Each prompt retains its selected model and uses the chat’s account. Reopen the chat to see pending prompts and completed replies. The workspace accepts up to 32 waiting prompts. Restricted actions still require approval. If a turn fails, is paused or has an uncertain outcome after a service restart, pending prompts in that chat wait for **Resume queue**. Resuming starts the first waiting prompt; it never replays the interrupted turn.

The workspace streams Codex's answer text from its private app-server transport. The worker accepts answer deltas only for the acknowledged thread, turn and final-answer item. A signed-in client can subscribe to its own active turn over Server-Sent Events. Reconnecting starts with a snapshot of the current preview and continues the same job. The account service commits the final reply to SQLite after the worker confirms completion. Interrupted previews are discarded.

When upgrading an existing workspace, apply the updated Codex pod manifest before starting the new broker. The CLI pod mounts the same account and session volume at an additional path with read-only empty configuration and rules for chat inference. Its normal interactive configuration remains available at the original path.

The workspace picker groups models by provider. Codex lists every selectable model for the remote Codex login and shows its plan. To keep two subscriptions available, connect both in Settings and choose the account when starting a chat. Gemini lists the Google models and reasoning levels available through the workspace’s Antigravity CLI connection.

Within a provider, the next message resumes the bound CLI session. Switching providers starts a new provider session in the same Kolmogor chat and includes recent completed exchanges from that chat. Transfers are limited to 32 KiB and 64 exchanges. The transfer marks omitted or shortened history, while the complete transcript stays in SQLite. Gemini checks the selected model and effort in its ACP session before dispatch. Completed replies retain their model and reopening restores the last successful choice.

On iPhone, the composer’s two-bar Pause button interrupts the active reply. Partial text stays in the chat after reopening. Pausing withdraws pending approvals. An action already running can finish, and its receipt stays visible. A new message continues the chat from its saved history.

### Workspace access

In **Settings → Workspace access**, **Restricted** asks for approval on each action.
**Full Access** runs actions automatically in that user's workspace. This preference
is stored in SQLite and shared by the user's devices. Codex, Gemini, and Claude can read
connection statuses, run Bash commands, and list, open, read and interact with
ordinary web pages in workspace Chrome.

For a secondary model account, **Browser for next message** can use that account’s Chrome or the owner’s Primary Chrome. A sent message saves this choice for later turns in that chat. Models and earlier sign-in windows keep their original accounts. On sites using Google for basic identity, a chat can select the verified account on Google’s account chooser. Additional scopes, consent, passwords and verification use the private sign-in window.

Hosted chats send the user’s message verbatim. Codex and Gemini discover tools through a turn-specific stdio MCP server. Claude discovers the same tools through its SDK MCP transport. The account service checks the model, account and thread and applies the workspace approval policy before dispatch. Claude receives the receipt on its original tool call and verifies the returned block before publishing the reply. Existing chats resume from visible history once when switching from the former prompt-based protocol. Use the workspace-v3 Claude image in existing and new workspaces.

The account service binds each decision to the owner, chat, turn and complete action.
Pending approvals survive closing and reopening a client. They expire after five
minutes or a service restart. An uncertain result stops the turn. Changing to Full
Access still requires an explicit decision on an already-pending action.

Each shell action gets a disposable non-root Kubernetes Job with the user's
`/workspace` volume, a read-only root filesystem, no network access or mounted
provider credentials, and a 60-second deadline. Files persist across commands.
Browser actions run in the workspace's existing headed Chrome. Controls are
identified by tab, document, accessibility label and node. The viewer,
OAuth flows and Kolmogor's own account controls remain under the user's control.

The broker exposes fixed chat and model-list operations. The phone can supply message text, an optional model ID and a request ID. Only the service chooses the provider thread and only the broker chooses the executable and pod. A retry with the same request ID returns the original receipt. An interrupted service records an unconfirmed send and never automatically resubmits it. The pilot runs a single account-service writer. Moving to multiple account-service replicas requires coordinated dispatch/recovery and shared storage.

## Install on the workspace node

1. Deploy the [K3s workspace](../k3s/README.md), its gateway, seccomp profile and pinned worker images. Install Node 24 at `/opt/node-runtime` and install `cloudflared` from Cloudflare's signed package repository.
2. In the standalone Google Cloud project `kolmogor`, create an external Google Auth application using the basic identity scopes `openid email`. Use a **Web application** client with redirect `https://accounts.kolmogor.com/oauth/callback`. The optional development callback is `http://127.0.0.1:8786/oauth/callback`. Download the client JSON on the administrator's machine and transfer it over an authenticated channel to `/etc/kolmogor-accounts/google-web.json` on the node. Use SSH standard input or SFTP to a private staging file, then install it on the node and remove the staging copy. Hypervisor guest-exec wrappers can place even base64-encoded stdin in process arguments. Use them only for commands and paths during credential installation. Keep credentials out of Git, app bundles, logs and command-line arguments.
3. Create a dedicated named tunnel under the Cloudflare account that owns `kolmogor.com` and route **only** `accounts.kolmogor.com` to it. Transfer only its tunnel-specific credentials to `/etc/kolmogor-accounts/tunnel.json`, owned by root with mode 0600. The installer writes the hostname and loopback origin to its ingress configuration.
4. In the root-owned `/etc/kolmogor-accounts/pilot.conf`, set `PILOT_EMAILS` to a comma-separated list of approved Google email addresses. Add those people to Google Auth Platform's test audience as needed. To deliberately open verified-Google signup after the pilot, configure Google's production audience, size the node, and set `WORKSPACE_SIGNUP=public`.
5. Copy the tracked `accounts/` and `k3s/` directories into the root-owned `/opt/kolmogor-workspace/` tree. Run `/opt/kolmogor-workspace/accounts/install` as root. It provisions the service user, builds the pinned static assets, and installs the systemd units. The account service listens on node loopback. Google credentials stay on the node. The tunnel unit receives a private copy of its own credential through systemd.
6. Confirm `systemctl is-active kolmogor-{broker,accounts,account-tunnel}` and `curl -fsS https://accounts.kolmogor.com/api/me` (signed-out result: `{"email":null}`). Use **Manage account** in the installed app for the full sign-in check. Verify the provider's own status after each approval.

Back up the account database, broker allocation directory, cluster workspace Secrets and PVCs using an encrypted, access-controlled backup. Keep the Google client secret and tunnel credential in the operator's credential system. A restart preserves the account database and provider state. Pending provider handshakes may require starting sign-in again.

## Checks

From this directory run `npm ci`, `npm test`, `python3 -m unittest discover -s tests -p 'test_*.py'`, `npm run build`, and `npm audit`. Run `npm run test:browser` with an installed Chrome (or set `CHROME_BIN`) for a complete fixture walkthrough through the browser UI. Run the same suite with `npm run test:browser -- --iphone` for the iPhone shell. The iPhone app advertises `KolmogorPhoneUI/1`. Its HTML shares the workspace template and controllers, and its bundled stylesheet uses Basecoat’s shadcn/ui Nova components. The identity tests use a disposable database. The HTTP tests cover authorization, origin checks, native handoff, and sign-out. The broker tests cover ownership namespace validation, admission capacity, allowed operations, and the official provider authorization URLs.

[Google web authorization](https://developers.google.com/identity/protocols/oauth2/web-server) · [Cloudflare named tunnels](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/do-more-with-tunnels/local-management/create-local-tunnel/)

## Paired Apple Contacts and Messages

See the [Messages worker setup](../messages-guest/README.md) to pair one Mac, enable read-only contact lookup and verify iMessage submission from a workspace model.

## Face ID approval for a Chrome-saved Outlook login

The iPhone sign-in card offers **Approve with Face ID** after Chrome fills the displayed Microsoft account’s password on the original Outlook tab. The worker checks Chrome’s AutoFill state and the form destination without reading the password. A signed receipt authorizes one submission. Microsoft may then require a code or approval. If the submission is uncertain, check the original tab before trying again.

The pilot pairs one iPhone with a workspace. The development iOS client puts its 65-byte uncompressed P-256 public key in its app container at `tmp/workspace-login-public-key`. Enroll it over an independently trusted physical pairing, verify the workspace owner and store the base64 point in `workspace_login_phones(owner, public_key)`. HTTP callers cannot enroll a key. Remove the row to revoke pairing. Challenges expire after 90 seconds and are lost on service restart. Using the private key requires the current Face ID enrollment.

Run `npm test` and `node tests/saved-login-browser.mjs`. The browser test saves a generated dummy login through Chrome Password Manager in a new profile and intercepts requests before they reach Microsoft. For the physical iPhone path, enable the mobile SavedLoginDeviceFixtureTests, set KOLMOGOR_FIXTURE_DEVICE to the paired device identifier and start the browser test alongside it.
