# Kolmogor

Kolmogor lets the AI you already use browse websites, edit files, and run commands on your Mac. You can follow the work in one chat without copying commands and results between apps.

> Fix the typo on my homepage, run the tests, and open the local preview.

[Download the macOS alpha](https://kolmogor.com/download) for Apple Silicon Macs running macOS 14 or later.

Drag **Kolmogor** from the disk image into **Applications**. Open the app and use the model picker to sign in to a chat service like ChatGPT or connect an installed tool like Codex CLI.

When the browser fills the window, press **⇧⌘B** to bring back your agent conversation. Press it again to give the browser the space back, leaving just the agent icons. **⌘B** still changes only the sidebar width.

In a webpage, **⌘-click** a link to open it in a background tab in the same window. **⌘⇧-click** opens the tab and switches to it.

Under **Settings → Browser**, choose horizontal or vertical browser pane tabs. The address bar shortens HTTPS addresses at rest; select it to edit or copy the full URL. Hover over the address and choose the sliders button for connection details, the types of data WebKit stores for the site, and site-specific password prompt settings.

Browser tabs start at 100%. Pages can reflow as the pane changes size, but cannot change Kolmogor’s zoom by changing their content. For a wide page, choose **View → Fit Page to Pane**: Kolmogor measures the page once and fits that width as you resize the pane. This fit ends when a new document loads or you use a zoom shortcut. **⌘0** returns to actual size.

Pasting an address and opening it raises its rank in your history. To make a short prefix such as `git` complete to a specific page, choose that page from the history results twice in a row within 14 days. Press **Tab** to edit the suggestion or **Return** to open it. To undo a shortcut, right-click the preferred result and choose **Forget preference**. These shortcuts stay in your local browser profile.

Use **File → Open ChatGPT Tab** (**⌥⌘P**) to open the ChatGPT account you used in the phone-passkey window. The tab keeps that browser profile separate from ordinary web tabs and agent accounts.

In **Settings → Import from Chrome…**, select your Chrome profile. **Browsing and search history** includes past searches and remembered address-bar shortcuts; **Bookmarks** includes local and synced bookmarks saved on this Mac. Type a search or URL prefix in the browser address bar, press **Return** to open the highlighted suggestion, or **Tab** to complete it and keep editing. Suggestions come from the local import, not a live Chrome or Google sync.

In a regular agent chat, choose another connected model to continue the same conversation across providers. Kolmogor keeps its Codex CLI chats in a private profile while reusing your existing Codex CLI sign-in (`~/.codex/auth.json`) so you stay signed in without syncing chats.

You can keep an agent tab for each project. Use **+** below the chats in the left sidebar (or **⇧⌘N**) to create an agent. Choose **Agent menu → Start fresh** to begin a new conversation with the same agent, model, folder, and saved instructions. Earlier conversations are available in **History**.

**Agent memory.** Send a standalone `Remember that …` or `/remember …` to save a short note for just this agent, without starting a model turn. It follows the agent across model changes, fresh conversations and app restarts. Use `/remember-all …` only for preferences you want every agent on this Mac to receive. **Agent menu → Memory** lets you review, add or forget notes. Nothing is learned automatically. Notes are stored locally and included as background context for the selected provider on future turns; forgetting stops future recall, not copies already in a provider’s chat history. Saved preferences do not override permissions or authorize new actions.

To ask an image-capable model about a picture, press **⌘V** in chat or drop a PNG or JPEG anywhere in the conversation. Check the preview, optionally add a question, then press **Send**. Pasting or dropping never sends by itself. Attach one image at a time (up to 8 MiB and 32 megapixels). Website chat connections currently accept text only.

If the agent is busy, press **Enter** or **Queue** to add the picture and its caption to **Up next**. They stay together, even after a restart. Queued pictures are stored on this Mac, not synced to other devices. By default they wait for a new turn. To send a picture into the current turn instead, expand **Up next** and choose **Send**. This requires a runtime that supports both images and live steering; it does not stop or restart the agent.

Chat replies can show up to four still PNG previews. An assistant can save a PNG in the chat's workspace and reply with Markdown such as `![Sleep redesign](daywake-sleep-concept.png)` (up to 8 MiB and 8 megapixels). Embedded PNG data URLs still work up to 256 KiB and 2 megapixels. Remote URLs, absolute paths, and paths outside the workspace are not loaded.
