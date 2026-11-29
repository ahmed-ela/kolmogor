# Pair Messages with a workspace

The signed-in macOS guest lets Codex, Gemini and Claude search Apple Contacts and send plain-text iMessages. It connects to the accounts service over outbound HTTPS. The pre-login system-information worker runs independently.

1. Log in to the guest and open Messages → Settings → iMessage. Confirm the Apple Account and one checked phone number or email to use for `self`.
2. On the Mac build the worker with `./build "/absolute/path/Kolmogor Messages.app"`. Set `SIGN_IDENTITY` for a stable signing identity when distributing future versions of the worker. Copy the app and `install` to a private guest enrollment directory.
3. On U01, from `/opt/kolmogor-workspace/accounts`, run `sudo -u kolmogor-accounts /opt/node-runtime/bin/node pair-messages.mjs pair OWNER_EMAIL` with stdout redirected into a mode-0600 file using `umask 077`. Transfer the enrollment secret privately to that guest. An existing pairing must be revoked explicitly before replacement.
4. In the signed-in guest Terminal, run `bash install "/path/to/Kolmogor Messages.app"`. Enter the pairing token and the verified self-address when prompted. Remove the temporary enrollment copy afterward. The login agent keeps its own credential under the guest user's private `~/.kolmogor-imessage` directory and starts at that user's GUI login.
5. In a fresh workspace chat ask the model to send a unique phrase to yourself. In Restricted mode inspect and approve the recipient and text. Approve the guest's macOS Automation prompt for Kolmogor Messages on first use. Verify the matching bubble in Messages. AppleScript's successful send means Messages accepted the request. “Delivered” or receipt on the destination device is separate evidence.

Each workspace pairs one Mac. Provider account switching preserves the workspace owner's pairing. A revoked or offline worker cannot receive a new send. A connected worker confirms the guest is reachable. Its presence alone does not establish the Apple Account can deliver messages. Loss of the guest receipt leaves an uncertain result and the service does not replay the message. To revoke, run the same operator command with `unpair OWNER_EMAIL`. To remove the worker in the guest, boot out `gui/$(id -u)/com.kolmogor.MessagesWorker` and remove its LaunchAgent, app and private enrollment directory.

## Find someone in Apple Contacts

Ask a workspace agent to “Find Ada in my Apple Contacts.” In Restricted mode the first approval shows the search name. Omit the name to browse. A page contains up to 12 names and their contact identifiers. A separate approval shows whose phone numbers and email addresses the agent wants to read. Sending an iMessage requires its own action. In Full Access these workspace actions run directly. The guest still requires macOS Contacts permission.

When the first lookup opens the macOS permission dialog in the guest, grant access to Kolmogor Messages and retry the lookup. You can change that permission in the guest’s System Settings → Privacy & Security → Contacts. Results come from the signed-in guest’s Contacts app. Check that app if an expected account or contact is missing. Only pages requested by the agent are returned to its provider.

To upgrade a paired guest, rebuild the version 2 helper and run the same installer from its signed-in session. It reuses the existing pairing and self-address. The server advertises Contacts only while that workspace’s paired worker reports support. An older helper continues to handle iMessages.

On November 29, 2026, the paired macOS guest was upgraded from helper version 1 to version 2 using its existing pairing. The first lookup reached the guest and returned a permission error. After approval in macOS, a fresh Codex chat found a known contact, and a separate chat retrieved one selected contact’s details. Gemini and Claude each searched for a synthetic name and correctly reported no matches. The workspace recorded a completed Contacts action for each successful lookup.

To run the native fixture without accessing an address book, from this directory run:

```sh
work=$(mktemp -d)
xcrun swiftc -parse-as-library Contacts.swift tests/ContactsTests.swift -o "$work/contacts-test"
"$work/contacts-test"
```

## Previous iMessage delivery checks

On November 28, 2026 the arm64 macOS 26.3.1 guest exposed one iMessage service through AppleScript, with zero services marked enabled or connected, even though Messages settings showed the signed-in account and its checked addresses. Selecting the unique iMessage service allowed the real Codex self-send to reach Messages. If multiple services appear, the worker requires one identifiable connected iMessage account. Its local `account-status` file records counts only. Following a clean reboot and GUI login, the Gemini and Claude workspace chats both verified the worker connection through `imessage_status`.

In the physical iPhone 17 Pro check on the same date, the verified self-address was selected in Settings → Apps → Messages → Send & Receive. The targeted conversation did not display the synthetic test phrase, and searching all of Messages for its unique marker returned “No Results.” This run verifies workspace submission through the guest. End-to-end delivery remains unconfirmed. The test message was not replayed.
