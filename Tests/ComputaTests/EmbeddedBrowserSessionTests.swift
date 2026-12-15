import AppKit
import WebKit
import XCTest
@testable import Computa

@MainActor
final class EmbeddedBrowserSessionTests: XCTestCase {
    func testCommandClickOpensBackgroundTab() async throws {
        try await checkWebLinkClick(modifiers: [.command], target: "_self", opensTab: true)
    }

    func testCommandShiftClickSelectsNewTab() async throws {
        try await checkWebLinkClick(modifiers: [.command, .shift], target: "_self", opensTab: true)
    }

    func testModifiedBlankLinksOpenOneOrdinaryTabNotAPopup() async throws {
        try await checkWebLinkClick(modifiers: [.command], target: "_blank", opensTab: true)
        try await checkWebLinkClick(modifiers: [.command, .shift], target: "_blank", opensTab: true)
    }

    func testUnmodifiedAndScriptedLinkClicksKeepNormalNavigation() async throws {
        try await checkWebLinkClick(modifiers: [], target: "_self", opensTab: false)
        try await checkWebLinkClick(modifiers: [], target: "_self", opensTab: false, scripted: true)
    }

    // Exercise the real WKNavigationAction, not a mock or posted system event.
    // The source is in a detached workspace while another workspace is current.
    private func checkWebLinkClick(modifiers: NSEvent.ModifierFlags, target: String, opensTab: Bool,
                                   scripted: Bool = false) async throws {
        let server = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "<p id='arrived'>Destination</p>")
        let base = try await server.start()
        defer { server.stop() }
        let prefs = isolatedTestPreferences()
        let session = EmbeddedBrowserSession(persistent: false, defaults: prefs)
        let state = AppState(tasks: [], preferences: prefs, browserSession: session)
        defer { session.shutdown() }
        let main = state.workspaceWindows.primary
        _ = try session.createTab()
        let originalMainSelection = try XCTUnwrap(main.selectedPage)
        let detached = state.workspaceWindows.createTemporary()
        state.workspaceWindows.focus(detached)
        let sourceID = try session.createTab(requestsMobileSite: true)
        let source = try XCTUnwrap(session.tabs.first { $0.id == sourceID })
        let view = try XCTUnwrap(session.webView(for: sourceID))
        state.workspaceWindows.focus(main)
        let initial = Set(session.tabs.map(\.id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.loadHTMLString("<a id='link' style='position:fixed;inset:0;display:block' target='\(target)' href='/human/final'>Link</a>",
                            baseURL: base)
        func waitForDocument(_ view: WKWebView, _ element: String) async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            repeat {
                if (try? await view.evaluateJavaScript("!!document.getElementById('\(element)')")) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            XCTFail("WebKit did not load the \(element) fixture")
            throw URLError(.timedOut)
        }
        try await waitForDocument(view, "link")
        if scripted {
            _ = try await view.evaluateJavaScript("link.dispatchEvent(new MouseEvent('click',{bubbles:true,metaKey:true,button:0}))")
        } else {
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 50, y: 250),
                    modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        if opensTab {
            let deadline = ContinuousClock.now + .seconds(5)
            while session.tabs.count == initial.count && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let child = try XCTUnwrap(session.tabs.first { !initial.contains($0.id) })
            let childView = try XCTUnwrap(session.webView(for: child.id))
            try await waitForDocument(childView, "arrived")
            XCTAssertEqual(session.tabs.count, initial.count + 1)
            XCTAssertFalse(child.isPopup)
            try assertHumanBrowserScripts(childView)
            XCTAssertTrue(child.requestsMobileSite)
            XCTAssertTrue(view.configuration.websiteDataStore === childView.configuration.websiteDataStore)
            let noOpener = try await childView.evaluateJavaScript("window.opener === null") as? Bool
            XCTAssertEqual(noOpener, true)
            try await waitForDocument(view, "link")
            XCTAssertTrue(state.workspaceWindows.owner(of: .browser(child.workspaceID)) === detached)
            let foreground = modifiers.contains(.shift)
            XCTAssertEqual(detached.selectedPage, foreground ? child.workspaceID : source.workspaceID)
            XCTAssertEqual(session.selectedTabID, foreground ? child.id : sourceID)
        } else {
            try await waitForDocument(view, "arrived")
            XCTAssertEqual(Set(session.tabs.map(\.id)), initial)
        }
        XCTAssertEqual(main.selectedPage, originalMainSelection)
        XCTAssertTrue(state.workspaceWindows.focused === main)
        XCTAssertEqual(server.requests.filter { $0.path == "/human/final" }.count, 1)
    }

    func testBrowserPlainPasteShortcutMatchesOnlyCommandShiftV() throws {
        func matches(_ flags: NSEvent.ModifierFlags, _ chars: String = "V", _ type: NSEvent.EventType = .keyDown) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 9))
            return BrowserPlainTextPaste.matches(event)
        }
        XCTAssertTrue(try matches([.command, .shift]))
        XCTAssertTrue(try matches([.command, .shift, .capsLock], "v"))
        XCTAssertFalse(try matches(.command, "v"))
        XCTAssertFalse(try matches([.command, .option, .shift]))
        XCTAssertFalse(try matches([.command, .control, .shift]))
        XCTAssertFalse(try matches([.command, .shift], "Z"))
        XCTAssertFalse(try matches([.command, .shift], "V", .keyUp))
    }

    // Opt in on a test Mac with an empty clipboard. Exercise WebKit's real editing
    // commands in a private, never-ordered window, without posting system key events.
    func testBrowserCommandShiftVPastesPlainText() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KOLMOGOR_TEST_BROWSER_PASTE"] == "1")
        let session = EmbeddedBrowserSession(persistent: false, defaults: isolatedTestPreferences())
        defer { session.shutdown() }
        let view = try XCTUnwrap(session.webView(for: try session.createTab()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = try XCTUnwrap(window.contentView)
        view.frame = host.bounds
        host.addSubview(view)
        defer { window.close() }
        view.loadHTMLString("<div id='editor' contenteditable='true'></div>", baseURL: nil)
        func waitFor(_ condition: String) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                if (try? await view.evaluateJavaScript(condition) as? Bool) == true { return }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            let html = try await view.evaluateJavaScript("document.getElementById('editor')?.innerHTML ?? '<missing>'")
            XCTFail("WebKit fixture never reached: " + condition + "; editor contained: " + String(describing: html))
            throw URLError(.timedOut)
        }
        try await waitFor("!!document.getElementById('editor')")
        XCTAssertTrue(window.makeFirstResponder(view))
        _ = try await view.evaluateJavaScript("editor.focus(); true")

        let board = NSPasteboard.general
        try XCTSkipUnless(board.pasteboardItems?.isEmpty != false && (board.types ?? []).isEmpty,
                          "Do not overwrite an existing clipboard")
        let item = NSPasteboardItem()
        let sample = "Kolmogor paste fixture"
        XCTAssertTrue(item.setString(sample, forType: .string))
        XCTAssertTrue(item.setString("<a href='https://example.invalid/'>Kolmogor paste fixture</a>", forType: .html))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
        let fixtureVersion = board.changeCount
        defer { if board.changeCount == fixtureVersion { board.clearContents() } }

        // Positive control: the same clipboard in the same rich editor actually carries a link.
        XCTAssertTrue(view.tryToPerform(#selector(NSText.paste(_:)), with: nil))
        try await waitFor("editor.textContent === 'Kolmogor paste fixture' && !!editor.querySelector('a')")
        _ = try await view.evaluateJavaScript("editor.replaceChildren(); editor.focus(); true")
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "V", charactersIgnoringModifiers: "V", isARepeat: false, keyCode: 9))
        XCTAssertTrue(window.performKeyEquivalent(with: key), "Focused browser must handle Command-Shift-V")
        try await waitFor("editor.textContent === 'Kolmogor paste fixture' && !editor.querySelector('a')")
        // The address and tab-search controls share this field editor. Do not send
        // the paste to the page when one of these controls owns the selection.
        let field = BrowserPasteTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 30))
        host.addSubview(field)
        field.stringValue = "replace me"
        field.selectText(nil)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(window.performKeyEquivalent(with: key))
        XCTAssertEqual(editor.string, sample)
        let unchanged = try await view.evaluateJavaScript("document.querySelector('#editor').textContent")
        XCTAssertEqual(unchanged as? String, sample)
        XCTAssertEqual(board.changeCount, fixtureVersion, "Plain paste must not rewrite the clipboard")
    }

    func testPinnedProviderSetupRestoresAtHomeStaysPrivateAndSupportsUndo() throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        registerKimiFixtureProfileForCleanup(profile)
        let session = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let normal = try session.createTab()
        let control = try XCTUnwrap(session.humanTab(id: normal))
        try session.openProviderSignIn(.chatgpt)
        let setup = try XCTUnwrap(session.setupTab(for: .chatgpt))
        let pin = WorkspaceTabID.browser(setup.workspaceID)
        XCTAssertFalse(WorkspaceTabs(defaults: prefs).order.contains(pin))
        state.workspaceTabs.setPinned(pin, pinned: true)
        state.selectWorkspaceTab(.browser(control.workspaceID))
        var saved = try XCTUnwrap(WorkspaceTabs(defaults: prefs).saved)
        let index = try XCTUnwrap(saved.pages.firstIndex { $0.id == setup.workspaceID })
        XCTAssertEqual(saved.pages[index].signIn?.provider, "chatgpt")
        XCTAssertNil(saved.pages[index].url)
        // Even a stored callback must never be replayed by a restored sign-in tab.
        saved.pages[index] = .init(id: setup.workspaceID, url: URL(string: "https://example.invalid/callback?code=fixture"),
                                   mobile: false, signIn: saved.pages[index].signIn)
        WorkspaceTabs(defaults: prefs).save(saved)

        let next = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { next.shutdown() }
        let reopened = AppState(tasks: [], preferences: prefs, browserSession: next, workspaceLayout: .mixedTabs)
        let dormant = try XCTUnwrap(next.setupTab(for: .chatgpt))
        XCTAssertEqual(dormant.workspaceID, setup.workspaceID)
        XCTAssertEqual(dormant.url, EmbeddedWebModelTransport.Provider.chatgpt.startURL)
        XCTAssertNil(next.webView(for: dormant.id))
        XCTAssertNil(next.browserToolTab(id: dormant.id))
        try next.openProviderSignIn(.chatgpt)
        XCTAssertEqual(next.selectedTabID, dormant.id)
        XCTAssertNotNil(next.webView(for: dormant.id))
        XCTAssertNil(next.browserToolTab(id: dormant.id))
        XCTAssertFalse(dormant.isWebInspectorAvailable)
        reopened.closeWorkspaceTab(pin)
        XCTAssertNil(next.setupTab(for: .chatgpt))
        XCTAssertFalse(WorkspaceTabs(defaults: prefs).order.contains(pin))
        reopened.reopenClosedTab()
        let undone = try XCTUnwrap(next.setupTab(for: .chatgpt))
        XCTAssertEqual(undone.workspaceID, setup.workspaceID)
        XCTAssertEqual(Array(reopened.workspaceTabs.pinnedTabs), [pin])
        XCTAssertNil(next.browserToolTab(id: undone.id))
        reopened.workspaceTabs.setPinned(pin, pinned: false)
        XCTAssertFalse(WorkspaceTabs(defaults: prefs).order.contains(pin))
    }

    func testPinnedDedicatedKimiSetupWakesInItsOriginalProfile() throws {
        let prefs = isolatedTestPreferences(), profile = UUID()
        registerKimiFixtureProfileForCleanup(profile)
        let session = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: prefs, browserSession: session, workspaceLayout: .mixedTabs)
        let normal = try session.createTab()
        let control = try XCTUnwrap(session.humanTab(id: normal))
        try session.openKimiSetup(usingDedicatedProfile: true)
        let setup = try XCTUnwrap(session.setupTab(for: .kimi))
        let dedicated = try XCTUnwrap(session.kimiModelProfileID)
        registerKimiFixtureProfileForCleanup(dedicated)
        state.workspaceTabs.setPinned(.browser(setup.workspaceID), pinned: true)
        state.selectWorkspaceTab(.browser(control.workspaceID))
        let next = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { next.shutdown() }
        var saved = try XCTUnwrap(WorkspaceTabs(defaults: prefs).saved)
        for signIn in [SavedWorkspace.ProviderSignIn(provider: "kimi", kimiProfileID: UUID()),
                       SavedWorkspace.ProviderSignIn(provider: "unknown", kimiProfileID: nil)] {
            let id = UUID()
            saved.pages.append(.init(id: id, url: URL(string: "https://example.invalid/callback"), mobile: false, signIn: signIn))
            saved.order.append(.browser(id))
        }
        next.restoreWorkspacePages(saved)
        let dormant = try XCTUnwrap(next.setupTab(for: .kimi))
        XCTAssertNil(next.webView(for: dormant.id))
        XCTAssertNil(next.browserToolTab(id: dormant.id))
        try next.openProviderSignIn(.kimi)
        XCTAssertEqual(next.selectedTabID, dormant.id)
        XCTAssertEqual(dormant.workspaceID, setup.workspaceID)
        XCTAssertEqual(next.webView(for: dormant.id)?.configuration.websiteDataStore.identifier, dedicated)
        XCTAssertNil(next.browserToolTab(id: dormant.id))
        XCTAssertEqual(next.workspaceBrowserTabs.count, 2)
    }

    func testKimiModelProfileIsolatesRealWebKitStorageAndPreservesNormalDraftAcrossSwitches() async throws {
        let normalProfile = UUID()
        registerKimiFixtureProfileForCleanup(normalProfile)
        let preferences = isolatedTestPreferences()
        let session = try makePersistentBrowserTestSession(profileID: normalProfile, defaults: preferences)
        defer { session.shutdown() }
        XCTAssertNil(session.kimiModelProfileID, "The regular profile is the default")

        let normal = try session.createTab()
        let normalView = try XCTUnwrap(session.webView(for: normal))
        let normalStore = normalView.configuration.websiteDataStore
        XCTAssertEqual(normalStore.identifier, normalProfile)
        let defaultModel = try session.createUnloadedModelTabForTesting()
        XCTAssertTrue(try XCTUnwrap(session.webView(for: defaultModel)).configuration.websiteDataStore === normalStore)
        session.closeTab(defaultModel)
        try await loadKimiProfileFixture(normalView)
        let normalGeneration = session.documentGeneration(for: normal)
        let normalDraft = Data("  Normal draft\nCafe\u{0301}\t🙂  ".utf8)
        try await writeKimiProfileFixtureDraft(normalDraft, in: normalView)
        let normalBefore = try await kimiProfileFixtureDraft(in: normalView)
        XCTAssertEqual(normalBefore, KimiProfileFixtureDraft(editor: normalDraft, stored: normalDraft))

        let signIn = try session.openKimiModelSignInForTesting()
        let profile = try XCTUnwrap(session.kimiModelProfileID)
        registerKimiFixtureProfileForCleanup(profile)
        XCTAssertNotEqual(profile, normalProfile)
        XCTAssertEqual(session.selectedTabID, signIn)
        let signInView = try XCTUnwrap(session.webView(for: signIn))
        let isolatedStore = signInView.configuration.websiteDataStore
        XCTAssertTrue(isolatedStore.isPersistent)
        XCTAssertEqual(isolatedStore.identifier, profile)
        XCTAssertFalse(isolatedStore === normalStore)
        let initialPrivateModel = try session.createUnloadedKimiModelTabForTesting(profileID: profile)
        let initialPrivateView = try XCTUnwrap(session.webView(for: initialPrivateModel))
        XCTAssertTrue(initialPrivateView.configuration.websiteDataStore === isolatedStore)
        XCTAssertEqual(session.selectedTabID, signIn)
        try await loadKimiProfileFixture(signInView)
        try await loadKimiProfileFixture(initialPrivateView)
        let initialSignIn = try await kimiProfileFixtureDraft(in: signInView)
        let initialPrivate = try await kimiProfileFixtureDraft(in: initialPrivateView)
        XCTAssertNil(initialSignIn.stored)
        XCTAssertNil(initialPrivate.stored)
        session.closeTab(initialPrivateModel)

        let dedicatedDraft = Data("Dedicated profile fixture\nOnly here".utf8)
        try await writeKimiProfileFixtureDraft(dedicatedDraft, in: signInView)
        let committedSignInDraft = try await kimiProfileFixtureDraft(in: signInView)
        XCTAssertEqual(committedSignInDraft.stored, dedicatedDraft)
        let laterNormal = try session.createTab(select: false)
        let laterNormalView = try XCTUnwrap(session.webView(for: laterNormal))
        XCTAssertTrue(laterNormalView.configuration.websiteDataStore === normalStore)
        try await loadKimiProfileFixture(laterNormalView)
        let laterNormalDraft = try await kimiProfileFixtureDraft(in: laterNormalView)
        XCTAssertEqual(laterNormalDraft.stored, normalDraft)
        let privateModel = try session.createUnloadedKimiModelTabForTesting(profileID: profile)
        let privateView = try XCTUnwrap(session.webView(for: privateModel))
        XCTAssertTrue(privateView.configuration.websiteDataStore === isolatedStore)
        let storageDeadline = ContinuousClock.now + .seconds(10)
        try await loadKimiProfileFixture(privateView, until: storageDeadline)
        var privateAfterSignIn = try await kimiProfileFixtureDraft(in: privateView)
        while privateAfterSignIn.stored == nil, ContinuousClock.now < storageDeadline {
            // A fresh document can precede cross-WebView storage propagation.
            try await loadKimiProfileFixture(privateView, until: storageDeadline)
            privateAfterSignIn = try await kimiProfileFixtureDraft(in: privateView)
        }
        XCTAssertEqual(privateAfterSignIn.stored, dedicatedDraft, "A fresh private document reads the dedicated WebKit store")
        let restoredEnabled = try makePersistentBrowserTestSession(profileID: normalProfile, defaults: preferences)
        XCTAssertEqual(restoredEnabled.kimiModelProfileID, profile)
        XCTAssertTrue(restoredEnabled.tabs.isEmpty)
        restoredEnabled.shutdown()

        session.useSharedKimiModelProfile()
        XCTAssertNil(session.kimiModelProfileID)
        let restoredShared = try makePersistentBrowserTestSession(profileID: normalProfile, defaults: preferences)
        XCTAssertNil(restoredShared.kimiModelProfileID)
        XCTAssertTrue(restoredShared.tabs.isEmpty)
        restoredShared.shutdown()
        XCTAssertThrowsError(try session.createUnloadedKimiModelTabForTesting(profileID: profile))
        XCTAssertTrue(session.isKimiProfileTab(signIn))
        XCTAssertTrue(session.webView(for: privateModel) === privateView)
        let sharedModel = try session.createUnloadedModelTabForTesting()
        XCTAssertTrue(try XCTUnwrap(session.webView(for: sharedModel)).configuration.websiteDataStore === normalStore)
        session.closeTab(sharedModel)
        session.closeTab(privateModel)
        session.closeTab(signIn)

        let reopened = try session.openKimiModelSignInForTesting()
        XCTAssertNotEqual(reopened, signIn)
        XCTAssertEqual(session.kimiModelProfileID, profile)
        let reopenedView = try XCTUnwrap(session.webView(for: reopened))
        XCTAssertTrue(reopenedView.configuration.websiteDataStore === isolatedStore)
        try await loadKimiProfileFixture(reopenedView)
        let reopenedDraft = try await kimiProfileFixtureDraft(in: reopenedView)
        XCTAssertEqual(reopenedDraft.stored, dedicatedDraft)
        let normalAfter = try await kimiProfileFixtureDraft(in: normalView)
        XCTAssertEqual(normalAfter, normalBefore)
        XCTAssertTrue(session.webView(for: normal) === normalView)
        XCTAssertEqual(session.documentGeneration(for: normal), normalGeneration)
    }

    func testKimiProfileSignInIsHumanVisibleButBothDedicatedViewsRejectBrowserToolAuthority() async throws {
        let session = EmbeddedBrowserSession(persistent: false, defaults: isolatedTestPreferences())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = host
        defer { session.shutdown(); window.close() }
        let normal = try session.createTab()
        let signIn = try session.openKimiModelSignInForTesting()
        let profile = try XCTUnwrap(session.kimiModelProfileID)
        let privateModel = try session.createUnloadedKimiModelTabForTesting(profileID: profile)
        XCTAssertEqual(session.humanTabs.map(\.id), [normal, signIn])
        XCTAssertEqual(session.selectedTabID, signIn)
        XCTAssertFalse(session.isKimiProfileTab(normal))
        XCTAssertTrue(session.isKimiProfileTab(signIn))
        XCTAssertTrue(session.isKimiProfileTab(privateModel))
        let opener = try XCTUnwrap(session.webView(for: signIn))
        try session.presentTab(signIn, in: host)
        for id in [normal, signIn, privateModel] {
            try await loadKimiProfileFixture(XCTUnwrap(session.webView(for: id)))
        }
        _ = try await script(opener, """
            setTimeout(() => { window.fixtureChild = window.open('', 'kimi-profile-fixture'); }, 30);
            return true;
            """)
        try await waitForPopupCount(4, session: session)
        let popup = try XCTUnwrap(session.humanTabs.first(where: \.isPopup))
        let popupView = try XCTUnwrap(session.webView(for: popup.id))
        XCTAssertTrue(popupView.configuration.websiteDataStore === opener.configuration.websiteDataStore)
        XCTAssertTrue(session.isKimiProfileTab(popup.id))
        XCTAssertEqual(session.humanTabs.map(\.id), [normal, signIn, popup.id])

        let transport = EmbeddedBrowserTabTransport(session: session)
        let targets = try await transport.humanTargets()
        XCTAssertEqual(targets.map(\.targetID), [normal.uuidString])
        let normalTarget = try await transport.target(id: normal.uuidString)
        XCTAssertNotNil(normalTarget)
        for protected in [signIn, privateModel, popup.id] {
            let target = try await transport.target(id: protected.uuidString)
            XCTAssertNil(target)
            let view = try XCTUnwrap(session.webView(for: protected))
            let forged = BrowserTarget(targetID: protected.uuidString, instanceToken: protected.uuidString,
                                       title: "Kimi profile fixture", url: try XCTUnwrap(view.url ?? URL(string: "about:blank")))
            do {
                _ = try await transport.observe(target: forged)
                XCTFail("A known profile tab ID must not grant read authority")
            } catch {
                XCTAssertEqual(error as? BrowserTabBrokerError, .targetClosed)
            }
            let generation = try XCTUnwrap(session.documentGeneration(for: protected))
            XCTAssertThrowsError(try session.prepareToolMutation(tabID: protected, generation: generation)) {
                XCTAssertEqual($0 as? BrowserTabBrokerError, .staleDocument)
            }
        }
        session.useSharedKimiModelProfile()
        XCTAssertTrue(session.isKimiProfileTab(signIn))
        XCTAssertTrue(session.isKimiProfileTab(popup.id))
        let afterOptOut = try await transport.humanTargets()
        XCTAssertEqual(afterOptOut.map(\.targetID), [normal.uuidString])
    }

    private struct KimiProfileFixtureDraft: Equatable {
        let editor: Data
        let stored: Data?
    }

    private func loadKimiProfileFixture(_ view: WKWebView, until deadline: ContinuousClock.Instant = .now + .seconds(10)) async throws {
        let url = try XCTUnwrap(URL(string: "https://kimi-profile.example.test/"))
        let document = UUID().uuidString
        view.loadHTMLString("<!doctype html><textarea id='draft' data-document='\(document)'></textarea>", baseURL: url)
        while ContinuousClock.now < deadline {
            if !view.isLoading, view.url == url,
               (try? await script(view, "return document.getElementById('draft')?.dataset.document === '\(document)';")) == Data("true".utf8) {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The local Kimi profile fixture did not load")
        throw URLError(.timedOut)
    }

    private func writeKimiProfileFixtureDraft(_ draft: Data, in view: WKWebView) async throws {
        let value = String(decoding: draft, as: UTF8.self)
        let encoded = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
        let literal = String(decoding: encoded, as: UTF8.self)
        _ = try await script(view, """
            const draft = \(literal);
            document.getElementById('draft').value = draft;
            localStorage.setItem('kimi-fixture-draft', draft);
            return true;
            """)
    }

    private func kimiProfileFixtureDraft(in view: WKWebView) async throws -> KimiProfileFixtureDraft {
        let raw = try await script(view, """
            return {editor: document.getElementById('draft').value, stored: localStorage.getItem('kimi-fixture-draft')};
            """)
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let editor = try XCTUnwrap(snapshot["editor"] as? String)
        let stored = (snapshot["stored"] as? String).map { Data($0.utf8) }
        return KimiProfileFixtureDraft(editor: Data(editor.utf8), stored: stored)
    }

    private func registerKimiFixtureProfileForCleanup(_ id: UUID) {
        addTeardownBlock { @MainActor in
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: id)
            } catch {
                print("KIMI_PROFILE_FIXTURE_CLEANUP_PENDING \(id.uuidString)")
            }
        }
    }

    func testBorrowedHumanRenderingRestoresUsableViewportWithoutNavigationSelectionOrFocus() async throws {
        try await verifyBorrowedHumanRendering(presented: false)
    }

    func testPresentedHumanRenderingKeepsStableTaskViewportAcrossPresentationUpdatesAndRestoresOnRelease() async throws {
        try await verifyBorrowedHumanRendering(presented: true)
    }

    private func verifyBorrowedHumanRendering(presented: Bool) async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { session.shutdown(); window.close() }
        let root = NSView(frame: window.contentView!.bounds)
        window.contentView = root
        let backing = EmbeddedModelRenderContainer(session: session)
        backing.frame = NSRect(x: -1_024, y: 0, width: 1_024, height: 768)
        root.addSubview(backing)
        session.installModelRenderHost(backing)
        let initialPaneSize = NSSize(width: 360, height: presented ? 527 : 665)
        let visible = NSView(frame: NSRect(origin: .zero, size: initialPaneSize))
        root.addSubview(visible)
        let field = NSTextField(string: "Unsent human buffer")
        field.frame = NSRect(x: 400, y: 20, width: 400, height: 24)
        root.addSubview(field)
        let human = try session.createTab(), other = try session.createTab()
        if presented { session.selectTab(human) }
        let selectedBefore = session.selectedTabID
        let view = try XCTUnwrap(session.webView(for: human))
        try session.presentTab(human, in: visible)
        let ordinaryFocusBehavior = view.acceptsFirstResponder
        view.loadHTMLString("""
            <!doctype html><style>#compose{display:none}@media(min-width:480px){#compose{display:block}}</style>
            <main>Inbox</main><section id="compose" aria-label="New Message">
            <input id="recipient" aria-label="Recipients" value="fixture@example.test"><textarea id="body" aria-label="Body">Unsent draft</textarea>
            </section><script>window.fixtureIdentity='same-document';window.inputs=0;window.addEventListener('input',()=>window.inputs++);</script>
            """, baseURL: URL(string: "https://viewport.example.test/"))
        let ready = ContinuousClock.now + .seconds(10)
        while true {
            if !view.isLoading, (try? await script(view, "return !!document.getElementById('body');")) == Data("true".utf8) { break }
            guard ContinuousClock.now < ready else { return XCTFail("Viewport fixture did not load") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let generation = session.documentGeneration(for: human)
        let narrow = try await script(view, "return {width:innerWidth,visible:!!document.getElementById('compose').getClientRects().length};")
        let narrowState = try XCTUnwrap(JSONSerialization.jsonObject(with: narrow) as? [String: Any])
        XCTAssertEqual(narrowState["width"] as? Int, 360)
        XCTAssertEqual(narrowState["visible"] as? Bool, false, "Control reproduces a responsive compose panel absent at narrow width")
        if !presented { session.detachPresentedTab(human, from: visible) }
        XCTAssertTrue(presented ? view.superview === visible : view.superview == nil)
        XCTAssertEqual(view.frame.width, 360)
        let transport = EmbeddedBrowserTabTransport(session: session)
        let resolvedTarget = try await transport.target(id: human.uuidString)
        let target = try XCTUnwrap(resolvedTarget)
        let narrowCapture = try await transport.observe(target: target)
        XCTAssertFalse(narrowCapture.nodes.contains { $0.name == "Recipients" || $0.name == "Body" },
                       "The real browser driver cannot expose the responsive panel at the detached narrow viewport")
        field.selectText(nil)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: 3, length: 4))
        let keyWindow = NSApplication.shared.keyWindow
        let lifetime = BrowserTabLifetime()
        try await transport.acquireRendering(target: target, lifetime: lifetime)
        XCTAssertTrue(view.superview === backing)
        XCTAssertTrue(view.window === window)
        XCTAssertFalse(view.acceptsFirstResponder)
        XCTAssertEqual(view.frame.size, NSSize(width: 1_024, height: 768))
        if presented {
            visible.setFrameSize(NSSize(width: 240, height: 400))
            try session.presentTab(human, in: visible)
            session.installModelRenderHost(backing)
            XCTAssertTrue(view.superview === backing, "Presentation updates must not steal the active tool lease")
            XCTAssertEqual(view.frame.size, NSSize(width: 1_024, height: 768), "A narrow selected pane cannot shrink the leased task viewport")
            visible.setFrameSize(initialPaneSize)
            try session.presentTab(human, in: visible)
            XCTAssertTrue(view.superview === backing)
        }
        // The first native capture must observe the resized page. No timer,
        // layout polling or intervening website request hides an IPC race.
        let wideCapture = try await transport.observe(target: target)
        let wide = try await script(view, "document.getElementById('body').focus();return {visible:!!document.getElementById('compose').getClientRects().length,recipient:document.getElementById('recipient').value,body:document.getElementById('body').value,inputs:window.inputs,identity:window.fixtureIdentity};")
        let wideState = try XCTUnwrap(JSONSerialization.jsonObject(with: wide) as? [String: Any])
        XCTAssertEqual(wideState["visible"] as? Bool, true)
        XCTAssertEqual(wideState["recipient"] as? String, "fixture@example.test")
        XCTAssertEqual(wideState["body"] as? String, "Unsent draft")
        XCTAssertEqual(wideState["inputs"] as? Int, 0)
        XCTAssertEqual(wideState["identity"] as? String, "same-document")
        XCTAssertEqual(wideCapture.loaderID, narrowCapture.loaderID)
        XCTAssertEqual(wideCapture.url, narrowCapture.url)
        let recipient = try XCTUnwrap(wideCapture.nodes.first { $0.name == "Recipients" })
        let body = try XCTUnwrap(wideCapture.nodes.first { $0.name == "Body" })
        XCTAssertTrue(recipient.isEditable)
        XCTAssertTrue(body.isEditable)
        XCTAssertEqual(recipient.value, "fixture@example.test")
        XCTAssertEqual(body.value, "Unsent draft")
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, "Unsent human buffer")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 4))
        XCTAssertTrue(NSApplication.shared.keyWindow === keyWindow)
        XCTAssertEqual(session.selectedTabID, selectedBefore)
        XCTAssertEqual(session.documentGeneration(for: human), generation)
        XCTAssertEqual(session.humanTabs.map(\.id), [human, other])
        lifetime.revoke()
        await transport.releaseRendering(target: target, lifetime: lifetime)
        XCTAssertTrue(presented ? view.superview === visible : view.superview == nil)
        XCTAssertTrue(presented ? view.window === window : view.window == nil)
        XCTAssertEqual(view.frame.size, initialPaneSize)
        XCTAssertEqual(view.acceptsFirstResponder, ordinaryFocusBehavior)
        XCTAssertTrue(session.webView(for: human) === view)
        XCTAssertEqual(session.documentGeneration(for: human), generation)
        XCTAssertEqual(session.selectedTabID, selectedBefore)
        let restored = try await script(view, "return {width:innerWidth,identity:window.fixtureIdentity,inputs:window.inputs,body:document.getElementById('body').value};")
        let restoredState = try XCTUnwrap(JSONSerialization.jsonObject(with: restored) as? [String: Any])
        XCTAssertEqual(restoredState["width"] as? Int, 360)
        XCTAssertEqual(restoredState["identity"] as? String, "same-document")
        XCTAssertEqual(restoredState["inputs"] as? Int, 0)
        XCTAssertEqual(restoredState["body"] as? String, "Unsent draft")
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, "Unsent human buffer")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 4))
    }

    func testBorrowedRenderLeasesRespectPresentationReplacementAndExactRelease() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { session.shutdown(); window.close() }
        let root = NSView(frame: window.contentView!.bounds); window.contentView = root
        let first = EmbeddedModelRenderContainer(session: session), second = EmbeddedModelRenderContainer(session: session)
        root.addSubview(first); root.addSubview(second)
        session.installModelRenderHost(first); session.installModelRenderHost(second)
        let human = try session.createTab(), view = try XCTUnwrap(session.webView(for: human))
        let ordinaryFocusBehavior = view.acceptsFirstResponder
        let transport = EmbeddedBrowserTabTransport(session: session)
        let resolvedTarget = try await transport.target(id: human.uuidString)
        let target = try XCTUnwrap(resolvedTarget)
        let old = BrowserTabLifetime(), current = BrowserTabLifetime()
        try await transport.acquireRendering(target: target, lifetime: old)
        try await transport.acquireRendering(target: target, lifetime: current)
        old.revoke()
        await transport.releaseRendering(target: target, lifetime: old)
        await transport.releaseRendering(target: target, lifetime: old)
        XCTAssertTrue(view.superview === first, "An old or repeated release cannot remove the newer lease")
        first.detach()
        XCTAssertTrue(view.superview === second)
        let visible = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 665)); root.addSubview(visible)
        try session.presentTab(human, in: visible)
        XCTAssertTrue(view.superview === second)
        XCTAssertEqual(view.frame.size, NSSize(width: 1_024, height: 768))
        XCTAssertFalse(view.acceptsFirstResponder)
        session.installModelRenderHost(second)
        XCTAssertTrue(view.superview === second, "The active render lease now wins; human presentation resumes after final release")
        session.detachPresentedTab(human, from: visible)
        XCTAssertTrue(view.superview === second)
        current.revoke(); await transport.releaseRendering(target: target, lifetime: current)
        XCTAssertNil(view.superview)
        XCTAssertEqual(view.frame.size, visible.bounds.size, "Restore the latest human presentation, not the older background frame")
        XCTAssertEqual(view.acceptsFirstResponder, ordinaryFocusBehavior)
        do { try await transport.acquireRendering(target: target, lifetime: old); XCTFail("Revoked lease mounted") }
        catch { XCTAssertEqual(error as? BrowserTabBrokerError, .handleMissing) }
        XCTAssertNil(view.superview)
        let late = BrowserTabLifetime()
        try await transport.acquireRendering(target: target, lifetime: late)
        session.closeTab(human)
        await transport.releaseRendering(target: target, lifetime: late)
        XCTAssertNil(view.superview)
        XCTAssertNil(session.webView(for: human))
        let model = try session.createUnloadedModelTabForTesting()
        XCTAssertThrowsError(try session.acquireToolRendering(tabID: model)) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .modelTabPrivate)
        }
        let survivor = try session.createTab(), survivorView = try XCTUnwrap(session.webView(for: survivor))
        _ = try session.acquireToolRendering(tabID: survivor)
        session.shutdown()
        XCTAssertNil(survivorView.superview)
        XCTAssertNil(session.webView(for: survivor))
    }

    func testBorrowedRenderingRejectsMissingOrDetachedPresentationHost() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let human = try session.createTab(), view = try XCTUnwrap(session.webView(for: human))
        func assertUnavailable() {
            XCTAssertThrowsError(try session.acquireToolRendering(tabID: human)) {
                guard case .browserUnavailable(let reason) = $0 as? BrowserTabBrokerError else {
                    return XCTFail("Expected explicit render-host admission failure, got \($0)")
                }
                XCTAssertTrue(reason.contains("render host is unavailable"))
            }
        }
        assertUnavailable()
        XCTAssertNil(view.superview)
        let detached = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 665))
        try session.presentTab(human, in: detached)
        assertUnavailable()
        XCTAssertTrue(view.superview === detached)
        XCTAssertEqual(view.frame.size, detached.bounds.size)
        XCTAssertEqual(session.selectedTabID, human)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(detached)
        assertUnavailable()
        XCTAssertTrue(view.superview === detached, "An attached human pane cannot replace the required background task surface")
        XCTAssertEqual(view.frame.size, detached.bounds.size)
    }

    func testPresentedRenderLeasesRestoreLatestHumanHostOnlyAfterFinalExactRelease() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { session.shutdown(); window.close() }
        let root = try XCTUnwrap(window.contentView)
        let backing = EmbeddedModelRenderContainer(session: session)
        root.addSubview(backing); session.installModelRenderHost(backing)
        let first = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 527))
        let latest = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 620))
        root.addSubview(first); root.addSubview(latest)
        let id = try session.createTab(), view = try XCTUnwrap(session.webView(for: id))
        let generation = session.documentGeneration(for: id)
        try session.presentTab(id, in: first)
        let old = try session.acquireToolRendering(tabID: id)
        let current = try session.acquireToolRendering(tabID: id)
        try session.presentTab(id, in: latest)
        session.detachPresentedTab(id, from: first)
        session.releaseToolRendering(tabID: id, lease: old)
        session.releaseToolRendering(tabID: id, lease: old)
        session.releaseToolRendering(tabID: id, lease: UUID())
        XCTAssertTrue(view.superview === backing)
        XCTAssertEqual(view.frame.size, NSSize(width: 1_024, height: 768))
        latest.setFrameSize(NSSize(width: 420, height: 580))
        session.releaseToolRendering(tabID: id, lease: current)
        XCTAssertTrue(view.superview === latest)
        XCTAssertEqual(view.frame.size, latest.bounds.size, "Final release uses current human layout, not a stale saved rectangle")
        XCTAssertTrue(session.webView(for: id) === view)
        XCTAssertEqual(session.documentGeneration(for: id), generation)
        XCTAssertEqual(session.selectedTabID, id)
        XCTAssertEqual(session.humanTabs.map(\.id), [id])
    }

    func testPresentedRenderHostLossRejectsCachedLeaseReadsAndInputWithoutDispatch() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { session.shutdown(); window.close() }
        let root = try XCTUnwrap(window.contentView), backing = EmbeddedModelRenderContainer(session: session)
        root.addSubview(backing); session.installModelRenderHost(backing)
        let visible = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 527)); root.addSubview(visible)
        let id = try session.createTab(), view = try XCTUnwrap(session.webView(for: id))
        try session.presentTab(id, in: visible)
        view.loadHTMLString("""
            <!doctype html><button onclick="window.clicks++">Fixture action</button><input id="field" aria-label="Fixture field">
            <script>window.clicks=0;window.inputs=0;document.addEventListener('input',()=>window.inputs++);</script>
            """, baseURL: URL(string: "http://localhost:8123/host-loss"))
        try await session.waitForHumanTabReady(id: id, until: .now + .seconds(10))
        let transport = EmbeddedBrowserTabTransport(session: session), lifetime = BrowserTabLifetime()
        let available = try await transport.target(id: id.uuidString), target = try XCTUnwrap(available)
        try await transport.acquireRendering(target: target, lifetime: lifetime)
        let observed = try await transport.observe(target: target)
        let action = try XCTUnwrap(observed.nodes.first { $0.name == "Fixture action" })
        let field = try XCTUnwrap(observed.nodes.first { $0.name == "Fixture field" })
        let generation = session.documentGeneration(for: id), url = view.url
        backing.detach()
        XCTAssertNil(view.superview, "A lost task surface cannot fall back to the narrow human pane")
        func assertUnavailable(_ error: Error) {
            guard case .browserUnavailable(let reason) = error as? BrowserTabBrokerError else {
                return XCTFail("Expected missing render-host admission failure, got \(error)")
            }
            XCTAssertTrue(reason.contains("render host is unavailable"))
        }
        do { try await transport.acquireRendering(target: target, lifetime: lifetime); XCTFail("Cached lease cannot bypass current host admission") }
        catch { assertUnavailable(error) }
        do { _ = try await transport.observe(target: target); XCTFail("Detached task capture cannot publish") }
        catch { assertUnavailable(error) }
        do { try await transport.press(target: target, backendNodeID: XCTUnwrap(action.backendNodeID), document: observed, permit: BrowserMutationPermit()); XCTFail("Detached task cannot press") }
        catch { assertUnavailable(error) }
        do { try await transport.setText(target: target, backendNodeID: XCTUnwrap(field.backendNodeID), text: "MUST_NOT_APPEAR", document: observed, permit: BrowserMutationPermit()); XCTFail("Detached task cannot fill") }
        catch { assertUnavailable(error) }
        do { try await transport.navigate(target: target, url: XCTUnwrap(URL(string: "http://localhost:8123/MUST_NOT_NAVIGATE")), permit: BrowserMutationPermit()); XCTFail("Detached task cannot navigate") }
        catch { assertUnavailable(error) }
        let effects = try await script(view, "return {clicks:window.clicks,inputs:window.inputs,value:document.getElementById('field').value};")
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: effects) as? [String: Any])
        XCTAssertEqual(state["clicks"] as? Int, 0); XCTAssertEqual(state["inputs"] as? Int, 0)
        XCTAssertEqual(state["value"] as? String, "")
        XCTAssertEqual(view.url, url); XCTAssertEqual(session.documentGeneration(for: id), generation)
        session.installModelRenderHost(backing)
        try await transport.acquireRendering(target: target, lifetime: lifetime)
        XCTAssertTrue(view.superview === backing)
        _ = try await transport.observe(target: target)
        lifetime.revoke(); await transport.releaseRendering(target: target, lifetime: lifetime)
        XCTAssertTrue(view.superview === visible)
        XCTAssertEqual(view.frame.size, visible.bounds.size)
        XCTAssertEqual(session.selectedTabID, id)
    }

    func testCommittedDocumentIdentityIgnoresCancelledProvisionalNavigationAndRejectsStaleOrModelReads() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(), view = try XCTUnwrap(session.webView(for: id))
        let delegate = try XCTUnwrap(view.navigationDelegate)
        // Use real WebKit navigation tokens with synchronous native delegate
        // callbacks. Detaching avoids asynchronous page-load races in this test.
        view.navigationDelegate = nil
        let initialGeneration = try XCTUnwrap(session.documentGeneration(for: id))
        XCTAssertNil(session.committedHumanDocumentID(for: id, generation: initialGeneration))
        let first = try XCTUnwrap(view.loadHTMLString("<main>First document</main>", baseURL: nil))
        delegate.webView?(view, didStartProvisionalNavigation: first)
        let firstGeneration = try XCTUnwrap(session.documentGeneration(for: id))
        XCTAssertNil(session.committedHumanDocumentID(for: id, generation: firstGeneration))
        delegate.webView?(view, didCommit: first)
        let firstID = try XCTUnwrap(session.committedHumanDocumentID(for: id, generation: firstGeneration))
        delegate.webView?(view, didFinish: first)
        let provisional = try XCTUnwrap(view.loadHTMLString("<main>Never committed</main>", baseURL: nil))
        delegate.webView?(view, didStartProvisionalNavigation: provisional)
        let provisionalGeneration = try XCTUnwrap(session.documentGeneration(for: id))
        XCTAssertNotEqual(firstGeneration, provisionalGeneration)
        XCTAssertNil(session.committedHumanDocumentID(for: id, generation: firstGeneration))
        XCTAssertEqual(session.committedHumanDocumentID(for: id, generation: provisionalGeneration), firstID)
        delegate.webView?(view, didFailProvisionalNavigation: provisional,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        XCTAssertEqual(session.committedHumanDocumentID(for: id, generation: provisionalGeneration), firstID,
                       "Cancelled provisional navigation must not refund failures on the old document")
        let replacement = try XCTUnwrap(view.loadHTMLString("<main>Replacement</main>", baseURL: nil))
        delegate.webView?(view, didStartProvisionalNavigation: replacement)
        let replacementGeneration = try XCTUnwrap(session.documentGeneration(for: id))
        XCTAssertEqual(session.committedHumanDocumentID(for: id, generation: replacementGeneration), firstID)
        delegate.webView?(view, didCommit: replacement)
        let replacementID = try XCTUnwrap(session.committedHumanDocumentID(for: id, generation: replacementGeneration))
        XCTAssertNotEqual(replacementID, firstID)
        delegate.webView?(view, didCommit: replacement)
        XCTAssertEqual(session.committedHumanDocumentID(for: id, generation: replacementGeneration), replacementID)
        XCTAssertNil(session.committedHumanDocumentID(for: id, generation: provisionalGeneration))
        let modelID = try session.createUnloadedModelTabForTesting()
        let modelView = try XCTUnwrap(session.webView(for: modelID)), modelDelegate = try XCTUnwrap(modelView.navigationDelegate)
        modelView.navigationDelegate = nil
        let modelNavigation = try XCTUnwrap(modelView.loadHTMLString("<main>Inference</main>", baseURL: nil))
        modelDelegate.webView?(modelView, didStartProvisionalNavigation: modelNavigation)
        modelDelegate.webView?(modelView, didCommit: modelNavigation)
        XCTAssertNil(session.committedHumanDocumentID(for: modelID, generation: try XCTUnwrap(session.documentGeneration(for: modelID))))
        session.closeTab(id)
        XCTAssertNil(session.committedHumanDocumentID(for: id, generation: replacementGeneration))
    }

    func testWebInspectorOptInIsPerTabAndPreservesTheBrowserDocument() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let firstID = try session.createTab()
        let secondID = try session.createTab(select: false)
        let first = try XCTUnwrap(session.webView(for: firstID))
        let second = try XCTUnwrap(session.webView(for: secondID))
        let generation = session.documentGeneration(for: firstID)
        XCTAssertFalse(first.isInspectable)
        XCTAssertFalse(second.isInspectable)
        XCTAssertTrue(session.canInspect(tabID: firstID))
        try session.setWebInspectorEnabled(true, for: firstID)
        XCTAssertTrue(first.isInspectable)
        XCTAssertTrue(try XCTUnwrap(session.humanTab(id: firstID)).isWebInspectorEnabled)
        XCTAssertFalse(second.isInspectable)
        XCTAssertEqual(session.selectedTabID, firstID)
        XCTAssertEqual(session.documentGeneration(for: firstID), generation)
        XCTAssertNil(first.url)
        try assertHumanBrowserScripts(first)
        try session.setWebInspectorEnabled(false, for: firstID)
        XCTAssertFalse(first.isInspectable)
        XCTAssertFalse(try XCTUnwrap(session.humanTab(id: firstID)).isWebInspectorEnabled)
        session.closeTab(firstID)
        XCTAssertFalse(session.canInspect(tabID: firstID))
        XCTAssertThrowsError(try session.setWebInspectorEnabled(true, for: firstID)) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .tabClosed)
        }
    }

    func testWebInspectorCannotBeEnabledForInferenceOrToolOwnedViews() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let modelID = try session.createUnloadedModelTabForTesting()
        let toolID = try session.createToolTab(url: XCTUnwrap(URL(string: "about:blank")))
        for id in [modelID, toolID] {
            let view = try XCTUnwrap(session.webView(for: id))
            XCTAssertFalse(session.canInspect(tabID: id))
            XCTAssertThrowsError(try session.setWebInspectorEnabled(true, for: id))
            XCTAssertFalse(view.isInspectable)
            try session.setWebInspectorEnabled(false, for: id)
            XCTAssertFalse(view.isInspectable)
        }
    }

    func testWebInspectorIsRevokedBeforeToolMutationAndDoesNotResumeAfterReplacement() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: id))
        try await loadPopupFixture(view)
        let generation = try XCTUnwrap(session.documentGeneration(for: id))
        try session.setWebInspectorEnabled(true, for: id)
        XCTAssertTrue(view.isInspectable)
        _ = try session.prepareToolMutation(tabID: id, generation: generation)
        XCTAssertFalse(view.isInspectable)
        XCTAssertFalse(try XCTUnwrap(session.humanTab(id: id)).isWebInspectorEnabled)
        XCTAssertFalse(session.canInspect(tabID: id))
        XCTAssertThrowsError(try session.setWebInspectorEnabled(true, for: id))
        XCTAssertEqual(session.documentGeneration(for: id), generation)
        let ready = try await script(view, "return !!document.getElementById('ready');")
        XCTAssertEqual(ready, Data("true".utf8))
        try await loadPopupFixture(view)
        XCTAssertTrue(session.canInspect(tabID: id), "A committed replacement releases the tool's old document")
        XCTAssertFalse(view.isInspectable, "Inspection requires another explicit opt-in")
        try session.setWebInspectorEnabled(true, for: id)
        session.closeTab(id)
        XCTAssertFalse(view.isInspectable, "Retaining the detached WebView cannot retain inspection access")
    }

    func testProviderSetupAndOAuthPopupShareProfileAndStayOutsideBrowserTools() async throws {
        let session = EmbeddedBrowserSession(persistent: false, defaults: isolatedTestPreferences())
        defer { session.shutdown() }
        let regular = try session.createTab()
        try session.openProviderSignIn(.chatgpt)
        let signIn = try XCTUnwrap(session.setupTab(for: .chatgpt))
        let opener = try XCTUnwrap(session.webView(for: signIn.id))
        XCTAssertTrue(opener.configuration.websiteDataStore === session.webView(for: regular)?.configuration.websiteDataStore)
        try await loadPopupFixture(opener)
        _ = try await script(opener, "document.getElementById('blank-link').click(); return true;")
        try await waitForPopupCount(3, session: session)
        let popup = try XCTUnwrap(session.humanTabs.first(where: \.isPopup))
        XCTAssertEqual(popup.setupProvider, .chatgpt)
        XCTAssertTrue(session.webView(for: popup.id)?.configuration.websiteDataStore === opener.configuration.websiteDataStore)
        XCTAssertNil(session.browserToolTab(id: signIn.id))
        XCTAssertNil(session.browserToolTab(id: popup.id))
        let targets = try await EmbeddedBrowserTabTransport(session: session).humanTargets()
        XCTAssertEqual(targets.map(\.targetID), [regular.uuidString])
    }

    func testWebInspectorDoesNotPropagateToPopupsAndShutdownRevokesHeldViews() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let openerID = try session.createTab()
        let opener = try XCTUnwrap(session.webView(for: openerID))
        defer { session.shutdown() }
        try await loadPopupFixture(opener)
        try session.setWebInspectorEnabled(true, for: openerID)
        _ = try await script(opener, "document.getElementById('blank-link').click(); return true;")
        try await waitForPopupCount(2, session: session)
        let childID = try XCTUnwrap(session.tabs.first(where: { $0.id != openerID })).id
        let child = try XCTUnwrap(session.webView(for: childID))
        XCTAssertTrue(opener.isInspectable)
        XCTAssertFalse(child.isInspectable)
        try session.setWebInspectorEnabled(true, for: childID)
        session.shutdown()
        XCTAssertFalse(opener.isInspectable)
        XCTAssertFalse(child.isInspectable)
        XCTAssertFalse(session.canInspect(tabID: childID))
        XCTAssertThrowsError(try session.setWebInspectorEnabled(true, for: childID)) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .sessionClosed)
        }
    }

    func testStartsEmptyAndCreatesBlankTabWithoutLoadingAHomepage() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        XCTAssertTrue(session.tabs.isEmpty)
        XCTAssertNil(session.selectedTabID)
        let id = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: id))
        XCTAssertEqual(session.tabs.count, 1)
        XCTAssertEqual(session.selectedTabID, id)
        XCTAssertEqual(session.tabs[0].title, "New tab")
        XCTAssertNil(session.tabs[0].url)
        XCTAssertNil(view.url)
        XCTAssertFalse(view.isLoading)
        XCTAssertFalse(session.tabs[0].isLoading)
        XCTAssertFalse(session.tabs[0].canGoBack)
        XCTAssertFalse(session.tabs[0].canGoForward)
    }

    func testPageTabNavigationIsEnabledForHumanViewsOnly() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        for mobile in [false, true] {
            let id = try session.createTab(requestsMobileSite: mobile)
            XCTAssertTrue(try XCTUnwrap(session.webView(for: id)).configuration.preferences.tabFocusesLinks)
        }
        let model = try session.createUnloadedModelTabForTesting()
        let tool = try session.createToolTab(url: XCTUnwrap(URL(string: "about:blank")))
        let defaultPreference = WKWebViewConfiguration().preferences.tabFocusesLinks
        for id in [model, tool] {
            XCTAssertEqual(try XCTUnwrap(session.webView(for: id)).configuration.preferences.tabFocusesLinks, defaultPreference)
        }
    }

    func testViewsHaveSeparateConfigurationWithoutPrivilegedScriptsOrDefaultProfile() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let otherSession = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown(); otherSession.shutdown() }
        let first = try XCTUnwrap(session.webView(for: session.createTab()))
        let second = try XCTUnwrap(session.webView(for: session.createTab()))
        let other = try XCTUnwrap(otherSession.webView(for: otherSession.createTab()))
        XCTAssertFalse(first.configuration.websiteDataStore.isPersistent)
        XCTAssertTrue(first.configuration.websiteDataStore === second.configuration.websiteDataStore)
        XCTAssertFalse(first.configuration.websiteDataStore === other.configuration.websiteDataStore)
        XCTAssertFalse(first.configuration.userContentController === second.configuration.userContentController)
        try assertHumanBrowserScripts(first)
        XCTAssertNil(first.configuration.urlSchemeHandler(forURLScheme: "localcodex-app"))
        XCTAssertTrue(first.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertNotNil(first.navigationDelegate)
        XCTAssertNotNil(first.uiDelegate)
    }

    func testOnlyInferenceViewsDisableInactiveSchedulingBeforeConstruction() throws {
        let platformDefault = WKWebViewConfiguration().preferences.inactiveSchedulingPolicy
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let humanID = try session.createTab()
        let human = try XCTUnwrap(session.webView(for: humanID))
        var constructionPolicy: WKPreferences.InactiveSchedulingPolicy?
        var constructionHasNoScripts = false
        let modelID = try session.createUnloadedModelTabForTesting { configuration in
            constructionPolicy = configuration.preferences.inactiveSchedulingPolicy
            constructionHasNoScripts = configuration.userContentController.userScripts.isEmpty
            return WKWebView(frame: .zero, configuration: configuration)
        }
        let model = try XCTUnwrap(session.webView(for: modelID))
        let toolID = try session.createToolTab(url: XCTUnwrap(URL(string: "about:blank")))
        let tool = try XCTUnwrap(session.webView(for: toolID))
        let laterHuman = try XCTUnwrap(session.webView(for: session.createTab(select: false)))

        XCTAssertEqual(constructionPolicy, WKPreferences.InactiveSchedulingPolicy.none)
        XCTAssertEqual(model.configuration.preferences.inactiveSchedulingPolicy, .none)
        for view in [human, tool, laterHuman] {
            XCTAssertEqual(view.configuration.preferences.inactiveSchedulingPolicy, platformDefault,
                           "Model scheduling must not change the platform policy for human or tool tabs")
            XCTAssertFalse(view.configuration.preferences === model.configuration.preferences)
        }
        XCTAssertEqual(session.selectedTabID, humanID)
        XCTAssertFalse(model.isInspectable)
        XCTAssertFalse(model.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertFalse(tool.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertTrue(human.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertTrue(constructionHasNoScripts)
        // The production completion observer is installed only after the
        // inference view exists. It must never enter human or tool views.
        let scripts = model.configuration.userContentController.userScripts
        XCTAssertEqual(scripts.count, 1)
        XCTAssertTrue(try XCTUnwrap(scripts.first).source.contains(EmbeddedBrowserSession.responseCompletionName))
        XCTAssertTrue(try XCTUnwrap(scripts.first).isForMainFrameOnly)
        try assertHumanBrowserScripts(human)
        try assertHumanBrowserScripts(laterHuman)
        XCTAssertTrue(tool.configuration.userContentController.userScripts.isEmpty)
    }

    func testRendererStartupDiagnosticRejectsInvalidArmsAndUnavailableSource() throws {
        let now: TimeInterval = 1_800_000_000
        let template = "void __COMPUTA_RENDERER_STARTUP_DIAGNOSTIC_CONFIG__;"
        let invalid: [Any?] = [nil, true, false, now - 1, now, now + 601,
                               Double.infinity, Double.nan, String(now + 60)]
        var sourceReads = 0
        for arm in invalid {
            XCTAssertNil(EmbeddedBrowserSession.rendererStartupDiagnosticScript(armedUntil: arm, now: now) {
                sourceReads += 1; return template
            })
        }
        XCTAssertEqual(sourceReads, 0, "Default and invalid arms must not even load diagnostic source")
        for source in [nil, "no configuration placeholder", template + template, String(repeating: "x", count: 65_536) + template] {
            XCTAssertNil(EmbeddedBrowserSession.rendererStartupDiagnosticScript(armedUntil: now + 60, now: now) { source })
        }
        let script = try XCTUnwrap(EmbeddedBrowserSession.rendererStartupDiagnosticScript(armedUntil: now + 60.5, now: now) { template })
        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertFalse(script.isForMainFrameOnly)
        XCTAssertTrue(script.source.contains("expiresAtUnixSeconds"))
        XCTAssertTrue(script.source.contains("1800000060.5"))
        XCTAssertFalse(script.source.contains("__COMPUTA_RENDERER_STARTUP_DIAGNOSTIC_CONFIG__"))
    }

    func testRendererStartupDiagnosticOnlyInstallsInArmedIsolatedInferenceBeforeConstruction() throws {
        let suite = "ComputaRendererStartupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "ComputaRendererFailureDiagnosticExpiresAt", expiry = Date().timeIntervalSince1970 + 60
        defaults.set(expiry, forKey: key)
        let session = EmbeddedBrowserSession(persistent: false, defaults: defaults)
        defer { session.shutdown() }
        let humanID = try session.createTab()
        let discoveryID = try session.createUnloadedModelTabForTesting()
        let toolID = try session.createToolTab(url: XCTUnwrap(URL(string: "about:blank")))
        var constructionScriptCount: Int?
        var constructionScript: WKUserScript?
        let modelID = try session.createUnloadedModelTabForTesting(isolatedChatGPTProfile: true) { configuration in
            constructionScriptCount = configuration.userContentController.userScripts.count
            constructionScript = configuration.userContentController.userScripts.first
            return WKWebView(frame: .zero, configuration: configuration)
        }
        XCTAssertEqual(constructionScriptCount, 3)
        let script = try XCTUnwrap(constructionScript)
        XCTAssertFalse(script.isForMainFrameOnly)
        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertTrue(script.source.contains("__computaRendererStartupDiagnosticV1"))
        XCTAssertFalse(script.source.contains("__COMPUTA_RENDERER_STARTUP_DIAGNOSTIC_CONFIG__"))
        let model = try XCTUnwrap(session.webView(for: modelID))
        let regexScripts = model.configuration.userContentController.userScripts.filter { $0.source.contains("__computaRendererRegexDiagnosticV1") }
        XCTAssertEqual(regexScripts.count, 2)
        XCTAssertTrue(regexScripts.allSatisfy { $0.isForMainFrameOnly && $0.injectionTime == .atDocumentStart })
        XCTAssertFalse(model.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(model.isInspectable)
        XCTAssertNil(model.url)
        XCTAssertEqual(defaults.double(forKey: key), expiry, "Startup observation must not consume the eventual failure capture arm")
        XCTAssertEqual(session.selectedTabID, humanID)
        for id in [humanID, discoveryID, toolID] {
            XCTAssertFalse(try XCTUnwrap(session.webView(for: id)).configuration.userContentController.userScripts
                .contains { $0.source.contains("__computaRenderer") }, "Human, tool and nonisolated discovery views must receive no diagnostic")
        }
        defaults.removeObject(forKey: key)
        let unarmedID = try session.createUnloadedModelTabForTesting(isolatedChatGPTProfile: true)
        XCTAssertFalse(try XCTUnwrap(session.webView(for: unarmedID)).configuration.userContentController.userScripts
            .contains { $0.source.contains("__computaRenderer") })
    }

    func testRendererRegexDiagnosticInstallsOnlyWithValidArmInSeparateTopFrameWorlds() async throws {
        let now: TimeInterval = 1_800_000_000
        let template = "globalThis.__computaRegexRealmProbe=(globalThis.__computaRegexRealmProbe||0)+1; void __COMPUTA_RENDERER_REGEX_DIAGNOSTIC_CONFIG__;"
        var reads = 0
        for arm: Any? in [nil, true, now, now - 1, now + 601, Double.infinity, Double.nan, String(now + 60)] {
            XCTAssertTrue(EmbeddedBrowserSession.rendererRegexDiagnosticScripts(armedUntil: arm, now: now) {
                reads += 1; return template
            }.isEmpty)
        }
        XCTAssertEqual(reads, 0)
        for source in [nil, "missing", template + template, String(repeating: "x", count: 65_536) + template] {
            XCTAssertTrue(EmbeddedBrowserSession.rendererRegexDiagnosticScripts(armedUntil: now + 60, now: now) { source }.isEmpty)
        }
        let scripts = EmbeddedBrowserSession.rendererRegexDiagnosticScripts(armedUntil: now + 60.5, now: now) { template }
        XCTAssertEqual(scripts.count, 2)
        XCTAssertEqual(scripts.first?.source, scripts.last?.source)
        XCTAssertTrue(scripts.allSatisfy { $0.isForMainFrameOnly && $0.injectionTime == .atDocumentStart
            && $0.source.contains("1800000060.5") && !$0.source.contains("__COMPUTA_RENDERER_REGEX_DIAGNOSTIC_CONFIG__") })
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.inactiveSchedulingPolicy = .none
        scripts.forEach { configuration.userContentController.addUserScript($0) }
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: configuration)
        defer { view.stopLoading() }
        try await loadDiagnosticFixture(view, host: "example.test")
        let privateWorld = WKContentWorld.world(name: "computa-chatgpt-model-v1")
        let pageCount = try await script(view, "return globalThis.__computaRegexRealmProbe;")
        let privateCount = try await script(view, "return globalThis.__computaRegexRealmProbe;", world: privateWorld)
        XCTAssertEqual(pageCount, Data("1".utf8))
        XCTAssertEqual(privateCount, Data("1".utf8))
        _ = try await script(view, "globalThis.__computaRegexRealmProbe=7; return true;", world: privateWorld)
        let unchangedPage = try await script(view, "return globalThis.__computaRegexRealmProbe;")
        XCTAssertEqual(unchangedPage, Data("1".utf8), "The page and adapter probes must have independent realm state")
    }

    func testAsyncBlankPopupPreservesOpenerAndSharedConfigurationAndClosesOnlyChild() async throws {
        let session = EmbeddedBrowserSession(persistent: false, maximumPopups: 1)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = host
        defer { session.shutdown(); window.close() }
        let openerID = try session.createTab()
        let opener = try XCTUnwrap(session.webView(for: openerID))
        try session.presentTab(openerID, in: host)
        try await loadPopupFixture(opener)
        let document = session.documentGeneration(for: openerID)
        _ = try await script(opener, """
        window.receipts = [];
        window.addEventListener('message', event => {
          if (event.source === window.fixtureChild && event.data === 'popup-finished') window.receipts.push(event.data);
        });
        setTimeout(() => {
          window.fixtureChild = window.open('', 'computa-auth-fixture');
          if (window.fixtureChild) {
            window.fixtureChild.document.write('<!doctype html><p id="popup-ready">Popup fixture</p>');
            window.fixtureChild.document.close();
          }
        }, 30);
        return true;
        """)
        try await waitForPopupCount(2, session: session)
        let childTab = try XCTUnwrap(session.tabs.first(where: { $0.id != openerID }))
        let child = try XCTUnwrap(session.webView(for: childTab.id))
        XCTAssertNil(session.errorMessage)
        XCTAssertNil(session.tabs.first(where: { $0.id == openerID })?.error)
        session.detachPresentedTab(openerID, from: host)
        try session.presentTab(childTab.id, in: host)
        XCTAssertTrue(childTab.isPopup)
        XCTAssertEqual(session.selectedTabID, childTab.id)
        XCTAssertTrue(child.configuration.websiteDataStore === opener.configuration.websiteDataStore)
        XCTAssertTrue(child.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertTrue(child.configuration.preferences.tabFocusesLinks)
        try assertHumanBrowserScripts(child, opener: opener)
        XCTAssertNil(child.configuration.urlSchemeHandler(forURLScheme: "localcodex-app"))
        let childReady = try await script(child, "return !!document.getElementById('popup-ready') && !!window.opener;")
        XCTAssertEqual(childReady, Data("true".utf8))
        let ordinary = try session.createTab(select: false)
        session.closeTab(ordinary)
        let nested = try await script(child, "return window.open('about:blank', 'nested') === null;")
        XCTAssertEqual(nested, Data("true".utf8))
        _ = try await script(child, "window.opener.postMessage('popup-finished', window.opener.location.origin); return true;")
        let deadline = ContinuousClock.now + .seconds(5)
        var received = false
        while ContinuousClock.now < deadline {
            received = (try? await script(opener, "return window.receipts.length === 1;")) == Data("true".utf8)
            if received { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(received, "The real popup must deliver its completion to the unchanged opener")
        _ = try await script(child, "setTimeout(() => window.close(), 0); return true;")
        try await waitForPopupCount(1, session: session)
        XCTAssertEqual(session.selectedTabID, openerID)
        XCTAssertTrue(session.webView(for: openerID) === opener)
        XCTAssertEqual(session.documentGeneration(for: openerID), document)
        XCTAssertNil(session.webView(for: childTab.id))
        XCTAssertNil(child.uiDelegate)
        XCTAssertNil(child.navigationDelegate)
        let closed = try await script(opener, "return window.fixtureChild.closed && !!document.getElementById('ready');")
        XCTAssertEqual(closed, Data("true".utf8))
        try session.presentTab(openerID, in: host)
        _ = try await script(opener, "document.getElementById('blank-link').click(); return true;")
        try await waitForPopupCount(2, session: session)
        XCTAssertNotEqual(session.selectedTabID, childTab.id)
    }

    func testClosingSelectedPopupInMixedWorkspaceReturnsToItsOpener() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabs)
        let openerID = try session.createTab()
        let opener = try XCTUnwrap(session.webView(for: openerID))
        let openerTab = WorkspaceTabID.browser(try XCTUnwrap(session.humanTab(id: openerID)).workspaceID)
        _ = try session.createTab()
        state.selectWorkspaceTab(openerTab)
        try await loadPopupFixture(opener)
        _ = try await script(opener, "document.getElementById('blank-link').click(); return true;")
        try await waitForPopupCount(3, session: session)
        let popup = try XCTUnwrap(session.tabs.first(where: \.isPopup))
        XCTAssertEqual(state.selectedWorkspaceTab, .browser(popup.workspaceID))
        let view = try XCTUnwrap(session.webView(for: popup.id))
        _ = try await script(view, "window.close(); return true;")
        try await waitForPopupCount(2, session: session)
        XCTAssertEqual(state.selectedWorkspaceTab, openerTab)
        XCTAssertTrue(session.webView(for: openerID) === opener)
    }

    func testClosingDetachedPopupLeavesOtherWindowsSelectedPageAlone() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session, workspaceLayout: .mixedTabs)
        let primary = state.workspaceWindows.primary
        let detached = state.workspaceWindows.createTemporary()
        let openerID = try session.createTab()
        let opener = try XCTUnwrap(session.webView(for: openerID))
        let openerPage = try XCTUnwrap(session.humanTab(id: openerID))
        let secondID = try session.createTab()
        let secondPage = try XCTUnwrap(session.humanTab(id: secondID))
        state.selectWorkspaceTab(.browser(openerPage.workspaceID))
        try await loadPopupFixture(opener)
        _ = try await script(opener, "document.getElementById('blank-link').click(); return true;")
        try await waitForPopupCount(3, session: session)
        let popup = try XCTUnwrap(session.tabs.first(where: \.isPopup))
        XCTAssertTrue(state.transferTabs([.browser(popup.workspaceID)], from: primary, to: detached))
        state.selectWorkspaceTab(.browser(secondPage.workspaceID))
        state.focusWorkspace(detached)
        let child = try XCTUnwrap(session.webView(for: popup.id))
        _ = try await script(child, "window.close(); return true;")
        try await waitForPopupCount(2, session: session)
        XCTAssertEqual(primary.selection, .browser(secondPage.workspaceID))
        XCTAssertTrue(detached.order.isEmpty)
        XCTAssertNil(detached.selection)
    }

    func testTargetBlankPopupAndCloseCallbacksPreserveOpenerAndBackgroundSelection() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let openerID = try session.createTab()
        let opener = try XCTUnwrap(session.webView(for: openerID))
        try await loadPopupFixture(opener)
        _ = try await script(opener, "document.getElementById('blank-link').click(); return true;")
        try await waitForPopupCount(2, session: session)
        let firstID = try XCTUnwrap(session.tabs.first(where: { $0.id != openerID })).id
        let first = try XCTUnwrap(session.webView(for: firstID))
        let firstDelegate = try XCTUnwrap(first.uiDelegate)
        XCTAssertTrue(session.tabs.first(where: { $0.id == firstID })?.isPopup == true)
        firstDelegate.webViewDidClose?(opener)
        opener.uiDelegate?.webViewDidClose?(opener)
        XCTAssertEqual(session.tabs.count, 2, "Wrong-view and ordinary-tab close callbacks have no child authority")
        _ = try await script(opener, "window.otherChild = window.open('about:blank', 'second-popup'); return !!window.otherChild;")
        try await waitForPopupCount(3, session: session)
        let secondID = try XCTUnwrap(session.tabs.last).id
        let second = try XCTUnwrap(session.webView(for: secondID))
        session.selectTab(openerID)
        firstDelegate.webViewDidClose?(first)
        XCTAssertEqual(session.selectedTabID, openerID, "Closing a background child cannot switch tabs")
        firstDelegate.webViewDidClose?(second)
        XCTAssertNotNil(session.webView(for: secondID), "A late child delegate cannot close another tab")
        session.closeTab(openerID)
        XCTAssertNotNil(session.webView(for: secondID), "Closing the opener leaves its human child usable")
        session.selectTab(secondID)
        second.uiDelegate?.webViewDidClose?(second)
        XCTAssertTrue(session.tabs.isEmpty)
        XCTAssertNil(session.selectedTabID)
    }

    func testPopupCapAndInferenceOwnershipRejectWithoutReplacingTabs() async throws {
        let session = EmbeddedBrowserSession(persistent: false, maximumPopups: 1)
        defer { session.shutdown() }
        let openerID = try session.createTab()
        let opener = try XCTUnwrap(session.webView(for: openerID))
        try await loadPopupFixture(opener)
        let opened = try await script(opener, "return window.open('about:blank', 'first') !== null;")
        XCTAssertEqual(opened, Data("true".utf8))
        let popup = try XCTUnwrap(session.tabs.first(where: \.isPopup))
        let selected = try session.createTab()
        let generation = session.documentGeneration(for: openerID)
        let rejected = try await script(opener, "return window.open('about:blank', 'over-cap') === null;")
        XCTAssertEqual(rejected, Data("true".utf8))
        XCTAssertEqual(session.tabs.map(\.id), [openerID, popup.id, selected])
        XCTAssertEqual(session.selectedTabID, selected)
        XCTAssertEqual(session.documentGeneration(for: openerID), generation)
        XCTAssertEqual(session.tabs[0].error, EmbeddedBrowserSession.Failure.popupLimit(1).localizedDescription)
        session.closeTab(popup.id)
        let reopened = try await script(opener, "return window.open('about:blank', 'replacement') !== null;")
        XCTAssertEqual(reopened, Data("true".utf8))

        let modelSession = EmbeddedBrowserSession(persistent: false)
        defer { modelSession.shutdown() }
        let humanID = try modelSession.createTab()
        let modelID = try modelSession.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let model = try XCTUnwrap(modelSession.webView(for: modelID))
        try await loadPopupFixture(model)
        XCTAssertFalse(model.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        let modelRejected = try await script(model, "return window.open('about:blank', 'model-popup') === null;")
        XCTAssertEqual(modelRejected, Data("true".utf8))
        model.uiDelegate?.webViewDidClose?(model)
        XCTAssertEqual(modelSession.tabs.map(\.id), [humanID, modelID])
        XCTAssertEqual(modelSession.selectedTabID, humanID)
        XCTAssertTrue(modelSession.webView(for: modelID) === model)
    }

    func testSettledWebPagePopupsDoNotConsumePopupLimitWhileBlankAndSignInPopupsRemainCapped() async throws {
        let server = try InitialRequestHTTPFixture(
            finalStatus: 200,
            finalHTML: """
            <p id='arrived'>Loaded</p>
            <a id='doc-link' href='/model/final' target='_blank'>Open Doc</a>
            """
        )
        let base = try await server.start()
        defer { server.stop() }

        let session = EmbeddedBrowserSession(persistent: false, maximumPopups: 1)
        defer { session.shutdown() }
        func waitForDocument(_ view: WKWebView, _ elementID: String) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            var ready = false
            while ContinuousClock.now < deadline {
                if !view.isLoading {
                    ready = (try? await script(view, "return !!document.getElementById('\(elementID)');")) == Data("true".utf8)
                }
                if ready { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(ready, "Timed out waiting for #\(elementID)")
        }
        let openerID = try session.createTab(url: base.appendingPathComponent("human/final"))
        let opener = try XCTUnwrap(session.webView(for: openerID))
        try await waitForDocument(opener, "arrived")

        // 1. Opening multiple real web pages via target="_blank" and window.open()
        // must not hit maximumPopups once each child commits its http(s) document.
        _ = try await script(opener, "document.getElementById('doc-link').click(); return true;")
        try await waitForPopupCount(2, session: session)
        let firstChildID = try XCTUnwrap(session.tabs.last?.id)
        try await waitForDocument(try XCTUnwrap(session.webView(for: firstChildID)), "arrived")

        _ = try await script(opener, "return window.open('/model/final', '_blank') !== null;")
        try await waitForPopupCount(3, session: session)
        let secondChildID = try XCTUnwrap(session.tabs.last?.id)
        try await waitForDocument(try XCTUnwrap(session.webView(for: secondChildID)), "arrived")

        _ = try await script(opener, "document.getElementById('doc-link').click(); return true;")
        try await waitForPopupCount(4, session: session)
        let thirdChildID = try XCTUnwrap(session.tabs.last?.id)
        try await waitForDocument(try XCTUnwrap(session.webView(for: thirdChildID)), "arrived")
        XCTAssertNil(session.errorMessage)
        XCTAssertNil(session.tabs.first(where: { $0.id == openerID })?.error)

        // 2. A synchronous multi-popup flood still hits maximumPopups before the first child commits.
        let burstResult = try await script(opener, """
            const a = window.open('/model/final', '_blank');
            const b = window.open('/model/final', '_blank');
            return (a !== null) && (b === null);
            """)
        XCTAssertEqual(burstResult, Data("true".utf8))
        try await waitForPopupCount(5, session: session)
        let burstChildID = try XCTUnwrap(session.tabs.last?.id)
        try await waitForDocument(try XCTUnwrap(session.webView(for: burstChildID)), "arrived")

        // 3. An active sign-in/OAuth pop-up continues consuming the pop-up slot until it settles on a normal page.
        let signInOpened = try await script(opener, "return window.open('/model/final#access_token=temporary', '_blank') !== null;")
        XCTAssertEqual(signInOpened, Data("true".utf8))
        try await waitForPopupCount(6, session: session)
        let signInID = try XCTUnwrap(session.tabs.last?.id)
        let signInView = try XCTUnwrap(session.webView(for: signInID))
        try await waitForDocument(signInView, "arrived")
        let blockedWhileSigningIn = try await script(opener, "return window.open('/model/final', '_blank') === null;")
        XCTAssertEqual(blockedWhileSigningIn, Data("true".utf8))
        XCTAssertEqual(session.tabs.first(where: { $0.id == openerID })?.error,
                       EmbeddedBrowserSession.Failure.popupLimit(1).localizedDescription)

        // Navigating the sign-in tab onto an ordinary page releases its pop-up slot and clears the opener error on next open.
        _ = try await script(signInView, "location.replace('/human/final'); return true;")
        let settledDeadline = ContinuousClock.now + .seconds(5)
        while signInView.url?.path != "/human/final" || signInView.url?.fragment != nil, ContinuousClock.now < settledDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try await waitForDocument(signInView, "arrived")

        let openedAfterSettling = try await script(opener, "return window.open('/model/final', '_blank') !== null;")
        XCTAssertEqual(openedAfterSettling, Data("true".utf8))
        try await waitForPopupCount(7, session: session)
        XCTAssertNil(session.tabs.first(where: { $0.id == openerID })?.error)
    }

    private func loadPopupFixture(_ view: WKWebView) async throws {
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.loadHTMLString("<p id='ready'>Opener fixture</p><a id='blank-link' href='about:blank' target='_blank'>New tab</a>",
                            baseURL: URL(string: "https://popup.example.test/"))
        let deadline = ContinuousClock.now + .seconds(5)
        var ready = false
        while ContinuousClock.now < deadline {
            if !view.isLoading {
                ready = (try? await script(view, "return !!document.getElementById('ready');")) == Data("true".utf8)
            }
            if ready { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(ready)
    }

    private func waitForPopupCount(_ count: Int, session: EmbeddedBrowserSession) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while session.tabs.count != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(session.tabs.count, count, "Browser error: \(session.errorMessage ?? session.tabs.compactMap(\.error).first ?? "none")")
    }

    func testNonpersistentSessionDoesNotCreateProductionProfilePreference() throws {
        let suite = "Computa.EmbeddedBrowser.Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = EmbeddedBrowserSession(persistent: false, defaults: defaults)
        defer { session.shutdown() }
        _ = try session.createTab()
        XCTAssertNil(defaults.string(forKey: EmbeddedBrowserSession.profileDefaultsKey))
    }

    func testUnselectedCreationAndSelectionPreserveStableTabAndDocumentIdentities() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let first = try session.createTab()
        let document = session.tabs[0].documentID
        let view = session.webView(for: first)
        let second = try session.createTab(select: false)
        XCTAssertEqual(session.selectedTabID, first)
        session.selectTab(second)
        session.selectTab(first)
        XCTAssertEqual(session.selectedTabID, first)
        XCTAssertEqual(session.tabs[0].documentID, document)
        XCTAssertTrue(session.webView(for: first) === view)
    }

    func testFirstInactiveTabDoesNotAcquireSelectionAndClosingItLeavesInventoryEmpty() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let first = try session.createTab(select: false)
        let second = try session.createTab(select: false)
        XCTAssertNil(session.selectedTabID)
        XCTAssertEqual(session.tabs.map(\.id), [first, second])
        XCTAssertNil(session.webView(for: first)?.superview)
        XCTAssertNil(session.webView(for: second)?.superview)
        session.closeTab(first)
        XCTAssertNil(session.selectedTabID)
        session.closeTab(second)
        XCTAssertTrue(session.tabs.isEmpty)
        XCTAssertNil(session.selectedTabID)
    }

    func testUserTabsCanGrowPastEightWhileAgentSlotsRemainBounded() throws {
        let session = EmbeddedBrowserSession(persistent: false, maximumAgentTabs: 2)
        defer { session.shutdown() }
        let human = try (0..<12).map { _ in try session.createTab() }
        let tool = try session.createToolTab(url: XCTUnwrap(URL(string: "about:blank")))
        _ = try session.createUnloadedModelTabForTesting()
        XCTAssertThrowsError(try session.createUnloadedModelTabForTesting()) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .tabLimit(2))
        }
        let extra = try session.createTab(select: false)
        XCTAssertEqual(session.workspaceBrowserTabs.map(\.id), human + [extra])
        XCTAssertEqual(session.selectedTabID, human.last)
        session.closeTab(tool)
        XCTAssertNoThrow(try session.createUnloadedModelTabForTesting())
    }

    func testPressureReleasesReadOnlyResourceButKeepsLiveEditsAndTabOrder() async throws {
        let text = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "read-only marker",
            finalMIME: "text/plain", cacheControl: "private, max-age=60")
        let editor = try InitialRequestHTTPFixture(finalStatus: 200,
            finalHTML: "<textarea id='draft'></textarea><div contenteditable id='rich'></div>",
            cacheControl: "private, max-age=60")
        let textURL = try await text.start().appendingPathComponent("human/final")
        let editURL = try await editor.start().appendingPathComponent("human/final")
        defer { text.stop(); editor.stop() }
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let textID = try session.createTab(url: textURL)
        let editID = try session.createTab(url: editURL)
        for id in [textID, editID] {
            try await session.waitForHumanTabReady(id: id, until: .now + .seconds(10))
        }
        let editView = try XCTUnwrap(session.webView(for: editID))
        _ = try await script(editView, """
            document.querySelector('#draft').value = 'unsaved draft';
            document.querySelector('#rich').textContent = 'rich draft';
            window.editorBuffer = 'memory only';
            return true;
            """)
        for _ in 0..<10 { _ = try session.createTab() }
        let order = session.workspaceBrowserTabs.map(\.id)
        let selected = session.selectedTabID
        let priorDocument = session.documentGeneration(for: textID)
        for level: DispatchSource.MemoryPressureEvent in [.warning, .critical, .normal] {
            session.handleMemoryPressure(level)
            XCTAssertEqual(session.workspaceBrowserTabs.map(\.id), order)
            XCTAssertEqual(session.selectedTabID, selected)
            XCTAssertNil(session.webView(for: textID))
            XCTAssertTrue(session.webView(for: editID) === editView)
        }
        session.selectTab(editID)
        let edits = try await script(editView, """
            return [document.querySelector('#draft').value, document.querySelector('#rich').textContent, window.editorBuffer];
            """)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: edits) as? [String], ["unsaved draft", "rich draft", "memory only"])
        session.selectTab(textID)
        try await session.waitForHumanTabReady(id: textID, until: .now + .seconds(10))
        let reloaded = try XCTUnwrap(session.webView(for: textID))
        let body = try await script(reloaded, "return document.body.innerText.trim();")
        XCTAssertEqual(body, Data("\"read-only marker\"".utf8))
        XCTAssertNotEqual(priorDocument, session.documentGeneration(for: textID))
        XCTAssertEqual(session.workspaceBrowserTabs.map(\.id), order)
    }

    func testPressureKeepsRedirectedAndNoStoreResponsesInTheirOriginalViews() async throws {
        let privateText = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "private", finalMIME: "text/plain")
        let redirected = try InitialRequestHTTPFixture(finalStatus: 200, finalHTML: "redirected", finalMIME: "text/plain",
                                                      cacheControl: "private, max-age=60")
        defer { privateText.stop(); redirected.stop() }
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let direct = try await privateText.start().appendingPathComponent("human/final")
        let redirect = try await redirected.start().appendingPathComponent("human/start")
        let ids = try [direct, redirect].map { try session.createTab(url: $0) }
        for id in ids { try await session.waitForHumanTabReady(id: id, until: .now + .seconds(10)) }
        let views = try ids.map { try XCTUnwrap(session.webView(for: $0)) }
        _ = try session.createTab()
        session.handleMemoryPressure(.critical)
        for (id, view) in zip(ids, views) { XCTAssertTrue(session.webView(for: id) === view) }
    }

    func testRestoringManyPagesAllocatesOnlySelectedRendererAndKeepsDormantTabs() throws {
        let profile = UUID(), prefs = isolatedTestPreferences()
        registerKimiFixtureProfileForCleanup(profile)
        let session = try makePersistentBrowserTestSession(profileID: profile, defaults: prefs)
        defer { session.shutdown() }
        let pages = (0..<16).map { _ in SavedWorkspace.Page(id: UUID(), url: nil, mobile: false) }
        session.restoreWorkspacePages(SavedWorkspace(order: pages.map { .browser($0.id) },
            drafts: [:], browserProfile: profile, pages: pages, selectedPage: pages[9].id, browserIsPrimary: true, showsBrowserPane: false))
        let tabs = session.workspaceBrowserTabs
        XCTAssertEqual(tabs.map(\.workspaceID), pages.map(\.id))
        XCTAssertEqual(tabs.filter { session.webView(for: $0.id) != nil }.map(\.workspaceID), [pages[9].id])
        XCTAssertEqual(session.restorablePages.map(\.id), pages.map(\.id))
        session.closeTab(tabs[0].id)
        session.selectTab(tabs[3].id)
        XCTAssertTrue(session.humanTab(id: tabs[3].id) === tabs[3])
        XCTAssertTrue(try XCTUnwrap(session.webView(for: tabs[3].id)).configuration.preferences.tabFocusesLinks)
        XCTAssertEqual(session.workspaceBrowserTabs.map(\.workspaceID), Array(pages.dropFirst().map(\.id)))
    }

    func testClosingTabDetachesViewClearsDelegatesAndIgnoresLateCallbacks() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let first = try session.createTab()
        let last = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: last))
        let delegate = try XCTUnwrap(view.navigationDelegate)
        let host = NSView()
        host.addSubview(view)
        session.closeTab(last)
        XCTAssertNil(session.webView(for: last))
        XCTAssertNil(view.superview)
        XCTAssertNil(view.navigationDelegate)
        XCTAssertNil(view.uiDelegate)
        XCTAssertEqual(session.selectedTabID, first)
        delegate.webViewWebContentProcessDidTerminate?(view)
        delegate.webView?(view, didFinish: nil)
        XCTAssertNil(session.errorMessage)
        XCTAssertNil(session.tabs[0].error)
        XCTAssertEqual(session.tabs.map(\.id), [first])
    }

    func testClosingMiddleSelectedTabChoosesNextThenPreviousWithoutCreatingTabs() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let a = try session.createTab(), b = try session.createTab(), c = try session.createTab()
        session.selectTab(b)
        session.closeTab(b)
        XCTAssertEqual(session.selectedTabID, c)
        session.closeTab(c)
        XCTAssertEqual(session.selectedTabID, a)
        session.closeTab(a)
        XCTAssertNil(session.selectedTabID)
        XCTAssertTrue(session.tabs.isEmpty)
        session.closeTab(a)
        XCTAssertTrue(session.tabs.isEmpty)
    }

    func testInvalidNavigationAndCreationDoNotReplaceCurrentTabOrDocument() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab()
        let document = session.tabs[0].documentID
        for address in ["file:///tmp/example.html", "javascript:alert(1)", "data:text/html,hello", "mailto:test@example.com"] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertThrowsError(try session.navigate(tabID: id, to: url))
            XCTAssertThrowsError(try session.createTab(url: url))
            XCTAssertEqual(session.tabs.map(\.id), [id])
            XCTAssertEqual(session.tabs[0].documentID, document)
            XCTAssertNil(session.webView(for: id)?.url)
            XCTAssertEqual(session.selectedTabID, id)
        }
    }

    func testNavigationAndStopInvalidateDocumentIdentityWithoutChangingTabIdentity() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab()
        let before = session.tabs[0].documentID
        try session.navigate(tabID: id, to: XCTUnwrap(URL(string: "about:blank")))
        let afterNavigation = session.tabs[0].documentID
        XCTAssertNotEqual(before, afterNavigation)
        session.stop(tabID: id)
        XCTAssertNotEqual(afterNavigation, session.tabs[0].documentID)
        XCTAssertEqual(session.tabs[0].id, id)
        XCTAssertFalse(session.tabs[0].isLoading)
    }

    func testFullDocumentGenerationChangesForNavigationButNotSPARoutes() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: id))
        let initial = session.documentGeneration(for: id)
        view.loadHTMLString("<p id='ready'>Ready</p>", baseURL: URL(string: "https://example.test/"))
        let deadline = ContinuousClock.now + .seconds(10)
        var loaded = false
        while ContinuousClock.now < deadline {
            if !view.isLoading, (try? await script(view, "return !!document.getElementById('ready');")) == Data("true".utf8) {
                loaded = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(loaded)
        let document = session.documentGeneration(for: id)
        XCTAssertNotEqual(initial, document)
        _ = try await script(view, "history.pushState({}, '', '/spa-route#fragment'); return true;")
        _ = try await script(view, "history.replaceState({}, '', '/another-route'); return true;")
        XCTAssertEqual(session.documentGeneration(for: id), document)
        XCTAssertEqual(view.url?.path, "/another-route")
        try session.navigate(tabID: id, to: XCTUnwrap(URL(string: "about:blank")))
        XCTAssertNotEqual(session.documentGeneration(for: id), document, "Native full navigation must invalidate before WebKit starts")
    }

    func testModelChangeRecordedBeforeWaitDoesNotLoseTheWakeup() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false)
        try session.installModelChangeSignal(tabID: id, ownerToken: UUID().uuidString,
                                             world: .world(name: "computa-model-test"))
        let before = try session.modelChangeRevision(for: id)
        // This is a native navigation signal; it arrives before the waiter is registered.
        session.stop(tabID: id)
        let after = try await session.waitForModelChange(tabID: id, after: before, until: .now + .seconds(5))
        XCTAssertGreaterThan(after, before)
        XCTAssertNotNil(session.webView(for: id))
    }

    func testModelNavigationDiagnosticsTrackActualProvisionalCommitAndFinish() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createUnloadedModelTabForTesting()
        let view = try XCTUnwrap(session.webView(for: id))
        let initial = try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view))
        XCTAssertFalse(initial.generationCommitted)
        XCTAssertFalse(initial.generationFinished)
        XCTAssertFalse(initial.settled, "An idle unloaded view is not a finished document")
        let delegate = try XCTUnwrap(view.navigationDelegate)
        let observer = ModelNavigationDiagnosticFixture(delegate: delegate) {
            session.modelNavigationDiagnostic(tabID: id, view: view)
        }
        view.navigationDelegate = observer
        defer { view.navigationDelegate = delegate }
        view.loadHTMLString("<p>Local navigation diagnostic fixture</p>", baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(10)
        while observer.finished == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let provisional = try XCTUnwrap(observer.provisional)
        XCTAssertTrue(provisional.navigationPending)
        XCTAssertFalse(provisional.generationCommitted)
        XCTAssertFalse(provisional.generationFinished)
        XCTAssertFalse(provisional.settled)
        let committed = try XCTUnwrap(observer.committed)
        XCTAssertTrue(committed.navigationPending)
        XCTAssertTrue(committed.generationCommitted)
        XCTAssertFalse(committed.generationFinished)
        XCTAssertFalse(committed.settled)
        let finished = try XCTUnwrap(observer.finished)
        XCTAssertFalse(finished.navigationPending)
        XCTAssertTrue(finished.generationCommitted)
        XCTAssertTrue(finished.generationFinished)
        XCTAssertFalse(finished.navigationError)
        XCTAssertTrue(try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view)).settled)
        XCTAssertTrue(session.humanTabs.isEmpty)
    }

    func testModelNavigationDiagnosticsRejectFailedOrUncommittedFinish() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createUnloadedModelTabForTesting()
        let view = try XCTUnwrap(session.webView(for: id))
        let delegate = try XCTUnwrap(view.navigationDelegate)
        // Drive the real delegate with local WebKit navigation identities;
        // no asynchronous navigation callbacks can race this fixture.
        view.navigationDelegate = nil
        for committed in [false, true] {
            let navigation = try XCTUnwrap(view.loadHTMLString("<p>Local failure</p>", baseURL: nil))
            delegate.webView?(view, didStartProvisionalNavigation: navigation)
            if committed { delegate.webView?(view, didCommit: navigation) }
            let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled,
                                  userInfo: [NSLocalizedDescriptionKey: "PRIVATE_NAVIGATION_ERROR_CANARY"])
            if committed { delegate.webView?(view, didFail: navigation, withError: failure) }
            else { delegate.webView?(view, didFailProvisionalNavigation: navigation, withError: failure) }
            let result = try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view))
            XCTAssertEqual(result.generationCommitted, committed)
            XCTAssertFalse(result.generationFinished)
            XCTAssertTrue(result.navigationError, "Cancellation is not a successful finish")
            XCTAssertFalse(result.navigationPending)
            XCTAssertFalse(result.settled)
            XCTAssertFalse(result.logDescription.contains("PRIVATE_NAVIGATION_ERROR_CANARY"))
        }
        let uncommitted = try XCTUnwrap(view.loadHTMLString("<p>No commit callback</p>", baseURL: nil))
        delegate.webView?(view, didStartProvisionalNavigation: uncommitted)
        delegate.webView?(view, didFinish: uncommitted)
        let result = try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view))
        XCTAssertFalse(result.generationCommitted)
        XCTAssertFalse(result.generationFinished)
        XCTAssertFalse(result.navigationError)
        XCTAssertFalse(result.settled)
    }

    func testModelNavigationDiagnosticsResetAndIgnoreStaleCallbacks() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createUnloadedModelTabForTesting()
        let view = try XCTUnwrap(session.webView(for: id))
        let delegate = try XCTUnwrap(view.navigationDelegate)
        view.navigationDelegate = nil
        let first = try XCTUnwrap(view.loadHTMLString("<p>First</p>", baseURL: nil))
        delegate.webView?(view, didStartProvisionalNavigation: first)
        delegate.webView?(view, didCommit: first)
        delegate.webView?(view, didFinish: first)
        XCTAssertTrue(try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view)).generationFinished)
        let oldGeneration = session.documentGeneration(for: id)
        try session.navigate(tabID: id, to: XCTUnwrap(URL(string: "about:blank")))
        XCTAssertNotEqual(session.documentGeneration(for: id), oldGeneration)
        let prepared = try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view))
        XCTAssertFalse(prepared.generationCommitted, "Reset occurs synchronously before didStart")
        XCTAssertFalse(prepared.generationFinished)
        delegate.webView?(view, didCommit: first)
        delegate.webView?(view, didFinish: first)
        XCTAssertEqual(session.modelNavigationDiagnostic(tabID: id, view: view), prepared)
        let second = try XCTUnwrap(view.loadHTMLString("<p>Second</p>", baseURL: nil))
        delegate.webView?(view, didStartProvisionalNavigation: second)
        let current = try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view))
        delegate.webView?(view, didCommit: first)
        delegate.webView?(view, didFail: first, withError: NSError(domain: NSURLErrorDomain, code: -1000))
        XCTAssertEqual(session.modelNavigationDiagnostic(tabID: id, view: view), current)
        delegate.webView?(view, didCommit: second)
        delegate.webView?(view, didFinish: second)
        XCTAssertTrue(try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view)).generationFinished)
        for terminate in [false, true] {
            if terminate { delegate.webViewWebContentProcessDidTerminate?(view) }
            else { session.stop(tabID: id) }
            delegate.webView?(view, didCommit: second)
            delegate.webView?(view, didFinish: second)
            let reset = try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view))
            XCTAssertFalse(reset.generationCommitted)
            XCTAssertFalse(reset.generationFinished)
            XCTAssertFalse(reset.navigationPending)
            XCTAssertFalse(reset.settled)
        }
    }

    func testModelNavigationDiagnosticsRequireExactPrivateViewAndContainOnlyFacts() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createUnloadedModelTabForTesting()
        let otherID = try session.createUnloadedModelTabForTesting()
        let humanID = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: id))
        let other = try XCTUnwrap(session.webView(for: otherID))
        let human = try XCTUnwrap(session.webView(for: humanID))
        XCTAssertNil(session.modelNavigationDiagnostic(tabID: id, view: other))
        XCTAssertNil(session.modelNavigationDiagnostic(tabID: humanID, view: human))
        XCTAssertNil(session.modelNavigationDiagnostic(tabID: UUID(), view: view))
        let facts = try XCTUnwrap(session.modelNavigationDiagnostic(tabID: id, view: view))
        XCTAssertEqual(facts.logDescription, "known=true viewLoading=false tabLoading=false navigationPending=false generationCommitted=false generationFinished=false navigationError=false settled=false geminiDocumentCommitObserved=false serverRedirectObservedInCurrentNavigation=false")
        XCTAssertEqual(EmbeddedBrowserSession.ModelNavigationDiagnostic.unknownLogDescription,
                       "known=false viewLoading=unknown tabLoading=unknown navigationPending=unknown generationCommitted=unknown generationFinished=unknown navigationError=unknown settled=unknown geminiDocumentCommitObserved=unknown serverRedirectObservedInCurrentNavigation=unknown")
        session.closeTab(id)
        XCTAssertNil(session.modelNavigationDiagnostic(tabID: id, view: view))
        XCTAssertNotNil(session.modelNavigationDiagnostic(tabID: otherID, view: other))
        session.shutdown()
        XCTAssertNil(session.modelNavigationDiagnostic(tabID: otherID, view: other))
    }

    func testModelRenderHostAttachesFixedViewportWithoutChangingHumanSelectionOrFocus() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { session.shutdown(); window.close() }
        let host = EmbeddedModelRenderContainer(session: session)
        host.frame = NSRect(x: 0, y: 0, width: 1_100, height: 800)
        window.contentView = host
        session.installModelRenderHost(host)
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        host.addSubview(input)
        XCTAssertTrue(window.makeFirstResponder(input))
        let keyWindow = NSApplication.shared.keyWindow
        let humanID = try session.createTab()
        let modelID = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let model = try XCTUnwrap(session.webView(for: modelID))
        XCTAssertTrue(model.superview === host)
        XCTAssertTrue(model.window === window)
        XCTAssertFalse(model.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(model.frame.size, NSSize(width: 1_024, height: 768))
        XCTAssertEqual(session.selectedTabID, humanID)
        XCTAssertTrue(window.firstResponder === input)
        XCTAssertTrue(NSApplication.shared.keyWindow === keyWindow)
        XCTAssertNil(host.hitTest(NSPoint(x: 10, y: 10)))
        // Exercise the fixed adapter's actual focus path, rather than asking
        // NSWindow to perform an explicit native focus change the app never makes.
        model.loadHTMLString("<!doctype html><input id='model-editor'>", baseURL: URL(string: "https://chatgpt.com/"))
        let deadline = ContinuousClock.now + .seconds(10)
        var loaded = false
        while ContinuousClock.now < deadline {
            if !model.isLoading,
               (try? await script(model, "return !!document.getElementById('model-editor');")) == Data("true".utf8) {
                loaded = true; break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(loaded)
        session.captureModelNativeFocus(tabID: modelID)
        let focused = try await script(model, "document.getElementById('model-editor').focus(); return document.activeElement === document.getElementById('model-editor');")
        XCTAssertEqual(focused, Data("true".utf8))
        // The DOM editor can focus without changing AppKit's human responder.
        await Task.yield()
        XCTAssertTrue(window.firstResponder === input)
        XCTAssertTrue(NSApplication.shared.keyWindow === keyWindow)
        session.installModelRenderHost(host)
        XCTAssertTrue(model.superview === host)
        XCTAssertTrue(window.firstResponder === input)
        session.closeTab(modelID)
        XCTAssertNil(model.superview)
        XCTAssertNil(model.window)
        XCTAssertEqual(session.tabs.map(\.id), [humanID])
        XCTAssertTrue(window.firstResponder === input)
    }

    /// Diagnostic experiment, not a provider qualification: use the production
    /// host, model-owned configuration and one unchanged view/document. Only an
    /// opaque sibling's exposure changes. No provider request or user tab exists.
    func testModelOwnedRAFRemountCoveredVersusUncoveredUsesSameNativeDeadline() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["COMPUTA_MODEL_RAF_DIAGNOSTIC"] == "1",
            "Set COMPUTA_MODEL_RAF_DIAGNOSTIC=1 for the offline on-screen rendering diagnostic.")
        guard let screen = NSScreen.main, screen.visibleFrame.width >= 1_024, screen.visibleFrame.height >= 768 else {
            throw XCTSkip("RAF diagnostic is unperformed: an on-screen 1024x768 fixture viewport is unavailable")
        }
        let session = EmbeddedBrowserSession(persistent: false)
        let frame = NSRect(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY, width: 1_024, height: 768)
        let window = ModelRAFProbePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.isFloatingPanel = false
        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        window.contentView = root
        let host = EmbeddedModelRenderContainer(session: session)
        host.frame = root.bounds
        root.addSubview(host)
        session.installModelRenderHost(host)
        let cover = ModelRAFProbeCover(frame: root.bounds)
        root.addSubview(cover, positioned: .above, relativeTo: host)
        let keyWindow = NSApplication.shared.keyWindow
        let firstResponder = keyWindow?.firstResponder
        let foregroundPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        defer { session.shutdown(); window.orderOut(nil); window.close() }
        let id = try session.createUnloadedModelTabForTesting()
        let view = try XCTUnwrap(session.webView(for: id))
        XCTAssertEqual(view.configuration.preferences.inactiveSchedulingPolicy, .none)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(view.acceptsFirstResponder)
        XCTAssertFalse(view.isInspectable)
        XCTAssertTrue(session.humanTabs.isEmpty)
        view.loadHTMLString("""
            <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <style>html,body{margin:0;background:white;color:black}button{display:block}</style>
            <main id="fixture-root"><button id="fixture-model">Synthetic model</button></main>
            """, baseURL: URL(string: "https://raf-fixture.invalid/"))
        window.orderFrontRegardless() // Non-key, mouse-ignoring fixture; never activate the application.
        let loadDeadline = ContinuousClock.now + .seconds(10)
        var loaded = false
        while ContinuousClock.now < loadDeadline {
            if !view.isLoading,
               (try? await script(view, "return !!document.getElementById('fixture-model');")) == Data("true".utf8) {
                loaded = true; break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard loaded else { return XCTFail("Offline RAF fixture did not load") }
        let generation = session.documentGeneration(for: id)
        var observations: [[String: Any]] = []
        // A final covered control exposes ordering/warmup effects without a new
        // document, configuration, owner, native focus acquisition or provider call.
        for covered in [true, false, true] {
            cover.isHidden = !covered
            window.displayIfNeeded()
            await Task.yield()
            let nativeBefore = session.modelDiagnosticSnapshot(tabID: id)
            let nativeStart = ContinuousClock.now
            let start = try await script(view, """
                const root=document.getElementById('fixture-root');
                const old=document.getElementById('fixture-model');
                if(!root||!old||window.fixtureRAFProbe?.active)throw new Error('invalid fixture phase');
                const p={active:true,start:performance.now(),frames:0,framesWithinDeadline:0,
                  timers:0,timersWithinDeadline:0,mutations:0,remountElapsed:null,frame:null,timer:null,
                  visibilityAtStart:document.visibilityState,hiddenAtStart:document.hidden};
                window.fixtureRAFProbe=p;
                p.observer=new MutationObserver(rs=>{p.mutations=Math.min(32,p.mutations+rs.length)});
                p.observer.observe(root,{childList:true}); old.remove();
                const step=()=>{if(!p.active)return; const elapsed=performance.now()-p.start;
                  p.frames++;if(elapsed<=1800)p.framesWithinDeadline++;
                  if(p.frames===2){const replacement=document.createElement('button');replacement.id='fixture-model';
                    replacement.textContent='Synthetic model';root.append(replacement);p.remountElapsed=elapsed;}
                  if(p.frames<8)p.frame=requestAnimationFrame(step);};
                p.frame=requestAnimationFrame(step);
                const tick=()=>{if(!p.active)return;p.timers++;if(performance.now()-p.start<=1800)p.timersWithinDeadline++;
                  if(p.timers<18)p.timer=setTimeout(tick,100);};p.timer=setTimeout(tick,100);
                return {width:innerWidth,height:innerHeight,oldConnected:old.isConnected};
                """)
            let initialParts = (ContinuousClock.now - nativeStart).components
            let initialEvaluationUpperBoundMs = Int(ceil(Double(initialParts.seconds) * 1_000 + Double(initialParts.attoseconds) / 1e15))
            let startState = try XCTUnwrap(JSONSerialization.jsonObject(with: start) as? [String: Any])
            XCTAssertEqual(startState["width"] as? Int, 1_024)
            XCTAssertEqual(startState["height"] as? Int, 768)
            XCTAssertEqual(startState["oldConnected"] as? Bool, false)
            // Native time is authoritative; webpage timer/rAF starvation cannot
            // extend the 1.8s measurement or hang the observation interval.
            try await Task.sleep(until: nativeStart + .milliseconds(1_800), clock: .continuous)
            let nativeElapsed = ContinuousClock.now - nativeStart
            let result = try await script(view, """
                const p=window.fixtureRAFProbe;p.active=false;
                cancelAnimationFrame(p.frame);clearTimeout(p.timer);p.observer.disconnect();
                const r={frames:p.frames,framesWithinDeadline:p.framesWithinDeadline,timers:p.timers,
                  timersWithinDeadline:p.timersWithinDeadline,mutations:p.mutations,
                  remountElapsedMs:p.remountElapsed===null?null:Math.min(10000,Math.ceil(p.remountElapsed)),
                  remountedWithinDeadline:p.remountElapsed!==null&&p.remountElapsed<=1800,
                  visibilityAtStart:p.visibilityAtStart,visibilityAtEnd:document.visibilityState,
                  hiddenAtStart:p.hiddenAtStart,hiddenAtEnd:document.hidden,width:innerWidth,height:innerHeight,
                  networkResourceCount:performance.getEntriesByType('resource').length};
                if(!document.getElementById('fixture-model')){const b=document.createElement('button');
                  b.id='fixture-model';b.textContent='Synthetic model';document.getElementById('fixture-root').append(b);}
                return r;
                """)
            let page = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
            let parts = nativeElapsed.components
            let nativeMs = Int(Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)
            let stable = view.superview === host && view.window === window && host.superview === root
                && view.frame.size == NSSize(width: 1_024, height: 768)
                && session.documentGeneration(for: id) == generation
            let focusUnchanged = NSApplication.shared.keyWindow === keyWindow
                && keyWindow?.firstResponder === firstResponder
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == foregroundPID
            let exposedWindow = window.isVisible && window.occlusionState.contains(.visible)
            // JS starts after native dispatch. Adding the full acknowledgement
            // latency is a conservative upper bound, never a later deadline.
            let remountedWithinNativeDeadline = (page["remountElapsedMs"] as? Int)
                .map { $0 + initialEvaluationUpperBoundMs <= 1_800 } ?? false
            let record: [String: Any] = ["covered": covered, "deadlineMs": 1_800,
                "initialEvaluationUpperBoundMs": initialEvaluationUpperBoundMs,
                "remountedWithinNativeDeadline": remountedWithinNativeDeadline,
                "nativeElapsedMs": nativeMs, "nativeBefore": nativeBefore,
                "nativeAfter": session.modelDiagnosticSnapshot(tabID: id), "page": page,
                "sameViewHostDocument": stable, "focusUnchanged": focusUnchanged,
                "windowExposed": exposedWindow, "coverOpaque": cover.isOpaque]
            observations.append(record)
            let encoded = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            print("OFFLINE_MODEL_RAF_PROBE " + String(decoding: encoded, as: UTF8.self))
            XCTAssertTrue(stable)
            XCTAssertTrue(focusUnchanged)
            XCTAssertTrue(exposedWindow, "An occluded fixture window cannot distinguish opaque sibling coverage")
            XCTAssertFalse(view.isHiddenOrHasHiddenAncestor)
            XCTAssertEqual(page["networkResourceCount"] as? Int, 0)
            XCTAssertEqual(page["width"] as? Int, 1_024)
            XCTAssertEqual(page["height"] as? Int, 768)
            XCTAssertLessThan(initialEvaluationUpperBoundMs, 1_800)
            XCTAssertGreaterThanOrEqual(nativeMs, 1_800)
            XCTAssertLessThan(nativeMs, 5_000)
        }
        XCTAssertEqual(observations.count, 3)
        XCTAssertTrue(session.humanTabs.isEmpty)
        // Frame/remount outcomes are measurements, not predetermined pass
        // assertions. They do not establish Claude's implementation or cause.
    }

    func testModelPresentationIsRejectedAndKeepsExactViewInPrivateBackingHost() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let backing = EmbeddedModelRenderContainer(session: session)
        session.installModelRenderHost(backing)
        let human = try session.createTab()
        let id = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let model = try XCTUnwrap(session.webView(for: id))
        let generation = session.documentGeneration(for: id)
        let first = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 600))
        let second = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 700))
        XCTAssertThrowsError(try session.presentTab(id, in: first)) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .modelTabPrivate)
        }
        XCTAssertThrowsError(try session.presentTab(id, in: second)) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .modelTabPrivate)
        }
        session.detachPresentedTab(id, from: first)
        session.detachPresentedTab(id, from: second)
        XCTAssertTrue(model.superview === backing)
        XCTAssertTrue(first.subviews.isEmpty)
        XCTAssertTrue(second.subviews.isEmpty)
        XCTAssertEqual(model.frame.size, NSSize(width: 1_024, height: 768))
        XCTAssertTrue(session.webView(for: id) === model)
        XCTAssertEqual(session.documentGeneration(for: id), generation)
        XCTAssertEqual(session.selectedTabID, human)
        XCTAssertNil(session.errorMessage, "Private presentation rejection cannot become a human Browser error")
        XCTAssertEqual(session.humanTabs.map(\.id), [human])
        session.detachPresentedTab(id, from: second)
        XCTAssertTrue(model.superview === backing)
    }

    func testModelDOMFocusAndNavigationPreserveNativeTextFieldEditorAndUnsentSelection() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { session.shutdown(); window.close() }
        let host = EmbeddedModelRenderContainer(session: session)
        host.frame = NSRect(x: 0, y: 0, width: 1_100, height: 800)
        window.contentView = host
        session.installModelRenderHost(host)
        let field = NSTextField(string: "UNSENT human address sentinel")
        field.frame = NSRect(x: 20, y: 20, width: 480, height: 24)
        field.isEditable = true
        field.isSelectable = true
        host.addSubview(field)
        field.selectText(nil)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isFieldEditor, "Exercise the shared editor used by native text fields, not a standalone NSTextView")
        XCTAssertTrue(field.currentEditor() === editor)
        let selectedRange = NSRange(location: 7, length: 5)
        editor.setSelectedRange(selectedRange)
        let sentinel = editor.string
        let keyWindow = NSApplication.shared.keyWindow
        let humanID = try session.createTab()
        let modelID = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let model = try XCTUnwrap(session.webView(for: modelID))

        for document in 0..<3 {
            session.captureModelNativeFocus(tabID: modelID)
            model.loadHTMLString("""
                <!doctype html><title>Field editor fixture \(document)</title>
                <textarea id="model-editor" autofocus></textarea>
                """, baseURL: URL(string: "https://chatgpt.com/"))
            let deadline = ContinuousClock.now + .seconds(10)
            var loaded = false
            while ContinuousClock.now < deadline {
                if !model.isLoading,
                   (try? await script(model, "return !!document.getElementById('model-editor');")) == Data("true".utf8) {
                    loaded = true; break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(loaded)
            session.captureModelNativeFocus(tabID: modelID)
            let domFocused = try await script(model, "document.getElementById('model-editor').focus(); return document.activeElement === document.getElementById('model-editor');")
            XCTAssertEqual(domFocused, Data("true".utf8))
            session.restoreModelNativeFocus(tabID: modelID)
            try await Task.sleep(for: .milliseconds(50))
            let activeEditor = try XCTUnwrap(window.firstResponder as? NSTextView,
                                             "Background DOM focus must preserve the native field's editing owner")
            XCTAssertTrue(activeEditor.isFieldEditor)
            XCTAssertTrue(field.currentEditor() === activeEditor)
            XCTAssertEqual(activeEditor.string, sentinel)
            XCTAssertEqual(field.stringValue, sentinel)
            XCTAssertEqual(activeEditor.selectedRange(), selectedRange)
            XCTAssertEqual(session.selectedTabID, humanID)
            XCTAssertTrue(NSApplication.shared.keyWindow === keyWindow)
        }
    }

    func testModelFocusRestorationPreservesHumanEditsAndSelectionMadeAfterCapture() async throws {
        let fixture = try await makeFieldEditorFocusFixture()
        defer { fixture.session.shutdown(); fixture.window.close() }
        let editor = try XCTUnwrap(fixture.field.currentEditor() as? NSTextView)
        fixture.session.captureModelNativeFocus(tabID: fixture.modelID)
        let latest = "LATEST human input after the asynchronous capture"
        editor.insertText(latest, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        let selection = NSRange(location: 9, length: 8)
        editor.setSelectedRange(selection)
        try await focusModelEditor(fixture.model, session: fixture.session, tabID: fixture.modelID)
        let restored = try XCTUnwrap(fixture.window.firstResponder as? NSTextView)
        XCTAssertTrue(restored.isFieldEditor)
        XCTAssertTrue(fixture.field.currentEditor() === restored)
        XCTAssertEqual(restored.string, latest, "A stale captured buffer cannot overwrite a newer human edit")
        XCTAssertEqual(restored.selectedRange(), selection)
    }

    func testModelFocusRestorationRespectsHumanSwitchToAnotherEditingControl() async throws {
        let fixture = try await makeFieldEditorFocusFixture()
        defer { fixture.session.shutdown(); fixture.window.close() }
        fixture.session.captureModelNativeFocus(tabID: fixture.modelID)
        let other = NSTextField(string: "Human intentionally selected another control")
        other.frame = NSRect(x: 20, y: 60, width: 480, height: 24)
        fixture.host.addSubview(other)
        other.selectText(nil)
        let otherEditor = try XCTUnwrap(other.currentEditor() as? NSTextView)
        let selection = NSRange(location: 6, length: 4)
        otherEditor.setSelectedRange(selection)
        fixture.session.restoreModelNativeFocus(tabID: fixture.modelID)
        XCTAssertTrue(fixture.window.firstResponder === otherEditor,
                      "A restoration request must respect an explicit newer human focus destination")
        // Complete the same asynchronous operation without taking a new native
        // focus receipt: the explicit human destination is the latest owner.
        try await focusModelEditor(fixture.model, session: fixture.session, tabID: fixture.modelID)
        let restored = try XCTUnwrap(fixture.window.firstResponder as? NSTextView)
        XCTAssertTrue(other.currentEditor() === restored)
        XCTAssertNil(fixture.field.currentEditor())
        XCTAssertEqual(restored.string, other.stringValue)
        XCTAssertEqual(restored.selectedRange(), selection)
    }

    func testDetachedCapturedFieldCannotBeRestoredOrMovedIntoAnotherWindow() async throws {
        let fixture = try await makeFieldEditorFocusFixture()
        let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
                                   styleMask: [], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        let otherHost = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        otherWindow.contentView = otherHost
        defer { fixture.session.shutdown(); fixture.window.close(); otherWindow.close() }
        let keyWindow = NSApplication.shared.keyWindow
        fixture.session.captureModelNativeFocus(tabID: fixture.modelID)
        XCTAssertTrue(fixture.window.makeFirstResponder(nil))
        fixture.field.removeFromSuperview()
        XCTAssertNil(fixture.field.window)
        try await focusModelEditor(fixture.model, session: fixture.session, tabID: fixture.modelID)
        XCTAssertNil(fixture.field.currentEditor(), "A detached original field is no longer an admissible focus destination")
        otherHost.addSubview(fixture.field)
        XCTAssertTrue(fixture.field.window === otherWindow)
        try await focusModelEditor(fixture.model, session: fixture.session, tabID: fixture.modelID)
        XCTAssertNil(fixture.field.currentEditor(), "An old focus receipt must not reenter a control now owned by another window")
        XCTAssertFalse(otherWindow.isVisible)
        XCTAssertFalse(otherWindow.isKeyWindow)
        XCTAssertTrue(NSApplication.shared.keyWindow === keyWindow)
    }

    func testSecureNativeFieldReentryPreservesItsBufferAndSelection() async throws {
        let fixture = try await makeFieldEditorFocusFixture(secure: true)
        defer { fixture.session.shutdown(); fixture.window.close() }
        XCTAssertTrue(fixture.field is NSSecureTextField)
        let editor = try XCTUnwrap(fixture.field.currentEditor() as? NSTextView)
        let expected = editor.string
        let selection = NSRange(location: 2, length: 3)
        editor.setSelectedRange(selection)
        fixture.session.captureModelNativeFocus(tabID: fixture.modelID)
        try await focusModelEditor(fixture.model, session: fixture.session, tabID: fixture.modelID)
        let restored = try XCTUnwrap(fixture.window.firstResponder as? NSTextView)
        XCTAssertTrue(fixture.field.currentEditor() === restored)
        // Compare a synthetic fixture value without putting secure text in a
        // failure message or requesting a production plaintext snapshot.
        XCTAssertTrue(restored.string == expected, "The synthetic secure buffer must remain unchanged")
        XCTAssertEqual(restored.selectedRange(), selection)
    }

    private func makeFieldEditorFocusFixture(secure: Bool = false) async throws -> (
        session: EmbeddedBrowserSession, window: NSWindow, host: EmbeddedModelRenderContainer,
        field: NSTextField, modelID: UUID, model: WKWebView
    ) {
        let session = EmbeddedBrowserSession(persistent: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        do {
            let host = EmbeddedModelRenderContainer(session: session)
            host.frame = NSRect(x: 0, y: 0, width: 1_100, height: 800)
            window.contentView = host
            session.installModelRenderHost(host)
            let field: NSTextField = secure ? NSSecureTextField(string: "Synthetic secure fixture buffer")
                : NSTextField(string: "Original unsent human input")
            field.frame = NSRect(x: 20, y: 20, width: 480, height: 24)
            host.addSubview(field)
            let modelID = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
            let model = try XCTUnwrap(session.webView(for: modelID))
            model.loadHTMLString("<!doctype html><textarea id='model-editor'></textarea>",
                                 baseURL: URL(string: "https://chatgpt.com/"))
            let deadline = ContinuousClock.now + .seconds(10)
            var loaded = false
            while ContinuousClock.now < deadline {
                if !model.isLoading,
                   (try? await script(model, "return !!document.getElementById('model-editor');")) == Data("true".utf8) {
                    loaded = true; break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(loaded)
            field.selectText(nil)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertTrue(editor.isFieldEditor)
            XCTAssertTrue(window.firstResponder === editor)
            return (session, window, host, field, modelID, model)
        } catch {
            session.shutdown()
            window.close()
            throw error
        }
    }

    private func focusModelEditor(_ view: WKWebView, session: EmbeddedBrowserSession, tabID: UUID) async throws {
        let focused = try await script(view, "document.getElementById('model-editor').focus(); return document.activeElement === document.getElementById('model-editor');")
        XCTAssertEqual(focused, Data("true".utf8))
        session.restoreModelNativeFocus(tabID: tabID)
        try await Task.sleep(for: .milliseconds(50))
    }

    func testModelCreationSelectionNavigationFailureAndClosePreserveHumanError() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let humanID = try session.createTab()
        let humanView = try XCTUnwrap(session.webView(for: humanID))
        let rejectedURL = try XCTUnwrap(URL(string: "file:///tmp/computa-never-loaded.html"))
        XCTAssertThrowsError(try session.navigate(tabID: humanID, to: rejectedURL))
        let humanError = try XCTUnwrap(session.errorMessage)
        let humanDocument = session.documentGeneration(for: humanID)

        let modelID = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let model = try XCTUnwrap(session.webView(for: modelID))
        XCTAssertEqual(session.humanTabs.map(\.id), [humanID])
        XCTAssertEqual(session.tabs.map(\.id), [humanID, modelID], "Private sessions remain internally owned until verified cleanup")
        XCTAssertEqual(session.selectedTabID, humanID)
        XCTAssertEqual(session.errorMessage, humanError)
        session.selectTab(modelID)
        XCTAssertEqual(session.selectedTabID, humanID)
        XCTAssertEqual(session.errorMessage, humanError)
        XCTAssertThrowsError(try session.presentTab(modelID, in: NSView())) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .modelTabPrivate)
        }
        XCTAssertEqual(session.errorMessage, humanError)

        try session.navigate(tabID: modelID, to: XCTUnwrap(URL(string: "about:blank")))
        XCTAssertEqual(session.errorMessage, humanError, "Starting private navigation cannot clear the selected human's error")
        XCTAssertThrowsError(try session.navigate(tabID: modelID, to: rejectedURL))
        model.navigationDelegate?.webViewWebContentProcessDidTerminate?(model)
        XCTAssertEqual(session.errorMessage, humanError)
        XCTAssertEqual(session.humanTabs.first?.error, humanError)
        XCTAssertTrue(session.tabs.first(where: { $0.id == modelID })?.error?.contains("web content process stopped") == true)
        XCTAssertEqual(session.documentGeneration(for: humanID), humanDocument)
        XCTAssertTrue(session.webView(for: humanID) === humanView)
        XCTAssertNil(humanView.url)

        session.closeTab(modelID)
        XCTAssertEqual(session.selectedTabID, humanID)
        XCTAssertEqual(session.errorMessage, humanError)
        XCTAssertEqual(session.tabs.map(\.id), [humanID])
    }

    func testModelWorkPreservesHumanCreationErrorWithoutAttachingItToHumanTab() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let humanID = try session.createTab()
        let rejectedURL = try XCTUnwrap(URL(string: "file:///tmp/computa-never-loaded.html"))
        XCTAssertThrowsError(try session.createTab(url: rejectedURL))
        let humanError = try XCTUnwrap(session.errorMessage)
        XCTAssertNil(session.humanTabs.first?.error)
        let modelID = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        XCTAssertEqual(session.errorMessage, humanError)
        XCTAssertThrowsError(try session.createModelTab(url: rejectedURL))
        XCTAssertEqual(session.errorMessage, humanError)
        session.selectTab(modelID)
        XCTAssertEqual(session.selectedTabID, humanID)
        XCTAssertEqual(session.errorMessage, humanError)
        session.closeTab(modelID)
        XCTAssertEqual(session.errorMessage, humanError, "Cleanup of a private tab cannot dismiss a separate human action error")
        XCTAssertEqual(session.humanTabs.map(\.id), [humanID])
    }

    func testClosingHumanTabsNeverSelectsARetainedPrivateModelSession() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let first = try session.createTab()
        let model = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let second = try session.createTab()
        session.selectTab(first)
        session.closeTab(first)
        XCTAssertEqual(session.selectedTabID, second, "Selection skips the private model tab between human tabs")
        session.closeTab(second)
        XCTAssertTrue(session.humanTabs.isEmpty)
        XCTAssertEqual(session.tabs.map(\.id), [model])
        XCTAssertNil(session.selectedTabID, "Retained inference cleanup must not expose its website in an empty Browser pane")
        XCTAssertNil(session.errorMessage)
        session.selectTab(model)
        XCTAssertNil(session.selectedTabID)
        XCTAssertNil(session.errorMessage)
        let replacement = try session.createTab()
        XCTAssertEqual(session.selectedTabID, replacement)
        XCTAssertEqual(session.humanTabs.map(\.id), [replacement])
        session.closeTab(model)
        XCTAssertEqual(session.selectedTabID, replacement)
    }

    func testModelRenderHostReplacementPreservesViewsAndShutdownRemovesThem() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let first = EmbeddedModelRenderContainer(session: session)
        let second = EmbeddedModelRenderContainer(session: session)
        session.installModelRenderHost(first)
        let id = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let model = try XCTUnwrap(session.webView(for: id))
        session.installModelRenderHost(second)
        session.installModelRenderHost(first)
        session.installModelRenderHost(second)
        XCTAssertTrue(model.superview === first, "Other WindowGroup updates must preserve the designated live render host")
        first.detach()
        XCTAssertTrue(model.superview === second)
        second.detach()
        XCTAssertNil(model.superview)
        XCTAssertNotNil(session.webView(for: id), "Unmounting a workspace is not authority to destroy a model session")
        session.installModelRenderHost(second)
        XCTAssertTrue(model.superview === second)
        session.shutdown()
        XCTAssertNil(model.superview)
        XCTAssertTrue(second.subviews.isEmpty)
        XCTAssertNil(session.webView(for: id))
    }

    func testModelChangeWaitCancellationKeepsTheOwnedTab() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false)
        try session.installModelChangeSignal(tabID: id, ownerToken: UUID().uuidString,
                                             world: .world(name: "computa-model-test"))
        let revision = try session.modelChangeRevision(for: id)
        let waiter = Task { try await session.waitForModelChange(tabID: id, after: revision, until: .now + .seconds(30)) }
        await Task.yield()
        waiter.cancel()
        do { _ = try await waiter.value; XCTFail("A cancelled wait must fail") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNotNil(session.webView(for: id))
        XCTAssertEqual(try session.modelChangeRevision(for: id), revision)
    }

    func testModelChangeWaitDeadlineAndTabClosureAreDistinct() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false)
        try session.installModelChangeSignal(tabID: id, ownerToken: UUID().uuidString,
                                             world: .world(name: "computa-model-test"))
        let revision = try session.modelChangeRevision(for: id)
        let unchanged = try await session.waitForModelChange(tabID: id, after: revision, until: .now + .milliseconds(25))
        XCTAssertEqual(unchanged, revision, "Only the deadline elapsed; no page change was reported")
        let waiter = Task { try await session.waitForModelChange(tabID: id, after: revision, until: .now + .seconds(30)) }
        await Task.yield()
        session.closeTab(id)
        do { _ = try await waiter.value; XCTFail("Closing the owned tab must wake its waiter") }
        catch { XCTAssertEqual(error as? EmbeddedBrowserSession.Failure, .tabClosed) }
    }

    func testNativeChannelDeadlineCannotInventChangeOrConsumeTheNextWaiter() async throws {
        let channel = EmbeddedModelChangeChannel(ownerToken: UUID().uuidString)
        defer { channel.close() }
        let before = try channel.currentRevision()
        let deadline = ContinuousClock.now + .milliseconds(50)
        let expired = try await channel.wait(after: before, until: deadline)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now, deadline, "A deadline-only wake must never return early")
        XCTAssertEqual(expired, before, "Timer expiry is not a page mutation")
        XCTAssertEqual(try channel.currentRevision(), before)
        let alreadyExpired = try await channel.wait(after: before, until: deadline)
        XCTAssertEqual(alreadyExpired, before)

        let next = Task { try await channel.wait(after: before, until: .now + .seconds(5)) }
        await Task.yield()
        channel.signal()
        let nextRevision = try await next.value
        XCTAssertEqual(nextRevision, before + 1, "An expired wait cannot consume a subsequent real signal")
        XCTAssertEqual(try channel.currentRevision(), before + 1)

        let cancelled = Task { try await channel.wait(after: before + 1, until: .now + .seconds(5)) }
        await Task.yield()
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancellation must terminate its own waiter") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try channel.currentRevision(), before + 1, "Cancelling a waiter must not invent a mutation")

        let afterCancellation = Task { try await channel.wait(after: before + 1, until: .now + .seconds(5)) }
        await Task.yield()
        channel.signal()
        let afterCancellationRevision = try await afterCancellation.value
        XCTAssertEqual(afterCancellationRevision, before + 2,
                       "A cancelled waiter must be removed and resumed only once")
        XCTAssertEqual(try channel.currentRevision(), before + 2)
    }

    func testNativeDOMSignalBatchingDoesNotDependOnWebsiteTimers() async throws {
        let channel = EmbeddedModelChangeChannel(ownerToken: UUID().uuidString)
        let before = try channel.currentRevision()
        for _ in 0..<500 { channel.signalDOMChange() }
        let first = try await channel.wait(after: before, until: .now + .seconds(2))
        XCTAssertEqual(first, before + 1, "A burst produces one native wake")
        let settled = try await channel.wait(after: first, until: .now + .milliseconds(150))
        XCTAssertEqual(settled, first, "The native timer is one-shot, never recurring polling")
        for _ in 0..<500 { channel.signalDOMChange() }
        let second = try await channel.wait(after: first, until: .now + .seconds(2))
        XCTAssertEqual(second, first + 1, "A later actual change starts a fresh batch")
        channel.close()
    }

    func testNativeNavigationSignalBypassesPendingDOMBatch() async throws {
        let channel = EmbeddedModelChangeChannel(ownerToken: UUID().uuidString)
        defer { channel.close() }
        channel.signalDOMChange()
        channel.signal()
        XCTAssertEqual(try channel.currentRevision(), 1, "Native navigation/profile changes wake synchronously")
        let after = try await channel.wait(after: 1, until: .now + .seconds(2))
        XCTAssertEqual(after, 2)
    }

    func testClosingNativeChannelCancelsDOMBatchAndResumesWaiterOnce() async throws {
        let channel = EmbeddedModelChangeChannel(ownerToken: UUID().uuidString)
        let waiting = Task { try await channel.wait(after: 0, until: .now + .seconds(2)) }
        await Task.yield()
        channel.signalDOMChange()
        channel.close()
        do { _ = try await waiting.value; XCTFail("Closed channel must reject the pending read") }
        catch { XCTAssertEqual(error as? EmbeddedBrowserSession.Failure, .tabClosed) }
        channel.signalDOMChange()
        channel.signal()
        XCTAssertThrowsError(try channel.currentRevision())
    }

    func testModelSignalProgressRequiresExactOwnedViewOwnerGenerationAndOpenChannel() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let view = try XCTUnwrap(session.webView(for: id))
        let owner = UUID().uuidString
        let generation = try XCTUnwrap(session.documentGeneration(for: id))
        XCTAssertNil(session.modelSignalProgress(tabID: id, view: view, ownerToken: owner, generation: generation))
        try session.installModelChangeSignal(tabID: id, ownerToken: owner,
            world: WKContentWorld.world(name: "model-progress-exact"), originHost: "chat.qwen.ai")
        XCTAssertNotNil(session.modelSignalProgress(tabID: id, view: view, ownerToken: owner, generation: generation))
        XCTAssertNil(session.modelSignalProgress(tabID: UUID(), view: view, ownerToken: owner, generation: generation))
        XCTAssertNil(session.modelSignalProgress(tabID: id, view: WKWebView(), ownerToken: owner, generation: generation))
        XCTAssertNil(session.modelSignalProgress(tabID: id, view: view, ownerToken: UUID().uuidString, generation: generation))
        XCTAssertNil(session.modelSignalProgress(tabID: id, view: view, ownerToken: owner, generation: UUID()))
        let human = try session.createTab(select: false)
        let humanView = try XCTUnwrap(session.webView(for: human))
        try session.installModelChangeSignal(tabID: human, ownerToken: owner,
            world: WKContentWorld.world(name: "model-progress-human"), originHost: "chat.qwen.ai")
        XCTAssertNil(session.modelSignalProgress(tabID: human, view: humanView, ownerToken: owner,
            generation: try XCTUnwrap(session.documentGeneration(for: human))))
        session.closeTab(id)
        XCTAssertNil(session.modelSignalProgress(tabID: id, view: view, ownerToken: owner, generation: generation))
    }

    func testModelSignalProgressIsReadOnlyNativeMetadataWithClosedPrivacyShape() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let view = try XCTUnwrap(session.webView(for: id))
        let owner = UUID().uuidString
        try session.installModelChangeSignal(tabID: id, ownerToken: owner,
            world: WKContentWorld.world(name: "model-progress-readonly"), originHost: "chat.qwen.ai")
        let generation = try XCTUnwrap(session.documentGeneration(for: id))
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        host.addSubview(view)
        view.isHidden = true
        let revision = try session.modelChangeRevision(for: id)
        let first = try XCTUnwrap(session.modelSignalProgress(tabID: id, view: view, ownerToken: owner, generation: generation))
        let second = try XCTUnwrap(session.modelSignalProgress(tabID: id, view: view, ownerToken: owner, generation: generation))
        XCTAssertEqual(second.received, first.received)
        XCTAssertEqual(second.accepted, first.accepted)
        XCTAssertEqual(second.revision, first.revision)
        XCTAssertEqual(try session.modelChangeRevision(for: id), revision)
        XCTAssertEqual(session.documentGeneration(for: id), generation)
        XCTAssertTrue(second.attached)
        XCTAssertTrue(second.hidden)
        XCTAssertFalse(second.windowPresent)
        XCTAssertFalse(second.visible)
        XCTAssertFalse(second.occluded)
        XCTAssertEqual(Set(Mirror(reflecting: second).children.compactMap(\.label)),
            Set(["received", "accepted", "revision", "saturated", "attached", "hidden", "windowPresent", "visible", "occluded"]))
        XCTAssertTrue(Mirror(reflecting: second).children.allSatisfy { $0.value is Int || $0.value is Bool },
            "No URL, owner, document/body text, provider data or timing enters this snapshot")
        view.removeFromSuperview()
    }

    func testModelSignalProgressClampsRevisionAndMarksSaturationWithoutAdvancingOnRead() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createModelTab(url: XCTUnwrap(URL(string: "about:blank")))
        let view = try XCTUnwrap(session.webView(for: id))
        let owner = UUID().uuidString
        try session.installModelChangeSignal(tabID: id, ownerToken: owner,
            world: WKContentWorld.world(name: "model-progress-cap"), originHost: "chat.qwen.ai")
        let generation = try XCTUnwrap(session.documentGeneration(for: id))
        for _ in 0...UInt16.max { session.notifyModelSessionChange(tabID: id) }
        let nativeRevision = try session.modelChangeRevision(for: id)
        XCTAssertGreaterThan(nativeRevision, UInt64(UInt16.max))
        let progress = try XCTUnwrap(session.modelSignalProgress(tabID: id, view: view, ownerToken: owner, generation: generation))
        XCTAssertEqual(progress.revision, Int(UInt16.max))
        XCTAssertTrue(progress.saturated)
        XCTAssertEqual(progress.received, 0)
        XCTAssertEqual(progress.accepted, 0)
        XCTAssertEqual(try session.modelChangeRevision(for: id), nativeRevision)
    }

    func testModelNotificationHandlerIsPrivateAndAcceptsOnlyItsExactReceipt() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false)
        let humanID = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: id))
        let humanView = try XCTUnwrap(session.webView(for: humanID))
        let token = UUID().uuidString
        let world = WKContentWorld.world(name: "computa-model-test")
        try session.installModelChangeSignal(tabID: id, ownerToken: token, world: world)
        view.loadHTMLString("<p id='ready'>Ready</p>", baseURL: URL(string: "https://chatgpt.com/?temporary-chat=true"))
        let deadline = ContinuousClock.now + .seconds(10)
        var loaded = false
        while ContinuousClock.now < deadline {
            if !view.isLoading, (try? await script(view, "return !!document.getElementById('ready');")) == Data("true".utf8) {
                loaded = true; break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(loaded)
        let hidden = "return !window.webkit?.messageHandlers?.computaChatGPTSignal;"
        let pageHidden = try await script(view, hidden)
        let humanHidden = try await script(humanView, hidden, world: world)
        XCTAssertEqual(pageHidden, Data("true".utf8), "The website page world receives no native handler")
        XCTAssertEqual(humanHidden, Data("true".utf8), "Human tabs receive no model handler")
        // Drain earlier native load/KVO callbacks before recording this receipt.
        await Task.yield()
        let before = try session.modelChangeRevision(for: id)
        let invalid = "window.webkit.messageHandlers.computaChatGPTSignal.postMessage({ownerToken: '\(UUID().uuidString)', kind: 'dom_changed'}); window.webkit.messageHandlers.computaChatGPTSignal.postMessage({ownerToken: '\(token)', kind: 'dom_changed', text: 'not allowed'}); return true;"
        _ = try await script(view, invalid, world: world)
        let ignored = try await session.waitForModelChange(tabID: id, after: before, until: .now + .milliseconds(100))
        XCTAssertEqual(ignored, before)
        _ = try await script(view, "window.webkit.messageHandlers.computaChatGPTSignal.postMessage({ownerToken: '\(token)', kind: 'dom_changed'}); return true;", world: world)
        let after = try await session.waitForModelChange(tabID: id, after: before, until: .now + .seconds(2))
        XCTAssertGreaterThan(after, before)
    }

    func testModelNotificationsPinEachProviderOriginRatherThanTrustingAnotherProvider() async throws {
        for host in ["claude.ai", "gemini.google.com", "chat.groq.com"] {
            let session = EmbeddedBrowserSession(persistent: false)
            defer { session.shutdown() }
            let id = try session.createTab(select: false)
            let view = try XCTUnwrap(session.webView(for: id))
            let token = UUID().uuidString
            let world = WKContentWorld.world(name: "computa-origin-test-\(host)")
            try session.installModelChangeSignal(tabID: id, ownerToken: token, world: world, originHost: host)
            let receipt = "window.webkit.messageHandlers.computaChatGPTSignal.postMessage({ownerToken: '\(token)', kind: 'dom_changed'}); return true;"
            for origin in [host, "chatgpt.com"] {
                view.loadHTMLString("<p id='ready'>Ready</p>", baseURL: URL(string: "https://\(origin)/"))
                let deadline = ContinuousClock.now + .seconds(10)
                var loaded = false
                while ContinuousClock.now < deadline {
                    if !view.isLoading, (try? await script(view, "return document.getElementById('ready')?.textContent;")) == Data("\"Ready\"".utf8) {
                        loaded = true; break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertTrue(loaded)
                // Let native navigation/KVO signals settle; only the fixed
                // private-world DOM receipt is under test below.
                try await Task.sleep(for: .milliseconds(150))
                let before = try session.modelChangeRevision(for: id)
                _ = try await script(view, receipt, world: world)
                let after = try await session.waitForModelChange(tabID: id, after: before, until: .now + .milliseconds(150))
                if origin == host { XCTAssertGreaterThan(after, before) }
                else { XCTAssertEqual(after, before, "Another supported provider cannot wake this provider's session") }
            }
        }
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false)
        for host in ["example.com", "groq.com", "api.groq.com", "chat.groq.com.example.test"] {
            XCTAssertThrowsError(try session.installModelChangeSignal(tabID: id, ownerToken: UUID().uuidString,
                                                                     world: .world(name: "invalid-origin"), originHost: host))
        }
        XCTAssertThrowsError(try session.modelChangeRevision(for: id), "An unsupported origin must not install a channel")
    }

    func testModelDiagnosticsRejectForeignAndLateReceiptsWithoutWakingTheChannel() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false)
        let human = try XCTUnwrap(session.webView(for: session.createTab()))
        let view = try XCTUnwrap(session.webView(for: id))
        let owner = UUID().uuidString, operation = UUID()
        let world = WKContentWorld.world(name: "computa-diagnostic-test")
        try session.installModelChangeSignal(tabID: id, ownerToken: owner, world: world)
        try await loadDiagnosticFixture(view, host: "chatgpt.com")
        try session.beginModelDiagnostic(tabID: id, ownerToken: owner, operationID: operation)
        let hidden = "return !window.webkit?.messageHandlers?.computaModelDiagnostic;"
        let pageHidden = try await script(view, hidden)
        let humanHidden = try await script(human, hidden, world: world)
        XCTAssertEqual(pageHidden, Data("true".utf8))
        XCTAssertEqual(humanHidden, Data("true".utf8))
        let revision = try session.modelChangeRevision(for: id)
        let invalid = """
        const handler = window.webkit.messageHandlers.computaModelDiagnostic;
        const valid = {ownerToken: '\(owner)', operationID: '\(operation.uuidString)', phase: 'first_user_hash'};
        for (const body of [{...valid, ownerToken: '\(UUID().uuidString)'},
          {...valid, operationID: '\(UUID().uuidString)'}, {...valid, phase: 'PRIVATE_RAW_PAGE_CANARY'},
          {...valid, text: 'PRIVATE_RAW_PAGE_CANARY'}, {...valid, operationID: null},
          {ownerToken: valid.ownerToken, phase: valid.phase}]) handler.postMessage(body);
        return true;
        """
        _ = try await script(view, invalid, world: world)
        let rejected = session.modelDiagnosticSnapshot(tabID: id)
        XCTAssertTrue(rejected.contains("phases=not_started"))
        XCTAssertTrue(rejected.contains("diagnosticsReceived=6 diagnosticsAccepted=0 diagnosticRejected=payload"))
        XCTAssertTrue(rejected.contains("generationCurrent=true originCurrent=true"))
        let receipt = "window.webkit.messageHandlers.computaModelDiagnostic.postMessage({ownerToken: '\(owner)', operationID: '\(operation.uuidString)', phase: 'first_user_hash'}); return true;"
        _ = try await script(view, receipt, world: world)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("phases=first_user_hash"))
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("diagnosticsReceived=7 diagnosticsAccepted=1"))
        let after = try await session.waitForModelChange(tabID: id, after: revision, until: .now + .milliseconds(100))
        XCTAssertEqual(after, revision, "Diagnostics cannot wake an inference or authorize an action")
        session.endModelDiagnostic(tabID: id, operationID: UUID())
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("active=true"))
        let next = UUID()
        try session.beginModelDiagnostic(tabID: id, ownerToken: owner, operationID: next)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("diagnosticsReceived=0 diagnosticsAccepted=0 diagnosticRejected=none"))
        XCTAssertEqual(session.modelDiagnosticSnapshot(tabID: id, operationID: operation), "state=superseded")
        session.endModelDiagnostic(tabID: id, operationID: operation)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("active=true"), "Ending an older operation cannot cancel the newer diagnostic")
        _ = try await script(view, receipt, world: world)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("phases=not_started"), "A late callback cannot contaminate the next operation")
        let nextReceipt = receipt.replacingOccurrences(of: operation.uuidString, with: next.uuidString)
        let childFixture = DiagnosticChildFrameFixture()
        view.configuration.userContentController.add(childFixture, name: "fixtureFrame")
        defer { view.configuration.userContentController.removeScriptMessageHandler(forName: "fixtureFrame") }
        // The production delegate must load the frame while its independent
        // native message handler continues to reject child-frame authority.
        let navigationDelegate = view.navigationDelegate
        _ = try await script(view, "const frame = document.createElement('iframe'); frame.srcdoc = '<script>window.webkit.messageHandlers.fixtureFrame.postMessage(\"ready\")<\\/script>'; document.body.appendChild(frame); return true;")
        let childDeadline = ContinuousClock.now + .seconds(5)
        while childFixture.frame == nil, ContinuousClock.now < childDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let frame = try XCTUnwrap(childFixture.frame, "The controlled child frame must actually load")
        XCTAssertNil(session.tabs.first(where: { $0.id == id })?.error)
        _ = try await script(view, nextReceipt, world: world, frame: frame)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("phases=not_started"), "A same-origin child frame has no diagnostic authority")
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("diagnosticRejected=frame"))
        view.navigationDelegate = navigationDelegate
        view.navigationDelegate?.webViewWebContentProcessDidTerminate?(view)
        _ = try await script(view, nextReceipt, world: world)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("phases=not_started"), "A changed generation invalidates the diagnostic operation")
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("generationCurrent=false originCurrent=true"))
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("diagnosticRejected=generation"))
        session.closeTab(id)
        XCTAssertEqual(session.modelDiagnosticSnapshot(tabID: id), "state=closed")
    }

    func testModelDiagnosticsPinOriginsAndBoundPhaseHistoryAndNativeGeometry() async throws {
        for host in ["chatgpt.com", "claude.ai", "gemini.google.com", "chat.groq.com"] {
            let session = EmbeddedBrowserSession(persistent: false)
            defer { session.shutdown() }
            let id = try session.createTab(select: false)
            let view = try XCTUnwrap(session.webView(for: id))
            let owner = UUID().uuidString, world = WKContentWorld.world(name: "computa-diagnostic-\(host)")
            try session.installModelChangeSignal(tabID: id, ownerToken: owner, world: world, originHost: host)
            for origin in [host, "foreign.example.test"] {
                try await loadDiagnosticFixture(view, host: origin)
                let operation = UUID()
                try session.beginModelDiagnostic(tabID: id, ownerToken: owner, operationID: operation)
                let phases = EmbeddedBrowserSession.ModelAdapterPhase.allCases.map(\.rawValue)
                let encoded = try String(decoding: JSONSerialization.data(withJSONObject: phases), as: UTF8.self)
                _ = try await script(view, "for (const phase of \(encoded)) window.webkit.messageHandlers.computaModelDiagnostic.postMessage({ownerToken: '\(owner)', operationID: '\(operation.uuidString)', phase}); return true;", world: world)
                let snapshot = session.modelDiagnosticSnapshot(tabID: id)
                if origin == host {
                    XCTAssertTrue(snapshot.contains("phases=" + phases.suffix(8).joined(separator: ",")))
                    XCTAssertFalse(snapshot.contains("adapter_entry"))
                    XCTAssertTrue(snapshot.contains("diagnosticsReceived=\(phases.count) diagnosticsAccepted=\(phases.count) diagnosticRejected=none"))
                } else {
                    XCTAssertTrue(snapshot.contains("phases=not_started"))
                    XCTAssertTrue(snapshot.contains("diagnosticsReceived=\(phases.count) diagnosticsAccepted=0 diagnosticRejected=origin"))
                    XCTAssertTrue(snapshot.contains("originCurrent=false"))
                }
                XCTAssertLessThan(snapshot.utf8.count, 1_024)
                XCTAssertFalse(snapshot.contains(host))
                XCTAssertFalse(snapshot.contains(owner))
                XCTAssertFalse(snapshot.contains(operation.uuidString))
                XCTAssertFalse(snapshot.contains("PRIVATE_RAW_PAGE_CANARY"))
                session.endModelDiagnostic(tabID: id, operationID: operation)
            }
        }
    }

    func testModelClockUsesNativeDeadlineWhenWebsiteTimersNeverRun() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false), owner = UUID().uuidString, operation = UUID()
        let view = try XCTUnwrap(session.webView(for: id)), world = WKContentWorld.world(name: "computa-clock-test")
        try session.installModelChangeSignal(tabID: id, ownerToken: owner, world: world)
        try await loadDiagnosticFixture(view, host: "chatgpt.com")
        try session.beginModelDiagnostic(tabID: id, ownerToken: owner, operationID: operation)
        let hidden = try await script(view, "return !window.webkit?.messageHandlers?.computaModelClock;")
        XCTAssertEqual(hidden, Data("true".utf8), "The page world has no clock handler")
        _ = try await script(view, "window.webkit.messageHandlers.computaModelDiagnostic.postMessage({ownerToken: '\(owner)', operationID: '\(operation.uuidString)', phase: 'model_wait'}); globalThis.setTimeout = () => { throw new Error('website timer must not run'); }; return true;", world: world)
        let revision = try session.modelChangeRevision(for: id), began = ContinuousClock.now
        let elapsed = try await script(view, "return await window.webkit.messageHandlers.computaModelClock.postMessage({ownerToken: '\(owner)', operationID: '\(operation.uuidString)', milliseconds: 100});", world: world)
        XCTAssertEqual(elapsed, Data("true".utf8))
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - began, .milliseconds(80))
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(2))
        XCTAssertEqual(try session.modelChangeRevision(for: id), revision)
        let snapshot = session.modelDiagnosticSnapshot(tabID: id)
        let ageField = try XCTUnwrap(snapshot.split(separator: " ").first { $0.hasPrefix("phaseAgeMs=") })
        let age = try XCTUnwrap(Int(ageField.dropFirst("phaseAgeMs=".count)))
        XCTAssertGreaterThanOrEqual(age, 80)
        XCTAssertLessThanOrEqual(age, 45_000)
        XCTAssertTrue(snapshot.contains("clocksPending=0"))
        XCTAssertFalse(snapshot.contains(owner))
        XCTAssertFalse(snapshot.contains("PRIVATE_RAW_PAGE_CANARY"))
        session.endModelDiagnostic(tabID: id, operationID: operation)
    }

    func testModelClockRejectsInvalidReceiptsAndCancelsExactlyOnceOnSupersedeAndClose() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false), owner = UUID().uuidString, operation = UUID()
        let view = try XCTUnwrap(session.webView(for: id)), world = WKContentWorld.world(name: "computa-clock-scope-test")
        try session.installModelChangeSignal(tabID: id, ownerToken: owner, world: world)
        try await loadDiagnosticFixture(view, host: "chatgpt.com")
        try session.beginModelDiagnostic(tabID: id, ownerToken: owner, operationID: operation)
        let invalid = """
        const valid = {ownerToken: '\(owner)', operationID: '\(operation.uuidString)', milliseconds: 100};
        const bodies = [-1, 0, 0.5, 10001, true, '100', null].map(milliseconds => ({...valid, milliseconds}));
        bodies.push({...valid, ownerToken: '\(UUID().uuidString)'}, {...valid, operationID: '\(UUID().uuidString)'},
          {...valid, pageText: 'PRIVATE_RAW_PAGE_CANARY'}, {ownerToken: valid.ownerToken, operationID: valid.operationID});
        let rejected = 0;
        for (const body of bodies) {
          try { await window.webkit.messageHandlers.computaModelClock.postMessage(body); }
          catch (error) { if(error.message === 'model_clock_rejected') rejected++; }
        }
        return rejected === bodies.length;
        """
        let invalidRejected = try await script(view, invalid, world: world)
        XCTAssertEqual(invalidRejected, Data("true".utf8))
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("clocksPending=0"))
        _ = try await script(view, "globalThis.clockReplies = 0; for(let index = 0; index < 33; index++) window.webkit.messageHandlers.computaModelClock.postMessage({ownerToken: '\(owner)', operationID: '\(operation.uuidString)', milliseconds: 5000}).then(() => globalThis.clockReplies++, () => globalThis.clockReplies++); return true;", world: world)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("clocksPending=32"), "Pending native clocks are bounded")
        let next = UUID()
        try session.beginModelDiagnostic(tabID: id, ownerToken: owner, operationID: next)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("clocksPending=0"))
        let superseded = try await script(view, "return globalThis.clockReplies;", world: world)
        XCTAssertEqual(superseded, Data("33".utf8))
        _ = try await script(view, "window.webkit.messageHandlers.computaModelClock.postMessage({ownerToken: '\(owner)', operationID: '\(next.uuidString)', milliseconds: 5000}).then(() => globalThis.clockReplies++, () => globalThis.clockReplies++); return true;", world: world)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("clocksPending=1"))
        session.closeTab(id)
        let closed = try await script(view, "return globalThis.clockReplies;", world: world)
        XCTAssertEqual(closed, Data("34".utf8))
        XCTAssertEqual(session.modelDiagnosticSnapshot(tabID: id), "state=closed")
    }

    func testModelClockPinsProviderMainFrameAndDocumentGeneration() async throws {
        for host in ["chatgpt.com", "claude.ai", "gemini.google.com", "chat.groq.com"] {
            let session = EmbeddedBrowserSession(persistent: false)
            defer { session.shutdown() }
            let id = try session.createTab(select: false), owner = UUID().uuidString
            let view = try XCTUnwrap(session.webView(for: id)), world = WKContentWorld.world(name: "computa-clock-origin-\(host)")
            try session.installModelChangeSignal(tabID: id, ownerToken: owner, world: world, originHost: host)
            for origin in [host, "foreign.example.test"] {
                try await loadDiagnosticFixture(view, host: origin)
                let operation = UUID()
                try session.beginModelDiagnostic(tabID: id, ownerToken: owner, operationID: operation)
                let receipt = "try { await window.webkit.messageHandlers.computaModelClock.postMessage({ownerToken: '\(owner)', operationID: '\(operation.uuidString)', milliseconds: 1}); return 'expired'; } catch(error) { return error.message; }"
                let result = try await script(view, receipt, world: world)
                XCTAssertEqual(result, Data("\"\(origin == host ? "expired" : "model_clock_rejected")\"".utf8))
                session.endModelDiagnostic(tabID: id, operationID: operation)
            }
        }
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab(select: false), owner = UUID().uuidString, operation = UUID()
        let view = try XCTUnwrap(session.webView(for: id)), world = WKContentWorld.world(name: "computa-clock-frame-test")
        let human = try XCTUnwrap(session.webView(for: session.createTab()))
        try session.installModelChangeSignal(tabID: id, ownerToken: owner, world: world)
        let humanHidden = try await script(human, "return !window.webkit?.messageHandlers?.computaModelClock;", world: world)
        XCTAssertEqual(humanHidden, Data("true".utf8))
        try await loadDiagnosticFixture(view, host: "chatgpt.com")
        try session.beginModelDiagnostic(tabID: id, ownerToken: owner, operationID: operation)
        let receipt = "try { await window.webkit.messageHandlers.computaModelClock.postMessage({ownerToken: '\(owner)', operationID: '\(operation.uuidString)', milliseconds: 100}); return 'expired'; } catch(error) { return error.message; }"
        let childFixture = DiagnosticChildFrameFixture()
        view.configuration.userContentController.add(childFixture, name: "fixtureFrame")
        defer { view.configuration.userContentController.removeScriptMessageHandler(forName: "fixtureFrame") }
        let navigationDelegate = view.navigationDelegate
        _ = try await script(view, "const frame = document.createElement('iframe'); frame.srcdoc = '<script>window.webkit.messageHandlers.fixtureFrame.postMessage(\"ready\")<\\/script>'; document.body.appendChild(frame); return true;")
        let deadline = ContinuousClock.now + .seconds(5)
        while childFixture.frame == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        let frame = try XCTUnwrap(childFixture.frame)
        XCTAssertNil(session.tabs.first(where: { $0.id == id })?.error)
        let childResult = try await script(view, receipt, world: world, frame: frame)
        XCTAssertEqual(childResult, Data("\"model_clock_rejected\"".utf8))
        _ = try await script(view, "globalThis.clockResult = null; window.webkit.messageHandlers.computaModelClock.postMessage({ownerToken: '\(owner)', operationID: '\(operation.uuidString)', milliseconds: 100}).then(() => globalThis.clockResult = 'expired', error => globalThis.clockResult = error.message); return true;", world: world)
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("clocksPending=1"))
        view.navigationDelegate = navigationDelegate
        view.navigationDelegate?.webViewWebContentProcessDidTerminate?(view)
        try await Task.sleep(for: .milliseconds(150))
        let staleReply = try await script(view, "return globalThis.clockResult;", world: world)
        XCTAssertEqual(staleReply, Data("\"model_clock_cancelled\"".utf8))
        let staleReceipt = try await script(view, receipt, world: world)
        XCTAssertEqual(staleReceipt, Data("\"model_clock_rejected\"".utf8))
        XCTAssertTrue(session.modelDiagnosticSnapshot(tabID: id).contains("clocksPending=0"))
    }

    private func loadDiagnosticFixture(_ view: WKWebView, host: String) async throws {
        view.loadHTMLString("<p id='ready'>PRIVATE_RAW_PAGE_CANARY</p>", baseURL: URL(string: "https://\(host)/"))
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if !view.isLoading, (try? await script(view, "return !!document.getElementById('ready');")) == Data("true".utf8) {
                try await Task.sleep(for: .milliseconds(150))
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("The local diagnostic fixture did not load")
    }

    private func script(_ view: WKWebView, _ body: String, world: WKContentWorld = .page, frame: WKFrameInfo? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(body, arguments: [:], in: frame, in: world) { result in
                switch result {
                case .success(let value):
                    do { continuation.resume(returning: try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)) }
                    catch { continuation.resume(throwing: error) }
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }

    func testProcessTerminationReportsRecoverableErrorWithoutReloadingOrNewTab() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        let id = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: id))
        let previousDocument = session.tabs[0].documentID
        view.navigationDelegate?.webViewWebContentProcessDidTerminate?(view)
        XCTAssertNotEqual(previousDocument, session.tabs[0].documentID)
        XCTAssertTrue(session.tabs[0].error?.contains("Reload this tab to recover; no action was replayed") == true)
        XCTAssertEqual(session.errorMessage, session.tabs[0].error)
        XCTAssertFalse(session.tabs[0].isLoading)
        XCTAssertNil(view.url)
        XCTAssertEqual(session.tabs.map(\.id), [id])
    }

    func testShutdownIsIdempotentAndSessionCannotBeReused() throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let id = try session.createTab()
        session.shutdown()
        session.shutdown()
        XCTAssertTrue(session.tabs.isEmpty)
        XCTAssertNil(session.selectedTabID)
        XCTAssertNil(session.webView(for: id))
        XCTAssertThrowsError(try session.createTab()) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .sessionClosed)
        }
        XCTAssertThrowsError(try session.navigate(tabID: id, to: URL(string: "about:blank")!)) {
            XCTAssertEqual($0 as? EmbeddedBrowserSession.Failure, .sessionClosed)
        }
    }

    func testClosedWebViewIsReleasedAfterCallbacksDrain() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        defer { session.shutdown() }
        weak var releasedView: WKWebView?
        try autoreleasepool {
            let id = try session.createTab()
            releasedView = session.webView(for: id)
            XCTAssertNotNil(releasedView)
            session.closeTab(id)
        }
        for _ in 0..<40 where releasedView != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(releasedView, "Closed tabs must not stay retained by the browser owner, observers or delegates")
    }

    func testAppShutdownReleasesAllOwnedTabs() async throws {
        let session = EmbeddedBrowserSession(persistent: false)
        let state = AppState(tasks: [], preferences: isolatedTestPreferences(), browserSession: session)
        _ = try session.createTab()
        _ = try session.createTab()
        _ = await state.shutdownRuntime()
        XCTAssertTrue(session.tabs.isEmpty)
        XCTAssertThrowsError(try session.createTab())
    }

    func testAddressNormalizationAddsHTTPSAndPreservesExplicitWebAddresses() throws {
        for (input, expected) in [
            ("example.com", "https://example.com"),
            ("  https://example.com/path?q=1  ", "https://example.com/path?q=1"),
            ("localhost:5181", "https://localhost:5181"),
            ("example.com:443/path?q=1", "https://example.com:443/path?q=1"),
            ("example.com?hello=world", "https://example.com?hello=world"),
            ("example.com/?next=https://example.org", "https://example.com/?next=https://example.org"),
            ("[::1]:5181", "https://[::1]:5181"),
            ("http://127.0.0.1:5181", "http://127.0.0.1:5181"),
            ("about:blank", "about:blank"),
        ] {
            XCTAssertEqual(try EmbeddedBrowserURLPolicy.normalize(input).absoluteString, expected)
        }
    }

    func testAddressNormalizationSearchesWordsAndEncodesQueriesWithoutLosingCharacters() throws {
        for input in ["hello", "search for papers", "site:example.com", "site:example.com cats", "Rust: ownership guide", "compare https://example.com and https://example.org", "C++ & Swift #1", "café 東京", "  two words  "] {
            let url = try EmbeddedBrowserURLPolicy.normalize(input)
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "www.google.com")
            XCTAssertEqual(url.path, "/search")
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                           [URLQueryItem(name: "q", value: input.trimmingCharacters(in: .whitespacesAndNewlines))])
        }
        XCTAssertTrue(try EmbeddedBrowserURLPolicy.normalize("C++ & Swift #1").absoluteString.contains("C%2B%2B"))
    }

    func testAddressNormalizationStillRejectsExternalSchemesAndInvalidAddresses() throws {
        for input in ["", "  ", "javascript:alert(1)", "javascript:alert('hello world')", "file:///tmp/test", "data:text/html,x", "mailto:user@example.com", "about:config", "https://user:secret@example.com", "https://", "https://example.com:70000", "example.com:abc"] {
            XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.normalize(input), input)
        }
    }

    func testSrcdocNavigationRequiresSubframeWithinValidWebDocument() throws {
        let srcdoc = try XCTUnwrap(URL(string: "about:srcdoc"))
        for parent in ["https://example.test/", "http://localhost:5181/"] {
            let document = try XCTUnwrap(URL(string: parent))
            XCTAssertNoThrow(try EmbeddedBrowserURLPolicy.validateNavigation(srcdoc, isMainFrame: false, mainDocumentURL: document))
            XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.validateNavigation(srcdoc, isMainFrame: true, mainDocumentURL: document))
        }
        for parent in [nil, "about:blank", "file:///tmp/page.html", "https://user:secret@example.test/", "https://example.test:70000/"] as [String?] {
            XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.validateNavigation(srcdoc, isMainFrame: false, mainDocumentURL: parent.flatMap(URL.init(string:))))
        }
        XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.validate(srcdoc))
        XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.normalize("about:srcdoc"))
        for address in ["about:srcdoc#other", "about:config", "file:///tmp/page.html", "javascript:alert(1)", "data:text/html,hello", "custom:page"] {
            XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.validateNavigation(XCTUnwrap(URL(string: address)), isMainFrame: false, mainDocumentURL: URL(string: "https://example.test/")))
        }
        XCTAssertNoThrow(try EmbeddedBrowserURLPolicy.validateNavigation(XCTUnwrap(URL(string: "https://example.test/path")), isMainFrame: true, mainDocumentURL: nil))
    }

    func testNavigationRejectionDiagnosticsNeverIncludePageOrCredentialData() {
        let inputs = ["about:srcdoc": "about_srcdoc", "about:blank": "about_blank", "about:config": "about_other",
                      "blob:https://example.com/private-identifier": "blob", "data:text/html,private-content": "data",
                      "file:///private/name": "file", "javascript:secret()": "javascript",
                      "https://user:password@example.com/private?token=secret": "https", "custom:secret": "other"]
        XCTAssertEqual(EmbeddedBrowserURLPolicy.diagnosticAddressKind(nil), "missing")
        for (input, expected) in inputs {
            XCTAssertEqual(EmbeddedBrowserURLPolicy.diagnosticAddressKind(URL(string: input)), expected)
        }
    }

    func testWebsiteNavigationDoesNotUseSearchFallback() throws {
        for input in ["javascript:alert(1)", "file:///tmp/test", "data:text/html,x", "custom:search"] {
            XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.validate(XCTUnwrap(URL(string: input))), input)
        }
    }
}

@MainActor
private final class ModelNavigationDiagnosticFixture: NSObject, WKNavigationDelegate {
    let delegate: any WKNavigationDelegate
    let snapshot: () -> EmbeddedBrowserSession.ModelNavigationDiagnostic?
    var provisional: EmbeddedBrowserSession.ModelNavigationDiagnostic?
    var committed: EmbeddedBrowserSession.ModelNavigationDiagnostic?
    var finished: EmbeddedBrowserSession.ModelNavigationDiagnostic?

    init(delegate: any WKNavigationDelegate, snapshot: @escaping () -> EmbeddedBrowserSession.ModelNavigationDiagnostic?) {
        self.delegate = delegate
        self.snapshot = snapshot
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        delegate.webView?(webView, didStartProvisionalNavigation: navigation)
        provisional = snapshot()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        delegate.webView?(webView, didCommit: navigation)
        committed = snapshot()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        delegate.webView?(webView, didFinish: navigation)
        finished = snapshot()
    }
}

@MainActor
private final class DiagnosticChildFrameFixture: NSObject, WKScriptMessageHandler {
    var frame: WKFrameInfo?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if !message.frameInfo.isMainFrame, message.body as? String == "ready" { frame = message.frameInfo }
    }
}

@MainActor
private final class ModelRAFProbePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ModelRAFProbeCover: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}
