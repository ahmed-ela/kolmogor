import AuthenticationServices
import XCTest
@testable import Computa

final class BrowserPasskeyTests: XCTestCase {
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
