// Offline regression for the real (non-SwiftPM) driver. No application launch,
// network check, download, activation or installation. From the repo root
// set SPARKLE_FRAMEWORK_DIR to the directory containing Sparkle.framework:
//   xcrun swiftc -O -swift-version 6 -F "$SPARKLE_FRAMEWORK_DIR" \
//     -Xlinker -rpath -Xlinker "$SPARKLE_FRAMEWORK_DIR" \
//     Sources/Computa/ComputaUpdates.swift Scripts/test-sparkle-menu.swift -o /tmp/test-sparkle-menu
//   /tmp/test-sparkle-menu
import AppKit
import Sparkle

@main
struct SparkleMenuRegression {
    @MainActor
    static func main() throws {
        precondition(!UpdatePresentationPolicy.usesMenuDriver(on: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)))
        precondition(UpdatePresentationPolicy.usesMenuDriver(on: .init(majorVersion: 27, minorVersion: 0, patchVersion: 0)))
        let windows = NSApp?.windows.count ?? 0
        var badge = false
        let driver = MenuUpdateDriver { badge = $0 }
        let callbacks: any SPUUserDriver = driver
        let item = try require(SUAppcastItem(dictionary: [
            "sparkle:version": "775", "enclosure": ["url": "https://example.invalid/App_775.dmg"]
        ], relativeTo: nil, failureReason: nil))
        for manual in [true, false] {
            // Exercise Sparkle's actual callback with both forms of its public
            // NSSecureCoding state; it exposes no public memberwise initializer.
            let archive = NSKeyedArchiver(requiringSecureCoding: true)
            archive.encode(manual, forKey: "SPUUserUpdateStateUserInitiated")
            archive.encode(SPUUserUpdateStage.notDownloaded.rawValue, forKey: "SPUUserUpdateStateStage")
            archive.finishEncoding()
            let decoder = try NSKeyedUnarchiver(forReadingFrom: archive.encodedData)
            let state = try require(SPUUserUpdateState(coder: decoder))
            decoder.finishDecoding()
            precondition(state.userInitiated == manual)
            var cancelled = false
            if manual { callbacks.showUserInitiatedUpdateCheck { cancelled = true } }
            var replies: [SPUUserUpdateChoice] = []
            callbacks.showUpdateFound(with: item, state: state) { replies.append($0) }
            callbacks.showUpdateInFocus?()
            let offer = try require(driver.presentation)
            precondition(replies.isEmpty && badge && !cancelled)
            precondition(offer.actions.map(\.title) == ["Install Update", "Remind Me Later"])
            let choice = manual ? 0 : 1
            driver.choose(choice, from: offer.id)
            driver.choose(choice, from: offer.id)
            precondition(replies == [manual ? .install : .dismiss] && !badge)
            if manual {
                callbacks.showReady { replies.append($0) }
                let ready = try require(driver.presentation)
                precondition(ready.actions.first?.title == "Install and Relaunch" && replies.count == 1)
                driver.choose(0, from: offer.id) // stale click cannot authorize relaunch
                precondition(replies.count == 1)
                driver.choose(0, from: ready.id)
                precondition(replies == [.install, .install])
            }
            callbacks.dismissUpdateInstallation()
            precondition(driver.presentation == nil && !badge)
            let information = try require(SUAppcastItem(dictionary: [
                "sparkle:version": "776", "link": "https://example.invalid/notice"
            ], relativeTo: nil, failureReason: nil))
            precondition(information.isInformationOnlyUpdate)
            callbacks.showUpdateFound(with: information, state: state) { replies.append($0) }
            let notice = try require(driver.presentation)
            precondition(!notice.actions.contains { $0.title.contains("Install") })
            driver.choose(notice.actions.count - 1, from: notice.id)
            precondition(replies.last == .dismiss)
            callbacks.dismissUpdateInstallation()
        }
        var cancelCount = 0
        callbacks.showDownloadInitiated { cancelCount += 1 }
        let download = try require(driver.presentation)
        callbacks.showDownloadDidStartExtractingUpdate()
        driver.choose(0, from: download.id)
        precondition(cancelCount == 0, "A stale download cancel must not cancel extraction")
        var acknowledgements = 0
        callbacks.showUpdaterError(NSError(domain: "OfflineFixture", code: 1)) { acknowledgements += 1 }
        callbacks.dismissUpdateInstallation()
        precondition(driver.result != nil && driver.presentation == nil && acknowledgements == 1)
        precondition((NSApp?.windows.count ?? 0) == windows)
        print("PASS: manual and scheduled offers, no windows, explicit one-shot install/dismiss/relaunch")
    }

    private enum FixtureError: Error { case invalid }
    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw FixtureError.invalid }
        return value
    }
}
