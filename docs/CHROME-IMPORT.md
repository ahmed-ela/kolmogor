# Importing from Chrome

Settings → Browser → **Import from Chrome…** copies browsing history, search terms, bookmarks and saved passwords from one Chrome profile on the same Mac into the current Kolmogor browser profile.

## What is read

| Data | Chrome source | Kolmogor destination |
| --- | --- | --- |
| History and search terms | `History` | Per-profile `BrowserLibrary/<profile>/places.sqlite` (`0700` dir, `0600` DB) |
| Bookmarks | `Bookmarks` and `AccountBookmarks` | Same database, with folder paths |
| Saved passwords | `Login Data For Account` and `Login Data` | Device-only Keychain items per exact HTTPS origin |

Chrome holds an exclusive lock on its SQLite databases while it runs. [ChromeDatabaseSnapshot](../Sources/Computa/Browser/ChromeDatabaseSnapshot.swift) copies each database and its rollback/WAL sidecar into an owner-only (`0700`) staging directory using `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` file descriptors with `fstat` ownership and size bounds, runs `PRAGMA quick_check` with `trusted_schema=OFF` and `cell_size_check=ON`, reads with `query_only=ON`, and deletes the copy before any credential prompt runs. Stale snapshots from crashed sessions are purged automatically. The original profile is never modified.

## Direct password import & security model

The default **Directly from Chrome** option works like the direct importers in desktop password managers:

- **Two-layer approval:** [ChromePasswordSource](../Sources/Computa/Browser/ChromePasswordSource.swift) first stages encrypted rows from `Login Data For Account` and `Login Data` (falling back from empty `origin_url` to `signon_realm`) and deletes the temporary SQLite snapshots. If no encrypted passwords exist, no prompt appears. Otherwise [ChromeProfileImport](../Sources/Computa/Browser/ChromeProfileImport.swift) requires fresh macOS owner authentication (`LAContext.evaluatePolicy(.deviceOwnerAuthentication)`) — even if the user previously clicked *Always Allow* on Keychain — re-verifies Settings eligibility, and then reads the local `Chrome Safe Storage` Keychain item (`account = "Chrome"`), which triggers macOS's Keychain approval dialog.
- **Cryptography & memory hygiene:** Chrome encrypts each value with AES-128-CBC and an IV of 16 spaces, deriving the key via PBKDF2-HMAC-SHA1 (1003 iterations) from the Safe Storage secret (`v10` / `saltysalt` for the default profile folder; `v11` / `pepper` for a custom `--user-data-dir`, matching Chromium 158 `keychain_key_provider.mm` and `browser_process_impl.cc`). Raw Keychain secret bytes, derived AES keys, and plaintext decryption/Keychain buffers are scrubbed with `memset_s` immediately after use. Decrypted values containing NUL bytes are rejected.
- **Strict bounds & destination isolation:** Direct and CSV imports are both capped at 10,000 logins with strict URL/username/password byte limits and symlink rejection. Only validated HTTPS origins (no userinfo, no `http://`, no `android://`) are written to [BrowserSavedLogins](../Sources/Computa/Browser/BrowserSavedLogins.swift) as `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` + `kSecAttrSynchronizable = false` Keychain items isolated per Kolmogor browser profile. Existing logins for the same origin and username are preserved.
- **Agent & UI boundary:** `importChromeProfile` is accepted only on the trusted main-frame Settings WebUI bridge while Settings is open and no approval gate is active. Secrets never appear in UI snapshots, status strings, diagnostics, or agent tools. Filling a saved login (`View → Fill Saved Login…`) separately requires user selection, fresh `LAContext` authentication, an unchanged top-level HTTPS document, and a visible non-cross-origin sign-in form.
- **Independent categories & fallback:** If Mac authentication or Keychain access is canceled/denied, history and bookmarks still finish cleanly. **From a Chrome CSV export** remains available as an option.

## Qualification

- `swift test --filter "ChromePasswordSourceTests|BrowserSavedLoginTests|ChromeProfileLibraryTests|testSettingsChromeProfileImportAndOpenBookmarkFromNewTab"` covers decryption, filtering, both login stores, exclusive locks, `LAContext` enforcement, denied Keychain access, symlink/TOCTOU/NUL/oversized-field rejection, memory scrubbing, snapshot cleanup, last-used profile order, account bookmarks and the Settings UI flow. Keychain writes need a logged-in GUI session; over SSH, launch the run with `open -a Terminal`.
- `KOLMOGOR_TEST_DISPOSABLE_CHROME=1` adds live checks against the installed Chrome in throwaway profiles (a history visit, and two logins saved via Chrome's Password Manager with `--use-mock-keychain`, decrypted while Chrome is running and imported into the Keychain).
- `python3 Scripts/verify-chrome-password-import.py` saves one synthetic login through the installed Chrome in a throwaway profile, confirms the encrypted format, and imports it through the real Keychain path when approved.
