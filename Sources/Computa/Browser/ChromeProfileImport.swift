import AppKit
import LocalAuthentication
import SwiftUI

@MainActor
enum ChromeProfileImport {
    typealias Profile = ChromeProfileLibrary.Profile
    typealias Categories = ChromeProfileLibrary.Categories
    struct Selection {
        let profile: Profile
        let categories: Categories
    }

    private struct PickerSheet: View {
        let profiles: [Profile]
        @State var profile: Profile
        @State var categories = Categories()
        @State var managerUnavailable = false
        let finish: (Selection?) -> Void
        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                Text("Import from Chrome").font(.title2.bold())
                Picker("Chrome profile", selection: $profile) {
                    ForEach(profiles) { Text($0.name).tag($0) }
                }
                Toggle("Browsing and search history", isOn: $categories.history)
                Toggle("Bookmarks", isOn: $categories.bookmarks)
                Toggle("Saved passwords", isOn: $categories.passwords)
                if categories.passwords {
                    Picker("Passwords", selection: $categories.passwordSource) {
                        Text("Directly from Chrome").tag(Categories.PasswordSource.chrome)
                        Text("From a Chrome CSV export").tag(Categories.PasswordSource.csv)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    if categories.passwordSource == .chrome {
                        Text("You’ll confirm with Touch ID or your Mac password, then allow macOS Keychain access to “Chrome Safe Storage”. Imported passwords stay in this Mac’s Keychain.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("In Chrome Password Manager → Settings, export passwords for this profile. You’ll choose the CSV next. Delete the export after importing.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("Open Chrome Password Manager") {
                            managerUnavailable = !ChromeProfileImport.openPasswordManager(for: profile)
                        }
                        if managerUnavailable { Text("Open Password Manager in Chrome to export your passwords.").font(.callout) }
                    }
                }
                HStack {
                    Spacer()
                    Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                    Button("Import") { finish(.init(profile: profile, categories: categories)) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!categories.history && !categories.bookmarks && !categories.passwords)
                }
            }.padding(22).frame(width: 420)
        }
    }

    private static func openPasswordManager(for profile: Profile) -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
              let executable = Bundle(url: app)?.executableURL else { return false }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--user-data-dir=" + profile.folder.deletingLastPathComponent().path,
                             "--profile-directory=" + profile.folder.lastPathComponent, "chrome://password-manager/settings"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); return true } catch { return false }
    }

    static func choose(in window: NSWindow, profiles: [Profile]) async -> Selection? {
        guard let first = profiles.first else { return nil }
        let sheet = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "Import from Chrome"
        var result: Selection?
        let host = NSHostingController(rootView: PickerSheet(profiles: profiles, profile: first) { selection in
            result = selection
            window.endSheet(sheet)
        })
        sheet.contentViewController = host
        sheet.setContentSize(host.view.fittingSize)
        await window.beginSheet(sheet)
        return result
    }

    private static func authenticateOwner(for profileName: String) async throws -> Bool {
        try await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                                             localizedReason: "Import saved passwords from Chrome (\(profileName))")
    }

    static func run(in window: NSWindow, state: AppState, root: URL = ChromeProfileLibrary.chromeRoot,
                    library: ChromeProfileLibrary, vault: BrowserSavedLogins,
                    passwords source: ChromePasswordSource = .chrome,
                    chooseProfile: (NSWindow, [Profile]) async -> Selection? = choose,
                    chooseCSV: (NSWindow) async -> URL? = BrowserLoginControls.chooseCSV,
                    authenticate: @Sendable (String) async throws -> Bool = authenticateOwner) async {
        func eligible() -> Bool { state.presentedSheet == .settings && !state.approvalGateBlocksInteraction }
        guard eligible(), !state.importingChromeProfile else { return }
        state.importingChromeProfile = true
        state.chromeProfileImportStatus = nil
        defer { state.importingChromeProfile = false }
        let profiles: [Profile]
        do {
            profiles = try await Task.detached { try ChromeProfileLibrary.profiles(in: root) }.value
        } catch {
            state.chromeProfileImportStatus = ChromeProfileLibrary.Failure.read.localizedDescription
            return
        }
        guard eligible() else { return }
        guard !profiles.isEmpty else { state.chromeProfileImportStatus = "No Chrome profiles were found on this Mac."; return }
        guard let selection = await chooseProfile(window, profiles), eligible(), profiles.contains(selection.profile) else { return }
        let selected = selection.categories
        var file: URL?
        if selected.passwords, selected.passwordSource == .csv {
            guard let chosen = await chooseCSV(window), eligible() else { return }
            file = chosen
        }

        // Each category reports separately, so a problem with one never discards another's result.
        var parts: [String] = []
        if selected.history || selected.bookmarks {
            state.chromeProfileImportStatus = "Importing the selected Chrome data…"
            do {
                let counts = try await Task.detached { try library.importPlaces(from: selection.profile, categories: selected) }.value
                parts.append(counts.summary(for: selected))
            } catch {
                parts.append((error as? ChromeProfileLibrary.Failure ?? .read).localizedDescription)
            }
        }
        if selected.passwords {
            if let file {
                parts.append(await Task.detached { () -> String in
                    do { return try vault.importCSV(at: file).summary }
                    catch { return (error as? BrowserSavedLogins.Failure ?? .file).localizedDescription }
                }.value)
            } else {
                let folder = selection.profile.folder
                do {
                    // Stage encrypted rows first so profiles with no saved passwords never prompt for authentication,
                    // and temporary SQLite snapshots are removed before any approval prompt appears.
                    let staged = try await Task.detached { try source.stage(profile: folder) }.value
                    if staged.isEmpty {
                        parts.append("No saved passwords were found in this Chrome profile.")
                    } else if !staged.hasEncryptedPasswords {
                        var result = BrowserSavedLogins.ImportResult()
                        result.skipped = staged.skipped
                        parts.append(result.summary)
                    } else {
                        state.chromeProfileImportStatus = (parts + ["Confirm with Touch ID or your Mac password to import Chrome’s saved passwords…"])
                            .joined(separator: " ")
                        let approved: Bool
                        do {
                            approved = try await authenticate(selection.profile.name)
                        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
                            approved = false
                        } catch {
                            approved = false
                        }
                        guard approved, eligible() else {
                            parts.append("Passwords weren’t imported because Mac authentication wasn’t completed.")
                            state.chromeProfileImportStatus = parts.joined(separator: " ")
                            return
                        }
                        state.chromeProfileImportStatus = (parts + ["Waiting for you to allow access to Chrome’s saved passwords…"])
                            .joined(separator: " ")
                        parts.append(await Task.detached { () -> String in
                            do {
                                let found = try source.decrypt(staged)
                                var result = vault.importLogins(found.logins)
                                result.skipped += found.skipped
                                result.undecryptable += found.undecryptable
                                return result.summary
                            } catch {
                                return (error as? ChromePasswordSource.Failure ?? .unreadable).localizedDescription
                            }
                        }.value)
                    }
                } catch {
                    parts.append((error as? ChromePasswordSource.Failure ?? .unreadable).localizedDescription)
                }
            }
        }
        state.chromeProfileImportStatus = parts.joined(separator: " ")
    }
}
