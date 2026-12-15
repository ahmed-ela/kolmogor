# Website model choices

Kolmogor's Swift desktop runtime discovers choices from the signed-in ChatGPT, Gemini, and Claude websites and sends website inference through its owned embedded browser. ChatGPT now has a Chat-only power-preset contract with automatic selection of the highest offered plain GPT family. Gemini and Claude retain exact website-family choices. Neither contract identifies an immutable backend model version.

**Complete live qualification of all advertised choices is pending.** Earlier provider-default harness results in [BACKGROUND-WEBSITE-SESSIONS.md](BACKGROUND-WEBSITE-SESSIONS.md) and [EMBEDDED-PROVIDERS-QUALIFICATION.md](EMBEDDED-PROVIDERS-QUALIFICATION.md) do not establish that every concrete choice works. Automated fixtures, source changes, builds, installed-app behavior, and live provider results are separate evidence.

On October 31, installed build339 passed fresh literal `hi` tasks for all five
ChatGPT Chat presets with exact selected family/power evidence and confirmed
cleanup. See the [Chat preset qualification and remaining timing limit](CHATGPT-CHAT-PRESET-QUALIFICATION-2026-10-31.md).

The current Chat-only contract supersedes the earlier remove-Latest preference and the historical ChatGPT family tables below. It is implemented in source; signed installed validation and live qualification remain separate. Build 66's four direct human controls failed with the same native -1000 / POSIX 22 error chain across normal app restart, family and temporary-mode changes. Empty-page selector inspection established the controls described here, not a network fix or a successful inference. See the [current benchmark and receipts](HARNESS-WORKFLOW-BENCHMARK.md#requested-chat-power-presets-and-selector-observations).

On October 8, signed installed build34's human Google search and Gemini composer loaded without CAPTCHA. One explicit website-model refresh cleared the stale saved Gemini checkpoint. Google had already recovered before refresh; the original challenge trigger remains unknown, and no post-recovery model turn was submitted. See [the experiments, recovery explanation and deferred first-request follow-up](GOOGLE-VERIFICATION-RECOVERY.md).

## Discovery and selector

The composer and Settings model-refresh buttons are temporarily commented out.
The refresh component, native actions and automatic discovery remain available
in code; the explicit refresh paths described below are not currently exposed by
those buttons.

After the privileged app UI and its background render host are ready, `AppState` reuses cached choices and starts one bounded discovery pass only for providers without a saved catalog. Opening or relaunching the app with all three catalogs cached makes no discovery page requests. The task composer refreshes only its selected website provider: **Refresh Gemini models** reads Gemini without probing ChatGPT or Claude. The Settings-wide **Refresh website models** action still explicitly refreshes all providers. Unknown or malformed provider-scoped bridge messages are rejected instead of becoming an all-provider refresh. Both paths retain the idle, readiness, discovery, cleanup and unchanged-checkpoint checks. Equivalent refresh requests share an in-flight pass. An explicit recovery request can extend a startup pass, but it retains its own recovery authority instead of being silently consumed by an already-running non-recovery startup read. Each provider receives at most one pending equivalent intent; a distinct explicit recovery can require a second sequential read. Each requested provider is inspected sequentially in an app-owned background `WKWebView` using the provider's configured sign-in profile. These pages are excluded from the human tab strip; the background-session ownership and cleanup rules still apply.

The fixed provider adapters inspect the actual picker and close menus they opened. They do not populate choices from marketing documentation, an API catalog, or an assistant's self-description. Gemini and Claude advertise enabled model-family leaves; their thinking and effort controls remain separate. ChatGPT instead advertises the five observed Chat powers: **Instant, Medium, High, Extra High and Pro**. Work and Sol are excluded from this Chat contract. Disabled controls, upgrades, descriptions, ambiguous identities and unsupported menu shapes cannot establish availability.

For each Chat inference, the selected family must be the highest enabled plain GPT version in the associated observed family menu. Numeric components determine ordering, so GPT-6.10 follows GPT-6.9. Sol, Work and other suffixes are not plain GPT versions. Equivalent or duplicate versions, leading-zero components and ambiguous menus fail verification. “Latest” names this policy; it is not a literal website option. A native parser independently validates the bounded offered-family list and the resolved family/power evidence.

The October 29 Gemini observation contains **3.5 Flash-Lite, 3.8 Flash, 3.1 Pro and 4 Argon**. New numeric versions of these families come from a fresh enabled website menu, not a hardcoded release list. Google's [model overview](https://support.google.com/gemini/answer/18648722?hl=en-ci) describes the families and plan-dependent availability; it is not account-specific discovery evidence. A subsequent CAPTCHA prevented another fresh catalog read, so these remain the last observed choices.

Each successful provider result replaces that provider's cached choices. A provider failure retains its previous cache and reports a provider-specific refresh error. Cached options are previous observations, not promises of current availability. The cache is `Computa.websiteModelChoices.v3-chat-latest-power`, bounded to 32 choices per provider, 96 overall and 100 KiB. Migration validates the complete prior `v2-chat-product` or `v1` catalog before preserving Gemini and Claude entries. Prior ChatGPT entries are removed until fresh discovery proves the family and power contract; migration cannot invent availability or hide duplicate malformed entries.

The task and Settings pickers hide **Website default** for all providers and hide local models. They offer specific website choices and supported API models, with provider icons and the specific model name; accessible labels retain provider names. A saved hidden default remains identified in its trigger without being reinserted into the options or silently substituted. Gemini and Claude's legacy implicit-default inference routes remain supported. ChatGPT requires an explicit power preset: its old Website default, literal Latest, Sol and concrete-family IDs remain readable in history but cannot start a new inference. Defaults and idle chats with retired ChatGPT selections move to an observed Medium preset, then Instant or another observed preset. Without one, the saved default appears as disabled **Choose a Chat preset** until discovery succeeds. Active or queued turns retain their captured identities; recorded messages are not rewritten. Other valid saved choices absent from the current cache remain unavailable, and invalid website IDs cannot fall through to local inference.

Chat power and family are separate evidence dimensions. Native inspection saw power values 1–5 while the associated DOM slider used 0–4. The slider had no direct label; its owning Power menuitem belonged to the exact popup referenced by the expanded Select ChatGPT model button. Family radios appeared in that same popup. The fixed adapter must establish these structural relationships rather than identify an arbitrary slider by position or a numeric value alone. Claude and Gemini effort settings remain outside their family-choice contract; see [Claude's settings](https://support.claude.com/en/articles/8664678-change-the-model-effort-and-thinking-settings) and [Gemini's model and feature availability](https://support.google.com/gemini/answer/16275805?hl=en).

On a fresh page the **Select ChatGPT model** button can initially show a
family name such as **GPT-6.3 Astra**. During discovery or the first selection,
that exact caption format permits opening the picker for inspection. If it
opens directly to a model list with no checked radio and no Power control,
the adapter can choose the highest eligible numbered GPT family once. It
then requires the associated Power panel, sets the requested effort and
reopens the model list to verify the checked family. A missing slider,
a different family or an unconfirmed effort stops the request before input.

The closed button normally shows Instant, Medium, High, Extra High or Pro.
Opening that picker changes its caption to
**Thinking effort**, so the open caption cannot establish the power. A read
starts with a fresh canonical closed label, observes the checked highest plain
GPT family in the active associated popup, closes its owned popup, and requires
the same canonical power on the same restored enabled button. The popup may
remember the Family panel on reopening; a read does not require reopening an
inactive Power panel. Closed buttons may remove `aria-controls`; that alone
does not invalidate acknowledged closure.

Changing power requires the visible enabled Power menuitem and its physically
rendered SPAN thumb with ordinal 0–4. Accessibility suppression on the thumb or
a wrapper strictly inside that exact item does not hide its metadata. Inert or
hidden state at or above the Power item, disabled controls, foreign or CSS-
hidden metadata, duplicates and unsupported shapes block input. After focusing
the Power item, the adapter checks the same enabled trigger, item, thumb and
ordinal before one arrow event, then requires exactly one ordinal step. Power
changes precede family selection; an unexpected reset by the family choice
rejects the operation instead of repairing it. Scoped inactive slider metadata
can detect contradictory or changed selection but cannot authorize a read or
input. Bounded `chatPower` and `chatHeader` diagnostics contain only structural
flags, recognized ordinals and fixed panel modes.

## Stable local identity

`WebsiteModelChoice` has three fields: `provider`, `key`, and `label`. Providers are exactly `chatgpt`, `gemini`, or `claude`. Keys and labels must each be 1–128 UTF-8 bytes, NFC normalized, without control characters or surrounding whitespace. Duplicate keys or duplicate labels invalidate a provider discovery result.

A concrete local model ID is:

```text
browser/<provider>/choice/<unpadded-base64url-of-canonical-JSON>
```

The encoded JSON contains exactly `key` and `label`, with sorted keys. The provider is in the path. Parsing requires the canonical round trip, so extra or duplicate fields, alternate encodings, padding, and malformed identities are rejected. The ID is self-contained: restoring a chat does not depend on a mutable global model-name registry.

The native start request passes the provider and a `modelChoice` string containing canonical JSON with exactly `key`, `label`, and `provider`. An inference retains that full ID. Chat preset keys are `chat/latest/instant`, `chat/latest/medium`, `chat/latest/high`, `chat/latest/extra-high` and `chat/latest/pro`. Canonical identities name the power, including the stable label Pro. The observed catalog can display a resolved family name such as GPT-6 Pro without baking that family into the Pro inference identity. The independently resolved family is carried in `chatSelection`, not inferred from a power label. A mismatched expected identity fails closed; the request model echo is not response attribution.

The old IDs still parse for saved history. `browser/gemini` and `browser/claude` retain their implicit-default behavior and carry no exact-choice claim; the runtime accepts missing legacy model evidence for those routes. `browser/chatgpt` is not an inference fallback: runtime, server and embedded-transport admission require an explicit current Chat preset before acquiring a website lease. Neither changing a selection nor cleaning up a website conversation deletes the local Kolmogor transcript.

## Session pinning and failure behavior

A website session is pinned to its owning Kolmogor task, provider, route, session token, and exact local model ID. Tool continuations reuse that session only while those identities remain identical. Before a model or provider switch, the server finishes any retained old session through its original transport and exact token, and requires cleanup reported as `deleted` or `not_created`. Only then may it start the replacement. Unconfirmed cleanup blocks the replacement and retains ownership for another cleanup attempt, including when the previous turn's cleanup failed and the UI subsequently changed providers. Runtime provider changes also use the existing retirement and cleanup path.

The selected choice is verified during preparation, immediately before Send in the provider adapter, on admitted ready/running/complete snapshots, and with a fresh native verification after awaited adapter results. These checks run alongside the existing session-token, document-generation, route, conversation, first-user fingerprint, and response-ownership checks. A proof copied from an earlier page or from before an asynchronous mutation is insufficient.

For Chat presets, both the embedded transport and Responses server pin the resolved family and power at the first accepted proof for that inference. A stable Medium ID cannot hide a family change between readiness, submission and completion. Subsequent snapshots must still resolve the highest offered family and match the pinned family/power. A new inference resolves the policy independently; it cannot change an existing inference's attribution or replay a failed prompt.

ChatGPT's focus-only preparation and read-only model verification each use one fresh final model read. Preparation does not insert text or click Send. Before admitting a successful awaited read, the adapter rechecks the exact owned URL, HTTPS provider origin, token, temporary mode, and preparation user count; native validation still follows. Insertion, Send readiness, submission, and response inspection retain their model checks before and after the operation.

During initial preparation, an already claimed concrete model-selection phase can advance while its owned popup hides the composer or temporary-mode control. Native inspection still requires zero users, zero responses, no conversation URL, the same document generation and route, and a previously verified temporary session. This branch cannot claim selection from an arbitrary hidden editor or bypass initial composer/mode preparation. It admits ready state only after the selection operation returns exact proof and a fresh native model verification succeeds. Ready confirms that proof and current temporary mode; the later prepare operation independently checks the actual composer before inserting any prompt.

Chat verification shares one 1,800 ms deadline for the active family proof and
fresh closed-power acknowledgment. After clicking a different family, it must
observe that family as checked and still highest among the enabled plain GPT
choices. A family choice can return to its associated parent popup. Under the
unchanged fresh-session identity and empty-message guards, the adapter may
dismiss that exact associated popup once with Escape. The closure attempt is
claimed before dispatch; an unrelated or ambiguous menu, trigger drift, lost
acknowledgment, or repeated settlement fails. A hidden checked family radio
cannot supply positive family proof. Canonical header changes are latched,
including a change followed by restoration before the next read. The open
Thinking effort caption is a presentation state, not a selected power.

An observation that opens a picker acknowledges its closure only after the same enabled trigger is visible, its `aria-expanded` and `data-state` attributes report closed (or are absent), and every visible menu is gone. Removing the popup alone is insufficient: a framework may update its trigger later. This wait uses the existing observation deadline and does not add another opening click. Content-free read diagnostics identify the fixed call scope, validated adapter action and selection-attempt state, without logging page, prompt or response text.

If the first primary opening of the fresh read is not acknowledged within at most 900 ms, this specific post-selection read may make one extra opening after reinspection. The same single enabled trigger must still be closed, all associated menus absent, and the exact owned document URL, provider origin, and token unchanged. The session must remain temporary and empty: native expected user counts exactly `[0]`, zero actual users and assistants, no submitted first message, and no bound private or native first-message fingerprint. The extra-opening flag is claimed before clicking and cannot reset on another invocation.

While the owned model menu is open, its modal can hide the temporary-mode control from Accessibility. Continuous checks retain the same identity, first-message, and empty-session guards; temporary-mode visibility is checked again with the full guard at closed settlement, before either primary opening, and after acknowledged owned closure before returning proof. Actual selected-model evidence and full native ownership validation still gate Send. Elapsed time or rendering callbacks do not prove selection or a framework commit, and paused rendering callbacks cannot authorize a weaker proof. General and established-session reads receive no extra-opening allowance. Family selection, secondary navigation, closure, editor actions, and Send cannot be replayed by this recovery. Thrown click failures, lost adapter callbacks or closure acknowledgments, ambiguous controls, and mismatches fail.

All three fixed provider adapters recheck their actual current temporary-mode controls after the final awaited selected-model read and owned-popup closure for concrete inference actions, including a verification before the first message. The check uses a provider callback that reads the current DOM, not the earlier snapshot's mode flag. Missing or failed current mode proof rejects the result. Discovery, selection, diagnostics, Stop, and legacy actions without an expected concrete choice retain their existing mode checks.

Read-only model observations share one allowance to discard a crossed observation and take a fresh full `inspect`. This can handle the user DOM appearing for an already acknowledged Send, or a provider framework replacing an already pinned first-message root and payload body. Replacement recovery requires both old objects to be disconnected, different connected current objects, the same user count and exact normalized payload, the same marker and existing provider identity, and a freshly computed fingerprint matching both native and private pins. Owner, document, temporary-mode, and fresh-node checks still apply. Changed content, a wrong marker or identity, and another replacement during verification fail. The allowance stays consumed through nested model checks and route refreshes; it does not permit another insertion, Send, or mutation retry.

Nested read-only checks also preserve a finite route-refresh allowance for genuine first-conversation creation or ChatGPT's owned local-to-public conversation promotion. They discard each crossed result and use a fresh full `inspect`, retaining document generation, private ownership, temporary mode, and first-message lineage requirements. During the first submitted inference only, before any conversation is bound, an empty-to-local ChatGPT transition may retain one refresh for that local route's subsequent public promotion. The local-to-public edge consumes it. Direct empty-to-public creation or promotion of an already bound local conversation consumes the original allowance immediately. Another local route, public-to-public change, foreign provider route, or document change cannot acquire another refresh. This monotonic route graph does not reset the separate consumed observation allowance or relax editor-action route checks. Unknown or unrelated navigation remains an ownership failure.

Missing or malformed choice proof produces `modelUnverified`; an observed different selection or response attribution produces `modelMismatch`; an unavailable menu choice produces `modelUnavailable`. The runtime does not admit the response, substitute a different family or provider, route to a local model, or replay the prompt automatically. A website can still accept a Send before a later mismatch is detected; rejection of that response is not a claim that nothing reached the website. An uncertain Send acknowledgment does not authorize another Send.

The embedded transport uses versioned page-change notifications to wake response reads. Reading a new snapshot still validates the choice; an event is not itself model evidence. Website usage limits and sign-in requirements continue to apply.

## Cleanup receipts and recovery

The runtime records automatic and manual website cleanup in the private `WebsiteSessionCleanup-v1` store. Each finite receipt identifies the original task, thread and turn when available, the app runtime generation, attempt, trigger and outcome. It contains no conversation URL, session token, prompt or reply. A `closed` receipt requires the original guarded transport to acknowledge `deleted` or `not_created`; the runtime saves the receipt before retiring that exact owner and publishing the result. An `unconfirmed` attempt retains the original session for another cleanup attempt. `no_owned_session` describes current app ownership only and cannot prove deletion of an earlier website conversation. If local persistence fails, the receipt explicitly reports `receiptSaved:false`.

An idle failed website task exposes **Retry website cleanup**. This action pauses its prompt queue and asks the runtime to clean up only that task's original session. It sends no prompt, starts no model, resumes no failed turn and does not change the task's status or transcript. Duplicate requests, active turns, approval handling, compaction and shutdown are guarded before the asynchronous operation. Changing the selected model cannot redirect cleanup to the new provider. A saved receipt can be projected onto the same reloaded thread, but it never recreates live session ownership. Repeated in-process history loads preserve the original live task identity.

The store uses bounded private files and atomic publication. Records are observations, not authorization to retry an inference. Live qualification checks automatic cleanup separately from the provider response and selected-model proof.

History loading restores the outcome of the latest actual user turn. Saved terminal errors or interruptions remain Waiting, while a later successful user turn supersedes an older failure. Active turns with transient errors remain Running. Rejected assistant claims are excluded, and missing output alone does not prove failure. Older chats display the engine error actually retained in their history; unrecorded website diagnostics are not reconstructed. Future supported finite website diagnostics are saved privately under `WebsiteTurnFailureStore-v1`, correlated to the original thread, turn and model and admitted only after exact native error reconstruction. Both terminal error and completion events use this path. A restored error never recreates browser session ownership.

## ChatGPT normal Chat product mode

ChatGPT model labels can appear in both normal Chat and Work. A model label, root URL, or `temporary-chat=true` query alone cannot establish which product mode produced an answer. Kolmogor opens each owned discovery, fresh inference and standby page with the fixed link `https://chatgpt.com/?model=auto&disable_auto_send=1`. This asks the site to show the Chat composer with automatic sending disabled. The link never contains a prompt. While the site is consuming the link, preparation waits within its existing deadline. The normal checks still apply on the empty root and the requested model must be verified separately. Before discovery or inference, the fixed adapter observes one semantic **Composer mode** group with enabled, unambiguous Chat and Work controls and their role-appropriate selected states. Chat must be selected and Work unselected. If the owned empty root currently selects Work, the adapter may claim one actual Chat click; a later fresh observation must acknowledge the change. Missing or conflicting controls fail rather than imply Chat.

The exact recognized, visible complementary pair may initially render disabled while the empty normal root hydrates. Before any product proof or Chat, temporary, model or submission claim, its fixed `chatModeHydrating` signal grants only pending inspection within the existing preparation deadline. Disabled controls establish no evidence and authorize no clicks. Missing, ambiguous, hidden or conflicting controls, and an existing invalidated proof cannot use this allowance. Once normal Chat is proven, loss of enabled controls before the temporary transition invalidates it. After the temporary transition is acknowledged, hidden or disabled complementary Chat-on/Work-off controls may retain the pinned proof; current physical temporary mode and the absence of contradictory Work evidence remain required.

Only that owned normal-Chat document can claim the explicit temporary-chat button transition. Readiness requires the rendered temporary-mode acknowledgment after the claim. The private proof pins the owner, document and provider origin and survives the owned SPA conversation promotion; an exposed Work selection or conflicting controls invalidates it. The temporary URL cannot bootstrap a missing proof.

Every embedded action admitted as product-ready carries separate finite `productModeEvidence` with `product:chatgpt`, `mode:chat`, `source:composer_mode_control` and `temporaryTransition:not_requested|acknowledged`. Native checks reject missing evidence or transition regression and perform a fresh read-only product observation after awaited actions. The existing claimed pending model-picker phase can finish closing while its modal hides a previously verified temporary control; terminal readiness, insertion, Send and response admission still require the physical mode. The native Responses server independently requires the acknowledged product proof at ready, submission and response boundaries, including Website default. Private model sidecars retain that proof alongside model identity and document lineage. This establishes observed website product mode and selection, without claiming backend model attestation.

An invalid product proof returns finite `product_mode_unverified`, `retryable:false`, and `required_action:inspect_website`. It cannot cause an automatic prompt replay. A later rejection can occur after one genuine Send; it does not imply that the website received nothing.

## External website gates

The native transport classifies known checkpoint URLs before provider JavaScript or a loading wait, after an awaited adapter result, and after a failed JavaScript callback that may have crossed navigation. Classification reads the current native `WKWebView.url`; it does not execute the model adapter on a foreign checkpoint or adopt that page as the conversation. Only HTTPS URLs without user information and with no explicit port or port 443 qualify for a known gate.

For Gemini, the exact hosts `google.com` and `www.google.com` with path `/sorry` or a descendant of `/sorry/` produce human-verification failure. Lookalike hosts, plain HTTP, other ports, credential-bearing URLs, `/sorry-about`, query text containing a checkpoint URL, and another provider's Google route do not qualify. Known sign-in routes include `accounts.google.com` for Gemini/ChatGPT, and exact provider-origin path roots `/auth` or `/login` for ChatGPT, `/login` or `/signup` for Claude, and `/signin` for Gemini. Existing fixed-adapter sign-in and usage-limit signals remain supported. Other nonempty URLs outside the accepted provider pages produce unexpected-page failure, including an unknown redirect observed after a callback or across an await before generation validation. An initial unbound `about:blank` and a missing URL retain bounded loading hydration; a bound blank page cannot receive that allowance. Accepted-origin document changes and unrelated conversation routes still face the existing generation and ownership checks.

Typed external failures preserve `type: browser_model_error` and the finite user message, and add the following metadata:

| `code` | `retryable` | `required_action` |
| --- | --- | --- |
| `website_verification_required` | `false` | `complete_website_verification` |
| `sign_in_required` | `false` | `sign_in` |
| `website_usage_limit` | `false` | `wait_for_quota_reset` |
| `unexpected_website_page` | `false` | `inspect_website` |

Other failures do not acquire recovery metadata from a matching error string. URL/query tokens, account contents and credentials are excluded from the error and finite diagnostic message. `retryable: false` forbids automatically continuing the current attempt; it does not claim the account can never recover.

A recognized external failure is latched on its owned inference session. Further Poll or Send requests return that same failure without another adapter read, insertion or Send, even if the page later returns to an apparently valid URL. CAPTCHA, sign-in and usage-limit failures also establish an in-memory gate for that provider in the shared browser transport. The gate rejects new inference sessions and automatic discovery before opening another page, fails existing sessions for that provider, and wakes their active waits. Other providers can continue. An unexpected route or ownership error does not establish this provider-wide gate.

To recover, resolve verification or sign-in in Kolmogor's built-in Browser, or wait for the provider's quota to reset, then choose **Refresh website models**. That explicit action may open a prompt-free discovery page while the gate continues to protect other requests. Only successful menu discovery and its confirmed unused-page cleanup can clear the unchanged gate. A failed discovery or a new gate observed during recovery leaves the provider blocked. Recovery does not revive failed tasks or replay their prompts; start a new attempt after refresh succeeds. Finish and Cancel remain available through the original ownership and cleanup checks: classifying a checkpoint cannot confirm deletion, adopt a new document or free retained ownership through a weaker rule. A gate detected after an acknowledged Send is not proof that no prompt reached the provider.

The original generic readiness path allowed up to three bounded local read retries before any mode toggle or submission. The repeated Pro diagnostics were local native URL/host inspections, not repeated website messages or navigation requests. Known external gates now bypass that hydration retry. Reusing cached catalogs and stopping new sessions while a provider is blocked reduce needless traffic; they do not guarantee that a provider will never request a CAPTCHA. The observed CAPTCHA does not establish that WebKit or its version caused the rejection. The earlier failed private view's exact redirect destination and whether browser characteristics, network/IP reputation or request rate caused it remain unproven. A successful Flash-Lite task in the same runtime establishes useful compatibility evidence without identifying Google's blocking reason.

This change does not add a guessed same-origin challenge DOM detector. An unfamiliar verification page that retains an accepted provider URL and lacks a supported adapter signal can still produce a generic readiness/composer/model error. Recognizing the trusted native route is a narrow early gate, not universal challenge detection or automated CAPTCHA completion.

## Host tool handoff

The shared endpoint now follows the supported [Open Responses interface](OPEN-RESPONSES.md), including JSON and SSE modes, standard error fields, local tool-choice enforcement and a separately tested Codex custom-tool compatibility profile. This protocol qualification remains separate from live website-model qualification.

Every website inference receives a fresh contract built from that request's validated tool schemas, including tool-result continuations. The contract frames the exchange as a structured-output RPC request to Kolmogor's local host functions. The model retains its website identity and governing rules; serialized application roles do not replace them. References to a Kolmogor or local-assistant persona inside serialized instructions label the application's task context, not the website model's identity or native capabilities. The complete original Responses request is preserved inside the application-context envelope, including the user's scope, history, current function schemas, and `tool_choice`.

For a supported authorized operation that remains necessary, the model can return ordinary website text containing the offered `tool_calls` JSON for Kolmogor's external local parser. The website does not execute that JSON. Kolmogor validates the envelope, enforces native permissions and approvals, executes admitted host requests, and supplies their matching outputs to a subsequent inference. Offering a tool does not require a call, and the model must not fabricate execution or revive historical tool names. Unsupported or denied operations remain subject to the actual native restrictions. A refusal or final answer without the requested native observation is a failed tool qualification even if the website response and native turn complete normally.

For a final reply, Kolmogor unwraps the `text` value of the `message` envelope before displaying it to the user. A user's instruction to return only file contents therefore applies to that value; the website transport still requires the single JSON envelope. The fresh handoff states this explicitly. It does not relax the strict parser, repair malformed output, change the original request serialization, or allow a plain-text answer to replace the required envelope.

Malformed reply diagnostics add `code: malformed_website_reply`, `retryable: false`, a finite `reason`, the reply's UTF-8 byte count as `reply_bytes`, and `json_fenced` indicating whether the existing parser removed a supported JSON fence. Reasons are limited to `invalid_json`, `not_object`, `missing_or_unknown_type`, `invalid_message_text`, `invalid_calls`, `invalid_call_name`, `invalid_envelope_fields`, and `invalid_message_phase`. Classification first confirms the existing parser's malformed-envelope failure; valid replies and other parser failures retain their behavior. Diagnostics contain no reply text, arbitrary JSON keys, tool names, arguments, prompts, or credentials. They do not repair output, dispatch rejected tool calls, or retry inference.

For an explicitly selected local debugging task, the runtime supports a one-shot rejected-reply capture at `<runtime CodexHome>/WebsiteReplyDiagnostics-v1`. Capture is disabled until an operator creates that existing directory with mode `0700` and its regular, owned `arm.json` with mode `0600`, containing only `{"taskID":"<exact local UUID>"}`. It records at most one rejected parser input, bounded to 220,000 UTF-8 bytes, with finite failure, model-selection and extraction metadata. It does not separately collect request prompts, page HTML, cookies or HTTP headers. Successful replies are not captured. The arm must be removed when the selected debugging task finishes; an existing record is never overwritten. Records and arms remain private local artifacts and must not be committed or shared as ordinary logs.

The capture uses no-follow file descriptors, exclusive claims and atomic publication. Invalid permissions, ownership, links, arm data or output state skip capture without changing the original error. The Claude adapter additionally reports finite JSON validity, known envelope type, selected extraction and rejection-reason fields; these explain literal-code admission versus rendered-text fallback without admitting additional response forms. A `json_fenced:false` error describes the parser input and does not establish whether the website rendered a code block. None of these diagnostics repair a reply, dispatch rejected calls, replay a prompt or establish a successful fixture.

This handoff does not register website-native tools or give the website direct filesystem access. Kolmogor's ordinary built-in browser tools use `EmbeddedBrowserTabTransport` through `EmbeddedBrowserControlBackend`, without requiring Chrome. They list and bind human tabs, create background task-owned tabs, navigate, read bounded visible DOM semantics, click or fill exact observed controls, wait for DOM changes and close only task-owned tabs. Inference conversations and the privileged app UI are excluded from that inventory. Reads expose snapshot IDs and element indices through the shared AX-style text format; their source is `computa_webkit_dom`, not a native accessibility-tree capture. This tool set has no browser screenshot operation. Separate computer tools use their own native-app bindings and access checks. The ordinary WebKit driver has offline fixture coverage; that does not establish a completed installed-provider workflow under the current Chat preset contract.

Local terminal and native-app capabilities depend on the schemas and permissions actually offered for the inference. Full Access changes eligible approval handling, not sandbox or macOS access boundaries.

## What model verification proves

Chat presets additionally require `chatSelection`, with exact `family` and `power` identities and `automaticFamily: {"policy":"highest_offered_plain_gpt","offered":[...]}`. The family key and label must name the same plain GPT version; the power key and label must be one of the five canonical pairs. The offered list is bounded to 32 unique plain versions, and its highest member must equal the resolved family. Native comparison pins these dimensions independently of the stable preset ID. Missing, extra, malformed or contradictory fields cannot authorize the preset. Chat presets require `website_selection` and no `response` field: repeating a synthetic preset key cannot establish which family and power produced a response. The independent response-attribution form below remains available for Gemini and Claude family choices, not Chat presets.

The general family-selection parser accepts this bounded evidence schema:

```json
{
  "selected": { "key": "<observed key>", "label": "<observed label>" },
  "verification": "website_selection",
  "source": "model_picker_label"
}
```

For Gemini and Claude family choices, `source` is optional and, when present, must be `model_picker_label`, `checked_model_option`, or `selected_model_indicator`. Chat presets require `selected_model_indicator` together with the family/power evidence above. This source combines a fresh canonical closed-power label with the active checked family control; focus or active styling alone cannot establish selection. The selected key and label must exactly match the requested concrete choice. All three sources remain selection-only proof, supported explicitly as `website_selection`.

When the website exposes response attribution, evidence can instead contain:

```json
{
  "selected": { "key": "<observed key>", "label": "<observed label>" },
  "verification": "response_reported",
  "source": "checked_model_option",
  "response": {
    "key": "<response model key>",
    "label": "<response model label>",
    "source": "response_attribute"
  }
}
```

Response sources are limited to `response_attribute` and `response_label`. Response identity must equal the selected identity exactly. `response_reported` without response attribution, or `website_selection` with response attribution, is malformed. Unknown fields, sources, verification levels, types, and unbounded identities are rejected.

| Evidence | Supported conclusion |
| --- | --- |
| Fresh `website_selection` | The website controls showed the requested choice at the checked stages. |
| Matching `response_reported` | The website additionally attributed the captured response to that choice. |
| Response `model` field | Echoes the requested local ID; it is not independent provenance. |
| Assistant self-identification, output quality, timing, or a correct marker | Does not establish model identity. |

Independent native evidence is included in Responses metadata at `metadata.computa_website_model` when present. No evidence is invented for a legacy response that lacks it. Website attribution is still a website label, not cryptographic attestation or disclosure of the actual backend build. Backend version remains unknown, including for automatic routing or silent provider fallbacks that the website does not expose. Receipts must retain the distinction between selection-only and response-reported proof.

## Private native evidence records

The desktop runtime configures a private sidecar directory at:

```text
<runtime CodexHome>/WebsiteModelEvidence-v1/<local-task-UUID>.jsonl
```

The local Kolmogor `taskID` and App Server `threadID` are distinct identifiers. The filename and `taskID` use the local task UUID. After starting or resuming the App Server thread, runtime registration adds the actual native `threadID` to subsequent records. A record without that mapping cannot independently be matched to a native rollout thread.

Each verified inference has an `inferenceID` and records these phases:

- `submission_verified`: persisted after a successful Send acknowledgment. The adapter checked the choice immediately before Send; this record is not a timestamped `before_send` event.
- `complete`: persisted after response proof and the tool/final envelope have validated, before returning the response stream.

Schema version 1 records contain UTC timestamps, local task ID, registered native thread ID when available, exact model ID, provider, inference ID, phase, session token, inference sequence, document generation, actual pre-Send `baselineResponseCount`, latest observed `responseCount`, optional first-user SHA-256 fingerprint, and model evidence. The fingerprint is omitted until it is bound. Records contain no raw prompt, tool payload, response text, cookies, or credentials.

A fast response can already be rendered when the Send acknowledgment returns. Its actual acknowledgment count remains truthful; the exporter does not replace it with the earlier baseline. A completion must exceed the count before Send, and may equal the acknowledgment count. Both count fields are required bounded integers from 0 through 10,000, excluding booleans. The baseline stays identical through an inference, actual snapshots stay monotonic, and the next inference's baseline equals the prior completed count.

The store uses directory mode `0700` and file mode `0600`, tightens an existing directory's permissions, refuses direct directory/file symlinks, and writes atomically. A record is bounded to 4,096 bytes; each file to 1 MiB; creation of new files to a directory with fewer than 256 entries. Sequence and response count must be bounded integers, excluding booleans. Invalid context or failed persistence skips the record; missing records cannot be treated as successful qualification. This is a bounded evidence store, not an unbounded transcript or a tamper-proof audit log.

## Qualification requirements

Automated coverage exercises catalog identity and restoration, provider refresh isolation, unavailable selector states, concrete routing, adapter menu discovery and selection, exact associated parent-popup dismissal and bounded primary-opening recovery after ChatGPT family changes, paused rendering callbacks and crossed fresh-session scope, exact session reuse, cleanup before switching, wrong or stale choice proof, finite response-attribution sources, metadata distinct from request echoes, native exporter scope/permissions/bounds, current host-tool schemas and unchanged request serialization, and asynchronous page changes. Synthetic provider fixtures test these contracts; they do not establish current live website compatibility.

A live qualification receipt for each advertised choice must correlate the following independently:

1. The actual account's discovered menu choice and exact local model ID.
2. The installed desktop app's native rollout `session_meta.payload.id` and exact turn ID, with `task_started`/`task_complete` time bounds and the same concrete ID in turn context.
3. Raw app-produced sidecar lines within that turn window, with `threadID` equal to the rollout ID, a stable separate local `taskID` matching the sidecar filename, and matched submission/completion inference IDs.
4. One owned website session and document generation, contiguous non-overlapping inference sequences, matching pre-Send baselines, monotonic actual response snapshots, a completed count exceeding its baseline, and stable first-user fingerprint through a tool continuation. The next baseline must equal the prior completed count; a completed count need not exceed an acknowledgment count that already observed the answer.
5. An actual native tool read of a fresh local marker absent from the prompt, successful correlated tool output, and the exact clean final answer.
6. Selection-only versus response-reported website proof for each inference, with no claim of backend identity when it is absent.

Raw exports and their digests must be retained before later turns append records. A manually assembled evidence wrapper, requested-model echo, or copied historical provider result cannot replace the native export. Send counts, cleanup success, browser focus behavior, installed artifact identity, and human selector behavior require their own observations; the sidecar alone does not prove them. Per-choice results belong to their exact signed installed candidate and independently observed running executable. Preserve passes and failures from earlier candidates separately rather than aggregating them into the current candidate's matrix. Preparing fresh fixtures, signing a build, or declaring a native turn complete cannot establish a live harness pass.

Negative live and fixture checks must include unavailable choices, changed selections before Send and before response admission, conflicting attribution, stale documents, invalid IDs, unsupported menus, interrupted cleanup, and uncertain acknowledgment. They must confirm failure without silent fallback, automatic replay, or unverified response admission. Synthetic negative coverage and a completed positive marker turn are separate evidence.

### External execution relay framing

Website instructions now describe Kolmogor as an external desktop execution relay. The website assistant writes an action-request document; Kolmogor validates and executes permitted requests separately and returns real matching outputs. Serialized role labels and the local assistant name are application context, not new website platform messages or a change to the provider assistant's identity. Website governing rules, local permissions, tool-choice enforcement and strict response admission remain intact. A truthful limitation can use a message envelope. Fresh installed qualification is required to establish provider cooperation with this framing.

### Owned Claude picker closure

Claude closure verification tracks the exact associated popup nodes observed during the current read. It requires those nodes to be physically hidden or disconnected, no remaining associated popup, and the same enabled trigger restored to its closed state. Loss of ARIA association alone is insufficient. An unrelated nonmodal dialog is never dismissed; accepting closure with such a dialog additionally requires a fresh hit-test proving the current composer is exposed. Modal dialogs, inert controls, missing geometry and occluded editor or Send targets fail closed. Other providers retain their existing closure rules.

Candidate25 (0.5.0 build25) passed 299 native tests and 283 adapter/version tests. Its signed installed ChatGPT GPT-5.6 Sol and Gemini 3.1 Pro tasks each produced an independently verified native file read, clean final and two paired website-selection proofs. Sonnet 5 stopped at `close_unconfirmed` in the insertion final guard, before any admitted local tool call. This is separate from the earlier format refusal. The refreshed selector exposed Haiku 5.5 alongside the legacy Haiku 4.5; both require fresh qualification. These candidate25 results do not qualify the subsequent closure change.

### Candidate34 bounded first-message body observations

ChatGPT ownership diagnostics additionally distinguish the existing selected body from its text-content and containing root, with bounded lengths, marker-presence/final-line flags, and whether the rendered body is a prefix of the privately retained outbound prompt. They count only recognized expand controls in the first message or local wrappers containing that message alone; wrappers containing a composer or navigation are excluded. Oversized alternative text reports analysis unavailable without claiming the marker is absent. No text, marker, selector, control label or private prompt is logged. Native code projects these fields into a separate record under the existing 960-byte cap. Selectors, ownership admission, retries, Send and cleanup remain unchanged. Final frozen candidate34 checks passed 321 three-provider adapter tests (4,655 assertions), six targeted native diagnostic/ownership methods, and 21 version/product checks. This focused native run is separate from candidate33's 100-method suite. Earlier adapter runs, including the fixture API mismatch, remain recorded. Signed installed testing was pending at this checkpoint.

The signed installed candidate34 (`b6e60b7`, 0.5.0 build34) ran one fresh exclusive GPT-5.6 Sol probe. It again rejected before any admitted native tool or final and retained unconfirmed automatic cleanup. Its bounded observations showed the selected `whitespace_pre_wrap` body contained exactly 10,240 characters in both rendered text and text content; the private outbound prompt was 40,165 characters and the displayed body matched its prefix. Neither containing-root representation held the marker, and one recognized local expansion control was present. These observations are consistent with a collapsed message and support testing scoped message expansion; a text-content read alone does not recover the missing proof. Successful expansion has not yet been tested in the installed app. This diagnostic task itself did not qualify Sol and was not replayed.

### Candidate33 first-message ownership diagnostics

ChatGPT first-message rejections now add fixed branch, action and scope metadata to the existing bounded structural diagnostic channel. Native rejection records distinguish absent or invalid proof fields, fingerprint disagreement, unauthorized binding and rejected replacement refresh, with entry/current native state. Only finite enums, counts, shape tags and presence/agreement flags are projected; prompts, replies, URLs, markers, session tokens and fingerprints are excluded. Each projected log record remains at most 960 bytes. Ownership predicates, guard order, route promotion, retry budgets, Send and cleanup behavior are unchanged.

Successful first-message metadata uses a separate `firstUserDebugStructure` field so ordinary completion diagnostics remain intact. A deterministic regression reproduced lost metadata when a nested inspect bound native lineage after an outer read had already pinned the private JavaScript message. Pending native-binding inspections now return that metadata even with the private pin already present, while the existing native gate logs it once. This fixes diagnostic delivery, not the unproved cause of build32's live ownership failures.

The final frozen candidate33 runs passed all 100 native transport methods with zero failures (173.504 seconds), 313 three-provider adapter tests with 4,406 assertions, and 21 version/product checks. Earlier failing runs remain recorded separately. Delayed first bubbles at three native boundaries still bind only through eligible inspect; an identical replacement before native binding still rejects without replay. A synthetic whole-article body fallback with a nested user bubble and trailing control also demonstrates a false first-message rejection; candidate33 preserves that selector behavior so a fresh installed probe can identify whether it explains the live failure. Signed installation and live qualification were pending at this checkpoint.

The signed installed candidate33 (`f20b144`, 0.5.0 build33) was tested with one fresh GPT-5.6 Sol file-marker task. Its exact-task receipt recorded submission verification and normal Chat provenance, but no completion proof. The task then rejected at `marker_not_final`: the selected first-user body was 10,240 characters with zero exact marker occurrences, while private ownership binding was still pending. No native file read or qualifying final was admitted, and automatic cleanup remained unconfirmed. A second matching diagnostic followed task completion during automatic cleanup. This identifies the failed predicate, but does not establish whether the website clipped the message or the adapter selected incomplete text. The trailing-control synthetic fixture therefore remains a separate finding.

### Candidate32 verification checkpoint prevention

Verification can first appear while an inference is finishing, before another Poll observes it. The native URL classifier and fixed-adapter gate boundary now latch recognized verification, sign-in and quota failures even during cleanup. Cleanup retains its original ownership checks and reports failure when the owned conversation cannot be verified. That failure blocks new and active sessions for the provider without another insertion or Send. Inspecting an old, already-failed page after successful recovery does not re-latch its stale checkpoint.

Human-verification checkpoints persist with the existing browser profile across app and transport restarts. The bounded record contains only recognized provider names and random checkpoint IDs; it contains no URL, query string, cookies, account identifiers, prompt or reply. Nonpersistent browser sessions keep their state in memory. Trusted native Google verification URLs observed in ordinary browser tabs also pause Gemini and wake existing model channels. Repeated observations of the same document at the same URL do not renew the checkpoint. A different profile is independent.

Only an explicit, prompt-free refresh can clear a checkpoint, after guarded discovery and disposal of that exact read-only view both succeed. A newer human verification observation during recovery prevents clearing the gate. Automatic startup discovery and new tasks cannot bypass the saved block; successful recovery never replays or revives a failed inference. This prevents demonstrated unnecessary requests around known checkpoints. It does not establish Google's reason for the original challenge or guarantee that a provider will never request verification.

On October 8, one ordinary navigation from the previous day's human verification page to the official Gemini root showed the signed-in composer, model picker and Temporary chat control without a CAPTCHA. No model prompt or CAPTCHA action occurred. One subsequent cleanup-only retry for the original candidate30 Pro task remained unconfirmed; the recovered human tab does not prove deletion of that older owned session. Candidate32 passed 427 native tests with zero failures (214.570 seconds), 21 version/product tests, and seven fresh pinned schema/lifecycle wire checks. Installed qualification was still pending at that checkpoint.

Candidate32 was subsequently signed, installed and verified from compiled source `6829a8df15fbc823e0c03c02900f83748f95c075`, with all 318 frozen native inputs matching committed bytes. Ten fresh model choices were each attempted once in the installed app with the browser pane hidden. Gemini 3.8 Flash and Claude Sonnet 5.5, Haiku 5.5 and Sonnet 4.6 each passed all 20 applicable checks: one actual native file read, exact final, paired website model proofs and exact current automatic cleanup. The additive QA generation-anchor validator retained the original strict 21-check ChatGPT contract and the corresponding 20-check Gemini/Claude contract; 87 synthetic controls passed. Ten immutable turn archives and 158 archived evidence-file hashes were verified.

Six choices failed qualification. ChatGPT GPT-5.6 Sol, GPT-5.5 and GPT-6 stopped with first-user-message ownership errors, no admitted native calls or final, and unconfirmed cleanup. The current finite records do not identify the failing guard or establish provider overload. Gemini's task requesting 3.1 Pro encountered verification, with no native calls and unconfirmed cleanup; its absent model sidecar cannot prove the selected model or Send count. Haiku 4.5 returned malformed JSON before local execution but had confirmed cleanup. Sonnet 5 completed with a refusal instead of the expected marker, with no native calls and confirmed cleanup; UI completion is not qualification. Candidate31's relay handoff, retained in candidate32, does not qualify those two older Claude choices. GPT-6 also lacks a model sidecar, so its website Send/proof counts remain unknown.

The installed candidate32 human Gemini tab initially displayed the signed-in composer without verification, and the Flash fixture then succeeded. Verification was encountered when the later task requesting Pro started. One subsequent ordinary human-tab reload displayed Google's unchecked CAPTCHA and unusual-traffic notice. The native profile record persisted the Gemini checkpoint using only 77 bytes of finite provider/observation data. No CAPTCHA was completed and no recovery was claimed. Further Gemini qualification stopped, leaving Flash-Lite unattempted. The final candidate32 result is four verified, six failed and one held; full model qualification and original candidate30 deletion remain unresolved.

A controlled restart of that same signed binary preserved the saved checkpoint IDs and released the previous process's local session owners. A separate harmless local admission probe then returned HTTP 403 `website_verification_required` in 51 ms, with no native tools or final, no model sidecar and an automatic `no_owned_session` receipt. The frozen source checks the saved gate before creating or registering an owned model page; these source-correlated records support rejection before session creation, without a direct network trace. The original qualification receipts remain bound to their earlier process and runtime generation. Releasing local owners and recording `no_owned_session` do not confirm historical website deletion. One subsequent ordinary human Gemini tab still showed the unchecked CAPTCHA; verification and recovery remained pending at the end of candidate32 testing. The later build34 browser and local-gate recovery is documented in [GOOGLE-VERIFICATION-RECOVERY.md](GOOGLE-VERIFICATION-RECOVERY.md).

### Candidate31 handoff preparation

Candidate31 shortens the generic response handoff and places the local request → matching host output → message sequence beside the JSON envelope examples. It explicitly separates the website's direct file access from requesting an offered local operation, and applies a user's return-only constraint to `message.text`. The full original request, current schema-derived names, custom literal inputs, permissions, parser and no-replay policy are unchanged. Four new assembled-request regressions and the unchanged parser suite passed 66 focused tests; the version/product suite passed 21 checks. The final 372-test native regression suite passed with zero failures (213.110 seconds), and seven fresh wire artifacts passed the pinned schema/lifecycle validator. Signed/live qualification of this changed handoff remains pending. This is a salience hypothesis, not a demonstrated cause or fix for candidate30's rejected replies.

### Candidate30 saved failure validation

Candidate30 restores failed saved user turns as Waiting with a stable Agent error and permits exact-task cleanup recovery. Its private bounded diagnostic store retains only known native website errors. The final 368-test native regression suite passed with zero failures, including actual bundled-engine restart and completion-only failure tests; 21 version/product checks passed. The unchanged browser adapters and frontend retain candidate29's passing checks and matching frozen source hashes. Seven fresh wire artifacts passed the pinned official schemas and lifecycle validator. Signed installed 0.5.0 (30), compiled from `32c309a4c90b32879a58a55fcf2c334c4017b77a`, independently matched the signed stage, running process, 17 browser/UI resources and five MLX resources. The actual old failed Haiku 4.5 chat restored as Waiting with its saved generic engine error and original prompt. A prior-generation automatic no-owned-session receipt suppresses an unnecessary cleanup retry; no candidate30 manual action or past deletion is claimed. Fresh automatic receipts establish the current runtime generation separately.

All eleven offered concrete choices were attempted once on candidate30 with fresh plain-language local-file fixtures. Seven passed the independent native execution, final marker, paired selected-model and current saved automatic-cleanup contract: normal-Chat GPT-5.6 Sol and GPT-5.5 (21 checks each); Claude Sonnet 5.5, Haiku 5.5 and Sonnet 4.6; and Gemini 3.5 Flash-Lite and 3.8 Flash (20 checks each). All operated with the browser pane hidden. These are selected website-family proofs, not private backend-version attribution.

GPT-6 performed a native file read but its later reply failed JSON admission (94 bytes); Sonnet 5 and Haiku 4.5 failed before a native call (1,100 and 598 bytes). Each remains a failed qualification despite confirmed current cleanup. One narrowly scoped, private Haiku 4.5 capture showed prose denying local file access rather than a relay request; its raw text and session token were not exported. This does not establish the cause of GPT-6, Sonnet 5 or historical failures. No rejected prompt was replayed. Gemini 3.1 Pro stopped at `website_verification_required` with cleanup unconfirmed and no model sidecar. Its missing evidence is recorded using the unchanged strict oracle's 13-check fallback; it does not establish zero website Sends. The human browser separately displayed Google's unusual-traffic CAPTCHA. Completing that verification requires action-time user confirmation; none has been completed by the tester. Complete model qualification remains open.

### Candidate29 cleanup automated validation

Candidate29's exact-task cleanup recovery and finite automatic receipts passed 355 native tests with zero failures, including a real bundled-engine failed turn, original transport/token retention, in-process history reload, duplicate and submission/compaction/shutdown guards, private persistence and six AppState cases. The 293 provider-adapter tests, 21 version/product checks and 123 frontend tests passed; frontend typechecking and production bundling passed. The retained seven JSON/SSE artifacts passed the separate official-schema and lifecycle checks. The initial focused shutdown assertion raced the test's shutdown task; an explicit test-only shutdown-start signal replaced that timing assumption, and the final focused run passed all 49 tests. These results do not establish signed installation or live provider qualification for this candidate.

Signed installed candidate29 (source `24f41d589904a401453fb9c49f20893f3eafc798`) passed independent installation, process, resource and signature checks. Its first live recovery check failed: the exact old Haiku 4.5 chat reloaded as Completed with only its original user prompt and no error or cleanup control. The saved engine history contains an error for that turn, but the loader did not restore it. No candidate29 model prompt or cleanup action was submitted. The original candidate28 rollout, model evidence and failed receipt remain unchanged; this is a failure-restoration regression, not model qualification or evidence of past deletion.

### Candidate27 normal Chat automated validation

The normal-Chat provenance change passed 323 native tests with zero failures in the final frozen run, all 289 provider-adapter tests with 4,003 assertions, and 21 version/product-identity tests with 123 assertions. Seven retained raw Open Responses wire artifacts passed the pinned schema and lifecycle validator; selected official acceptance coverage remains seven cases, including six actual HTTP requests and one upstream local schema case. Intermediate integration failures and earlier successful runs are retained separately.

Coverage includes the actual empty-root Chat acknowledgment and temporary click, one claimed Work-to-Chat switch, absent/conflicting/message-authored mode controls, transient or detached Work replacements, drift across native awaits, exact product proof at HTTP submission and response boundaries, v1 catalog migration, and finite diagnostic sanitization. The product-only read inherits the caller's route and first-message discard budgets; a real WebKit regression rejects a second first-message replacement after the original allowance is exhausted while retaining one insertion and one Send. Fresh signed installed qualification remains separate from these tests. Signed installed candidate27 independently qualified GPT-5.6 Sol through a real native `cat` read, exact final, two paired model inferences and acknowledged normal-Chat evidence on all four sidecar phases (20 checks). Its next fresh GPT-5.5 task stopped before any recorded native tool or model sidecar with `product_mode_unverified`. Finite sequence-zero diagnostics showed a recognized normal pair with both controls disabled and no proof yet. This motivated the narrower hydration pending state; the candidate27 failure and unknown cleanup remain recorded separately.

Candidate28's bounded initial-control hydration change passed 327 native tests with zero failures, 293 provider-adapter tests with 4,065 assertions, and 21 version/product-identity tests with 123 assertions. Real WebKit tests verify a disabled-to-enabled Chat or Work pair, an event-driven wake when the controls enable, the original deadline with zero actions for never-enabled controls, and rejection of control-readiness loss after root proof but before the temporary claim. An acknowledged-temporary regression verifies that locked complementary controls retain the same private proof with one insertion and one Send. An initial test that incorrectly expected locked controls after acknowledgment to revoke proof is retained as a policy mismatch; production acknowledgment semantics were unchanged.

Signed installed candidate28 (0.5.0 build28, application source `54dfa84351a72ceff227317f567bf6e150cc9dba`) independently qualified **GPT-6, GPT-5.6 Sol and GPT-5.5 in normal Chat**, with all 20 checks per choice. Each fresh task performed a real native file read, returned the exact fixture marker and retained acknowledged normal-Chat evidence at every boundary of two paired model inferences. Sonnet 5.5, Haiku 5.5 and Sonnet 4.6 each passed the separate 19-check provider contract on this installation. The current executable, signatures, 17 browser/UI resources and five MLX resources match the signed stage and source; 19 frozen tested source hashes and all 109 pinned official files were independently verified. Website backend versions and actual provider-side deletion remain unobserved; successful cleanup claims use the runtime's completion gate.

Candidate28 Haiku 4.5 stopped with finite `malformed_website_reply` / `invalid_json` for a 1,279-byte reply. It has one checked-model submission, no paired completion, no native tools and no final marker. No raw reply was captured, so its cause remains unknown; its prompt was not replayed. The failed receipt and cleanup uncertainty remain separate from candidate26's prior pass. Sonnet 5 and all three Gemini choices have not been qualified on candidate28; Gemini's earlier verification gate and explicit cleanup warning remain unresolved. Complete provider qualification is still open.

### Candidate26 live qualification and product provenance

Signed installed 0.5.0 (26), source `1cb1bbf9a7552be91fda61174d61a200d86f0769`, passed 299 native tests and 291 adapter/version tests with 4,006 assertions before installation. Seven selected Open Responses wire artifacts passed; this remains a supported-subset result. Source, staged and installed executable, runtime and browser resources were verified, and the installed running executable was observed separately.

Fresh tasks verified real native file reads, exact marker finals and two paired selection proofs for Claude Sonnet 5.5, Haiku 5.5, Sonnet 4.6 and Haiku 4.5, plus ChatGPT GPT-5.6 Sol and GPT-5.5. The ChatGPT receipts do not establish normal Chat product mode because candidate26 did not record that provenance. A separate prompt-free public inspection observed the same three ChatGPT labels on the normal root with Chat selected and Work off; that observation does not qualify earlier inference sessions. They require fresh guarded qualification after the product-mode change.

GPT-6 failed before a verified submission when the owned primary model-picker opening was not acknowledged. Sonnet 5's initial task and a fresh diagnostic failed JSON admission without local tools; their rejected text was not retained and their precise causes remain unknown. A third fresh Sonnet 5 diagnostic returned an ordinary valid refusal of the external execution relay, with no local file read. The refusal is the proven cause of that diagnostic task only.

Gemini 3.5 Flash-Lite initially stopped at `website_verification_required`. After one explicit successful prompt-free refresh, two fresh tasks independently qualified Flash-Lite and 3.8 Flash. A subsequent fresh 3.1 Pro task again stopped at website verification and displayed **Website session cleanup unconfirmed**. Gemini submissions stopped at that gate; a public signed-in page and successful catalog refresh did not establish that the private inference session was cleared. No CAPTCHA was completed. Complete qualification of the current advertised choices remains pending.

### Candidate24 diagnostics and current live boundary

Candidate24 adds the explicitly armed private rejection capture and finite Claude extraction diagnostics described above. The final native runs passed 297 distinct tests, including all 206 prior Open Responses tests, 79 embedded transport tests and 12 capture tests. The three provider adapter suites plus version/product identity checks passed 283 tests with 3,816 assertions. An earlier run failed because the capture fixture resolved through macOS's `/var` symlink and the protocol runner lacked its explicit Bun path; the corrected final runs pass. The production capture continues to refuse symlinked paths. The Developer ID signed 0.5.0 (24) candidate was installed and its executable, runtime and bundled resources were verified. Its fresh Sonnet 5 task failed before local execution. A separately armed diagnostic on the restored task captured a prose refusal during managed compaction; the queued new file request was not confirmed delivered. The refusal rejected the harness as claiming tools native to the website. This establishes that diagnostic inference's cause, not the cause of every historical failure.

Signed, installed candidate23 (0.5.0 build23) produced six strict native-marker receipts: ChatGPT GPT-5.6 Sol and GPT-5.5; Claude Sonnet 5.5 and Haiku 4.5; Gemini 3.5 Flash-Lite and 3.8 Flash. Each had one correlated successful native file read, an exact clean final answer and two paired selection-only inferences. Backend versions remain unknown. These passes apply only to candidate23.

Claude Sonnet 5 failed before any admitted native tool call with `malformed_website_reply/invalid_json` and a 970-byte parser input. Its rejected text was not retained, so the cause remains unknown; `json_fenced:false` does not prove that the provider omitted a fence. Gemini 3.1 Pro stopped at `website_verification_required` and displayed an explicit cleanup warning. A separate controlled human browser tab then displayed Google's unusual-traffic CAPTCHA. The blocked native turn had no sidecar, so its original local task mapping and website Send count are unknown. Sonnet 4.6 remained unattempted. Complete nine-choice qualification is pending; the new diagnostic capability is not a claim that either provider failure was fixed.

### Candidate22 automated validation

Candidate22 removes ChatGPT Latest from discovery, persisted catalogs and selectable choices. Saved defaults and idle chats migrate as described above, including when the last queued prompt is deleted or delivery finishes. Active and uncertain queued turns retain their model. ChatGPT preparation and verification use one fresh final model read, and picker closure requires both popup removal and the trigger's closed state.

The completed automated runs passed 139 distinct native tests: 78 transport, 13 catalog, 16 state and 32 queue tests. The 106-test transport/catalog/state run and final 48-test state/queue run overlap by 15 state tests; these are counted once. The three provider script suites passed 260 tests with 3,601 assertions. An earlier 78-test run failed one error-reason expectation: the new preparation count check rejected an unsolicited second user as `javaScriptUserCount` before the older first-user check. The fixture expectation was updated; its one-insertion/one-Send and failed-cleanup assertions remain intact. That earlier failed run remains recorded separately.

Fresh installed qualification for the nine remaining concrete choices is pending. Earlier candidate passes do not establish candidate22 live compatibility. Candidate21 verified Gemini 3.1 Pro and ChatGPT GPT-5.6 Sol through native marker reads, then failed Latest during the second model-menu read in preparation before insertion. Latest is now retired by request and is no longer required for qualification.

### Recorded candidate20 qualification

Candidate20 reuses saved provider catalogs at startup and gates new sessions after CAPTCHA, sign-in and quota failures. An explicit successful, prompt-free model refresh clears an account gate; failed tasks are never replayed. The completed focused native run passed 125 tests (78 transport, 35 server, 12 state), after the synthetic page fixture was changed to load one document without competing provisional navigations. Release 0.4.0 (20) was built, Developer ID signed and installed. Bundle identity, source/staged/installed browser resources, executable/runtime digests, version/build and strict deep signatures passed; the running executable was observed independently.

| Provider | Website family | Candidate20 live result |
| --- | --- | --- |
| ChatGPT | Latest | Verified native file read, exact clean final and two paired selection-only inferences. |
| ChatGPT | GPT-5.6 Sol | Failed model verification after switching a completed Gemini Pro chat to ChatGPT. No recorded native tool call or matching sidecar phase for this turn. |
| ChatGPT | GPT-5.5 | Unattempted. |
| Gemini | 3.8 Flash, 3.5 Flash-Lite, 3.1 Pro | Each verified a fresh native file read, exact clean final and two paired selection-only inferences. No CAPTCHA appeared during these tasks. |
| Claude | Sonnet 5.5, Haiku 4.5, Sonnet 5, Sonnet 4.6 | Unattempted. The installed candidate's human tab displayed out of free messages until `12:00 PM`; the website's timezone was not established. |

The four positive receipts and failed Sol turn are archived separately with exact turn windows. Sol's same-thread history contains prior Gemini proof; the collector rejects it as evidence for Sol. Its finite diagnostics show one enabled trigger still closed after a primary opening request, without menus or selection proof. Available logs cannot distinguish the selection/read stage or determine why the menu stayed closed. Switching providers preceded the failure but is not established as its cause. Missing sidecar records do not establish zero website Sends or confirmed cleanup.

All three Gemini choices working in the same installed WebKit runtime establishes compatibility, without proving what caused Google's earlier challenge or that it will not return. Locally observed Codex uses Chromium-derived framework version `155.0.8059.27`; Kolmogor links the macOS system WebKit (`21624.2.5.11.4` on macOS 26.5.1). A signed-out Gemini page in Codex was unchallenged, which is not a controlled comparison of the same signed-in profile. Complete qualification remains pending: four choices verified, one failed, five unattempted.

### Candidate19 status

Candidate19 adds the content-free malformed reply diagnostics above. Its focused codec/server run passed 72 tests. The full nine-class run completed 198 tests: 197 passed and one fixture-readiness test failed with two reported failures, including an unexpected `InvalidTransition` during teardown. The failing test was `testAcknowledgedDelayedUserAppendDuringModelPickerReadRetainsChoiceAcrossToolContinuation`; its initial synthetic document readiness timed out before model selection or the tested append race. The same test passed in 4.653 seconds when run alone on unchanged code. The precise cause remains unknown, and no production regression is established; the isolated pass does not make the full suite passing. Log bytes and SHA-256 digests were retained in the candidate19 native test audit. Release 0.4.0 (19) was built, Developer ID signed and installed. Source/staged/installed resource inventories, staged/installed executable and runtime hashes, version/build and deep signature checks passed. The running installed executable was observed independently and reconnected to its local runtime. Fresh per-model results are below; earlier candidate receipts do not establish those results.


| Provider | Website family | Candidate19 live result |
| --- | --- | --- |
| ChatGPT | GPT-5.5, GPT-5.6 Sol | Verified native file read, exact final marker, two paired selection-only inferences each. |
| Gemini | 3.1 Pro | Verified native file read, exact final marker, two paired selection-only inferences. |
| ChatGPT | Latest | Failed model verification before any recorded verified submission or native tool call. |
| Gemini | 3.8 Flash | Human-verification error in 594 ms, with `website_verification_required`, `retryable: false`, and `complete_website_verification`. |
| Gemini | 3.5 Flash-Lite | Unattempted after the verification gate returned. |
| Claude | Sonnet 5.5, Haiku 4.5, Sonnet 5, Sonnet 4.6 | Unattempted while quota-limited; a separate candidate19 human-tab check again displayed free messages returning at `12:00 PM`, timezone unverified. |

The five attempted tasks have immutable native rollouts and strict receipts; the three positive tasks also have matched native sidecar proof. Selection-only evidence does not establish independent response attribution or an immutable backend version. Latest's finite diagnostics show an enabled model trigger still closed after an unacknowledged opening, with no associated menu or conflicting selection. They do not establish why the website ignored or closed it. Neither that failed task nor the verification-gated task was retried. No CAPTCHA was completed. Absent sidecars in the failed tasks do not independently prove zero website Sends or successful cleanup. Three choices are verified, two failed, and five remain unattempted; complete qualification is blocked by the account gates and the unresolved Latest picker failure.

### Recorded candidate18 qualification

Candidate18 adds the external-gate classification and terminal session behavior above. The completed nine-class native feature suite passed all 194 unique tests, including five new transport tests and two server tests (16 HTTP gate/phase combinations). Initial unbound blank-page hydration, recognized and unknown redirects across awaits, blocked response admission, repeated Poll/Send rejection, exact finite error metadata and unchanged cleanup ownership are covered. Earlier failed runs remain recorded separately: one corrected retained-tab fixture assertion and intermittent fixture `InvalidTransition` failures do not count as passes. The last isolated full run completed with zero failures.

The 0.4.0 (18) Release candidate was built, Developer ID signed and installed. Source/staged/installed resource inventories, staged/installed executable and runtime hashes, expected version/build, and strict deep code-signature checks passed. The running installed executable was observed separately, and the app reconnected to its local runtime.

Fresh candidate18 tasks verified ChatGPT Latest and GPT-5.6 Sol. Each completed one correlated native file read, returned the exact unknown marker, and exported two contiguous submission/completion pairs with selection-only proof. GPT-5.5 failed with a malformed response envelope before any native tool call and produced no final answer. Its single submission record verified the selected GPT-5.5 family; it did not establish a successful response or continuation. The raw website reply was not retained, so the precise malformed shape remains unknown. All three raw native rollouts and matching sidecars were archived with strict receipts. The other seven choices were unattempted on candidate18. Candidate17 receipts below remain historical and cannot substitute for fresh candidate18 or candidate19 receipts.

### Recorded candidate17 qualification

The 0.4.0 (17) Release candidate was built, signed and installed. The source-to-staged resource inventories, staged-to-installed executable/runtime digests, bundle identity, version/build and strict deep code-signature checks passed. The running installed executable was observed separately by the root tester; the receipt collector did not inspect its process or browser UI.

Four fresh tasks passed the strict receipt collector on this candidate. One additional task failed, and five choices remain unattempted:

| Provider | Website family | Candidate17 live result |
| --- | --- | --- |
| ChatGPT | Latest | Verified native file read, clean final, two paired selection-only inferences. |
| ChatGPT | GPT-5.6 Sol | Verified native file read, clean final, two paired selection-only inferences. |
| ChatGPT | GPT-5.5 | Verified native file read, clean final, two paired selection-only inferences. |
| Gemini | 3.5 Flash-Lite | Verified native file read, clean final, two paired selection-only inferences. |
| Gemini | 3.1 Pro | Failed page inspection; no native tool call, clean final or exported choice proof. |
| Gemini | 3.8 Flash | Not attempted on candidate17; human Google verification and confirmed session cleanup/capacity remain required. |
| Claude | Sonnet 5.5, Haiku 4.5, Sonnet 5, Sonnet 4.6 | Not attempted on candidate17; the website displays free messages returning at `12:00PM`. Its timezone was not established. |

Each positive task used the ordinary file-read request with a new unknown marker and no manually supplied tool instructions. Raw closed native rollouts, exact thread/turn/time/model scope, registered task sidecars, artifact references and byte digests were archived before collection. All four positive tasks contained one correlated successful native terminal read, an exact clean final and two complete contiguous inference proof pairs. Their website proof remains selection-only; response-specific attribution and backend version remain unknown. The root tester reported the human Browser pane off and the private inference views hidden; those visibility observations are separate from the receipt's model and execution evidence.

Gemini temporarily showed its normal signed-in composer, allowing the fresh Flash-Lite task to complete. The subsequent Pro task failed page inspection at 14:00:43 UTC. At 14:05 UTC the root tester's protected human Gemini tab again displayed Google's unusual-traffic verification page with no usable composer. No CAPTCHA had been completed, and human verification remained pending. This later human-tab observation does not establish the failed Pro view's destination or exact cause. The missing sidecar does not prove zero website Sends, confirmed cleanup or available browser capacity. Gemini Flash remains unattempted until verification and cleanup/capacity are confirmed. At the same observation, Claude's new-chat page displayed `Your free messages return at 12:00PM`; the four fresh Claude fixtures remain unused until actual availability is observed.

Candidate17 automated validation completed 187 unique native tests in nine classes in one zero-failure run (158.555 seconds), 248 provider adapter tests, 116 Web UI tests and TypeScript checking, 79 independent receipt/diagnostic/installed-identity QA oracles, and one Rust unsupported-routing boundary test. The interrupted original candidate16 native run is not a passing suite. Its artifact identity, four live positives, one failure and five unattempted choices remain distinct claims. These results describe candidate17 before the subsequent external-gate product changes. Complete qualification of all ten choices is still pending.

### Recorded candidate16 live results

The signed installed 0.4.0 (16) desktop candidate attempted all ten original choices on October 7, 2026. Each task used a plain request to read a fresh local file and return its contents. The native transport added its automatic background-only interaction policy; the user prompt supplied no tool names, harness instructions, or expected marker. Immutable raw rollouts, native sidecars when available, installed-artifact identity, and independent receipts were retained in the local qualification workspace.

| Provider | Website family | Full marker-turn result on candidate16 |
| --- | --- | --- |
| ChatGPT | GPT-5.5 | Verified native file read, clean final, two paired selection-only inferences. |
| ChatGPT | GPT-5.6 Sol | Verified native file read, clean final, two paired selection-only inferences. |
| ChatGPT | Latest | Failed malformed response envelope after one native file read; no clean final. |
| Gemini | 3.8 Flash | Verified native file read, clean final, two paired selection-only inferences. |
| Gemini | 3.5 Flash-Lite | Failed page inspection; no admitted native tool or exported choice proof. |
| Gemini | 3.1 Pro | Failed page inspection; no admitted native tool or exported choice proof. |
| Claude | Sonnet 4.6 | Verified native file read, clean final, two paired selection-only inferences. |
| Claude | Sonnet 5 | Failed malformed response envelope before any admitted native tool. |
| Claude | Haiku 4.5 | Failed malformed response envelope before any admitted native tool. |
| Claude | Sonnet 5.5 | Website usage limit after one native file read; no clean final. |

A separate fresh Latest retry on the same candidate failed ownership validation at `route_after`, with no native tool call or clean final. Its raw evidence and failed receipt remain separate from the original Latest attempt. Candidate17's subsequent route change and fresh fixtures do not convert that failure into a pass.

The two Gemini inspection failures logged an unexpected provider host without publishing its URL; cleanup was unconfirmed. A later human-browser observation showed Google's unusual-traffic verification page. That later observation does not prove the earlier redirect's destination. Further Gemini execution is gated by human verification and confirmed session cleanup/capacity. Further Claude execution is gated by the actual website usage-limit reset. Historical passes from candidate16 or earlier builds cannot substitute for fresh candidate17 receipts.

All four candidate16 positive receipts establish the website's selected family at submission and completion, alongside genuine local execution and the exact final marker. They contain no response-specific attribution or backend-version proof. Sidecar absence in a failed case establishes missing exported evidence, not zero website Sends, confirmed cleanup, or browser capacity.

## Rust boundary

This feature targets the Swift desktop runtime. Rust's model contract explicitly rejects concrete `browser/.../choice/...` IDs with `UnsupportedWebsiteModelChoice`; its external/local inference path cannot accept them accidentally. Rust concrete website selection remains unqualified and unsupported. The contract rejection test is a compatibility guard, not qualification of a Rust website transport. See [RUST-MIGRATION.md](RUST-MIGRATION.md) for the migration gate.

## Implementation references

- `Sources/Computa/Models/WebsiteModelCatalog.swift`: canonical IDs, validation, cache, and saved-choice options.
- `Sources/Computa/State/AppState.swift` and `WebUI/src/ModelSelector.tsx`: discovery lifecycle and selector states.
- `Sources/Computa/Browser/EmbeddedWebModelTransport.swift` and `Sources/Computa/Resources/BrowserModels/*.js`: owned-page discovery, selection, and fresh verification.
- `Sources/Computa/Browser/WebsiteModelEvidence.swift`: strict evidence levels and attribution identities.
- `Sources/Computa/Runtime/WebModelServer.swift` and `WebModelResponseCodec.swift`: session pinning, response admission, metadata, and private records.
- `Tests/ComputaTests/WebsiteModelCatalogTests.swift`, `WebsiteModelStateTests.swift`, `WebsiteModelEvidenceTests.swift`, `WebModelServerTests.swift`, and `EmbeddedWebModelTransportTests.swift`: native contract and failure coverage.
- `Scripts/embedded-model-choice-tests.ts` and provider adapter tests: deterministic DOM fixtures.
- `crates/computa-contracts/src/models.rs`: explicit Rust rejection of unqualified concrete choices.
