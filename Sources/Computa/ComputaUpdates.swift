import Foundation

enum UpdatePresentationPolicy {
    nonisolated static func usesMenuDriver(on version: OperatingSystemVersion) -> Bool {
        version.majorVersion >= 27
    }
}

#if !SWIFT_PACKAGE
import Sparkle
import SwiftUI

@MainActor
final class ComputaUpdates: ObservableObject {
    let updater: SPUUpdater
    let menuDriver: MenuUpdateDriver?
    @Published private(set) var canCheck = false
    @Published private(set) var startupError: String?

    init() {
        let driver: any SPUUserDriver
        if UpdatePresentationPolicy.usesMenuDriver(on: ProcessInfo.processInfo.operatingSystemVersion) {
            let menu = MenuUpdateDriver { needed in
                if needed { NSApp.dockTile.badgeLabel = "↑" }
                else if NSApp.dockTile.badgeLabel == "↑" { NSApp.dockTile.badgeLabel = nil }
            }
            menuDriver = menu
            driver = menu
        } else {
            menuDriver = nil
            driver = SPUStandardUserDriver(hostBundle: .main, delegate: nil)
        }
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: nil)
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        do { try updater.start() } catch { startupError = error.localizedDescription }
    }
}

// Build 763 crashed in SPUStandardUserDriver.showUpdateFound when a manual check
// ordered its update alert on screen. The gentle-reminder delegate only covers
// scheduled checks. On macOS 27 neither kind of check may create that window.
// Sparkle still owns scheduling, verification, installation and relaunch.
@MainActor
final class MenuUpdateDriver: NSObject, ObservableObject, SPUUserDriver {
    struct Action {
        let title: String
        let perform: () -> Void
        init(_ title: String, _ perform: @escaping () -> Void) { self.title = title; self.perform = perform }
    }

    struct Presentation {
        let id = UUID()
        let message: String
        let actions: [Action]
        let needsAttention: Bool
    }

    @Published private(set) var presentation: Presentation?
    @Published private(set) var result: String?
    private let badge: (Bool) -> Void
    init(badge: @escaping (Bool) -> Void) { self.badge = badge }

    private func present(_ message: String, actions: [Action] = [], attention: Bool = false) {
        result = nil
        presentation = Presentation(message: message, actions: actions, needsAttention: attention)
        badge(attention)
    }

    func choose(_ index: Int, from id: UUID) {
        guard let current = presentation, current.id == id, current.actions.indices.contains(index) else { return }
        // Consume before calling Sparkle: its reply may synchronously present the next stage.
        present("Updating…")
        current.actions[index].perform()
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        present("Automatically check for updates?", actions: [
            Action("Allow Automatic Checks") { reply(.init(automaticUpdateChecks: true, sendSystemProfile: false)) },
            Action("Don’t Allow") { reply(.init(automaticUpdateChecks: false, sendSystemProfile: false)) }
        ], attention: true)
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        present("Checking for updates…", actions: [Action("Cancel Check", cancellation)])
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        var actions = [Action]()
        if !item.isInformationOnlyUpdate {
            actions.append(Action(state.stage == .installing ? "Install and Relaunch" : "Install Update") { reply(.install) })
        } else if let url = item.infoURL, url.scheme?.lowercased() == "https" {
            actions.append(Action("View Update Details…") { NSWorkspace.shared.open(url); reply(.dismiss) })
        }
        actions.append(Action("Remind Me Later") { reply(.dismiss) })
        present("Kolmogor \(item.displayVersionString) is available", actions: actions, attention: true)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
    func showUpdateInFocus() { badge(presentation?.needsAttention == true) }

    private func finish(_ message: String, _ acknowledge: () -> Void) {
        dismissUpdateInstallation()
        result = message
        acknowledge()
    }
    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        finish(error.localizedDescription, acknowledgement)
    }
    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        finish(error.localizedDescription, acknowledgement)
    }
    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        present("Downloading update…", actions: [Action("Cancel Download", cancellation)])
    }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() { present("Preparing update…") }
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        present("Update ready", actions: [
            Action("Install and Relaunch") { reply(.install) },
            Action("Later") { reply(.dismiss) }
        ], attention: true)
    }
    func showInstallingUpdate(withApplicationTerminated terminated: Bool, retryTerminatingApplication retry: @escaping () -> Void) {
        present("Installing update…", actions: terminated ? [] : [Action("Retry Relaunch", retry)])
    }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        finish("Update installed", acknowledgement)
    }
    func dismissUpdateInstallation() {
        presentation = nil
        badge(false)
    }
}

struct CheckForUpdatesButton: View {
    @ObservedObject var updates: ComputaUpdates

    var body: some View {
        if let error = updates.startupError {
            Text("Updater unavailable: \(error)")
        } else if let driver = updates.menuDriver {
            UpdateMenuItems(driver: driver, canCheck: updates.canCheck, check: updates.updater.checkForUpdates)
        } else {
            Button("Check for Updates…", action: updates.updater.checkForUpdates).disabled(!updates.canCheck)
        }
    }
}

private struct UpdateMenuItems: View {
    @ObservedObject var driver: MenuUpdateDriver
    let canCheck: Bool
    let check: () -> Void

    var body: some View {
        if let stage = driver.presentation {
            Text(stage.message)
            ForEach(stage.actions.indices, id: \.self) { index in
                Button(stage.actions[index].title) { driver.choose(index, from: stage.id) }
            }
        } else {
            if let result = driver.result { Text(result) }
            Button("Check for Updates…", action: check).disabled(!canCheck)
        }
    }
}
#endif
