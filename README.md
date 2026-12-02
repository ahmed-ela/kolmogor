# Kolmogor

Kolmogor lets the AI you already use browse websites, edit files, and run commands on your Mac. You can follow the work in one chat without copying commands and results between apps.

> Fix the typo on my homepage, run the tests, and open the local preview.

[Download the macOS alpha](https://kolmogor.com/download) for Apple Silicon Macs running macOS 14 or later.

Drag **Kolmogor** from the disk image into **Applications**. Open the app and use the model picker to sign in to a chat service like ChatGPT or connect an installed tool like Codex CLI.

In a regular agent chat, choose another connected model to continue the same conversation across providers. Kolmogor keeps its Codex CLI chats in a private profile while reusing your existing Codex CLI sign-in (`~/.codex/auth.json`) so you stay signed in without syncing chats.

You can keep an agent tab for each project. Choose **Agent menu → Start fresh** to begin a new conversation with the same model, folder, and saved instructions. Earlier conversations are available in **History**.

To ask an image-capable model about a picture, press **⌘V** in chat or drop a PNG or JPEG anywhere in the conversation. Check the preview, optionally add a question, then press **Send**. Pasting or dropping never sends by itself. Attach one image at a time (up to 8 MiB and 32 megapixels). Website chat connections currently accept text only.

Chat replies can show small, self-contained PNG previews using Markdown image syntax with a base64 PNG data URL. Up to four still previews per reply can display (256 KiB and 2 megapixels each). Links to remote images and local files show their descriptions instead; reading a reply never fetches those images.
