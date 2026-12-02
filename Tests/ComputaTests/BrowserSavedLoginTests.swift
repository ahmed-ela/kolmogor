import AppKit
import Security
import WebKit
import XCTest
@testable import Computa

final class BrowserSavedLoginTests: XCTestCase {
    private let site = "https://saved-login.example.invalid"

    private func vault() -> BrowserSavedLogins {
        let store = BrowserSavedLogins(servicePrefix: "test.kolmogor.logins." + UUID().uuidString + ".")
        let origins = [site, site + ":8443"]
        addTeardownBlock {
            for origin in origins {
                let query = [kSecClass as String: kSecClassGenericPassword as String,
                             kSecAttrService as String: store.servicePrefix + origin]
                SecItemDelete(query as CFDictionary)
            }
        }
        return store
    }

    private func export(_ content: String) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(content.utf8).write(to: file, options: .withoutOverwriting)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    func testChromeExportPersistsExactValuesAndPreservesExistingLogins() throws {
        let store = vault()
        let csv = try export("\u{feff}" + """
        name,url,username,password,note
        One,https://SAVED-LOGIN.example.invalid:443/login,00017,"  00,a""b
        c  ",ignored
        Other,\(site):8443/login,,NULL,
        Duplicate,\(site)/elsewhere,00017,different,
        Unsafe,http://saved-login.example.invalid,case,skip,
        Userinfo,https://user@saved-login.example.invalid,case,skip,
        Incomplete,\(site)/,case,,
        """)
        let first = try store.importCSV(at: csv)
        XCTAssertEqual(first, .init(added: 2, existing: 1, skipped: 3))
        let reopened = BrowserSavedLogins(servicePrefix: store.servicePrefix)
        XCTAssertEqual(try reopened.accounts(for: site), ["00017"])
        XCTAssertEqual(try reopened.password(for: "00017", at: site), "  00,a\"b\nc  ")
        XCTAssertEqual(try reopened.password(for: "", at: site + ":8443"), "NULL")
        XCTAssertThrowsError(try reopened.password(for: "00017", at: site + ":8443"))
        XCTAssertEqual(try reopened.importCSV(at: csv), .init(added: 0, existing: 3, skipped: 3))
        XCTAssertEqual(try reopened.accounts(for: site + ".other.invalid"), [])
    }

    func testMalformedExportReturnsFixedError() throws {
        let store = vault()
        let invalid = try export("url,username,note\n\(site),fixture,synthetic-private-value")
        XCTAssertThrowsError(try store.importCSV(at: invalid)) {
            XCTAssertEqual($0.localizedDescription, BrowserSavedLogins.Failure.file.localizedDescription)
        }
        XCTAssertEqual(try store.accounts(for: site), [])
    }

    @MainActor
    func testSettingsImportAndFillIntoWebKitRequiresConsentAndCorrectDocument() async throws {
        let store = vault()
        let csv = try export("url,username,password\n\(site)/login,demo,fixture-only")
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        let tabID = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: tabID))
        state.isBrowserPresented = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ChromeProfileLibrary(database: root.appendingPathComponent("destination/places.sqlite"))
        func run(choose: @escaping (NSWindow, [ChromeProfileLibrary.Profile]) async -> ChromeProfileImport.Selection?) async {
            await ChromeProfileImport.run(in: window, state: state, root: root, library: library, vault: store,
                                         chooseProfile: choose, chooseCSV: { _ in csv })
        }
        await run { _, _ in XCTFail("Settings required"); return nil }
        state.presentedSheet = .settings
        await run { _, _ in nil }
        XCTAssertNil(state.chromeProfileImportStatus)
        await run { _, profiles in
            XCTAssertTrue(state.importingChromeProfile)
            return .init(profile: profiles[0], categories: .init(history: false, bookmarks: false, passwords: true, passwordSource: .csv))
        }
        XCTAssertEqual(state.chromeProfileImportStatus, "Imported 1 saved login.")
        XCTAssertFalse(state.importingChromeProfile)

        state.presentedSheet = nil
        let html = """
        <form id="login"><input id="u" autocomplete="username"><input id="p" type="password" autocomplete="current-password">
        <button id="go">Sign in</button></form>
        <script>window.edits=0;window.submits=0;document.oninput=()=>edits++;document.onsubmit=e=>{e.preventDefault();submits++}</script>
        """
        func loadPage() async throws {
            view.loadHTMLString(html, baseURL: URL(string: site + "/login")!)
            for _ in 0..<120 {
                if !view.isLoading, (try? await view.evaluateJavaScript("document.getElementById('p') !== null && isSecureContext")) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("The local HTTPS fixture failed to load")
        }
        try await loadPage()
        let page = try XCTUnwrap(BrowserLoginControls.selectedPage(in: state))
        XCTAssertEqual(page.tabID, tabID)
        XCTAssertEqual(page.origin, site)
        state.presentedSheet = .settings
        XCTAssertNil(BrowserLoginControls.selectedPage(in: state))
        state.presentedSheet = nil
        func fill(choose: Bool = true, stalePage: Bool = false, auth: @escaping () async throws -> Bool) async throws {
            try await BrowserLoginControls.fillSelectedPage(in: window, selectedPage: { stalePage ? page : BrowserLoginControls.selectedPage(in: state) }, vault: store, choose: { accounts, origin, _ in
                XCTAssertEqual(origin, self.site)
                XCTAssertEqual(accounts, ["demo"])
                return choose ? accounts.first : nil
            }, authenticate: { _ in try await auth() })
        }
        try await fill(choose: false) { XCTFail("Cancel must skip authentication"); return false }
        try await fill { false }
        let blank = try await view.evaluateJavaScript("p.value === '' && u.value === '' && edits === 0")
        XCTAssertEqual(blank as? Bool, true)
        do {
            try await fill(stalePage: true) { try await loadPage(); return true }
            XCTFail("Replacing the document on the same origin must cancel the fill")
        } catch BrowserSavedLogins.Failure.form {}
        do {
            try await fill {
                _ = try session.createTab()
                return true
            }
            XCTFail("Switching tabs must cancel the fill")
        } catch BrowserSavedLogins.Failure.changed {}
        session.selectTab(tabID)
        for mutate in ["go.formAction = 'https://other.example.invalid/'", "p.autocomplete = 'new-password'",
                       "login.insertAdjacentHTML('beforeend','<input type=password>')"] {
            try await loadPage()
            _ = try await view.evaluateJavaScript(mutate + ";true")
            do { try await fill { true }; XCTFail("Ineligible form was filled") } catch BrowserSavedLogins.Failure.form {}
            let untouched = try await view.evaluateJavaScript("p.value === '' && edits === 0 && submits === 0")
            XCTAssertEqual(untouched as? Bool, true)
        }
        try await loadPage()
        try await fill { true }
        let filled = try await view.evaluateJavaScript("u.value === 'demo' && p.value === 'fixture-only' && edits === 2 && submits === 0")
        XCTAssertEqual(filled as? Bool, true)

    }

    func testVaultSaveUpdateAndClassifyCredentials() throws {
        let store = vault()
        XCTAssertEqual(BrowserSavedLogins.displayHost(for: "https://www.github.com"), "github.com")
        XCTAssertEqual(BrowserSavedLogins.displayHost(for: "https://login.example.com:8443"), "login.example.com:8443")

        XCTAssertEqual(try store.classify(username: "alice@example.com", password: "pw1", for: site), .new)
        XCTAssertEqual(try store.saveLogin(username: "alice@example.com", password: "pw1", for: site), .saved)
        XCTAssertEqual(try store.accounts(for: site), ["alice@example.com"])
        XCTAssertEqual(try store.password(for: "alice@example.com", at: site), "pw1")

        XCTAssertEqual(try store.classify(username: "alice@example.com", password: "pw1", for: site), .unchanged)
        XCTAssertEqual(try store.saveLogin(username: "alice@example.com", password: "pw1", for: site), .unchanged)

        XCTAssertEqual(try store.classify(username: "alice@example.com", password: "pw2", for: site), .updated)
        XCTAssertEqual(try store.saveLogin(username: "alice@example.com", password: "pw2", for: site), .updated)
        XCTAssertEqual(try store.password(for: "alice@example.com", at: site), "pw2")

        XCTAssertThrowsError(try store.saveLogin(username: "alice", password: "pw", for: "http://insecure.example.invalid"))
    }

    @MainActor
    func testInlineAutofillDetectsLoginFormFocusFillsOneClickAndPromptsToSaveOrUpdateNewLogins() async throws {
        let store = vault()
        let prefs = isolatedTestPreferences()
        let profile = UUID()
        let session = EmbeddedBrowserSession(persistent: false, profileID: profile, defaults: prefs)
        session.savedLoginsVaultOverrideForTesting = store
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let tabID = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: tabID))
        state.isBrowserPresented = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let loginHTML = """
        <!doctype html><html><body>
        <form id="login">
          <input id="u" type="email" autocomplete="username">
          <input id="p" type="password" autocomplete="current-password">
          <button id="go" type="submit">Sign in</button>
          <button id="spa-go" type="button">SPA Sign in</button>
        </form>
        <script>
          window.edits = 0; window.submits = 0;
          document.addEventListener('input', () => window.edits++);
          document.getElementById('login').addEventListener('submit', e => { e.preventDefault(); window.submits++; });
        </script>
        </body></html>
        """

        func load(_ html: String, path: String = "/login") async throws {
            view.loadHTMLString(html, baseURL: URL(string: site + path)!)
            for _ in 0..<120 {
                if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState === 'complete' && isSecureContext")) as? Bool == true {
                    try await Task.sleep(for: .milliseconds(60))
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("HTTPS login fixture failed to load")
        }

        func waitUntil(_ predicate: @escaping @MainActor () -> Bool) async -> Bool {
            for _ in 0..<80 {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return predicate()
        }

        try await load(loginHTML)

        // Security check: website JS in .page world must NOT see our isolated .defaultClient handler.
        let pageHandlerVisible = try await view.evaluateJavaScript("Boolean(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kolmogorLogin)") as? Bool
        XCTAssertEqual(pageHandlerVisible, false)

        // 1. Submitting a new login on a site with no saved logins prompts to save.
        _ = try await view.evaluateJavaScript("""
            u.value = 'alice@example.com'; u.dispatchEvent(new Event('input', {bubbles:true}));
            p.value = 'secret-v1'; p.dispatchEvent(new Event('input', {bubbles:true}));
            login.dispatchEvent(new Event('submit', {bubbles:true, cancelable:true}));
            true
            """)
        let promptedNew = await waitUntil { session.pendingLoginSave != nil }
        XCTAssertTrue(promptedNew, "Expected save-login prompt after submitting a new login")
        XCTAssertEqual(session.pendingLoginSave?.origin, site)
        XCTAssertEqual(session.pendingLoginSave?.username, "alice@example.com")
        XCTAssertEqual(session.pendingLoginSave?.password, "secret-v1")
        XCTAssertEqual(session.pendingLoginSave?.isUpdate, false)

        // Passwords must never leak into the privileged WebUI snapshot.
        let snapshotData = try JSONEncoder().encode(WebUISnapshot(state: state))
        XCTAssertFalse(String(decoding: snapshotData, as: UTF8.self).contains("secret-v1"))

        // Clicking Save writes to Keychain, clears the prompt, and refreshes savedLoginAccounts.
        XCTAssertNil(session.savePendingLogin(username: "alice@example.com"))
        XCTAssertNil(session.pendingLoginSave)
        XCTAssertEqual(try store.password(for: "alice@example.com", at: site), "secret-v1")
        XCTAssertEqual(session.workspaceBrowserTabs.first(where: { $0.id == tabID })?.savedLoginAccounts, ["alice@example.com"])

        // 2. Resubmitting the exact same saved credentials does NOT re-prompt.
        try await load(loginHTML)
        _ = try await view.evaluateJavaScript("""
            u.value = 'alice@example.com'; u.dispatchEvent(new Event('input', {bubbles:true}));
            p.value = 'secret-v1'; p.dispatchEvent(new Event('input', {bubbles:true}));
            login.dispatchEvent(new Event('submit', {bubbles:true, cancelable:true}));
            true
            """)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(session.pendingLoginSave)

        // 3. Focusing a login field on a site with saved logins opens inline autofill; one-click fills without Touch ID.
        try await load(loginHTML)
        _ = try await view.evaluateJavaScript("u.focus(); true")
        let autofillShown = await waitUntil { session.autofillPromptTabID == tabID }
        XCTAssertTrue(autofillShown, "Focusing a username/password field on a site with saved logins should show autofill prompt")
        let fillError = await session.fillSavedLogin(account: "alice@example.com", in: tabID)
        XCTAssertNil(fillError)
        XCTAssertNil(session.autofillPromptTabID)
        let filled = try await view.evaluateJavaScript("u.value === 'alice@example.com' && p.value === 'secret-v1' && edits === 2 && submits === 0") as? Bool
        XCTAssertEqual(filled, true)

        // 4. Changing password and clicking an SPA sign-in button (no form submit) prompts to Update.
        _ = try await view.evaluateJavaScript("""
            p.value = 'secret-v2'; p.dispatchEvent(new Event('input', {bubbles:true}));
            document.getElementById('spa-go').click();
            true
            """)
        let promptedUpdate = await waitUntil { session.pendingLoginSave?.isUpdate == true }
        XCTAssertTrue(promptedUpdate, "SPA login with a new password should offer an Update prompt")
        XCTAssertEqual(session.pendingLoginSave?.password, "secret-v2")
        XCTAssertNil(session.savePendingLogin(username: "alice@example.com"))
        XCTAssertEqual(try store.password(for: "alice@example.com", at: site), "secret-v2")

        // 5. Two-step sign-in (Step 1 email -> Step 2 password) remembers Step 1 username across same-origin navigation.
        let step1HTML = """
        <!doctype html><html><body>
        <form id="step1"><input id="u" type="email" autocomplete="username"><button id="next" type="button">Next</button></form>
        </body></html>
        """
        let step2HTML = """
        <!doctype html><html><body>
        <form id="step2"><input id="p" type="password" autocomplete="current-password"><button id="go" type="submit">Sign in</button></form>
        <script>document.getElementById('step2').addEventListener('submit', e => e.preventDefault());</script>
        </body></html>
        """
        try await load(step1HTML, path: "/signin")
        _ = try await view.evaluateJavaScript("""
            u.value = 'bob@example.com'; u.dispatchEvent(new Event('input', {bubbles:true}));
            document.getElementById('next').click();
            true
            """)
        try await Task.sleep(for: .milliseconds(100))
        try await load(step2HTML, path: "/signin/password")
        _ = try await view.evaluateJavaScript("""
            p.value = 'bob-secret'; p.dispatchEvent(new Event('input', {bubbles:true}));
            document.getElementById('step2').dispatchEvent(new Event('submit', {bubbles:true, cancelable:true}));
            true
            """)
        let promptedTwoStep = await waitUntil { session.pendingLoginSave?.username == "bob@example.com" }
        XCTAssertTrue(promptedTwoStep, "Two-step sign-in should carry the username from step 1 into the Save prompt")
        XCTAssertEqual(session.pendingLoginSave?.password, "bob-secret")

        // 6. Clicking Never suppresses future Save prompts for this origin.
        session.neverSavePendingLoginOrigin()
        XCTAssertNil(session.pendingLoginSave)
        XCTAssertTrue(session.isNeverSaveOrigin(site))
        try await load(loginHTML)
        _ = try await view.evaluateJavaScript("""
            u.value = 'charlie@example.com'; u.dispatchEvent(new Event('input', {bubbles:true}));
            p.value = 'charlie-secret'; p.dispatchEvent(new Event('input', {bubbles:true}));
            login.dispatchEvent(new Event('submit', {bubbles:true, cancelable:true}));
            true
            """)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(session.pendingLoginSave, "Origins marked Never must not prompt again")

        // 7. Cross-origin form action is still blocked by one-click autofill.
        try await load(loginHTML)
        _ = try await view.evaluateJavaScript("login.action = 'https://evil.example.invalid/steal'; true")
        let blockedError = await session.fillSavedLogin(account: "alice@example.com", in: tabID)
        XCTAssertNotNil(blockedError)
        let stillBlank = try await view.evaluateJavaScript("u.value === '' && p.value === ''") as? Bool
        XCTAssertEqual(stillBlank, true)
    }
}
