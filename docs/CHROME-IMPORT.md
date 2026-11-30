# Importing from Chrome

Settings → Browser → **Import from Chrome…** copies browsing history, search terms, bookmarks and saved passwords from one Chrome profile on the same Mac into the current Kolmogor browser profile.

## What is read

| Data | Chrome source | Kolmogor destination |
| --- | --- | --- |
| History and search terms | `History` | Per-profile `BrowserLibrary/<profile>/places.sqlite` |
| Bookmarks | `Bookmarks` and `AccountBookmarks` | Same database, with folder paths |
| Saved passwords | `Login Data For Account` and `Login Data` | Device-only Keychain items per HTTPS origin |

Chrome holds an exclusive lock on its SQLite databases while it runs. [ChromeDatabaseSnapshot](../Sources/Computa/Browser/ChromeDatabaseSnapshot.swift) copies a database and its journal into a private temporary folder, runs `PRAGMA quick_check`, reads the copy and deletes it. Chrome can stay open and the original profile is never modified.

## Direct password import

The default **Directly from Chrome** option works like the direct importers in desktop password managers. [ChromePasswordSource](../Sources/Computa/Browser/ChromePasswordSource.swift) reads Chrome's `logins` rows and skips entries the person chose never to save, federated sign-ins, HTTP authentication entries and empty passwords. If at least one password is encrypted, it reads the `Chrome Safe Storage` Keychain item.

That read makes macOS ask the person to allow Kolmogor to use the item. Chrome encrypts each value with AES-128-CBC and an IV of 16 spaces. The key is derived from the Safe Storage secret through PBKDF2-HMAC-SHA1 with 1003 iterations. The default profile folder uses the `v10` tag and salt `saltysalt`. A custom `--user-data-dir` uses `v11` and salt `pepper`. See `keychain_key_provider.mm` and `browser_process_impl.cc` in Chromium 158. Passwords are kept in memory only until [BrowserSavedLogins](../Sources/Computa/Browser/BrowserSavedLogins.swift) writes them. Existing logins for the same origin and username are kept. The status line reports counts and never includes secrets.

If Keychain access is denied, the import reports it and other selected categories still finish. **From a Chrome CSV export** remains available for a password export file.

## Qualification

- `swift test --filter "ChromePasswordSourceTests|BrowserSavedLoginTests|ChromeProfileLibraryTests"` covers decryption, filtering, both login stores, exclusive locks, denied access, snapshot cleanup, last-used profile order, account bookmarks and the Settings flow. Keychain writes need a logged-in GUI session; over SSH, launch the run with `open -a Terminal`.
- `KOLMOGOR_TEST_DISPOSABLE_CHROME=1` adds checks against the installed Chrome in throwaway profiles. One records a history visit. The other saves two logins through Chrome's Password Manager with `--use-mock-keychain`, so Chrome uses Chromium's fixed test secret and no prompt appears. It decrypts them while Chrome is still running and imports them into the Keychain.
- `python3 Scripts/verify-chrome-password-import.py` saves one synthetic login through the installed Chrome in a throwaway profile, confirms the `v10` format and imports it through the real Keychain path. Approve the macOS prompt when it appears.
