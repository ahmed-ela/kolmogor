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
                Text("In the address bar, type part of a previous search or saved URL. Press Tab to complete it, then Return to open it.")
                    .font(.callout).foregroundStyle(.secondary)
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

    enum AccessResolution: Equatable {
        case openFilesAndFolders
        case openFullDiskAccess
        case chosenFolder(URL)
        case cancel
    }

    static let filesAndFoldersSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders"
    )!
    static let fullDiskAccessSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
    )!

    private static func requestFolderAccess(in window: NSWindow, root: URL) async -> AccessResolution {
        let alert = NSAlert()
        alert.messageText = "Allow Kolmogor to read Chrome’s data"
        alert.informativeText = """
            macOS blocked access to Google Chrome’s folder. Open System Settings → Privacy & Security → Files & Folders (or Full Disk Access), enable Kolmogor, and try again.

            You can also select Google Chrome’s folder directly.
            """
        alert.addButton(withTitle: "Open Files & Folders")
        alert.addButton(withTitle: "Open Full Disk Access")
        alert.addButton(withTitle: "Choose Chrome Folder…")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        switch await alert.beginSheetModal(for: window) {
        case .alertFirstButtonReturn:
            return .openFilesAndFolders
        case .alertSecondButtonReturn:
            return .openFullDiskAccess
        case .alertThirdButtonReturn:
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.showsHiddenFiles = true
            panel.directoryURL = root
            panel.prompt = "Choose Chrome Folder"
            panel.message = "Choose your Google Chrome data folder (usually ~/Library/Application Support/Google/Chrome)."
            guard await panel.beginSheetModal(for: window) == .OK, let folder = panel.url else { return .cancel }
            return .chosenFolder(folder)
        default:
            return .cancel
        }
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
                    authenticate: @Sendable (String) async throws -> Bool = authenticateOwner,
                    requestAccess: (NSWindow, URL) async -> AccessResolution = requestFolderAccess,
                    openSettings: (URL) -> Bool = { NSWorkspace.shared.open($0) }) async {
        func eligible() -> Bool { state.presentedSheet == .settings && !state.approvalGateBlocksInteraction }
        guard eligible(), !state.importingChromeProfile else { return }
        state.importingChromeProfile = true
        state.chromeProfileImportStatus = nil
        defer { state.importingChromeProfile = false }
        var accessedScopedFolder: URL?
        defer { accessedScopedFolder?.stopAccessingSecurityScopedResource() }
        let profiles: [Profile]
        do {
            profiles = try await Task.detached { try ChromeProfileLibrary.profiles(in: root) }.value
        } catch ChromeProfileLibrary.Failure.permissionDenied {
            guard eligible() else { return }
            switch await requestAccess(window, root) {
            case .openFilesAndFolders:
                _ = openSettings(filesAndFoldersSettingsURL)
                state.chromeProfileImportStatus = ChromeProfileLibrary.Failure.permissionDenied.localizedDescription
                return
            case .openFullDiskAccess:
                _ = openSettings(fullDiskAccessSettingsURL)
                state.chromeProfileImportStatus = ChromeProfileLibrary.Failure.permissionDenied.localizedDescription
                return
            case .chosenFolder(let chosen):
                guard eligible() else { return }
                if chosen.startAccessingSecurityScopedResource() { accessedScopedFolder = chosen }
                do {
                    profiles = try await Task.detached { () throws -> [Profile] in
                        let inRoot = try ChromeProfileLibrary.profiles(in: chosen)
                        if !inRoot.isEmpty { return inRoot }
                        if let single = ChromeProfileLibrary.profile(at: chosen) { return [single] }
                        return []
                    }.value
                } catch let failure as ChromeProfileLibrary.Failure {
                    state.chromeProfileImportStatus = failure.localizedDescription
                    return
                } catch {
                    state.chromeProfileImportStatus = ChromeProfileLibrary.Failure.read.localizedDescription
                    return
                }
            case .cancel:
                state.chromeProfileImportStatus = ChromeProfileLibrary.Failure.permissionDenied.localizedDescription
                return
            }
        } catch {
            state.chromeProfileImportStatus = (error as? ChromeProfileLibrary.Failure ?? .read).localizedDescription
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
            for tab in state.browserSession.workspaceBrowserTabs {
                state.browserSession.refreshSavedLogins(for: tab.id)
            }
        }
        state.chromeProfileImportStatus = parts.joined(separator: " ")
    }
}
