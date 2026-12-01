# Kolmogor

Kolmogor lets the AI you already use browse websites, edit files, and run commands on your Mac. You can follow the work in one chat without copying commands and results between apps.

> Fix the typo on my homepage, run the tests, and open the local preview.

[Download the macOS alpha](https://kolmogor.com/download) for Apple Silicon Macs running macOS 14 or later.

Drag **Kolmogor** from the disk image into **Applications**. Open the app and use the model picker to sign in to a chat service like ChatGPT or connect an installed tool like Codex CLI.

In a regular agent chat, choose another connected model to continue the same conversation across providers. Kolmogor keeps its Codex CLI chats in a private profile. After upgrading, use the model picker to sign in to Codex CLI if prompted.

To copy a chat from the Codex desktop app, choose **Imports → Import from Codex…** and select the chat. Choose a model from a signed-in website or a connected CLI to continue the copy in Kolmogor. Each app keeps its own future replies.

You can keep an agent tab for each project. Choose **Agent menu → Start fresh** to begin a new conversation with the same model, folder, and saved instructions. Earlier conversations are available in **History**.

Chat replies can show small, self-contained PNG previews using Markdown image syntax with a base64 PNG data URL. Up to four still previews per reply can display (256 KiB and 2 megapixels each). Links to remote images and local files show their descriptions instead; reading a reply never fetches those images.
