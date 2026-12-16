# Human-operated embedded browser

## Scope

Kolmogor opens native WKWebView browser tabs from the workspace sidebar. People can browse in
these tabs; fresh agent chats receive the nine typed
[built-in browser tools](BUILT-IN-BROWSER-TOOLS.md) for bounded page observation
and actions. The Swift app's adapters use separate owned Temporary Chat or
Incognito pages. ChatGPT creates a fresh private store for each inference,
seeded with the signed-in profile's eligible ChatGPT cookies while excluding
canonical conversation-key and history-off cookie families. Gemini and Claude
use the shared profile. Gemini retains one owned page for a native turn;
ChatGPT and Claude use a fresh page for each
[inference transaction](WEBSITE-INFERENCE-TRANSACTIONS.md). Embedded ChatGPT
still requires per-submission ownership. Browser tasks use this built-in browser;
external Chrome connection code and controls have been removed.
Installed Qwen tasks, arbitrary public sites and sustained concurrent human use
retain their [separate qualification gates](../TODO.md#embedded-browser-agent-control).

## Using browser tabs

With vertical browser tabs, click the sidebar icon immediately left of the globe to
**Keep browser tab bar expanded**. Click it again to collapse the bar to icons until
you hover over it. This is the same preference as **Settings → Vertical tab bar**.

To give the page the whole window, click the separate **Expand browser** arrows in the title bar.
The chat is hidden and the agent list shrinks to its icon rail. Hover over the rail to see
the chat names; move away to collapse it again, or choose a chat to return to it. Click
**Restore previous layout** to leave this mode without changing tabs or entering macOS full screen.
On relaunch, each window remembers whether its browser was expanded or split.
Leaving expanded mode returns to that window’s previous layout.

Press **⌘T** to open a browser tab in the current window, with its address selected.
An expanded browser stays expanded. In a wide window, the browser opens next to chat
with an even split. Opening more tabs keeps the divider in place. Below 961 points,
the page gets the full height and the chat sidebar shrinks to its icon rail. Widen the window
to restore the split. If you used **Expand browser**, the page stays expanded at any width.
Choose a chat to give it the window, or use **⌘⇧B** to switch between chat and the page
in a narrow window. Your tabs and unsent draft stay open.

Type a URL or a Google search and press **Return**. **⇧⌘N** opens an agent composer in the current
window. **⌘N** opens a new window with the cursor in its agent composer. An agent
gets a sidebar tab when you send its first message.

On a webpage, **Tab** moves forward through links, buttons and form fields in the
page’s focus order. **Shift-Tab** moves backward. Use **⌘L** to select the address.

Kolmogor underlines misspellings by default in the chat composer and in web editors
that allow spelling checks. Right-click a word for suggestions. To change this
setting, right-click in a text field and choose **Spelling and Grammar → Check
Spelling While Typing**. Kolmogor remembers your choice across launches.
The address bar is excluded. Automatic correction stays off on macOS 27.

Click **New tab** in the sidebar to choose a destination. **Browser** is first.
Press **↓** to select **Agent**, **↑** to return to **Browser**, or **Esc** to
dismiss the chooser. **Return** opens the selected destination. Text submitted
on the Browser row searches Google. Text submitted on the Agent row becomes
its first message using your selected model. Press **⌘⇧[** for the
previous open tab and **⌘⇧]** for the next. In the default layout these cycle
through browser tabs; in the mixed sidebar they follow its combined tab order.
Selection wraps at either end, and switching to a browser tab focuses its page
immediately so scrolling, typing, and page shortcuts work without an extra click.
Add **Control** to move the selected tab one
position instead. **⌘W** closes the selected tab.
If it was the last tab, or the window was already empty, **⌘W** closes that window.

Selecting an agent opens its conversation **in place**. Replies and other
activity do not sort the agent sidebar. Drag a row to rearrange it, even if its
conversation is closed; the new order is kept on relaunch.

For just the agent tabs in the current space, use **Control-Shift-[** or
**Control-Shift-]** to select the previous or next agent, wrapping at the ends.
Add **Option** to move the selected agent one slot up or down instead. Moving
stops at the ends and at the pinned boundary; it never reorders browser tabs.

Hover over an open agent or browser tab and click the pin to move it into **Pinned**
at the top of the sidebar. Click **Unpin tab** to return it to the regular list.
Pins follow a tab between windows. The main window restores its pins on relaunch.

Drag a browser or agent tab out of the sidebar to open it in a temporary window.
You can open more tabs there. Drop an individual browser tab anywhere in another
Kolmogor workspace window (including over chat or a webpage) to add it to that
window’s current Space. Drop on a tab row to choose its position. Drag an agent
tab onto the destination sidebar, or drag the window by its title bar onto that sidebar to move
all its tabs in order. The source window closes after a merge. Closing a temporary
window discards its open-tab layout. Tabs moved back to the main window reopen on
the next launch. Sent conversations stay in agent history.

Press **⌘F** to find text in the focused pane: the active conversation or the
current browser page. **Return** and **Shift-Return** step forward and backward;
**Escape** closes Find. Chat search excludes the sidebar and unsent drafts.
In the browser, **⌘F** is delivered to the webpage first so web apps that implement
their own canvas or virtualized search (such as Google Docs, Sheets, Notion, and code
editors) can handle it with `event.preventDefault()`. When a page leaves **⌘F**
unhandled, Kolmogor opens its built-in Find bar (and **Edit → Find in Focused Pane…**
always opens Kolmogor's Find bar directly). The current text match stays highlighted
while you type in Find. Next and Previous move the highlight; clearing the query or
closing Find removes it.
Clicking non-editable content chooses that pane for Find even if macOS leaves
keyboard focus in the previous pane. Moving keyboard focus or resuming typing
takes precedence. You can press **⌘F** immediately after selecting an agent:
the request belongs to that window and conversation, not the previous transcript.

Click the address bar once to select the entire URL. Type a web address or search term to replace it,
then press **Return**. Click again within the selected URL to place the cursor and edit it.
Each tab has its own history and reload control. Select a chat in the sidebar to return
to the conversation. The browser tab keeps its place and page.

## Inspecting a tab during development

In a Debug session, developers can opt a human tab into Safari’s Develop menu
by calling `EmbeddedBrowserSession.setWebInspectorEnabled(_:for:)` with its tab ID.
Pass `false` to detach inspection when finished. The session checks tab ownership
and revokes inspection when a tool takes control of the tab.

## Composition

- `EmbeddedBrowserSession` owns tabs, WebViews, independent website data,
  navigation state and teardown on the main actor. Hiding a view does not
  destroy its session. User-created tabs have no fixed count limit. Agent-owned
  renderers and pending inference preparations share eight slots. Website pop-ups
  have a separate four-window allowance.
- The macOS workspace restores background tabs without allocating a WebView until
  needed. On memory warnings it suspends eligible detached views. It can release
  the renderer for a standalone, cacheable plain-text or raster-image GET with no
  navigation history. Selecting that tab reloads it in place. Editable websites,
  pop-ups, inspected pages and active tool sessions retain their documents.
  Critical pressure also clears WebKit’s in-memory resource cache.
- On macOS WebKit `22625.1.22.11.4`, a reload followed by opening a new tab
  can leave revalidated scripts, styles and images empty. For regular persistent
  tabs, `EmbeddedBrowserRevalidation` checks the main HTML GET response for a
  validator and immediate revalidation before WebKit loads the subresources.
  On first use per host in a session, it refreshes the matching WebKit site
  group's HTTP caches. Later loads normally refresh only the memory cache.
  A module worker can also revalidate repeatedly within one page and leave an
  empty script on disk. An isolated resource timing observer flags a same-origin
  worker script with a positive transfer size and zero decoded bytes. This is
  a risk signal, since valid revalidations can report the same sizes. Only a
  boolean leaves the observer. The next qualifying navigation refreshes the
  site group's HTTP caches again, allowing for a delayed WebKit disk write.
  The wait is capped at 1.6 seconds for this repair and one second otherwise.
  There is no navigation replay or change to cookies, saved site data
  or service worker caches. Run `swift test --filter EmbeddedBrowserIdentityTests`
  when qualifying another WebKit build. The loopback tests run on every engine.
- `EmbeddedBrowserPane` presents only human tabs from its injected session: tab strip, address field,
  history/reload/stop controls and errors. Only a human new-tab action focuses
  the address field.
- `EmbeddedBrowserURLPolicy` accepts HTTP(S) and exact `about:blank`, rejects
  credentials and native/file/JavaScript schemes, normalizes bare domains, and
  sends ordinary address-field text to Google search.
- `WebWorkspaceView` places the browser beside—not inside—the privileged
  Octane WebView. Human browsing pages have no native script-message handlers.
  Owned model views have only a private-world change-notification handler; it
  accepts ownership metadata, never tool requests or page content.
  Approval blocking covers both surfaces; Settings hides but retains the pane.
- `AppState` owns session lifetime and shuts it down with the application.
- `EmbeddedWebModelTransport` uses the profile's separate owned model views.
  Navigation and DOM-change signals wake inference reads, with streaming changes
  coalesced over approximately 100 ms. Document, route, first-message lineage and
  temporary-mode checks remain mandatory; deadlines and stable-response timers
  remain. The local harness executes tools and stores transcripts.
  Before the first Send, the entire editor contents must match the outbound
  prompt, including an opaque submission marker at its end. Each retained-page
  submission has a distinct marker and sequence. Its rendered user message must
  contain that marker as its last nonempty line. Its normalized rendered body is
  fingerprinted once and must match the native outbound fingerprint on later reads,
  mutation and cleanup, including the one allowed local-to-server SPA route
  promotion. Legacy first-message lineage can pin rendered Markdown. Retained
  submission proof additionally requires the complete canonical outbound body;
  removing Markdown delimiters or changing its whitespace cannot satisfy that
  digest merely because the visible message has a matching marker.
- Owned model views stay attached to a permanent render host behind the workspace,
  including while the Browser pane is hidden. The host does not accept input or
  expose model pages in Accessibility. DOM editor focus preserves the native
  responder, including a text field's editing owner, unsent buffer and selection.
  AppKit's shared field editor can detach during WebKit focus changes; the narrow
  native bridge reenters editing through the still-attached original control.
  New human field choices replace that destination, detached controls are ignored,
  and secure-field contents are never copied into the model's focus snapshot.
  Model pages never appear in the human tab strip and cannot be
  selected or presented by its navigation API, including retained sessions.
  Closing the last human tab shows the empty browser while model work continues;
  model loading, errors and teardown do not replace the human browser's errors.

ChatGPT observations defer fresh model verification while a response is running.
Pending snapshots expose no answer, tool instruction or fresh model proof, and
these reads do not open the model picker. Current visible header contradictions
still reject the session. Before publishing a stable answer or tool request,
Kolmogor rechecks the complete current model, product mode and owned submission.
The existing first owned SPA transition can follow its acknowledged first Send;
it cannot replay that Send or authorize a later unrelated conversation route.

Sign in through a regular human browser tab. ChatGPT inference copies only its
eligible sign-in and policy cookies into a private store; Gemini and Claude use
the persistent profile. Inference never takes over the sign-in tab. Saved model catalogs are
reused on startup; only missing catalogs are discovered once. **Refresh website
models** explicitly reads all provider menus sequentially without sending a
prompt.

When a provider reports a CAPTCHA, sign-in requirement or usage limit, Kolmogor
stops new sessions for that provider and wakes its active waits with the same
failure. Resolve the issue in the built-in Browser, or wait for quota recovery,
then choose **Refresh website models**. Successful menu discovery and cleanup
clear the provider gate; failed refreshes leave it in place. Then start a new
task attempt: recovery does not resume failed tasks or replay their messages.
Cached startup and provider gates reduce unnecessary page loads, but cannot
guarantee the absence of CAPTCHAs or establish that a WebKit version caused one.
See [website model behavior](WEBSITE-MODEL-CHOICES.md#external-website-gates).

This uses ordinary rendered WKWebViews attached behind the opaque workspace,
not a headless engine. It does not prevent providers from requesting sign-in,
applying usage limits or rejecting embedded browsers. Existing limits still
include background sessions. Unverified cleanup retains the owned page; if
retained sessions exhaust capacity, restarting frees local pages without
claiming their website conversations were deleted.

Kolmogor saves the open sidebar order, selected chat and browser tab, and split-pane state
in local preferences. On relaunch or update, ordinary browser tabs reopen their last web
address in the same WebKit profile. Each gets a fresh page and runtime handle. Pop-ups,
provider setup, private sessions, and task-owned pages are excluded. Form contents,
back/forward history and unsent chat text are session-local. Existing conversations
reconnect through local runtime history. Builds that saved only chat IDs can migrate
those IDs; browser addresses start persisting with the first build that records them.

## Deliberate first-version limitations

Human browser pages can open pop-ups as visible tabs, using WebKit's supplied
configuration so the opener relationship and signed-in profile remain intact.
Closing a child from the website returns selection to its surviving opener.
Ordinary tabs, agent tasks, and child tabs that have committed a normal non-sign-in
`http(s)` web page (such as links opened via `target="_blank"` or `window.open`) do
not consume the pop-up allowance, so keeping many web pages open never blocks new
tabs or flows such as Google Docs sign-in. Blank, uncommitted, active sign-in/OAuth,
and dedicated provider sign-in pop-ups remain bounded by the pop-up limit to prevent
pop-up floods; closing or settling a pop-up releases its slot. The same URL policy applies.
Inference-owned pages cannot create or close browser tabs this way.

Browser tools also reject popups from a human document after attempting input on it, including delayed callbacks after task cleanup. Human popup use on that document requires a reload or fresh document navigation that commits; a SPA route change is insufficient. Untouched documents and declined tool actions retain normal human popup behavior. This is a conservative ownership boundary, not precise attribution of concurrent human and agent input.

Human browser tabs support web downloads (`http`, `https`, and page-initiated `blob:`/`data:` exports) with modern browser security controls: private staging before finalization, fail-closed macOS Gatekeeper quarantine (`com.apple.quarantine`) and `kMDItemWhereFroms` metadata, execute-bit stripping, filename sanitization (path traversal, dotfiles, control/BiDi spoofing characters), atomic non-overwriting symlink-safe placement in `~/Downloads`, HTTPS→HTTP redirect blocking, per-origin rapid multi-download throttling, and explicit Keep/Discard confirmation for dangerous file types, executable binaries, and insecure mixed-content downloads. Downloaded files are never auto-opened. Inference tabs, background browser-tool tabs, borrowed tabs, tool-touched documents, and dedicated sign-in tabs cannot perform downloads.

The **Save PDF** arrow on WebKit’s floating PDF toolbar saves the displayed
document to Downloads, including PDFs in a frame. Kolmogor uses the bytes WebKit
provides, so saving works after the source goes offline and never repeats a form
submission. The file follows the same download checks as an attachment.

The direct-distribution Mac app receives this action through WebKit’s private
`_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:` delegate
callback. The public `WKDownload` callbacks do not fire for this button. Keep
the adapter limited to PDFs in interactive human tabs. The Mac release tests
click the native button with the test server stopped and compare both pages
and the saved bytes with the original. If WebKit changes its toolbar or delegate,
check the actual control and callback before updating the tests.

When you choose an attachment in a visible browser tab, Kolmogor opens a macOS file
picker on that window. Check the site named in the sheet before selecting Upload.
An embedded uploader may belong to a different site. The page can read your selection
immediately, including the contents of a folder if you choose Upload Folder.
Cancel, switch tabs, close the page or navigate away to discard a pending selection.

Background tabs, model pages, dedicated sign-in flows and tabs in use by browser
tools cannot open the picker. After a tool interacts with a page, reload it before
choosing files yourself. [Agent document uploads](BUILT-IN-BROWSER-TOOLS.md)
continue to require their own approval. The picker adds no page scripts or browser
tools. WebKit supplies the multiple-selection and folder flags. File format checks
remain with the website.

Camera and microphone requests, external-app schemes and JavaScript modal dialogs are declined.
Google can independently reject embedded
browser OAuth; pop-up support alone does not establish sign-in compatibility.
Website models accept text/Accessibility observations;
image, screenshot and audio inputs are unsupported. Unsaved website edits are
session-local and may be lost if macOS terminates a WebKit process.

## Validation

Session tests cover independent WebViews, profile separation, navigation,
selection, capacity, close/shutdown cleanup and delegate behavior using local
fixtures. Pane tests mount the real native/Octane workspace offscreen with
synthetic content, verify split layout and approval blocking, and export renders
without accessing accounts or sending desktop input. Launch tests preserve the
isolated test-host runtime.

Run the pane tests with `xcodebuild test -project Kolmogor.xcodeproj -scheme
Kolmogor -destination 'platform=macOS,arch=arm64' -only-testing:ComputaTests/EmbeddedBrowserSessionTests
-only-testing:ComputaTests/EmbeddedBrowserPaneStateTests`. These tests use blank
and in-memory documents; no fixture server is needed. No production model or
signed-in-account qualification is implied by these checks.

### Webpage rendering regression suite

Run `swift test --filter 'BrowserRenderingAuditTests|BrowserScrollFitTests'` on
macOS. These fixtures exercise Kolmogor's WebKit configuration and real pane
in windows that are never ordered on screen. They separate page painting from
problems in the native host:

- **Horizontal fit:** in a 500-point pane, build 780 measured a clipped
  decoration as a 1,400-pixel document and applied 45% zoom. Check both root
  and body overflow propagation, a vertically scrollable article, real
  horizontal overflow, and an intentionally wide body with outer gutters.
- **Presentation:** presenting the same view twice used to detach it and cover
  native controls. Verify attachment count, z-order and hit testing before and
  after an agent render lease. While the live page is elsewhere, show a status
  only in that tab; restore the same document after the last lease.
- **Engine controls:** compare sampled grid, SVG and canvas pixels with an
  unmodified WebKit view on the same machine at two widths. Also exercise a
  nested scrolling frame with a sticky toolbar and reachable end of document.
  These are not compatibility claims about a signed-in site or other OS builds.

### Earlier ChatGPT and sign-in qualification

On October 6, 2026, the Developer ID signed Swift app installed at
`~/Applications/Kolmogor.app` completed two live ChatGPT harness tasks with Chrome
disconnected and the Browser pane hidden. A local `/usr/bin/uname -m` execution
exited 0 and returned `arm64`. A separate task opened the existing synthetic
fixture app and read its exact marker through `computer_v2_read_page`, without a
CLI call. Each task closed only its owned Temporary Chat tab; the human ChatGPT
home tab stayed selected. After restarting Kolmogor, both assistant replies were
present in local history and the ChatGPT profile remained usable. This verifies
the installed Swift transport, not the deferred Rust runtime migration or other
providers. The build tested in this checkpoint did not yet restore open browser tabs.

The focused event, session, transport, response-codec, catalog, routing and
AppState scopes passed 86 Swift tests; the fixed adapter passed 8 JavaScript
tests. These scopes cover lost wakeups, source and owner validation, bounded
deadlines, cancellation, late completion evidence, literal insertion, rendered
Markdown lineage, changed-body rejection and exact-tab cleanup.

The later signed Swift build `0.1.2 (3)` qualified human pop-up support with
57 focused Swift tests across session lifecycle, pane state, launch isolation and
embedded model transport. A separate nonpersistent native loopback fixture
passed six paths: direct navigation, blank-first asynchronous navigation,
targeted form POST, `noopener`, COOP and blank `document.write`. It verified
shared synthetic cookies, exact opener callbacks where permitted, one initial
request, child-only teardown and selection restoration. The fixture's ports
are separate origins on the same site; it does not establish cross-site cookie
or provider compatibility.

With the existing Google profile already signed in, the installed app's Claude
"Continue with Google" opened the real account chooser, completed the standard
identity consent, closed its pop-up and returned to the authenticated
`https://claude.ai/new` composer. The previous build rejected this same action
as a disabled pop-up. No user-agent change or Chrome connection was needed.
That run qualified browser sign-in for the tested account/session. In that
`0.1.2 (3)` build, Claude inference still used the Chrome transport.

### Three-provider inference

The `0.2.0 (4)` Swift build routes ChatGPT, Gemini and Claude inference through
the embedded browser. See [provider qualification](EMBEDDED-PROVIDERS-QUALIFICATION.md)
for live harness results, automated checks and the remaining limits.

### Private background sessions

The locally installed `0.3.1 (7)` Swift build keeps inference pages private from
the human Browser pane and preserves native typing focus. See
[background session qualification](BACKGROUND-WEBSITE-SESSIONS.md) for the final
three-provider terminal/UI results and 91-test regression run.
