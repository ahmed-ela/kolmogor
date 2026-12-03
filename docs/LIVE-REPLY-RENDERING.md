# Typing while an answer streams

The composer and a growing public answer share a WebKit event loop. Editing
a draft must not depend on the length of the conversation. Memoizing rows
alone does not protect the input path: constructing and encoding the native
workspace snapshot, crossing IPC, decoding it, and parsing the growing answer
all precede or compete with reconciliation.

**Protocol.** AppState owns the single canonical transcript. The first visible
chunk establishes a normal workspace snapshot. A continuation of that item
mutates its native text in place and publishes only the task, item, index,
prior UTF-8 byte length, and suffix. Each window routes only its own visible
task; structural changes, phase transitions, discards and authoritative
completions continue through normal observation. A window admits at most one
WebKit delivery at a time and coalesces contiguous suffixes under pressure.
The client checks revision, task, item and byte offset. A mismatch requests a
fresh display baseline from canonical state; it never resubmits a user message.

**Rendering.** A suffix updates only the active answer and, if open, its
inspector. The open paragraph is append-only text. At a paragraph boundary,
finished segments render with the existing safe Markdown renderer and a
per-answer image budget. An open code fence or a text selection delays sealing.
Completion renders the authoritative document, including Markdown references
whose definitions arrive later. The composer and older transcript nodes are
not replaced to deliver new text.

**Regression check (Mac, offscreen).** Run:

    swift test --filter EmbeddedBrowserPaneStateTests.testLongNativePublicAnswerDoesNotResendHistoryWhileTyping

This is not a provider or display-refresh benchmark. It applies native public
answer deltas in a real WebKit chat with 180 prior turns and a 220-paragraph
answer, edits the real composer without sending, forces layout, and records
the input round trip. Gates include zero workspace frames for pure appends,
p95 below two 60 Hz frames, unchanged draft, bounded delivery during a burst,
recovery after a rejected delta, and correct final Markdown. The separate
240-turn fixture checks that settled activity is not rendered on typing.
