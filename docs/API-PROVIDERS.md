# API model providers

Kolmogor can connect native API providers without a browser session. Open **Settings → API providers → Manage providers**, select Cerebras or enter a custom provider, and choose Chat Completions or Open Responses. Connect loads the provider's actual `/models` catalog; unavailable saved selections stay unavailable instead of silently selecting another model. API keys are stored only in macOS Keychain, outside the WebUI, model snapshots, App Server configuration, and local transcript.

## Boundary and extension points

The existing native App Server owns instructions, terminal sessions, `apply_patch`, approvals, access mode, browser tools, diffs, and history. API adapters supply inference through the same local Responses interface. An API provider therefore does not own tool execution or permissions.

Cerebras advertises [strict tool mode](https://inference-docs.cerebras.ai/capabilities/tool-use), but build106's conservative opt-in was rejected by the live GPT-OSS endpoint as `invalid_tools` before any native tool call. The internal stage diagnostic identifies `request_transport`; the specific rejected schema or flag remains unisolated. Build107 restores the exact build105 tool wire configuration and keeps local schema and atomic response validation. Strict generation remains deferred until the actual native catalog can be qualified against the provider contract; published support and local schema tests alone do not establish live acceptance.

- `APIProviderDefinition` describes endpoint, wire format, and discovered models. Stable namespaced app model IDs retain the remote provider/model identity.
- `APIProviderCatalog` validates metadata and contains isolated capability profiles. New Chat Completions or Responses endpoints can be configured without changing the agent loop or frontend model selector. A different wire protocol belongs in an adapter at this boundary.
- `APIModelServer` admits requests only for the current native task/thread/turn, reads credentials in native code, and drains cancellation before retiring that context. Configuration/key updates are atomic and rejected while inference is active.
- `APIModelResponseCodec` translates structured history and namespaced/custom tools, preserves bounded native custom-tool grammars when wrapping their raw input in function JSON, validates tool names, schemas, arguments, call IDs and completion policy, and produces complete Responses resources/events. Private reasoning continuation is encrypted and bound to provider, endpoint, model and durable native thread.
- `APIProviderHTTPClient` owns outbound HTTP, bounds responses, rejects redirects before forwarding credentials, disables cookies/cache/ambient credentials, and exposes finite errors without raw provider bodies or automatic replay.

Changing API model, endpoint or context capacity requires a new task while an incompatible native thread is loaded. Provider reasoning also rejects incompatible continuation after a cold restart rather than replaying or silently discarding it.

## Cerebras compatibility

Qwen 3.8 27B uses the exact catalog ID `qwen-3.8-27b`. The official Cerebras endpoint profile combines system/developer instructions, in their original order, into one opening system message while preserving user/assistant/tool history. It preserves `reasoning` continuation with `clear_thinking:false`, and maps extra-high effort to the provider's high setting. Minimal effort is explicitly unsupported. User PNG/JPEG attachments are supported; this provider's assistant/tool messages accept text. Native screenshot capture is therefore omitted from its tool catalog, while accessibility and browser text tools remain available.

The adapter currently buffers a bounded provider response before forwarding Responses events. This allows complete tool-call validation before execution, but does not provide progressive first-token streaming. API support does not repair or qualify a blocked website provider session.

The five-minute timeout belongs to one API inference, not to the chat or user turn. For a streaming Chat Completions request, each complete, nonempty `data:` event on a successful upstream SSE response renews that window. A silent stream, comments alone, or an unfinished event do not. Non-streaming requests keep their operation deadlines. A timeout does not replay the prompt, publish partial tools, or delete the thread.

## Validation

### Alibaba Model Studio / Qwen3.7 Flash (November 1, 2026)

The model picker temporarily hides Alibaba Model Studio for new selections. Existing chats keep their saved model. Qwen’s signed-in website remains available through **Model picker → Qwen**.

A controlled installed-build370 marker failed before tool use with HTTP 400.
The private capture classified the response as non-JSON. A bounded native
URLSession comparison isolated the cause: a user-only request was accepted,
while adding developer messages returned a single SSE error frame stating that
the developer role was unsupported. Replacing those roles with system messages,
including a later host instruction, was accepted without rearranging history.
These 128-token probes establish request acceptance, not completed answers or
tool-use qualification; they reached the deliberately small output limit.

Build371 maps developer instructions to system messages only for validated
Alibaba workspace Chat Completions endpoints. Original message order, text,
user boundaries and completed tool history are preserved. Responses and other
provider profiles retain their role contracts. The HTTP error boundary now
recognizes one complete, bounded SSE error envelope, with existing redaction
and no automatic retry; malformed, mixed or duplicate frames remain generic
errors. This does not change success or tool-call validation.

Discovered `qwen3.7-flash` and `qwen3.7-flash-2026-07-15` receive the documented
1,000,000-token context metadata and user-image capability. Tool images remain
disabled. No model is added unless returned by the provider. The endpoint and
role contract are described in [Alibaba's Chat Completions reference](https://www.alibabacloud.com/help/en/model-studio/qwen-api-via-openai-chat-completions);
capacity is listed in the [Qwen3.7 Flash reference](https://www.alibabacloud.com/help/en/model-studio/qwen3-7-flash).

The affected catalog, codec, HTTP, capture, settings, runtime-contract and server
cohort passed 193 native tests. Installed build371 (`c7186ae`) returned an exact
Qwen3.7 Flash marker in 3.707 seconds. Refreshing the catalog reused the saved
Keychain credential and persisted the new metadata for both discovered IDs.

The first combined workflow reached 13 native tool calls in 52.416 seconds.
Independent audit verified the intended code edit, six passing tests, unchanged
protected fixture files, the expected reference and one accepted browser form
submission. The next API response failed `invalid_tool`; no model-issued tab
close or final answer followed. This decoder error also covers malformed or
duplicate call IDs and malformed tool fields, so its old wording does not prove
an unknown name caused this case. The rejected guard was not retained. Kolmogor
reported automatic cleanup of the one task-created browser tab; the operator
stopped the exact loopback fixture server and verified its listener was absent.
That cleanup is separate from model completion. Full workflow qualification
remains incomplete; no failed inference was replayed.

Build372 adds finite diagnostics for each existing tool-identity and shape
rejection. They identify the exact failed guard and wire format; a rejected
Chat Completions name records only whether it exactly matches a declared wire,
native or namespace-qualified name, or none. No provider name, call ID, argument
or response text is logged. Error wording now covers malformed as well as
unavailable calls. The same fatal rejection, atomic publication and correction
eligibility remain in force. All 173 codec, server and correction tests passed,
including rejected later calls in a batch and failures after the one permitted
argument-correction request. This instrumentation does not establish the cause
of the installed371 failure or qualify the combined workflow.

Private evidence is retained in `work/alibaba-qwen37-20261101/` as
`marker371-audit.json` and `workflow371b-audit.json`, and in the independent
`qwen37-371-a` fixture audit. Credentials remain only in device-local Keychain;
no account key or workspace endpoint is included in this repository.

The API unit/contract suite covers both wire formats, actual pinned Open Responses schemas, SSE lifecycles, interleaved/custom/namespaced tools, schema references and unions, encrypted reasoning, stale native turns, cancellation, model discovery, redirects, credential admission races, unavailable selections, and secret-free metadata/error projections.

Build127 preserves Foundation parser failures at the Chat JSON, Chat SSE and Responses JSON boundaries as typed `invalid_response` errors with the finite `json_parse` guard and native decode context. Previously these escaped as generic `unavailable` errors. Parser acceptance and correction eligibility are unchanged; no rejected batch can publish tools. The affected codec, server and correction cohort passed 94 tests. This reproduced classification fix does not attribute historical provider failures or establish live task reliability.

The opt-in `APIProviderHarnessLiveTests` uses the pinned bundled native engine with a loopback synthetic API and in-memory credentials. It exercises a native patch, an actual command/file check, shutdown, and cold resume with the same encrypted continuation. Enable it with `TEST_RUNNER_COMPUTA_API_ENGINE_TEST=1` when running Swift tests. This fixture is distinct from a live Cerebras account test.

Request rejections expose only fixed error categories by default. Local diagnosis can arm a single authenticated task/thread in a private `APIRequestDiagnostics-v1` directory; the consumed arm records a bounded, credential-redacted rejection description without headers, request prompts, or raw response bodies. It never sends another inference automatically.

A controlled installed Cerebras request identified a concrete Qwen chat-template rejection: `wrong_api_format` on `messages`, with “System message must be at the beginning.” The shared Responses history had a later developer instruction that became a later system message. The correction is confined to the official Cerebras/Qwen Chat Completions profile; generic providers and Responses adapters retain their original roles. Tests cover interleaved instructions, resumed private reasoning, and native/custom tool result identities.

Live Qwen checks on installed build 75 read an exact file marker, edited a Python fixture, ran its tests, and performed an observed open/read/click/read/close sequence in Kolmogor’s built-in browser. The initial custom patch input was malformed and recovered through the terminal; it was not counted as a successful native patch. That exposed a lost custom grammar contract in the adapter, now preserved with an explicit raw-input transport description. A separate reopened failed thread completed compaction but then exposed a retained API maintenance context; successful API maintenance now drains its own context before admitting the pending user turn, while the existing ownership checks remain fail-closed. A regression exercises failed-history resume, completed compaction, and exactly one following user turn against the actual API context manager. These observations are distinct from synthetic engine tests and do not qualify website providers.

Final installed qualification on Kolmogor 0.7.0 (76), native source `2278d26`, passed with the actual Cerebras `qwen-3.8-27b` API. A previously failed durable thread successfully compacted (3.220 seconds), then admitted exactly one new normal marker-read turn (1.381 seconds). A following plain-language task successfully applied the native patch on its first attempt, preserved the untouched line, ran the existing Python tests, observed the browser button's resulting flight details, and released the task-created tab (7.930 seconds). The Last turn review pane displayed the native patch's exact +2/−2 diff. Marker content matched after whitespace normalization; raw provider text retained its leading newlines.

The final API/compaction cohort passed 105 selected native tests with zero failures or skips, including the real bundled-engine synthetic patch/command/cold-resume fixture. The signed app matched all 54 installed bundle files and the running binary; 597 declared inputs remained unchanged during the build, and the pinned native engine remained unchanged. Earlier unaffected WebUI and version/protocol cohorts passed 123 and 50 checks respectively; these are separate cohorts, not an aggregated fresh full-suite claim. The owned localhost fixture server and one-shot app diagnostic capture were removed after qualification; fixture files, immutable evidence and rollback apps remain available for review. No release or PR merge was performed.

## Capacity and rate-limit failures

Cerebras can return HTTP 429 for temporary server traffic as well as account quotas. A reported “check my latest email” task was rejected before tools by one Cerebras request with zero tokens; its console message identified high traffic. The pinned engine labels a generic HTTP 429 “exceeded retry limit” even with both retry settings at zero. This message alone is not proof of retries.

Admitted streaming requests now terminate with a standard Responses `response.failed` event carrying the finite rate-limit or recognized high-traffic cause. Non-streaming clients retain HTTP 429. No output items or fabricated usage/quota are emitted, no alternate model is selected, and no inference is replayed. Explicit private one-shot diagnostics can capture the bounded 429 envelope; normal transcripts receive constants only.

The 35 affected native checks passed, including a real bundled-engine high-traffic regression proving one upstream POST, one credential read, zero tools/commands/approvals/file changes, and a clear capacity message. The private capture fixture uses a physical temporary-directory path so its intentional symlink prohibition remains intact.

## Built-in browser policy

Model-facing browser work uses Kolmogor's built-in `browser_*` tools. The external Chrome connection implementation, extension, native host, controls and tools have been removed. Native app tools, terminal commands, file editing and their permission controls remain available.

Saved native threads retain their original tool catalogs. API, website and app-launched MLX inference therefore filter the current callable definitions as well as new-thread catalogs; they preserve historical call/output pairs. API tool identifiers retain their original mapping when a hidden definition is removed, so an old Chrome call cannot be attributed to a built-in browser tool. A native dispatch guard rejects retained Chrome calls before permissions or input. Built-in page cursors continue through `browser_read(cursor=next_cursor)` and tab inventory cursors through `browser_tabs(cursor=next_cursor)`; neither belongs to `computer_v2_continue`.

The following build-80 qualification records predate removal of the retained Chrome implementation. They remain historical evidence.

The reported email failure mixed these domains: Chrome inventory failed before dispatch, then a built-in page cursor was sent to the computer continuation tool. A later built-in continuation with that cursor succeeded. This policy prevents offering the unavailable Chrome route; it does not silently rewrite an old failed turn or replay the email task.

The focused native cohort passed 211 tests, with five additional native routing/retained-implementation checks passing separately. The MLX boundary cohort passed 28 tests without loading a model. They cover fresh and retained catalogs, namespaced definitions, preserved history, stable API wire identifiers, forced hidden-call rejection, pre-input dispatch rejection and explicit built-in continuation routing. These checks establish the policy boundary; live provider/browser qualification is recorded separately.

Installed Kolmogor 0.7.0 (80), compiled from `282d2c1`, passed three controlled Cerebras Qwen browser tasks. An old build-79 read-only chat retained its original Chrome catalog in history but completed a new form lookup using seven successful built-in calls, one observed form submission and the exact resulting time/gate (11.019 seconds). A fresh task followed an observed link and read its arrival/baggage details (5.470 seconds). Another fresh task read all 181 document nodes with ten page reads and nine matched continuations from the same immutable source/tab/epoch, reaching the final marker and `next_cursor=none` (14.973 seconds). Matching repeated view filters on continuation calls are accepted by the native browser contract; the initial collector's cursor-only restriction was corrected without replaying the task.

Every live call was a successful `browser_*` operation; no computer or terminal call was used. Each task's final close returned confirmed release and user-tab preservation. The resumed history remains intact, while fresh native catalogs contain no Chrome tool names. All 54 installed bundle files matched the signed app; 597 build inputs and the pinned native engine remained unchanged. These synthetic pages contained no real mail or flight data. Immutable turn receipts and the collector versions remain private for review.

## Recent tool failure repairs (builds 82–84)

Recent Qwen and GPT-OSS turns exposed conflicting routing guidance: native app inventory still listed disabled Chrome targets, and metadata-only `computer_v2_status` was mistaken for application binding. Inventory and dispatch now share the same Chrome target policy. Status explicitly does not bind or read a page; native reads require `computer_v2_open`, while webpages use `browser_*` directly. Current errors and per-turn instructions suggest only currently supported recovery routes. Saved history remains intact.

A Chrome call rejected before dispatch also created an unresolved action record that could suppress a later successful built-in browser result. Disabled routes now reject before reference resolution and action accounting. The tool error and finite retry budget remain; genuine outstanding native input is still retained and cannot be cleared by an unrelated browser success.

Retained legacy PID-addressed tools check the exact bundle and process launch identity before admission and again at native read/input boundaries. A disabled Chrome process cannot bypass the policy by omitting its bundle ID. Process reuse or identity loss cannot publish an observation from a replacement app, and the retained foreground compatibility mode rechecks identity after approval. Default background-only policy is applied before resolving a forbidden legacy mutation.

Another turn clicked an enabled mail content container whose captured actions were empty, then recovered by reading and pressing the actual link. Click/fill preflight now checks the exact captured row before approval: `enabled=true` plus `AXPress` for clicking, or `settable=true` for filling. Unsupported intent sends no input and retains the observation. Approved execution repeats admission and the browser backend still revalidates physical identity, enabled state, document and obstruction before input. Admitted input consumes its snapshot before dispatch; no parent/child substitution or automatic replay is introduced.

The final focused cohort passed 296 native tests with zero failures or skips, including a real isolated WebKit gridcell/link fixture, changed/disabled physical targets, approval boundaries, continuation domains, genuine action debt, native failure persistence and background policy. Compatibility fixtures explicitly opt into their retained Chrome route so their injected failures reach the intended state machine; default-off rejection remains separately covered. Source hashes held throughout the run. This is distinct from installed-provider qualification.

Installed build 82 passed the synthetic five-message inbox task with Cerebras Qwen in 5.834 seconds: seven successful built-in browser calls, an observed `AXPress` link, the exact newest body, one server body request and confirmed tab release. A separate GPT-OSS attempt failed after 36 unrelated native calls and never opened the browser. Its two placeholder-file writes were verified as created within that exact test turn, backed up and removed. Its final `invalid_arguments` reply was rejected atomically; this does not mean earlier calls in the turn were not executed.

That attempt exposed a naming mismatch: Chat Completions functions use stable anonymous `computa_tool_N` aliases, while shared instructions refer to native tool names. Each callable description now explicitly identifies its native namespace/name and its actual provider alias after retained-history indices are rebound. Wire identifiers, schemas, historical call/output pairs and custom grammars remain intact; native Open Responses descriptions remain unchanged. Malformed/incomplete reply errors now scope their zero-execution claim to that response. The mapping is tested against current/filtered browser tools, same-name namespaces and cold sealed-reasoning history. A combined cohort passed 341 checks, including the real bundled-engine synthetic patch/command/resume fixture; installed provider results remain a separate evidence layer.

The build-83 description mapping alone was insufficient for GPT-OSS: its fresh task made 27 non-browser calls, including loopback reads, then failed argument validation without opening the browser or changing files. Qwen completed the same inbox case in 10.217 seconds with seven successful browser calls and confirmed release. These are retained independent results, not evidence that GPT-OSS was fixed by annotations.

Build 84 gives fresh Chat Completions chats descriptive callable names derived from the exact native namespace/name. A bounded ASCII stem and identity digest keep names stable across filtering and reordering; collisions reject against the full catalog. The same identity mapping governs declarations, named choices, history and decoding. Existing native chats retain their legacy aliases, including old sealed reasoning. Kolmogor pins the naming version locally per native thread; only an actual native thread creation can authorize the new scheme. Missing pins on resumed or compacted chats conservatively retain legacy naming. Pins survive restarts and compaction; unsafe, corrupt or conflicting metadata rejects before provider credential reads or provider requests. Chat reasoning authenticates its naming version and rejects mismatches; native Open Responses remains unchanged. No private reasoning is rewritten.

The final build-84 cohort passed 349 native checks with zero failures or skips and unchanged source hashes. It includes real WebKit action guards, default/compatibility route admission, genuine action debt, provider schema/history/capsule boundaries, ten unsafe pin cases, and the actual bundled engine's patch/command/cold-resume workflow with semantic names and an unchanged persisted pin. Earlier failed fixture logs are retained; the temporary-path fixes use physical paths and compare the same canonical file without weakening the production filesystem guard.

Installed Kolmogor 0.7.0 (84), compiled from `ffe0e62`, completed the same synthetic inbox task through actual Cerebras `gpt-oss-120b` in 4.938 seconds. All six calls were successful built-in browser operations: open, two reads, one observed link press, resulting body read and confirmed close. It observed all five subject/sender pairs and the exact body marker, with one matching server body request and a native `semantic_v2` pin. Its final prose replaced ASCII hyphens in the marker with U+2011 nonbreaking hyphens; the exact native body evidence is retained. The original strict display check and a second receipt accepting that explicit typesetting normalization are both preserved without replaying the task.

Qwen completed its build-84 inbox task in 6.224 seconds with seven successful browser calls and one rejected stale-snapshot click. It had copied a previous read's snapshot ID; no input was sent. A fresh read then supplied the current enabled `AXPress` link, which was pressed once; the resulting body and all five messages were reported, with one server body request and confirmed close. This is a recovery result, not an all-calls-successful qualification. The stale-reference rejection remains visible in the local history. Each provider's result is bound to its exact native turn and selected model; neither read real email data.

The signed build matched all 54 installed bundle files, all 597 declared build inputs held, and the pinned native engine remained unchanged. The independent Qwen recovery receipt verifies the rejected old reference sent no input, the fresh reference produced the sole body request, and the final close preserved user tabs. Both fixture tabs were released; the owned server process and listening port were confirmed stopped. The installed app is idle with no unsent test prompt. Local chat history, naming pins, failure receipts and rollback apps remain available. These are controlled task results, not a claim that every possible provider task is qualified. Existing API chats keep legacy naming for private-reasoning compatibility; start a new chat to use descriptive callable names.

## Fresh provider task matrix (installed build 84)

Two controlled task types were prepared for each provider: a browser form lookup and an isolated Python repair with existing tests, CLI output and browser submission. Five actual tasks were submitted. Hosted Cerebras Qwen completed both without errors (5.702/11.335 seconds), including a native patch, four unchanged passing tests, correct observed results and explicit confirmed closes. Hosted Cerebras GPT-OSS recovered from two undispatched browser errors in its lookup (6.818 seconds). Its combined task produced the correct repaired file, passing tests and browser result, but made six failed terminal/patch/bind/click calls and omitted an explicit browser close (18.501 seconds); it did not pass the stricter task qualification. Root independently reran both edited cases' four tests and verified unchanged test files and protected notes.

Normal ChatGPT Chat was independently verified as GPT-6 Instant, then failed after a completed 136-byte extracted reply was rejected as unfenced invalid JSON (14.160 seconds, zero tools). Current diagnostics do not distinguish model formatting from extraction damage. Temporary-session closure was confirmed. Gemini's prompt-free model refresh failed because the enabled picker-like control's model label was unrecognized; its saved verification checkpoint remained, and no Gemini task prompt was submitted. Current CAPTCHA or authentication failure was not established. Further website cases were stopped rather than replayed. These fresh findings supersede any inference that the earlier successful GPT-OSS inbox fixture qualified arbitrary tasks.

Each result has separate immutable exact-turn receipts. The final collector preserves previous versions and corrects only appended-handoff matching, native command working-directory representation and same-tab bind classification; no provider task was rerun. GPT-OSS's missing model close remains an omission even though the native turn retirement subsequently closed its owned tab. An empty browser tab strip and screenshot confirm cleanup; the owned server process/port are stopped and the installed app is idle. These are controlled observations, not a general speed or reliability estimate. Production source and installed build remained unchanged during this task matrix.

## Built-in browser timing baseline (build 77)

Three fresh tasks used Cerebras `qwen-3.8-27b`, the same installed source `62cb054`, and a synthetic localhost flight fixture. Read-only lookup completed in 5.024 seconds with three browser calls; a click/reveal completed in 4.779 seconds with five calls; a fill/submit lookup completed in 5.966 seconds with seven calls. Each returned the exact observed departure and gate, used no terminal commands, and released its created tab while preserving user tabs. This is one run of each distinct case; native turn durations exclude composing/selecting the prompt. The API validates the returned provider model ID before admitting tools.

Normal ChatGPT Chat / Instant attempted the identical read-only case once and failed in 6.723 seconds before any tool call. Its first private message was collapsed to a 10,240-character prefix of 57,495 characters, with one expansion control. The expansion model precheck rejected the saved selection pin (`model_mismatch`) before opening a picker or expanding. The visible closed power ordinal remained Instant (0); existing diagnostics cannot distinguish an earlier invalidation from a replaced physical header. Cleanup was unconfirmed, so no further Instant prompt was replayed and no speed ratio is reported.

The bundled engine replaces HTTP 500 bodies with generic high-demand prose; that text is not evidence of an external ChatGPT service incident. Kolmogor's saved finite cause remains the ownership failure. The next diagnostic retains the first finite pin invalidation cause and boolean semantic-mutation facts, without changing selection, first-message, replay or cleanup guards. Private immutable benchmark receipts are retained locally; no personal flight or email data was read.

A fresh build-78 diagnostic confirmed the cause: the old header was disconnected, the new header still showed Instant, and the first saved-pin rejection was `header_replaced`, with no semantic mutation. The repair permits one provisional replacement per read, retaining the old selection and observers until the replacement's newest checked plain GPT family and exact power are observed again. Only a synchronous final check transfers the header reference. Private observer queues are drained without consuming shared product-mode or wake-up records. Earlier drift, a connected old header, another replacement, wrong family/power, crossed ownership/route, and expired proof remain failures; Send is never replayed.

The affected adapter run passed 414 tests with zero failures and 7,382 assertions. Four selected real-WebKit methods passed with zero failures or skips, including six first-Send replacement conditions: unchanged route and native-certified local creation succeed; connected/hidden old header, wrong power/family and prior change-and-restore reject while retaining the failed tab. The original test run's four failures were incorrect human-only tab expectations for those deliberately retained negative cases; its immutable log is preserved. The corrected assertions verify both human-tab preservation and owned-tab retention.

Installed build 79 is compiled from `427cd8c`. All 54 installed bundle files matched its signed build, 597 declared build inputs held, and the pinned native engine remained unchanged. One fresh normal ChatGPT Chat / GPT-6 Instant request passed submission verification: the website offered GPT-6 and GPT-5.5, selected GPT-6 with Instant, acknowledged temporary mode, and expanded the full 57,495-character first message. It then returned no answer or tool call before the 300-second website deadline (303.983-second native turn). Its owned website session was confirmed closed; the local failed chat remains retained. This establishes the header/ownership repair and cleanup, not a completed Instant qualification.

The identical read task with actual Cerebras Qwen on that installed build completed in 22.747 seconds, with two observed open/read/close sequences, correct 13:42/C19 details, no terminal calls, and every created tab released. The earlier three-case baseline remains build 77; the slower final read made six calls instead of three. These single runs cannot establish a general speed ranking, and no Qwen/Instant ratio is calculated from a failed Instant task. Further Instant cases were not dispatched. Its remaining zero-answer state needs separate DOM/transport measurement; external service demand is unproven.

The owned localhost server and Cerebras diagnostic tab were closed; Safari's temporary developer setting was restored to its original disabled value. Fixture files and immutable receipts remain private for review. No real email or flight information was read, no release was published, and the PR remains draft.


## Bounded argument correction

The next candidate can request one new Chat Completions inference per native user turn after a fully received response fails only JSON argument or schema validation. It first validates the complete envelope, model, completion state, all tool identities and call IDs, reasoning bounds and present usage. No item from the rejected batch is published. History preparation errors, incomplete responses, unknown tools, transport failures and rate limits do not enter correction.

The corrective request preserves the original model, catalog, valid history and options, adding only fixed trusted validation feedback. It cannot repair argument text, lower schema constraints, fall back to another model or repeat a completed action. The same native context and lane must remain current immediately before dispatch. Both requests share the same inference deadline: starting a correction does not reset the clock. A second rejection stops the inference.

Known first-attempt usage is durably saved before another request can start in `CodexHome/APIModelCorrectionUsage-v1`. Records contain only finite usage, canonical context IDs and claimed/validated outcomes. Missing second-attempt usage remains unknown. Standard Responses usage describes the accepted response, preserving the native engine's context gauge; the separate journal and `x_computa_correction` extension record known billable totals and their completeness. Native token totals alone do not include rejected attempt usage. A corrected task is reported as recovered, even when its eventual native tool calls succeed. Installed qualification is pending.

## Final-text boundary diagnosis

A retained GPT-OSS browser task completed six tool calls and closed its tab, but its final receipt substituted five non-breaking hyphens (U+2011) for the required ASCII hyphens (U+002D). Those characters already appear in the native response item, before UI rendering. Source inspection found no codec typography conversion; the prior artifact alone does not establish whether the provider or adapter introduced them.

The next build records bounded final-message shape facts at the API boundary: UTF-8 length, Unicode scalar count, counts of those two hyphen characters, and exact byte-equality booleans between decoded provider content, serialized message, stream deltas and terminal response. The record uses the existing local response/model/provider identifiers. It records no message text, prompt, reasoning, content hash or credentials, and omits itself if parsing or size bounds fail. It never changes an inference, retries a request, repairs output text or qualifies a task. The three new JSON/SSE/privacy methods passed as part of the 73-test native cohort. Installed boundary verification is pending.


Installed build99 completed the GPT-OSS synthetic browser flow in 4.417 seconds: six successful built-in browser calls, one accepted form submission, a result read and confirmed task-tab close. Its final time and gate were correct, but the exact receipt was not, so the strict task qualification failed. The finite response-boundary record shows four U+2011 and zero U+002D in provider-decoded content, decoded output and serialized output; all adapter byte-equality flags are true. The local codec preserved the provider's logical output. This is distinct from a tool-call failure and does not qualify exact-data copying. The diagnostic log timestamp is 41.351 ms after the native final timestamp; the strict offline correlation helper rejected this order. A separately documented bounded clock-tolerance correlation may aid diagnosis, without qualifying a task or changing response bytes.
