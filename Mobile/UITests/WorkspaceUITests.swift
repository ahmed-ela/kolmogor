import XCTest

final class WorkspaceUITests: XCTestCase {
    @MainActor
    func testSignedInPhoneWorkspaceDestinations() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOLMOGOR_IOS_SIGNED_IN"] == "1",
                          "Requires the signed-in pilot iPhone.")
        let app = XCUIApplication(bundleIdentifier: "com.ahmedelamin.Kolmogor")
        app.activate()
        let web = app.webViews.firstMatch
        let back = web.buttons["All chats"]
        if back.waitForExistence(timeout: 4) {
            let draft = web.textViews.firstMatch
            if draft.exists, let text = draft.value as? String, !["", "Message"].contains(text) {
                throw XCTSkip("Keep the existing unsent draft open.")
            }
            back.tap()
        }
        let settings = web.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 25))
        XCTAssertFalse(app.navigationBars["Kolmogor"].exists)
        XCTAssertFalse(app.buttons["Reload workspace"].exists)
        settings.tap()
        XCTAssertTrue(web.buttons["Manage connections"].waitForExistence(timeout: 10))
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "iPhone Settings"
        capture.lifetime = .keepAlways
        add(capture)
        web.buttons["Connections"].tap()
        XCTAssertTrue(web.buttons["Connect all accounts"].waitForExistence(timeout: 10))
        web.buttons["Chats"].tap()
        let newChat = web.buttons["New chat"]
        XCTAssertTrue(newChat.waitForExistence(timeout: 10))
        newChat.tap()
        let composer = web.textViews["Message"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let formControls = NSPredicate(format: "label IN %@", ["Previous", "Next", "Done"])
        XCTAssertEqual(app.toolbars.buttons.matching(formControls).count, 0)
        back.tap()
        XCTAssertTrue(newChat.waitForExistence(timeout: 5))
    }

    @MainActor
    func testLivePilotOpensGoogleFromASignedOutPhone() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOLMOGOR_IOS_LIVE"] == "1",
                          "Requires a signed-out simulator and access to the pilot endpoint.")
        let app = XCUIApplication()
        app.launch()
        let signIn = app.webViews.links["Sign in with Google"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["Reload workspace"].exists)
        signIn.tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let consent = system.alerts.buttons["Continue"]
        if consent.waitForExistence(timeout: 5) { consent.tap() }
        let safari = XCUIApplication(bundleIdentifier: "com.apple.SafariViewService")
        let google = NSPredicate(format: "label CONTAINS[c] 'accounts.google.com' OR label CONTAINS[c] 'Email or phone' OR label CONTAINS[c] 'Use your Google Account'")
        let page = safari.descendants(matching: .any).matching(google).firstMatch
        let sheet = app.descendants(matching: .any).matching(google).firstMatch
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in page.exists || sheet.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 35), .completed)
    }
}
