import AuthenticationServices
import XCTest
import WebKit
@testable import Computa

final class BrowserPasskeyTests: XCTestCase {
    private let nonce = String(repeating: "a", count: 43)
    private var authorization: String {
        "https://auth.openai.com/oauth/authorize?client_id=app_X8zY6vW2pQ9tR3dE7nK1jL5gH&audience=https%3A%2F%2Fapi.openai.com%2Fv1&connection=google-oauth2&response_type=code&redirect_uri=https%3A%2F%2Fchatgpt.com%2Fapi%2Fauth%2Fcallback%2Fopenai&state=" + nonce + "&code_challenge=" + String(repeating: "b", count: 43) + "&code_challenge_method=S256"
    }

    func testAccountGuideRecognizesOnlyTheAddAccountLanding() {
        let landing = "https://chatgpt.com/?account_switch=True&account_switch_login=add_account"
        XCTAssertTrue(ChatGPTBrowserSignIn.isAccountSwitchLanding(URL(string: landing)))
        XCTAssertTrue(ChatGPTBrowserSignIn.isAccountSwitchLanding(
            URL(string: "https://chatgpt.com/?account_switch_login=add_account&account_switch=True")))
        XCTAssertFalse(ChatGPTBrowserSignIn.isLogin(URL(string: landing)))
        XCTAssertFalse(ChatGPTBrowserSignIn.isAccountSwitchLanding(ChatGPTBrowserSignIn.addAccount))
        for invalid in ["https://chatgpt.com/", landing + "&next=elsewhere", landing + "#fragment",
                        landing + "&account_switch=True", landing.replacingOccurrences(of: "True", with: "False"),
                        landing.replacingOccurrences(of: "https:", with: "http:"),
                        landing.replacingOccurrences(of: "chatgpt.com", with: "user@chatgpt.com"),
                        landing.replacingOccurrences(of: "chatgpt.com", with: "chatgpt.com.example"),
                        landing.replacingOccurrences(of: "chatgpt.com", with: "chatgpt.com:8443"),
                        landing.replacingOccurrences(of: "/?", with: "/c/123?")] {
            XCTAssertFalse(ChatGPTBrowserSignIn.isAccountSwitchLanding(URL(string: invalid)))
        }
    }

    func testBrowserSignInAcceptsOnlyOneReturnToOriginalDocument() throws {
        let tab = UUID(), doc = UUID(), generation = UUID(), start = ContinuousClock.now
        let source = ChatGPTBrowserSignIn.addAccount
        let request = URLRequest(url: try XCTUnwrap(URL(string: authorization)))
        let response = ChatGPTBrowserSignIn.callback + "?state=" + nonce + "&code=sample"
        let callback = try XCTUnwrap(URL(string: response))
        func make() throws -> ChatGPTBrowserSignIn {
            try XCTUnwrap(ChatGPTBrowserSignIn(request: request, source: source, tabID: tab,
                                               documentID: doc, generation: generation, now: start))
        }
        var good = try make()
        XCTAssertTrue(good.accept(callback, tabID: tab, documentID: doc, generation: generation))
        XCTAssertFalse(good.accept(callback, tabID: tab, documentID: doc, generation: generation))
        XCTAssertNil(EmbeddedBrowserURLPolicy.workspaceAddress(callback))
        XCTAssertTrue(EmbeddedBrowserURLPolicy.isSignInAddress(callback))
        for (t, d, g, seconds) in [(UUID(),doc,generation,0), (tab,UUID(),generation,0),
                                   (tab,doc,UUID(),0), (tab,doc,generation,600)] {
            var invalid = try make()
            XCTAssertFalse(invalid.accept(callback, tabID: t, documentID: d, generation: g, now: start.advanced(by: .seconds(seconds))))
        }
        for address in [response + "&state=" + nonce, response + "&code=second", response + "&redirect_uri=https://example.com",
                        response + "&error=denied", response + "#fragment", response + "&%73tate=evil",
                        response.replacingOccurrences(of: nonce, with: "different"),
                        response.replacingOccurrences(of: "chatgpt.com", with: "chatgpt.com.evil.test"),
                        response.replacingOccurrences(of: "chatgpt.com", with: "user@chatgpt.com"),
                        response.replacingOccurrences(of: "https:", with: "http:"),
                        response.replacingOccurrences(of: "sample", with: ""), response + "%0A",
                        response.replacingOccurrences(of: "/openai?", with: "/other?")] {
            var invalid = try make()
            XCTAssertFalse(invalid.accept(try XCTUnwrap(URL(string: address)), tabID: tab, documentID: doc, generation: generation))
            XCTAssertFalse(invalid.accept(callback, tabID: tab, documentID: doc, generation: generation))
        }
    }

    func testBrowserSignInRejectsForeignProvidersAndMissingPKCE() throws {
        func accepts(_ raw: String, from source: URL = ChatGPTBrowserSignIn.addAccount, method: String = "GET") throws -> Bool {
            var req = URLRequest(url: try XCTUnwrap(URL(string: raw)))
            req.httpMethod = method
            return ChatGPTBrowserSignIn(request: req, source: source, tabID: UUID(), documentID: UUID(), generation: UUID()) != nil
        }
        for (old, new) in [("S256", "plain"), ("app_X", "app_Y"), ("code_challenge=", "other="),
                           ("auth.openai.com", "auth.openai.com.evil.test"), ("chatgpt.com", "other.example"),
                           ("google-oauth2", "other"), ("oauth/authorize", "oauth/authorize/../authorize")] {
            XCTAssertFalse(try accepts(authorization.replacingOccurrences(of: old, with: new)))
        }
        XCTAssertFalse(try accepts(authorization, method: "POST"))
        XCTAssertFalse(try accepts(authorization + "&state=bogus"))
        XCTAssertFalse(try accepts(authorization + "&response_mode=form_post"))
        for url in ["https://chatgpt.com.evil.test/auth/login", "http://chatgpt.com/auth/login",
                    "https://chatgpt.com:444/auth/login", "https://chatgpt.com/c/123", "https://user@chatgpt.com/auth/login"] {
            XCTAssertFalse(try accepts(authorization, from: XCTUnwrap(URL(string: url))))
        }
    }

    @MainActor
    func testRegularChatGPTAccountUsesExistingWebKitStoreAndKeepsOtherTabs() async throws {
        let prefs = isolatedTestPreferences()
        let session = try makePersistentBrowserTestSession(profileID: UUID(), defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        let firstID = try session.createTab()
        let first = try XCTUnwrap(session.webView(for: firstID))
        let store = first.configuration.websiteDataStore
        let firstAccount = try XCTUnwrap(HTTPCookie(properties: [.name: "first", .value: "fixtureA",
            .domain: "example.invalid", .path: "/", .secure: "TRUE"]))
        await store.httpCookieStore.setCookie(firstAccount)
        state.openChatGPTWorkspace()
        let separate = try XCTUnwrap(state.displayedBrowserTab)
        XCTAssertTrue(separate.isChatGPTWorkspace)
        XCTAssertFalse(session.armPhoneSignIn(separate))
        state.addChatGPTBrowserAccount()
        let regular = try XCTUnwrap(state.displayedBrowserTab)
        let web = try XCTUnwrap(session.webView(for: regular.id))
        web.stopLoading()
        XCTAssertFalse(regular.isChatGPTWorkspace)
        XCTAssertTrue(regular.addingChatGPTAccount)
        XCTAssertFalse(separate.addingChatGPTAccount)
        XCTAssertFalse(try XCTUnwrap(session.humanTab(id: firstID)).addingChatGPTAccount)
        session.dismissChatGPTAccountGuide(regular)
        XCTAssertFalse(regular.addingChatGPTAccount)
        XCTAssertNotEqual(regular.id, firstID)
        XCTAssertTrue(web.configuration.websiteDataStore === store)
        XCTAssertTrue(session.webView(for: firstID) === first)
        XCTAssertTrue(session.humanTab(id: separate.id) === separate)
        XCTAssertFalse(session.armPhoneSignIn(regular))
        let secondAccount = try XCTUnwrap(HTTPCookie(properties: [.name: "second", .value: "fixtureB",
            .domain: "example.invalid", .path: "/", .secure: "TRUE"]))
        await web.configuration.websiteDataStore.httpCookieStore.setCookie(secondAccount)
        session.closeTab(regular.id)
        let newID = try session.createTab()
        let next = try XCTUnwrap(session.webView(for: newID))
        let markers = await next.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertEqual(Set(markers.filter { $0.domain == "example.invalid" }.map(\.name)), ["first", "second"])
        let privateSession = EmbeddedBrowserSession(persistent: false, defaults: isolatedTestPreferences())
        defer { privateSession.shutdown() }
        let other = try XCTUnwrap(privateSession.webView(for: privateSession.createTab()))
        let otherCookies = await other.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertTrue(otherCookies.isEmpty)
        XCTAssertFalse(privateSession.armPhoneSignIn(try XCTUnwrap(privateSession.tabs.first)))
    }

    @MainActor
    func testChatGPTWorkspaceKeepsRegularTabsAndDoesNotExposeBrowserToolTargets() async throws {
        for layout in [WorkspaceLayout.chatListWithSidePane, .mixedTabsWithSidePane, .mixedTabs] {
            let prefs = isolatedTestPreferences()
            let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
            defer { session.shutdown() }
            let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: layout)
            let task = try state.createAgent(name: "Editor", select: true)
            let webID = try XCTUnwrap(state.newWorkspaceBrowserTab())
            let web = try XCTUnwrap(state.displayedBrowserTab)
            let original = try XCTUnwrap(session.webView(for: web.id))
            state.openChatGPTWorkspace()
            let chat = try XCTUnwrap(state.displayedBrowserTab)
            XCTAssertTrue(state.shouldPresentBrowserPane)
            XCTAssertTrue(chat.isChatGPTWorkspace)
            XCTAssertEqual(chat.title, "ChatGPT")
            XCTAssertNil(chat.url)
            XCTAssertNil(session.webView(for: chat.id))
            XCTAssertNil(session.browserToolTab(id: chat.id))
            XCTAssertEqual(session.selectedTabID, chat.id)
            XCTAssertEqual(state.reloadableBrowserTabID(inBrowserPane: true), chat.id)
            if layout.mixesBrowserTabs {
                let row = try XCTUnwrap(WebUISnapshot(state: state).workspaceBrowsers.first { $0.id == chat.workspaceID.uuidString })
                XCTAssertTrue(row.canReload)
                XCTAssertNil(row.host)
            }
            XCTAssertThrowsError(try session.navigate(tabID: chat.id, to: XCTUnwrap(URL(string: "https://example.com/"))))
            try session.wakeTabIfNeeded(chat.id)
            XCTAssertNil(session.webView(for: chat.id))
            let list = try await state.executeWorkspaceBrowserTool("browser_tab_list", argumentsData: Data("{}".utf8), callingTaskID: task.id)
            XCTAssertFalse(list.localizedCaseInsensitiveContains(chat.id.uuidString))
            XCTAssertFalse(list.localizedCaseInsensitiveContains(chat.workspaceID.uuidString))
            XCTAssertTrue(list.localizedCaseInsensitiveContains(web.id.uuidString))
            state.selectWorkspaceTab(.browser(webID))
            XCTAssertTrue(session.webView(for: web.id) === original)
            state.openChatGPTWorkspace()
            XCTAssertTrue(state.displayedBrowserTab === chat)
            XCTAssertEqual(state.windowBrowserTabs.count, 2)
            state.closeWorkspaceTab(.browser(chat.workspaceID))
            XCTAssertTrue(state.displayedBrowserTab === web)
            XCTAssertTrue(session.webView(for: web.id) === original)
            XCTAssertNil(state.workspaceTabs.lastClosedBrowserTab)
            do {
                _ = try await state.reopenWorkspaceBrowserTabForAgent(callingTaskID: task.id)
                XCTFail("An agent reopened a human-only tab")
            } catch AppState.WorkspaceBrowserError.noClosedBrowserTab {}
            state.reopenClosedTab()
            let reopened = try XCTUnwrap(state.displayedBrowserTab)
            XCTAssertTrue(reopened.isChatGPTWorkspace)
            XCTAssertEqual(reopened.workspaceID, chat.workspaceID)
            XCTAssertNotEqual(reopened.id, chat.id)
            XCTAssertNil(session.browserToolTab(id: reopened.id))
        }
    }

    @MainActor
    func testWorkspaceRestoresOnlyChatGPTKindWithoutURLOrPageContent() throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        let original = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        let first = AppState(tasks: [], preferences: prefs, browserSession: original)
        first.openChatGPTWorkspace()
        let tab = try XCTUnwrap(first.displayedBrowserTab)
        let saved = try XCTUnwrap(first.workspaceTabs.saved?.pages.first)
        XCTAssertEqual(saved, SavedWorkspace.Page(id: tab.workspaceID, url: nil, mobile: false, chatGPTWorkspace: true))
        original.shutdown()
        let session = EmbeddedBrowserSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let restored = AppState(tasks: [], preferences: prefs, browserSession: session)
        let page = try XCTUnwrap(restored.displayedBrowserTab)
        XCTAssertTrue(page.isChatGPTWorkspace)
        XCTAssertEqual(page.workspaceID, tab.workspaceID)
        XCTAssertNil(session.browserToolTab(id: page.id))
        XCTAssertNil(session.webView(for: page.id))
        let untrusted = SavedWorkspace.Page(id: UUID(), url: URL(string: "https://example.com/"), mobile: false, chatGPTWorkspace: true)
        XCTAssertThrowsError(try session.reopenWorkspacePage(untrusted, at: 0))
        XCTAssertEqual(session.tabs.count, 1)
    }

    @MainActor
    func testWorkspaceChatGPTRespectsWindowOwnershipAndShutdown() throws {
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        state.openChatGPTWorkspace()
        let first = try XCTUnwrap(state.displayedBrowserTab)
        let other = state.workspaceWindows.createTemporary()
        try state.workspaceWindows.withWindow(other) {
            state.openChatGPTWorkspace()
            let second = try XCTUnwrap(state.displayedBrowserTab)
            XCTAssertNotEqual(first.workspaceID, second.workspaceID)
            XCTAssertTrue(second.isChatGPTWorkspace)
            XCTAssertEqual(state.windowBrowserTabs.count, 1)
        }
        XCTAssertTrue(state.displayedBrowserTab === first)
        session.shutdown()
        XCTAssertTrue(session.tabs.isEmpty)
        XCTAssertThrowsError(try session.chatGPTWorkspaceTab(in: []))
    }

    @MainActor
    func testChecksGrantBeforeTouchingBrowserCredentialManager() {
        func forbidden<T>(_ value: T) -> T {
            XCTFail("Unexpected access to a protected API")
            return value
        }
        XCTAssertEqual(BrowserPasskeys.status(entitled: false, authorization: forbidden(.authorized),
                                               configured: forbidden(true)), .missingEntitlement)
        XCTAssertEqual(BrowserPasskeys.status(entitled: true, authorization: .denied, configured: forbidden(true)), .denied)
        XCTAssertEqual(BrowserPasskeys.status(entitled: true, authorization: .notDetermined,
                                               configured: forbidden(true)), .needsPermission)
        XCTAssertEqual(BrowserPasskeys.status(entitled: true, authorization: .authorized, configured: false), .unconfigured)
        XCTAssertEqual(BrowserPasskeys.status(entitled: true, authorization: .authorized, configured: true), .ready)
    }

    @MainActor
    func testNoPromptWithoutSignedCapability() async throws {
        try XCTSkipIf(BrowserPasskeys.hasEntitlement, "Requires the standard unprovisioned test host")
        let access = await BrowserPasskeys.requestAccess()
        XCTAssertEqual(access, .missingEntitlement)
    }

    func testChatGPTAndGoogleRestartWithoutOAuthState() throws {
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/v3/signin/challenge/pk?state=private&continue=https://evil.example#secret"))
        let chat = try XCTUnwrap(URL(string: "https://chatgpt.com/auth/login?code=secret"))
        let openAI = try XCTUnwrap(URL(string: "https://auth.openai.com/log-in?state=private"))
        let other = try XCTUnwrap(URL(string: "https://other.example/login"))
        let googleOnly = PasskeySignIn.destination(for: google, chatGPTSetup: false, history: [])
        XCTAssertEqual(googleOnly?.startURL.absoluteString, "https://accounts.google.com/")
        for (current, setup, history) in [(google, false, [google, openAI]), (google, true, []),
                                          (google, false, [chat]), (chat, false, []), (openAI, false, [])] {
            let result = PasskeySignIn.destination(for: current, chatGPTSetup: setup, history: history)
            XCTAssertEqual(result?.startURL.absoluteString, "https://chatgpt.com/auth/login")
        }
        XCTAssertEqual(PasskeySignIn.destination(for: google, chatGPTSetup: false, history: [other, chat]), .google)
    }

    func testOpenAIVerificationRoutesAfterGoogleDoNotReplayChallenges() throws {
        for path in ["log-in/passkey", "mfa/challenge", "passkey-verification", "u/verify-passkey"] {
            let url = try XCTUnwrap(URL(string: "https://auth.openai.com/\(path)?state=private#fragment"))
            let result = PasskeySignIn.destination(for: url, chatGPTSetup: false, history: [])
            XCTAssertEqual(result?.startURL.absoluteString, "https://chatgpt.com/auth/login")
        }
    }

    func testNoHelpForLookalikesInsecurePagesOrOrdinaryBrowsing() throws {
        for address in ["https://accounts.google.com.evil.example/signin/challenge/pk", "http://accounts.google.com/challenge/pk",
                        "https://accounts.google.com:8443/challenge/pk", "https://user@accounts.google.com/challenge/pk",
                        "https://accounts.google.com/?next=/signin/challenge/pk", "https://chatgpt.com/c/abc",
                        "https://auth.openai.com/oauth/callback?code=secret", "https://accounts.google.com/signout"] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertNil(PasskeySignIn.destination(for: url, chatGPTSetup: true, history: []), address)
        }
    }

    func testLaunchServicesOnlyAcceptsWebAddressesWithoutUserInfo() throws {
        for address in ["https://example.com/a?b=c", "http://localhost:8080/"] {
            XCTAssertTrue(EmbeddedBrowserURLPolicy.acceptsExternalWebURL(try XCTUnwrap(URL(string: address))))
        }
        for address in ["javascript:alert(1)", "file:///tmp/example", "about:blank", "https://name:password@example.com",
                        "https://host:99999/", "custom://app/"] {
            XCTAssertFalse(EmbeddedBrowserURLPolicy.acceptsExternalWebURL(try XCTUnwrap(URL(string: address))))
        }
    }
}
