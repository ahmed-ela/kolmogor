import AppKit
import Foundation
import Observation
import OSLog
import WebKit

@MainActor @Observable
final class EmbeddedBrowserTab: Identifiable {
    let id: UUID
    // The privileged sidebar receives this display handle, never a browser-tool target ID.
    let workspaceID: UUID
    fileprivate var isDormant = false
    fileprivate(set) var addingChatGPTAccount = false
    fileprivate(set) var phonePasskey: PhonePasskeyRequest?
    fileprivate(set) var phoneSignInArmed = false
    fileprivate(set) var phoneSignInMessage: String?
    #if KOLMOGOR_CHATGPT_BROWSER
    fileprivate(set) var phoneVerification: ChatGPTWorkspaceBrowser?
    #endif
    // A workspace-only browser has no WebKit entry, broker handle, or URL.
    let isChatGPTWorkspace: Bool
    #if KOLMOGOR_CHATGPT_BROWSER
    @ObservationIgnored private var workspaceBrowser: ChatGPTWorkspaceBrowser?
    var chatGPTBrowser: ChatGPTWorkspaceBrowser {
        if let workspaceBrowser { return workspaceBrowser }
        let browser = ChatGPTWorkspaceBrowser { [weak self] canGoBack in
            self?.canGoBack = canGoBack
        }
        workspaceBrowser = browser
        return browser
    }
    fileprivate func closeChatGPTBrowser() { workspaceBrowser?.close() }
    #endif
    // Only human zoom commands change this value; it follows the tab across view replacement.
    fileprivate var userPageZoom: CGFloat = 1
    let isPopup: Bool
    fileprivate var popupDocumentURL: URL?
    var pinIsTemporary: Bool { isPopup && (setupProvider != nil || cliSignInRoute != nil || popupDocumentURL == nil) }
    let requestsMobileSite: Bool
    fileprivate let kimiProfileID: UUID?
    fileprivate(set) var setupProvider: EmbeddedWebModelTransport.Provider?
    fileprivate(set) var cliSignInRoute: String?
    fileprivate(set) var cliSignInName: String?
    fileprivate(set) var cliSignInLaunchURL: URL?
    fileprivate(set) var favicon: Data?
    fileprivate var pendingFaviconGeneration: UUID?
    var isFaviconLoading: Bool { isLoading || pendingFaviconGeneration == documentGeneration }
    fileprivate(set) var title = "New tab"
    fileprivate(set) var url: URL?
    fileprivate(set) var isLoading = false
    fileprivate(set) var isBorrowedForRendering = false
    fileprivate(set) var canGoBack = false
    fileprivate(set) var canGoForward = false
    fileprivate(set) var documentID = UUID()
    /// Invalidates full-document navigation receipts; SPA route changes preserve it.
    fileprivate(set) var documentGeneration = UUID()
    fileprivate(set) var siteConnection = BrowserSiteConnection.unknown
    fileprivate(set) var error: String?
    fileprivate(set) var isWebInspectorEnabled = false
    fileprivate(set) var isWebInspectorAvailable = false
    fileprivate(set) var savedLoginOrigin: String?
    fileprivate(set) var savedLoginAccounts: [String] = []
    fileprivate(set) var hasLoginForm = false
    fileprivate(set) var dismissedCookieBannerCount = 0

    fileprivate init(id: UUID = UUID(), workspaceID: UUID = UUID(), isPopup: Bool = false, kimiProfileID: UUID? = nil,
                     requestsMobileSite: Bool = false, isChatGPTWorkspace: Bool = false) {
        self.isChatGPTWorkspace = isChatGPTWorkspace
        self.workspaceID = workspaceID
        self.requestsMobileSite = requestsMobileSite
        self.id = id; self.isPopup = isPopup; self.kimiProfileID = kimiProfileID
    }
}

/// Browser views are independent of the privileged Octane UI WebView.
/// Hidden human views detach unless an active tool binding leases rendering.
/// Rendering leases never transfer tab ownership or presentation authority.
/// Only close/shutdown destroys either session.
@MainActor @Observable
final class EmbeddedBrowserSession {
    enum Failure: Error, LocalizedError, Equatable {
        case tabLimit(Int)
        case popupLimit(Int)
        case tabClosed
        case sessionClosed
        case modelTabPrivate
        case modelPopupUnsupported
        case toolPopupUnsupported
        case popupProfileMismatch
        case kimiProfileUnavailable
        case inspectionUnavailable, cookieMaintenancePending

        var errorDescription: String? {
            switch self {
            case .tabLimit(let limit): "All \(limit) agent browser slots are in use. Try again when another agent page finishes."
            case .popupLimit(let limit): "There are already \(limit) open pop-ups. Close one before opening another."
            case .tabClosed: "That browser tab is no longer open."
            case .sessionClosed: "This browser session has ended."
            case .modelTabPrivate: "Model sessions run privately in the background. Open a regular browser tab to visit the website."
            case .modelPopupUnsupported: "Pop-up windows are not enabled for model inference pages."
            case .toolPopupUnsupported: "This task tab cannot open an unowned pop-up. Open the observed destination with the browser tools."
            case .popupProfileMismatch: "The requested pop-up did not preserve this browser's sign-in profile."
            case .kimiProfileUnavailable: "The dedicated Kimi sign-in profile could not be verified."
            case .inspectionUnavailable: "Web Inspector is unavailable for this tab while a task owns or uses it."
            case .cookieMaintenancePending: "The browser profile is completing a local maintenance operation."
            }
        }
    }

    struct PendingLoginSave: Identifiable {
        let id = UUID()
        let tabID: UUID
        let origin: String
        let username: String
        let password: String
        let isUpdate: Bool
    }

    private(set) var autofillPromptTabID: UUID?
    private(set) var pendingLoginSave: PendingLoginSave?
    @ObservationIgnored var savedLoginsVaultOverrideForTesting: BrowserSavedLogins?
    let downloads: BrowserDownloadManager
    #if DEBUG
    @ObservationIgnored var presentFilePicker: BrowserFilePicker.Present = BrowserFilePicker.present
    #else
    let presentFilePicker: BrowserFilePicker.Present = BrowserFilePicker.present
    #endif
    @ObservationIgnored private var pendingHumanFocusTabID: UUID?
    @ObservationIgnored private var dismissedAutofillDocuments: [UUID: UUID] = [:]
    @ObservationIgnored private var rememberedLoginUsernames: [UUID: (origin: String, username: String)] = [:]
    private var neverSaveOriginsInMemory: Set<String> = []
    private(set) var siteCookiePolicies: [String: BrowserCookiePolicy] = [:]
    private(set) var cookieBannerOptOutHosts: Set<String> = []
    @ObservationIgnored private var humanCookieRuleList: WKContentRuleList?
    @ObservationIgnored private var cookieRuleListStore: WKContentRuleListStore?
    @ObservationIgnored private var cookieRuleListTempDirectory: URL?
    @ObservationIgnored private var cookieRuleCompilationTask: Task<Void, Never>?
    @ObservationIgnored private var cookieRuleCompilationGeneration: UInt64 = 0
    private static let maxStoredCookiePolicies = 512

    var savedLoginsVault: BrowserSavedLogins? {
        savedLoginsVaultOverrideForTesting ?? workspaceProfileID.map(BrowserSavedLogins.forProfile)
    }

    private var neverSaveOriginsKey: String? {
        guard let profile = workspaceProfileID ?? profileID else { return nil }
        return "Computa.BrowserSavedLogins.NeverSave.v1." + profile.uuidString
    }

    private var siteCookiePoliciesKey: String? {
        guard let profile = workspaceProfileID ?? profileID else { return nil }
        return "Computa.EmbeddedBrowser.SiteCookiePolicies.v1." + profile.uuidString
    }

    private var cookieBannerOptOutKey: String? {
        guard let profile = workspaceProfileID ?? profileID else { return nil }
        return "Computa.EmbeddedBrowser.CookieBannerOptOutHosts.v1." + profile.uuidString
    }

    func isNeverSaveOrigin(_ origin: String) -> Bool {
        if neverSaveOriginsInMemory.contains(origin) { return true }
        guard let key = neverSaveOriginsKey else { return false }
        let saved = defaults.stringArray(forKey: key) ?? []
        return saved.contains(origin)
    }

    private func addNeverSaveOrigin(_ origin: String) {
        neverSaveOriginsInMemory.insert(origin)
        guard let key = neverSaveOriginsKey else { return }
        var saved = defaults.stringArray(forKey: key) ?? []
        if !saved.contains(origin) {
            saved.append(origin)
            defaults.set(saved, forKey: key)
        }
    }

    func refreshSavedLogins(for tabID: UUID) {
        guard let entry = entries[tabID], !entry.isModelOwned, !entry.isToolOwned else { return }
        guard entry.view.hasOnlySecureContent,
              let origin = BrowserSavedLogins.origin(for: entry.view.url),
              let vault = savedLoginsVault else {
            entry.tab.savedLoginOrigin = nil
            entry.tab.savedLoginAccounts = []
            if autofillPromptTabID == tabID { autofillPromptTabID = nil }
            return
        }
        let accounts = (try? vault.accounts(for: origin)) ?? []
        entry.tab.savedLoginOrigin = origin
        entry.tab.savedLoginAccounts = accounts
        if accounts.isEmpty && autofillPromptTabID == tabID {
            autofillPromptTabID = nil
        }
    }

    func refreshSavedLogins(forOrigin origin: String) {
        for (id, entry) in entries where !entry.isModelOwned && !entry.isToolOwned {
            if BrowserSavedLogins.origin(for: entry.view.url) == origin || entry.tab.savedLoginOrigin == origin {
                refreshSavedLogins(for: id)
            }
        }
    }

    func requestAutofillPrompt(for tabID: UUID) {
        guard let entry = entries[tabID], !entry.isModelOwned, !entry.isToolOwned else { return }
        refreshSavedLogins(for: tabID)
        guard !entry.tab.savedLoginAccounts.isEmpty else { return }
        dismissedAutofillDocuments.removeValue(forKey: tabID)
        autofillPromptTabID = tabID
    }

    func dismissAutofillPrompt(for tabID: UUID, suppressForDocument: Bool = true) {
        if autofillPromptTabID == tabID { autofillPromptTabID = nil }
        if suppressForDocument, let docID = entries[tabID]?.tab.documentID {
            dismissedAutofillDocuments[tabID] = docID
        }
    }

    @discardableResult
    func fillSavedLogin(account: String, in tabID: UUID) async -> String? {
        guard let entry = entries[tabID], !entry.isModelOwned, !entry.isToolOwned,
              let vault = savedLoginsVault,
              entry.view.hasOnlySecureContent,
              let origin = BrowserSavedLogins.origin(for: entry.view.url) else {
            return BrowserSavedLogins.Failure.changed.localizedDescription
        }
        let page = BrowserLoginControls.Page(tabID: tabID, document: entry.tab.documentID, origin: origin, view: entry.view)
        do {
            try await BrowserLoginControls.fillAccount(account, on: page, vault: vault)
            dismissAutofillPrompt(for: tabID, suppressForDocument: true)
            focusPageAfterEditing(tabID)
            return nil
        } catch {
            return (error as? BrowserSavedLogins.Failure)?.localizedDescription ?? "Couldn’t fill saved login on this page."
        }
    }

    @discardableResult
    func savePendingLogin(username: String) -> String? {
        guard let pending = pendingLoginSave, let vault = savedLoginsVault else { return nil }
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try vault.saveLogin(username: trimmed, password: pending.password, for: pending.origin)
            pendingLoginSave = nil
            refreshSavedLogins(forOrigin: pending.origin)
            return nil
        } catch {
            return (error as? BrowserSavedLogins.Failure)?.localizedDescription ?? "Couldn’t save login to Keychain."
        }
    }

    func dismissPendingLoginSave() {
        pendingLoginSave = nil
    }

    func neverSavePendingLoginOrigin() {
        guard let pending = pendingLoginSave else { return }
        addNeverSaveOrigin(pending.origin)
        pendingLoginSave = nil
    }

    /// Bind site controls to the settled document in an ordinary human tab, not
    /// to an address currently being typed, a model page, or a previous origin.
    func siteDocument(tabID: UUID) -> BrowserSiteDocument? {
        guard let entry = entries[tabID], entry.isAvailableToBrowserTools, !entry.isToolOwned,
              !entry.tab.isLoading, !entry.view.isLoading, entry.tab.error == nil,
              entry.recoveryCommittedGeneration == entry.tab.documentGeneration,
              let url = entry.view.url, url == entry.tab.url else { return nil }
        return BrowserSiteDocument(tabID: tabID, documentID: entry.tab.documentID, url: url)
    }

    func setSitePasswordPrompts(_ enabled: Bool, for site: BrowserSiteDocument) {
        guard siteDocument(tabID: site.tabID) == site, let entry = entries[site.tabID],
              entry.tab.siteConnection == .secure, let origin = BrowserSavedLogins.origin(for: site.url) else { return }
        if enabled {
            if let key = neverSaveOriginsKey {
                defaults.set((defaults.stringArray(forKey: key) ?? []).filter { $0 != origin }, forKey: key)
            }
            neverSaveOriginsInMemory.remove(origin)
        } else {
            addNeverSaveOrigin(origin)
            if pendingLoginSave?.origin == origin { pendingLoginSave = nil }
        }
    }

    func siteDataSummary(for site: BrowserSiteDocument) async -> [String]? {
        guard siteDocument(tabID: site.tabID) == site, let entry = entries[site.tabID] else { return nil }
        // Read only WebKit's category names and group domains; never cookie or storage contents.
        let types = BrowserSiteDocument.dataTypes
        let records = await entry.view.configuration.websiteDataStore.dataRecords(ofTypes: Set(types.keys))
        guard !Task.isCancelled, siteDocument(tabID: site.tabID) == site else { return nil }
        return records.filter { site.includesDataGroup($0.displayName) }.map { record in
            record.displayName + ": " + Set(record.dataTypes.compactMap { types[$0] }).sorted().joined(separator: ", ")
        }.sorted()
    }

    func cookiePolicy(for host: String) -> BrowserCookiePolicy {
        guard let normalized = BrowserCookieRules.normalizedHost(host) else { return .defaultPolicy }
        return siteCookiePolicies[normalized] ?? .defaultPolicy
    }

    func setCookiePolicy(_ policy: BrowserCookiePolicy, for site: BrowserSiteDocument) {
        guard !isShutdown, siteDocument(tabID: site.tabID) == site,
              let host = BrowserCookieRules.normalizedHost(site.host) else { return }
        if policy == .defaultPolicy {
            siteCookiePolicies.removeValue(forKey: host)
        } else {
            if siteCookiePolicies[host] == nil, siteCookiePolicies.count >= Self.maxStoredCookiePolicies,
               let evicted = siteCookiePolicies.keys.min() {
                siteCookiePolicies.removeValue(forKey: evicted)
            }
            siteCookiePolicies[host] = policy
        }
        persistSiteCookiePolicies()
        scheduleHumanCookieRuleListCompilation()
    }

    func blocksCookieBanners(for host: String) -> Bool {
        guard let normalized = BrowserCookieRules.normalizedHost(host) else { return true }
        return !cookieBannerOptOutHosts.contains(normalized)
    }

    func setBlocksCookieBanners(_ enabled: Bool, for site: BrowserSiteDocument) {
        guard !isShutdown, siteDocument(tabID: site.tabID) == site,
              let host = BrowserCookieRules.normalizedHost(site.host) else { return }
        if enabled {
            cookieBannerOptOutHosts.remove(host)
        } else {
            if !cookieBannerOptOutHosts.contains(host),
               cookieBannerOptOutHosts.count >= Self.maxStoredCookiePolicies,
               let evicted = cookieBannerOptOutHosts.min() {
                cookieBannerOptOutHosts.remove(evicted)
            }
            cookieBannerOptOutHosts.insert(host)
        }
        persistCookieBannerOptOutHosts()
        applyHumanCookieBannerScriptToOpenTabs()
        scheduleHumanCookieRuleListCompilation()
    }

    func clearSiteData(for site: BrowserSiteDocument) async -> Bool {
        guard !isShutdown, siteDocument(tabID: site.tabID) == site, let entry = entries[site.tabID] else { return false }
        let types = Set(BrowserSiteDocument.dataTypes.keys)
        let records = await entry.view.configuration.websiteDataStore.dataRecords(ofTypes: types)
        guard !Task.isCancelled, !isShutdown, siteDocument(tabID: site.tabID) == site else { return false }
        let matching = records.filter { site.includesDataGroup($0.displayName) }
        guard !matching.isEmpty else { return false }
        await entry.view.configuration.websiteDataStore.removeData(ofTypes: types, for: matching)
        return true
    }

    func waitForHumanCookieRuleListCompilation() async {
        await cookieRuleCompilationTask?.value
    }

    var hasCompiledHumanCookieRuleList: Bool { humanCookieRuleList != nil }

    func hasHumanCookieRuleListInstalled(tabID: UUID) -> Bool {
        entries[tabID]?.hasHumanCookieRuleList == true
    }

    func hasCookieBannerScriptInstalled(tabID: UUID) -> Bool {
        guard let entry = entries[tabID] else { return false }
        if entry.cookieConsentUserScript != nil { return true }
        if let openerID = entry.popupOpenerTabID {
            return entries[openerID]?.cookieConsentUserScript != nil
        }
        return false
    }

    private func loadSiteCookiePolicies() {
        if let key = siteCookiePoliciesKey,
           let saved = defaults.dictionary(forKey: key) as? [String: String] {
            var loaded: [String: BrowserCookiePolicy] = [:]
            for (rawHost, rawPolicy) in saved.sorted(by: { $0.key < $1.key }) {
                guard loaded.count < Self.maxStoredCookiePolicies,
                      let host = BrowserCookieRules.normalizedHost(rawHost),
                      let policy = BrowserCookiePolicy(rawValue: rawPolicy),
                      policy != .defaultPolicy else { continue }
                loaded[host] = policy
            }
            siteCookiePolicies = loaded
        }
        if let key = cookieBannerOptOutKey,
           let saved = defaults.stringArray(forKey: key) {
            var optOuts = Set<String>()
            for rawHost in saved.sorted() {
                guard optOuts.count < Self.maxStoredCookiePolicies,
                      let host = BrowserCookieRules.normalizedHost(rawHost) else { continue }
                optOuts.insert(host)
            }
            cookieBannerOptOutHosts = optOuts
        }
    }

    private func persistSiteCookiePolicies() {
        guard let key = siteCookiePoliciesKey else { return }
        if siteCookiePolicies.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(siteCookiePolicies.mapValues(\.rawValue), forKey: key)
        }
    }

    private func persistCookieBannerOptOutHosts() {
        guard let key = cookieBannerOptOutKey else { return }
        if cookieBannerOptOutHosts.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(cookieBannerOptOutHosts.sorted(), forKey: key)
        }
    }

    private func resolvedCookieRuleListStore() -> WKContentRuleListStore? {
        if let existing = cookieRuleListStore { return existing }
        if persistent {
            let store = WKContentRuleListStore.default()
            cookieRuleListStore = store
            return store
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KolmogorCookieRules-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        cookieRuleListTempDirectory = tempDir
        let store = WKContentRuleListStore(url: tempDir)
        cookieRuleListStore = store
        return store
    }

    private func scheduleHumanCookieRuleListCompilation() {
        guard !isShutdown, let store = resolvedCookieRuleListStore() else { return }
        cookieRuleCompilationGeneration &+= 1
        let generation = cookieRuleCompilationGeneration
        let encoded = BrowserCookieRules.encodedRuleList(
            policies: siteCookiePolicies,
            cookieBannerOptOutHosts: cookieBannerOptOutHosts
        )
        cookieRuleCompilationTask?.cancel()
        cookieRuleCompilationTask = Task { @MainActor [weak self] in
            let compiled = try? await store.compileContentRuleList(
                forIdentifier: BrowserCookieRules.ruleListIdentifier,
                encodedContentRuleList: encoded
            )
            guard let self, !Task.isCancelled, !self.isShutdown,
                  self.cookieRuleCompilationGeneration == generation else { return }
            self.humanCookieRuleList = compiled
            self.applyHumanCookieRuleListToOpenTabs()
        }
    }

    private func applyHumanCookieRuleList(to entry: Entry) {
        let controller = entry.view.configuration.userContentController
        controller.removeAllContentRuleLists()
        if entry.appliesHumanCookiePolicy, let list = humanCookieRuleList {
            controller.add(list)
            entry.hasHumanCookieRuleList = true
        } else {
            entry.hasHumanCookieRuleList = false
        }
        applyHumanCookieBannerScript(to: entry)
    }

    private func applyHumanCookieBannerScript(to entry: Entry) {
        // Popups share their opener's WKUserContentController; only the controller owner manages scripts/handlers.
        guard entry.popupOpenerTabID == nil else { return }
        let controller = entry.view.configuration.userContentController
        if let existing = entry.cookieConsentUserScript {
            entry.cookieConsentUserScript = nil
            let surviving = controller.userScripts.filter { $0 !== existing }
            controller.removeAllUserScripts()
            surviving.forEach(controller.addUserScript)
        }
        if entry.appliesHumanCookiePolicy {
            let script = BrowserCookieConsentBlocker.userScript(optOutHosts: cookieBannerOptOutHosts)
            controller.addUserScript(script)
            entry.cookieConsentUserScript = script
            if !entry.ownsCookieConsentHandler {
                controller.add(
                    EmbeddedCookieConsentHandler(session: self),
                    contentWorld: BrowserCookieConsentBlocker.contentWorld,
                    name: BrowserCookieConsentBlocker.messageHandlerName
                )
                entry.ownsCookieConsentHandler = true
            }
        } else if entry.ownsCookieConsentHandler {
            controller.removeScriptMessageHandler(
                forName: BrowserCookieConsentBlocker.messageHandlerName,
                contentWorld: BrowserCookieConsentBlocker.contentWorld
            )
            entry.ownsCookieConsentHandler = false
        }
    }

    private func applyHumanCookieBannerScriptToOpenTabs() {
        for entry in entries.values {
            applyHumanCookieBannerScript(to: entry)
        }
    }

    private func applyHumanCookieRuleListToOpenTabs() {
        for entry in entries.values {
            applyHumanCookieRuleList(to: entry)
        }
    }

    fileprivate func receivedCookieConsentMessage(_ message: WKScriptMessage) {
        guard !isShutdown,
              let webView = message.webView,
              let entry = entries.values.first(where: { $0.view === webView }),
              entry.appliesHumanCookiePolicy,
              let body = message.body as? [String: Any],
              body["kind"] as? String == "dismissed" else { return }
        if let pageHost = webView.url?.host(percentEncoded: true), !blocksCookieBanners(for: pageHost) {
            return
        }
        if entry.tab.dismissedCookieBannerCount < 99 {
            entry.tab.dismissedCookieBannerCount += 1
        }
    }

    fileprivate func receivedLoginMonitorMessage(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let webView = message.webView,
              let entry = entries.values.first(where: { $0.view === webView }),
              !entry.isModelOwned, !entry.isToolOwned,
              webView.hasOnlySecureContent,
              let body = message.body as? [String: Any],
              let kind = body["kind"] as? String,
              let rawOrigin = body["origin"] as? String,
              let origin = BrowserSavedLogins.origin(for: URL(string: rawOrigin)),
              BrowserSavedLogins.origin(for: webView.url) == origin
        else { return }

        let tabID = entry.tab.id
        switch kind {
        case "formState":
            let hasLoginForm = body["hasLoginForm"] as? Bool == true
            let focusedLoginField = body["focusedLoginField"] as? Bool == true
            entry.tab.hasLoginForm = hasLoginForm
            refreshSavedLogins(for: tabID)
            if focusedLoginField && hasLoginForm && !entry.tab.savedLoginAccounts.isEmpty
                && dismissedAutofillDocuments[tabID] != entry.tab.documentID
                && pendingLoginSave?.tabID != tabID {
                autofillPromptTabID = tabID
            } else if !hasLoginForm && autofillPromptTabID == tabID {
                autofillPromptTabID = nil
            }
        case "usernameEntered":
            let username = (body["username"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !username.isEmpty {
                rememberedLoginUsernames[tabID] = (origin: origin, username: username)
            }
        case "credentialSubmitted":
            guard let password = body["password"] as? String, !password.isEmpty,
                  !isNeverSaveOrigin(origin),
                  let vault = savedLoginsVault else { return }
            var username = (body["username"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if username.isEmpty, let remembered = rememberedLoginUsernames[tabID], remembered.origin == origin {
                username = remembered.username
            }
            rememberedLoginUsernames.removeValue(forKey: tabID)
            guard let change = try? vault.classify(username: username, password: password, for: origin) else { return }
            switch change {
            case .unchanged:
                return
            case .new:
                if autofillPromptTabID == tabID { autofillPromptTabID = nil }
                pendingLoginSave = PendingLoginSave(tabID: tabID, origin: origin, username: username, password: password, isUpdate: false)
            case .updated:
                if autofillPromptTabID == tabID { autofillPromptTabID = nil }
                pendingLoginSave = PendingLoginSave(tabID: tabID, origin: origin, username: username, password: password, isUpdate: true)
            }
        default:
            break
        }
    }

    private(set) var tabs: [EmbeddedBrowserTab] = []

    private func permitsPasskey(_ entry: Entry) -> Bool {
        let tab = entry.tab, view = entry.view
        return persistent && !isShutdown && selectedTabID == tab.id && entries[tab.id] === entry
            && entry.isHumanPresented && !entry.delegate.filePicker.isPresenting && entry.isRegularBrowserTab && !entry.isToolOwned
            && !entry.usesIsolatedChatGPTProfile && !tab.isBorrowedForRendering && !entry.everInspected
            && !entry.recoveryToolUsed && entry.automatedNavigation == nil && !entry.suppressesHumanCookiePolicy
            && entry.toolPopupContext == nil && !tab.phoneSignInArmed
            && !entry.awaitingChatGPTReturn && tab.setupProvider == nil && tab.cliSignInRoute == nil
            && entry.recoveryCommittedGeneration == tab.documentGeneration && tab.url == view.url
            && view.configuration.websiteDataStore === websiteDataStore && websiteDataStore?.isPersistent == true
            && view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor
            && view.serverTrust != nil && view.hasOnlySecureContent && tab.error == nil
    }

    fileprivate func receivedPasskey(_ message: WKScriptMessage, reply: @escaping PhonePasskey.Reply) {
        let frame = message.frameInfo, site = frame.securityOrigin
        guard let helper = PhonePasskey.helper, let view = message.webView, frame.webView === view,
              let entry = entries.values.first(where: { $0.view === view }), permitsPasskey(entry),
              let origin = PhonePasskey.origin(url: view.url, mainFrame: frame.isMainFrame,
                                               scheme: site.protocol, host: site.host, port: site.port) else {
            reply(["name":"NotAllowedError"], nil)
            return
        }
        let tab = entry.tab
        let foreground = NSApp.isActive && view.window?.isKeyWindow == true
        if message.name == PhonePasskeyScript.activationHandler {
            if message.world === PhonePasskeyScript.activationWorld, foreground,
               tab.phonePasskey == nil, message.body as? Bool == true {
                entry.phoneActivation.record(document: entry.humanCommittedDocumentID, origin: origin)
            }
            reply([:], nil)
            return
        }
        guard message.name == PhonePasskeyScript.handler,
              let parsed = PhonePasskey.Message(body: message.body, origin: origin) else {
            reply(["name":"NotAllowedError"], nil)
            return
        }
        if parsed.operation == "abort" {
            if tab.phonePasskey?.messageID == parsed.id { tab.phonePasskey?.cancel("AbortError") }
            reply([:], nil)
            return
        }
        guard tab.phonePasskey == nil, entry.phonePolicy?.allows(parsed.operation) == true,
              entry.phoneQuota.admit() else { reply(["name":"NotAllowedError"], nil); return }
        let generation = tab.documentGeneration, document = entry.humanCommittedDocumentID
        let direct = entry.phoneActivation.consume(for: parsed, document: document, origin: origin, foreground: foreground)
        let request = PhonePasskeyRequest(message: parsed, origin: origin, direct: direct, current: { [weak self, weak entry] in
            guard let self, let entry else { return false }
            return self.permitsPasskey(entry) && entry.tab.documentGeneration == generation
                && PhonePasskey.origin(url: entry.view.url, mainFrame: true, scheme: site.protocol,
                                       host: site.host, port: site.port) == origin
                && entry.humanCommittedDocumentID == document && entry.tab.phonePasskey?.messageID == parsed.id
        }, clear: { [weak tab] in
            if tab?.phonePasskey?.messageID == parsed.id { tab?.phonePasskey = nil }
        }, reply: reply)
        tab.phonePasskey = request
        request.start(parsed, helper: helper)
    }

    /// Only an explicit command in a settled, selected regular browser tab can
    /// opt in. The normal browser profile keeps all ChatGPT account switching.
    private func eligibleForPhoneSignIn(_ tab: EmbeddedBrowserTab) -> Bool {
        guard persistent, !isShutdown, selectedTabID == tab.id, let entry = entries[tab.id],
              entry.tab === tab, entry.isDesktopHumanRecoverySource, !tab.isPopup,
              tab.setupProvider == nil, tab.cliSignInRoute == nil, !entry.everInspected,
              entry.toolRenderLeases.isEmpty, !entry.recoveryToolUsed, !tab.isBorrowedForRendering,
              entry.view.configuration.websiteDataStore === websiteDataStore,
              entry.recoveryCommittedGeneration == tab.documentGeneration, tab.siteConnection == .secure,
              entry.view.url == tab.url, ChatGPTBrowserSignIn.isLogin(tab.url) else { return false }
        return true
    }

    /// Transient help for a human-initiated account addition. It confers no
    /// authority to start verification, and never survives a workspace restore.
    func beginChatGPTAccountGuide(workspaceID: UUID) {
        guard persistent, let id = selectedTabID, let entry = entries[id],
              entry.tab.workspaceID == workspaceID, entry.isDesktopHumanRecoverySource,
              !entry.tab.isPopup, entry.pendingConversationURL == ChatGPTBrowserSignIn.addAccount
        else { return }
        entry.tab.addingChatGPTAccount = true
    }

    func dismissChatGPTAccountGuide(_ tab: EmbeddedBrowserTab) {
        tab.addingChatGPTAccount = false
    }

    func canStartPhoneSignIn(_ tab: EmbeddedBrowserTab) -> Bool {
        tab.phonePasskey == nil && eligibleForPhoneSignIn(tab) && !tab.isLoading && entries[tab.id]?.view.isLoading == false
    }

    @discardableResult
    func armPhoneSignIn(_ tab: EmbeddedBrowserTab) -> Bool {
        guard canStartPhoneSignIn(tab), !tab.phoneSignInArmed, let entry = entries[tab.id] else { return false }
        for other in tabs where other.phoneSignInArmed { cancelPhoneSignIn(other) }
        tab.addingChatGPTAccount = false
        tab.phoneSignInArmed = true
        tab.phoneSignInMessage = nil
        entry.phoneSignInSource = tab.documentID
        schedulePhoneTimeout(entry, seconds: 90)
        return true
    }

    private func schedulePhoneTimeout(_ entry: Entry, seconds: Int) {
        entry.phoneTimeout?.cancel()
        entry.phoneTimeout = Task { [weak self, weak entry] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, let entry, self.entries[entry.tab.id] === entry else { return }
            self.cancelPhoneSignIn(entry.tab, message: "Phone sign-in timed out. Try again in this tab.")
        }
    }

    func cancelPhoneSignIn(_ tab: EmbeddedBrowserTab, message: String? = nil) {
        guard let entry = entries[tab.id], entry.tab === tab else { return }
        entry.phoneTimeout?.cancel()
        entry.phoneTimeout = nil
        entry.phoneSignInSource = nil
        entry.phoneRequest = nil
        tab.phoneSignInArmed = false
        tab.phoneSignInMessage = message
        #if KOLMOGOR_CHATGPT_BROWSER
        tab.phoneVerification?.close()
        tab.phoneVerification = nil
        #endif
    }

    /// The provider page performs WebAuthn itself. Only the browser's own
    /// authorization request and its corresponding redirect cross engines.
    #if KOLMOGOR_CHATGPT_BROWSER
    fileprivate func interceptPhoneSignIn(_ action: WKNavigationAction, view: WKWebView, tabID: UUID) -> Bool {
        guard let entry = entries[tabID], entry.view === view, entry.tab.phoneSignInArmed,
              action.targetFrame?.isMainFrame == true else { return false }
        let tab = entry.tab
        let origin = action.sourceFrame.securityOrigin
        guard entry.phoneRequest == nil else { return true }
        guard eligibleForPhoneSignIn(tab), entry.phoneSignInSource == tab.documentID,
              action.sourceFrame.isMainFrame, origin.protocol == "https", origin.host == "chatgpt.com",
              origin.port == 0 || origin.port == 443, !action.shouldPerformDownload,
              let source = view.url, let url = action.request.url,
              let request = ChatGPTBrowserSignIn(request: action.request, source: source, tabID: tabID,
                  documentID: tab.documentID, generation: tab.documentGeneration) else {
            cancelPhoneSignIn(tab, message: "Couldn’t use phone verification for this request. Continue on the page.")
            return false
        }
        let browser = ChatGPTWorkspaceBrowser { _ in }
        guard browser.view.prepareAuthorization(url, returning: { [weak self, weak entry, weak browser] result in
            guard let self, let entry, let browser, entry.tab.phoneVerification === browser,
                  self.entries[entry.tab.id] === entry else { return }
            self.finishPhoneSignIn(result, in: entry)
        }) else {
            cancelPhoneSignIn(tab, message: "Couldn’t open phone verification. Continue on the page.")
            return false
        }
        entry.phoneRequest = request
        tab.phoneVerification = browser
        schedulePhoneTimeout(entry, seconds: 600)
        return true
    }
    #endif

    private func finishPhoneSignIn(_ result: URL?, in entry: Entry) {
        let tab = entry.tab
        guard let result, eligibleForPhoneSignIn(tab), !entry.view.isLoading,
              entry.phoneRequest?.accept(result, tabID: tab.id, documentID: tab.documentID,
                                         generation: tab.documentGeneration) == true else {
            cancelPhoneSignIn(tab, message: "Sign-in didn’t return to this tab. Reload ChatGPT to try again.")
            return
        }
        cancelPhoneSignIn(tab)
        // No page script, pasteboard, history entry or app-level network request.
        // WebKit follows the site's redirect and receives its first-party session.
        entry.awaitingChatGPTReturn = true
        entry.restoreURL = nil
        prepareNavigation(entry, replacesDocument: true)
        entry.navigation = entry.view.load(URLRequest(url: result, cachePolicy: .reloadIgnoringLocalCacheData))
        if entry.navigation == nil {
            entry.awaitingChatGPTReturn = false
            tab.phoneSignInMessage = "ChatGPT couldn’t finish sign-in. Reload the page and try again."
        }
    }

    /// The human browser never exposes an inference page, including a retained
    /// session whose website cleanup could not be confirmed.
    func passkeySignIn(for tab: EmbeddedBrowserTab) -> PasskeySignIn? {
        // The generic path reacts to a real WebAuthn request. Keep the previous
        // provider-specific path for an explicitly initiated account addition.
        if PhonePasskey.helper != nil && !tab.addingChatGPTAccount && tab.setupProvider == nil { return nil }
        guard !tab.isLoading, !tab.isBorrowedForRendering, tab.cliSignInRoute == nil,
              tab.siteConnection == .secure, let url = tab.url, let entry = entries[tab.id],
              entry.tab === tab, !entry.isModelOwned, !entry.isToolOwned, entry.view.url == url else { return nil }
        func history() -> [URL] {
            var urls = entry.view.backForwardList.backList.suffix(12).reversed().map(\.url)
            if let openerID = entry.popupOpenerTabID, let opener = entries[openerID],
               !opener.isModelOwned, !opener.isToolOwned, let openerURL = opener.view.url {
                urls.append(openerURL)
            }
            return urls
        }
        return PasskeySignIn.destination(for: url, chatGPTSetup: tab.setupProvider == .chatgpt, history: history())
    }

    var humanTabs: [EmbeddedBrowserTab] { tabs.filter { $0.isChatGPTWorkspace || $0.isDormant || entries[$0.id]?.isModelOwned == false } }
    var workspaceBrowserTabs: [EmbeddedBrowserTab] {
        humanTabs.filter { $0.isChatGPTWorkspace || $0.isDormant || entries[$0.id]?.isToolOwned == false }
    }
    @ObservationIgnored private var workspaceFaviconsEnabled = false
    @ObservationIgnored var onWorkspaceTabOpened: ((UUID, UUID?) -> Void)?
    @ObservationIgnored var onWorkspacePageSelected: ((UUID) -> Void)?
    /// Report the popup opener so its owning window can choose the next visible page.
    @ObservationIgnored var onWorkspaceTabClosed: ((UUID, UUID?) -> Void)?
    @ObservationIgnored var onWorkspacePageChanged: (() -> Void)?
    private(set) var selectedTabID: UUID?

    var workspaceProfileID: UUID? { persistent ? persistentProfileIdentifier() : nil }

    var restorablePages: [SavedWorkspace.Page] {
        restorablePages(pinnedIn: [])
    }

    func restorablePages(pinnedIn pins: Set<WorkspaceTabID>) -> [SavedWorkspace.Page] {
        guard persistent else { return [] }
        return tabs.compactMap { restorablePage(for: $0, pinned: pins.contains(.browser($0.workspaceID))) }
    }

    static func sanitizedRestorableTitle(_ title: String?, for url: URL?) -> String? {
        guard let url = EmbeddedBrowserURLPolicy.workspaceAddress(url),
              !EmbeddedBrowserURLPolicy.isSignInAddress(url),
              let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw != "New tab", raw != url.host else { return nil }
        return String(raw.prefix(200))
    }

    func restorablePage(for tab: EmbeddedBrowserTab, pinned: Bool = false) -> SavedWorkspace.Page? {
        if tab.isChatGPTWorkspace {
            return SavedWorkspace.Page(id: tab.workspaceID, url: nil, mobile: false, chatGPTWorkspace: true)
        }
        if tab.cliSignInRoute != nil { return nil }
        if let provider = tab.setupProvider {
            guard pinned, !tab.isPopup else { return nil }
            // OAuth redirects can contain credentials. Reconstruct a fresh provider homepage from its identity.
            return SavedWorkspace.Page(id: tab.workspaceID, url: nil, mobile: false,
                signIn: .init(provider: provider.rawValue, kimiProfileID: tab.kimiProfileID))
        }
        if tab.isPopup {
            // A pinned tab keeps its captured address. Ordinary child tabs reopen at
            // their current verified document, just like a directly opened tab.
            guard let url = pinned ? entries[tab.id]?.restoreURL : tab.popupDocumentURL else { return nil }
            let title = tab.url == url ? Self.sanitizedRestorableTitle(tab.title, for: url) : nil
            return SavedWorkspace.Page(id: tab.workspaceID, url: url, mobile: tab.requestsMobileSite, title: title)
        }
        if tab.isDormant {
            return SavedWorkspace.Page(id: tab.workspaceID, url: tab.url, mobile: tab.requestsMobileSite,
                title: Self.sanitizedRestorableTitle(tab.title, for: tab.url))
        }
        guard let entry = entries[tab.id], entry.isRestorable else { return nil }
        let title = tab.url == entry.restoreURL ? Self.sanitizedRestorableTitle(tab.title, for: entry.restoreURL) : nil
        return SavedWorkspace.Page(id: tab.workspaceID, url: entry.restoreURL, mobile: tab.requestsMobileSite, title: title)
    }

    /// A live tab can always join Pinned. Only a verified, standalone destination may be saved.
    func setPopupPinned(_ tab: EmbeddedBrowserTab, pinned: Bool) {
        guard tab.isPopup, let entry = entries[tab.id] else { return }
        entry.awaitingPopupPinAddress = pinned
        entry.restoreURL = nil
        capturePopupPinIfReady(entry)
    }

    private func updatePopupAddress(_ address: URL?, for entry: Entry) {
        guard entry.tab.popupDocumentURL != address else { return }
        entry.tab.popupDocumentURL = address
        capturePopupPinIfReady(entry)
        onWorkspacePageChanged?()
    }

    private func capturePopupPinIfReady(_ entry: Entry) {
        guard entry.awaitingPopupPinAddress, entry.tab.setupProvider == nil, entry.tab.cliSignInRoute == nil,
              let address = entry.tab.popupDocumentURL, address == entry.view.url,
              entry.popupPinNavigation.address(address) == address else { return }
        // Freeze the first eligible address. Subsequent navigations cannot replace the pin.
        entry.restoreURL = address
        entry.awaitingPopupPinAddress = false
    }

    func reopenWorkspacePage(_ page: SavedWorkspace.Page, at index: Int) throws {
        let next = workspaceBrowserTabs.dropFirst(index).first?.id
        let id = try createWorkspacePage(page)
        // registerTab appends new tabs. Put this one back in its old position in the native tab strip.
        if let next, let insertion = tabs.firstIndex(where: { $0.id == next }),
           let reopenedIndex = tabs.firstIndex(where: { $0.id == id }), insertion < reopenedIndex {
            let reopened = tabs.remove(at: reopenedIndex)
            tabs.insert(reopened, at: insertion)
            onWorkspacePageChanged?()
        }
    }

    private func createWorkspacePage(_ page: SavedWorkspace.Page) throws -> UUID {
        if page.signIn != nil || page.chatGPTWorkspace == true {
            guard let tab = restoredTab(page) else { throw Failure.tabClosed }
            tabs.append(tab)
            onWorkspaceTabOpened?(tab.workspaceID, nil)
            return tab.id
        }
        return try createTab(url: EmbeddedBrowserURLPolicy.workspaceAddress(page.url), select: false, modelOwned: false,
                      requestsMobileSite: page.mobile, workspaceID: page.id)
    }

    private func makeChatGPTWorkspaceTab(id: UUID) -> EmbeddedBrowserTab {
        let tab = EmbeddedBrowserTab(workspaceID: id, isChatGPTWorkspace: true)
        tab.title = "ChatGPT"
        return tab
    }

    func chatGPTWorkspaceTab(in visibleTabs: [EmbeddedBrowserTab]) throws -> EmbeddedBrowserTab {
        guard !isShutdown else { throw Failure.sessionClosed }
        if let existing = visibleTabs.first(where: { page in
            page.isChatGPTWorkspace && tabs.contains { $0 === page }
        }) { return existing }
        let tab = makeChatGPTWorkspaceTab(id: UUID())
        tabs.append(tab)
        onWorkspaceTabOpened?(tab.workspaceID, nil)
        return tab
    }

    private func restoredTab(_ page: SavedWorkspace.Page) -> EmbeddedBrowserTab? {
        if page.chatGPTWorkspace == true {
            guard page.signIn == nil, page.url == nil, !page.mobile else { return nil }
            #if KOLMOGOR_CHATGPT_BROWSER || DEBUG
            return makeChatGPTWorkspaceTab(id: page.id)
            #else
            return nil
            #endif
        }
        let tab = EmbeddedBrowserTab(workspaceID: page.id, kimiProfileID: page.signIn?.kimiProfileID, requestsMobileSite: page.mobile)
        tab.isDormant = true
        if let signIn = page.signIn {
            guard let provider = EmbeddedWebModelTransport.Provider(rawValue: signIn.provider) else { return nil }
            if let id = signIn.kimiProfileID {
                guard provider == .kimi, id == kimiDedicatedProfileID else { return nil }
            }
            tab.setupProvider = provider
            tab.url = provider.startURL
        } else {
            tab.url = EmbeddedBrowserURLPolicy.workspaceAddress(page.url)
        }
        let restoredTitle = page.signIn == nil ? Self.sanitizedRestorableTitle(page.title, for: tab.url) : nil
        tab.title = restoredTitle ?? tab.url?.host ?? "New tab"
        if let url = tab.url, tab.kimiProfileID == nil {
            tab.favicon = persistentFaviconCache()?.load(for: url)
        }
        return tab
    }

    func restoreWorkspacePages(_ snapshot: SavedWorkspace) {
        guard !isShutdown, persistent, snapshot.browserProfile == workspaceProfileID else { return }
        let open = Set(snapshot.order)
        var seen = Set(workspaceBrowserTabs.map(\.workspaceID))
        for page in snapshot.pages where open.contains(.browser(page.id)) && seen.insert(page.id).inserted {
            if let tab = restoredTab(page) { tabs.append(tab) }
        }
        let selected = workspaceBrowserTabs.first { $0.workspaceID == snapshot.selectedPage }
        // An empty space has no front page. Keep other spaces' restored pages dormant.
        let savedWindow = snapshot.windows?.first { $0.id == snapshot.focusedWindow } ?? snapshot.windows?.first
        if let tab = selected ?? (savedWindow?.activeSpace == nil ? workspaceBrowserTabs.first : nil) { selectTab(tab.id) }
    }

    private(set) var kimiModelProfileID: UUID?
    private(set) var errorMessage: String?
    #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
    enum ModelNativeFocusDiagnosticDisposition: String {
        case idle, armed, acquired, rejected, restored
    }
    private(set) var modelNativeFocusDiagnosticRequested = false
    private(set) var modelNativeFocusDiagnosticTabID: UUID?
    private(set) var modelNativeFocusDiagnosticDisposition: ModelNativeFocusDiagnosticDisposition = .idle

    /// Native UI only. A live, successfully saved synthetic first-turn capture
    /// consumes this choice; ordinary turns and Inspector leases cannot do so.
    func setModelNativeFocusDiagnosticRequested(_ requested: Bool) {
        guard !isShutdown, modelNativeFocusDiagnosticTabID == nil else { return }
        modelNativeFocusDiagnosticRequested = requested
        modelNativeFocusDiagnosticDisposition = requested ? .armed : .idle
    }

    func cancelModelNativeFocusDiagnostic() {
        modelNativeFocusDiagnosticRequested = false
        guard let id = modelNativeFocusDiagnosticTabID, let entry = entries[id] else {
            modelNativeFocusDiagnosticTabID = nil
            modelNativeFocusDiagnosticDisposition = .idle
            return
        }
        endModelNativeFocusDiagnostic(entry)
    }

    private func endModelNativeFocusDiagnostic(_ entry: Entry) {
        let synthetic = entry.syntheticNativeFocusDiagnostic
        entry.syntheticNativeFocusDiagnostic = nil
        synthetic?.expiry.cancel()
        synthetic?.binding.revoke()
        (entry.view as? EmbeddedModelWebView)?.endNativeFocusDiagnostic()
        if modelNativeFocusDiagnosticTabID == entry.tab.id {
            modelNativeFocusDiagnosticTabID = nil
            modelNativeFocusDiagnosticDisposition = .restored
        }
        if let synthetic {
            Self.inspectorDiagnosticLog.notice("syntheticNativeFocusDiagnostic version=1 nonce=\(synthetic.binding.nonce.uuidString.lowercased(), privacy: .public) sessionID=\(synthetic.binding.ownerToken.lowercased(), privacy: .public) generation=\(synthetic.binding.generation.uuidString.lowercased(), privacy: .public) disposition=restored")
        }
    }
    #endif
    let maximumAgentTabs: Int
    let maximumPopups: Int
    private var occupiedAgentSlots: Int {
        entries.values.lazy.filter { $0.isModelOwned || $0.isToolOwned }.count + pendingChatGPTInferenceCookiePreparationCount
    }
    @ObservationIgnored private var pressureSource: DispatchSourceMemoryPressure?
    private var memoryPressure: DispatchSource.MemoryPressureEvent = .normal
    var pendingChatGPTInferenceCookiePreparationCount: Int { inferenceCookieSeeds.count + inferenceCookieValidations.count }
    var failedChatGPTInferenceCookiePreparationCount: Int {
        inferenceCookieSeeds.values.filter(\.hasFailedCallerAwaitingCallback).count
            + inferenceCookieValidations.values.filter(\.hasFailedCallerAwaitingCallback).count
    }

    @ObservationIgnored private var websiteDataStore: WKWebsiteDataStore?
    @ObservationIgnored private var kimiDedicatedProfileID: UUID?
    @ObservationIgnored private var kimiDedicatedStore: WKWebsiteDataStore?
    @ObservationIgnored private var geminiCookieObservationRequests = 0
    @ObservationIgnored private var geminiCookieTimeline: GeminiVerificationCookieTimeline?
    @ObservationIgnored private var geminiDiagnosticCookieEvents: [GeminiCAPTCHADiagnostic.CookieEvent] = []
    @ObservationIgnored private var geminiDiagnosticCookieEventsDropped = 0
    @ObservationIgnored private let geminiDiagnosticDirectory: URL?
    @ObservationIgnored private var geminiDiagnosticSaveInstants: [ContinuousClock.Instant] = []
    #if DEBUG
    @ObservationIgnored private var geminiDiagnosticWriterForTesting: ((GeminiCAPTCHADiagnostic.Report) throws -> URL)?
    #endif
    @ObservationIgnored private var geminiResponseObservationClock: @MainActor () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private var geminiResponseObservationInstants: [ContinuousClock.Instant] = []
    #if DEBUG
    @ObservationIgnored private var geminiResponseObserverForTesting: (@MainActor (String) -> Void)?
    #endif
    @ObservationIgnored fileprivate let revalidation = EmbeddedBrowserRevalidation()
    @ObservationIgnored private var cacheIdentity: EmbeddedBrowserCacheIdentity?
    @ObservationIgnored private let persistent: Bool
    @ObservationIgnored private let profileID: UUID?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let cookieRetirementDirectory: URL?
    @ObservationIgnored private let faviconCacheDirectory: URL?
    @ObservationIgnored private var faviconCache: BrowserFaviconCache?
    @ObservationIgnored private let placesDatabaseURL: URL?
    @ObservationIgnored private var placesLibrary: ChromeProfileLibrary?
    private static let historyWriteQueue = DispatchQueue(label: "com.ahmedelamin.Kolmogor.BrowserHistoryWrite", qos: .utility)
    @ObservationIgnored private var temporaryCookieRetirement: ChatGPTTemporaryCookieRetirement?
    @ObservationIgnored private var inferenceCookieSeeds: [UUID: ChatGPTInferenceCookieSeed] = [:]
    @ObservationIgnored private var inferenceCookieValidations: [UUID: ChatGPTInferenceCookieValidation] = [:]
    @ObservationIgnored private var chatGPTInferencePrewarmingEnabled = false
    @ObservationIgnored private var chatGPTInferencePrewarmAdmission: (@MainActor () throws -> Void)?
    @ObservationIgnored private var chatGPTInferencePrewarm: InferencePrewarm?
    @ObservationIgnored private var chatGPTResumeProtections: [UUID: Set<UUID>] = [:]
    @ObservationIgnored private var uncertainChatGPTResumeProtections: Set<UUID> = []
    @ObservationIgnored private var chatGPTResumeProtectionOverflow = false
    @ObservationIgnored private var exclusiveCookieMaintenance: UUID?
    @ObservationIgnored private var chatGPTResumeProtectionRevision: UInt64 = 0
    @ObservationIgnored private let transientProfileID = UUID()
    @ObservationIgnored private var resolvedProfileID: UUID?
    @ObservationIgnored private var transientHumanVerificationCheckpoints: [String: UUID] = [:]
    @ObservationIgnored private var transientRecoveryReports: [String: EmbeddedHumanVerificationStore.RecoveryReport] = [:]
    @ObservationIgnored var onHumanVerificationRecoveryCandidate: (@MainActor (HumanVerificationRecoveryCandidate) -> Void)?
    @ObservationIgnored var onSetupPageReady: ((UUID, UUID) -> Void)?
    @ObservationIgnored var onCLISignInTabClosed: ((String, UUID) -> Void)?
    @ObservationIgnored var onProviderSignInRecoveryCandidate: (@MainActor (ProviderSignInRecoveryCandidate) -> Void)?
    @ObservationIgnored private var entries: [UUID: Entry] = [:]
    @ObservationIgnored private weak var modelRenderHost: NSView?
    @ObservationIgnored private var modelRenderHosts: [ModelRenderHostReference] = []
    @ObservationIgnored private var isShutdown = false
    @ObservationIgnored private var geminiPostBlockDiagnosticConsumed = false
    static let profileDefaultsKey = "Computa.EmbeddedBrowser.ProfileIdentifier.v1"

    private struct KimiProfile {
        let id: UUID
        let store: WKWebsiteDataStore
    }

    private static func kimiProfileKey(sharedProfileID: UUID) -> String {
        "Computa.EmbeddedBrowser.KimiModelProfile.v1." + sharedProfileID.uuidString
    }

    private final class ModelRenderHostReference {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    /// No transport Session, adapter, prompt, model choice or task owns this
    /// pristine root. Claiming consumes the exact physical page once.
    @MainActor private final class InferencePrewarm {
        let created = ContinuousClock.now
        let lifetime: Duration
        var deadline: ContinuousClock.Instant { created + lifetime }
        var claimed = false
        var task: Task<UUID?, Never>?
        var expiry: Task<Void, Never>?
        var tabID: UUID?
        var view: WKWebView?
        var generation: UUID?
        var source: WKWebsiteDataStore?
        var sourceCookies: [HTTPCookie]?
        var validation: ChatGPTInferenceCookieValidation?
        var resumeValidation: ChatGPTInferenceCookieValidation?
        var resumeTask: Task<Void, Never>?
        init(lifetime: Duration) { self.lifetime = lifetime }
    }

    private enum InferencePrewarmUnavailable: String {
        case identity, navigationError = "navigation_error", blankIdle = "blank_idle", unexpectedRoute = "unexpected_route"
        case unmarkedComposer = "unmarked_composer"
    }

    private enum InferenceCookieValidationPhase: String { case claim, resume }
    private enum InferenceCookieValidationOutcome: String { case match, mismatch, unavailable, cancelled }

    private struct ToolMutationPopupContext {
        let operationID = UUID()
        let documentID: UUID
        var rejected = false
    }

    @MainActor private final class Entry {
        let tab: EmbeddedBrowserTab
        let view: WKWebView
        let delegate: EmbeddedBrowserDelegate
        let isModelOwned: Bool
        let isToolOwned: Bool
        let usesIsolatedChatGPTProfile: Bool
        let navigationChanges = EmbeddedModelChangeChannel(ownerToken: UUID().uuidString)
        let popupOpenerTabID: UUID?
        let ownsLoginMonitor: Bool
        var awaitingPopupPinAddress = false
        var popupPinNavigation = PopupPinNavigation.pending
        var phoneSignInSource: UUID?
        var phoneRequest: ChatGPTBrowserSignIn?
        var phoneTimeout: Task<Void, Never>?
        var awaitingChatGPTReturn = false
        var restoreURL: URL?
        // Only the initial GET of a standalone, read-only resource can be replayed.
        var initialReadOnlyRequest: URL?
        var mainRequestIsGET = false
        var observeScriptCache = false
        var readOnlyGET: URL?
        var readOnlyResponse: URL?
        var openedPopup = false
        var everInspected = false
        let defaultSchedulingPolicy: WKPreferences.InactiveSchedulingPolicy
        var isRestorable: Bool { ordinaryBrowsing && !isToolOwned && !tab.isPopup }
        /// Active/transient pop-ups (blank, uncommitted, OAuth/sign-in routes, or dedicated
        /// provider sign-in children) consume a pop-up slot to prevent floods. Once a human
        /// child tab commits a standalone non-sign-in http(s) document (e.g. a Google Doc,
        /// ChatGPT link, or GitHub page opened via `target="_blank"` or `window.open`), it
        /// behaves like an ordinary open tab and releases its pop-up slot.
        var countsAgainstPopupLimit: Bool {
            guard tab.isPopup else { return false }
            if tab.setupProvider != nil || tab.cliSignInRoute != nil { return true }
            guard humanCommittedNavigation != nil,
                  let url = view.url,
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme),
                  !EmbeddedBrowserURLPolicy.isSignInAddress(url) else {
                return true
            }
            return false
        }
        var isRegularBrowserTab: Bool { !isModelOwned && tab.kimiProfileID == nil }
        var isDesktopHumanRecoverySource: Bool { isRegularBrowserTab && !isToolOwned && !tab.requestsMobileSite }
        var isAvailableToBrowserTools: Bool {
            ordinaryBrowsing && tab.phonePasskey == nil && !delegate.filePicker.isPresenting
        }
        var ordinaryBrowsing: Bool {
            isRegularBrowserTab && tab.setupProvider == nil && tab.cliSignInRoute == nil
                && !tab.phoneSignInArmed && !awaitingChatGPTReturn && !ChatGPTBrowserSignIn.isCallback(view.url)
        }
        var suppressesHumanCookiePolicy = false
        var hasHumanCookieRuleList = false
        var ownsCookieConsentHandler = false
        var cookieConsentUserScript: WKUserScript?
        /// Never apply human cookie-blocking rules to model inference tabs, tool tabs,
        /// dedicated provider sign-in flows, or Kimi profile tabs.
        var appliesHumanCookiePolicy: Bool {
            ordinaryBrowsing && !isToolOwned && !suppressesHumanCookiePolicy
        }
        var pageFit: EmbeddedBrowserPageFit = .manual
        var isHumanPresented: Bool {
            !isModelOwned && !isToolOwned && toolRenderLeases.isEmpty &&
                presentationHost != nil && view.superview === presentationHost
        }
        func applyPresentedZoom() {
            guard isHumanPresented, view.bounds.width > 0 else { return }
            setWebZoom(pageFit.scale(paneWidth: view.bounds.width, manual: tab.userPageZoom))
        }
        func setWebZoom(_ zoom: CGFloat) {
            if abs(view.pageZoom - zoom) > 0.0001 { view.pageZoom = zoom }
        }
        func discardDocumentFit() {
            pageFit = .manual
            applyPresentedZoom()
        }

        weak var presentationHost: NSView?
        var toolRenderLeases: Set<UUID> = [] {
            didSet {
                if !isModelOwned, !isToolOwned, oldValue.isEmpty != toolRenderLeases.isEmpty {
                    tab.isBorrowedForRendering = !toolRenderLeases.isEmpty
                }
            }
        }
        var frameBeforeToolRendering: (frame: NSRect, autoresizing: NSView.AutoresizingMask)?
        var needsBackgroundRendering: Bool { isModelOwned || isToolOwned || !toolRenderLeases.isEmpty }
        var shouldMountInBackground: Bool { needsBackgroundRendering && (presentationHost == nil || !toolRenderLeases.isEmpty) }
        var observations: [NSKeyValueObservation] = []
        var faviconRequestedGeneration: UUID?
        // This handle follows exactly one main-frame load in this tab. A page
        // transition, automation request, error or duplicate callback cannot reuse it.
        var addressLoad: (navigation: WKNavigation, url: URL, choice: ChromeProfileLibrary.AddressChoice?)?
        var successfulResponse: URL?
        var failedResponse = false
        var automatedNavigation: WKNavigation?
        var phonePolicy: PhonePasskey.Policy?
        var phoneActivation = PhonePasskey.Activation()
        var phoneQuota = PhonePasskey.Quota()
        var lastRecordedHistoryURL: URL?
        var navigation: WKNavigation?
        var convertedNavigationToDownload = false
        var geminiPostBlockObservation: (lease: GeminiPostBlockNativeLease, callback: @MainActor (GeminiPostBlockNativeEvent) -> Void)?
        var geminiResponseObservationGeneration: UUID?
        var geminiResponseObservationsInGeneration = 0
        var geminiDiagnosticJournal = GeminiCAPTCHADiagnostic.Journal()
        var geminiDiagnosticIncident: (generation: UUID, report: GeminiCAPTCHADiagnostic.Report, attempts: Int, saved: Bool)?
        var preparedDocumentNavigation = false
        // Native lifecycle facts can defer an untouched initial inspection,
        // but never grant adapter, document, or recovery authority.
        // Binds a future, page-initiated root navigation to its previous native generation.
        var hadChatRootDiagnostic = false
        var authorizedChatRootRequest: UUID?
        var initialChatRootTransition: (from: UUID, to: UUID)?
        var modelCommittedGeneration: UUID?
        var modelFinishedGeneration: UUID?
        var modelFailedGeneration: UUID?
        // Observation only: these never participate in readiness or quarantine.
        // A false flag means not observed, not proof that no redirect occurred.
        var modelNavigationGeneration: UUID?
        var geminiDocumentCommitObserved = false
        var serverRedirectObservedInCurrentNavigation = false
        var inspectorDiagnostic: (id: UUID, binding: ChatGPTInspectorLease.Binding, expiry: Task<Void, Never>)?
        var groqFixtureInspectorDiagnostic: (id: UUID, binding: GroqOwnedStatusLease.InspectorBinding, expiry: Task<Void, Never>)?
        #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
        var syntheticNativeFocusDiagnostic: (id: UUID, binding: WebsiteBenchmarkCaptureLease.NativeFocusBinding,
                                            expiry: Task<Void, Never>)?
        #endif
        var requestMetadataDiagnostic: RequestMetadataDiagnostic?
        var groqStatus: GroqStatusProbe?
        var qwenMarkerProbe: QwenMarkerProbe?
        var claudeResponseStreamDiagnostic: ClaudeResponseStreamDiagnosticState?
        // Stop removes the page observer, but close must still revoke this exact
        // lease after transport's pre-cleanup persistence attempt.
        var claudeResponseStreamLease: ClaudeResponseStreamLease?
        var responseCompletionObserver: ResponseCompletionObserver?
        var responseCompletion: ChatGPTResponseCompletion?
        var responseCompletionDiagnosticLogged = false
        var responseCompletionPreparation: ResponseCompletionPreparation?
        var ownedTemporaryChatGPTRoutes: Set<UUID> = []
        var inferenceCookieSummary: ChatGPTInferenceCookieSeed.Summary?
        var pendingConversationURL: URL?
        var pendingConversationAdmission: (id: UUID, generation: UUID)?
        var pendingCacheAdmission: (id: UUID, generation: UUID)?
        var modelChanges: EmbeddedModelChangeChannel?
        var qwenCodePayloadChannel: [String: String]?
        var modelSignalWorld: WKContentWorld?
        var modelSignalOriginHost: String?
        var modelDiagnosticOperation: UUID?
        var modelDiagnosticGeneration: UUID?
        var modelDiagnosticStarted: ContinuousClock.Instant?
        var modelDiagnosticPhaseStarted: ContinuousClock.Instant?
        var modelDiagnosticPhases: [ModelAdapterPhase] = []
        var modelDiagnosticReceived: UInt16 = 0
        var modelDiagnosticAccepted: UInt16 = 0
        var modelDiagnosticLastRejection: ModelDiagnosticRejection?
        var modelDOMReceivedAtOperationStart: UInt16 = 0
        var modelClockWaits: [UUID: ModelClockWait] = [:]
        var modelDOMSignalsReceived: UInt16 = 0
        var modelDOMSignalsAccepted: UInt16 = 0
        // Model generations also invalidate on provisional loads. Human
        // checkpoint observations advance only for a committed document.
        var humanCommittedDocumentID = UUID()
        var humanCommittedNavigation: WKNavigation?
        var recoveryCommittedGeneration: UUID?
        var recoverySettledGeneration: UUID?
        var geminiRecoveryNavigationStart: (checkpointID: UUID, generation: UUID)?
        var pendingGeminiRecoveryHTTPFailure: (navigation: WKNavigation, generation: UUID, url: URL)?
        var geminiRecoveryHTTPFailureGeneration: UUID?
        var recoveryToolUsed = false
        var geminiCookieObservationGeneration: UUID?
        var recoveryAttemptedCheckpointID: UUID?
        var recoveryAttemptedDocumentID: UUID?
        var providerSignInRecoveryAttemptedDocumentID: UUID?
        // The callback that requests a popup carries no public tool-origin
        // token. Retain the guard until a replacement document commits so
        // delayed page callbacks cannot become human-owned after tool cleanup.
        var toolPopupContext: ToolMutationPopupContext?
        // Ephemeral deduplication only; neither URL nor document identity is persisted.
        var humanCheckpointDocumentID: UUID?
        var humanCheckpointURL: URL?

        init(tab: EmbeddedBrowserTab, view: WKWebView, delegate: EmbeddedBrowserDelegate, isModelOwned: Bool, isToolOwned: Bool = false,
             popupOpenerTabID: UUID? = nil, usesIsolatedChatGPTProfile: Bool = false, ownsLoginMonitor: Bool = false,
             suppressesHumanCookiePolicy: Bool = false) {
            self.tab = tab
            self.view = view
            self.defaultSchedulingPolicy = view.configuration.preferences.inactiveSchedulingPolicy
            self.delegate = delegate
            self.isModelOwned = isModelOwned
            self.isToolOwned = isToolOwned
            self.usesIsolatedChatGPTProfile = usesIsolatedChatGPTProfile
            self.popupOpenerTabID = popupOpenerTabID
            self.ownsLoginMonitor = ownsLoginMonitor
            self.suppressesHumanCookiePolicy = suppressesHumanCookiePolicy
        }
    }

    /// `persistent: false` makes an isolated, nonpersistent test/private session.
    /// An explicit profile ID avoids reading or writing the production preference in tests.
    init(persistent: Bool = true, maximumAgentTabs: Int = 8, maximumPopups: Int = 8, profileID: UUID? = nil, defaults: UserDefaults = .standard,
         cookieRetirementDirectory: URL? = nil, geminiDiagnosticDirectory: URL? = nil, faviconCacheDirectory: URL? = nil,
         placesDatabaseURL: URL? = nil, downloadDestinationDirectory: (() -> URL)? = nil, downloadStagingDirectory: URL? = nil) {
        self.maximumAgentTabs = max(1, maximumAgentTabs)
        self.maximumPopups = max(1, maximumPopups)
        self.persistent = persistent
        self.profileID = profileID
        self.defaults = defaults
        self.cookieRetirementDirectory = cookieRetirementDirectory
        self.faviconCacheDirectory = faviconCacheDirectory
        self.placesDatabaseURL = placesDatabaseURL
        let stagingDir = downloadStagingDirectory ?? (persistent ? nil : FileManager.default.temporaryDirectory
            .appendingPathComponent("KolmogorTestDownloads-\(UUID().uuidString)", isDirectory: true))
        self.downloads = BrowserDownloadManager(
            destinationDirectory: downloadDestinationDirectory,
            stagingRootDirectory: stagingDir,
            notifyDock: persistent
        )
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        self.geminiDiagnosticDirectory = geminiDiagnosticDirectory ?? (persistent ? support.appendingPathComponent(
            "LocalCodex/CodexHome/GeminiCAPTCHADiagnostics-v1", isDirectory: true) : nil)
        if persistent, let sharedID = profileID ?? defaults.string(forKey: Self.profileDefaultsKey).flatMap(UUID.init(uuidString:)),
           let saved = defaults.dictionary(forKey: Self.kimiProfileKey(sharedProfileID: sharedID)),
           let id = (saved["identifier"] as? String).flatMap(UUID.init(uuidString:)), id != sharedID {
            resolvedProfileID = sharedID
            kimiDedicatedProfileID = id
            if saved["enabled"] as? Bool == true { kimiModelProfileID = id }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressureSource = source
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let event = self.pressureSource?.data else { return }
                self.handleMemoryPressure(event)
            }
        }
        source.activate()
        loadSiteCookiePolicies()
        scheduleHumanCookieRuleListCompilation()
    }

    /// Resolve once for both WebKit and saved checkpoints, even if preferences
    /// change while this browser instance is alive. Private sessions never call this.
    private func persistentProfileIdentifier() -> UUID {
        precondition(persistent)
        if let resolvedProfileID { return resolvedProfileID }
        let identifier: UUID
        if let profileID {
            identifier = profileID
        } else if let existing = defaults.string(forKey: Self.profileDefaultsKey).flatMap(UUID.init(uuidString:)) {
            identifier = existing
        } else {
            identifier = UUID()
            defaults.set(identifier.uuidString, forKey: Self.profileDefaultsKey)
        }
        resolvedProfileID = identifier
        return identifier
    }

    private func persistentFaviconCache() -> BrowserFaviconCache? {
        guard persistent else { return nil }
        if let faviconCache { return faviconCache }
        let profile = persistentProfileIdentifier()
        let directory: URL
        if let faviconCacheDirectory {
            directory = faviconCacheDirectory.appendingPathComponent(profile.uuidString.lowercased(), isDirectory: true)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
            directory = caches.appendingPathComponent("Computa/FaviconCache-v1/" + profile.uuidString.lowercased(), isDirectory: true)
        }
        let cache = BrowserFaviconCache(directory: directory)
        faviconCache = cache
        return cache
    }

    var historyLibrary: ChromeProfileLibrary? { persistentPlacesLibrary() }

    func cachedFavicon(for url: URL) -> Data? {
        persistentFaviconCache()?.load(for: url)
    }

    func flushHistoryWrites() async {
        await withCheckedContinuation { continuation in
            Self.historyWriteQueue.async { continuation.resume() }
        }
    }

    private func persistentPlacesLibrary() -> ChromeProfileLibrary? {
        guard persistent else { return nil }
        if let placesLibrary { return placesLibrary }
        let library: ChromeProfileLibrary?
        if let placesDatabaseURL {
            library = ChromeProfileLibrary(database: placesDatabaseURL)
        } else {
            library = ChromeProfileLibrary(profile: persistentProfileIdentifier())
        }
        placesLibrary = library
        return library
    }

    func isKimiProfileTab(_ id: UUID) -> Bool { entries[id]?.tab.kimiProfileID != nil }

    func setupTab(for provider: EmbeddedWebModelTransport.Provider) -> EmbeddedBrowserTab? {
        humanTabs.first { !$0.isPopup && $0.setupProvider == provider
            && (provider != .kimi || $0.kimiProfileID == kimiModelProfileID) }
    }

    /// Navigation is a reason to check the catalog. Only the provider adapter can confirm access.
    func checkSetupLanding(tabID: UUID) {
        guard !isShutdown, selectedTabID == tabID, let entry = entries[tabID],
              !entry.isModelOwned, !entry.isToolOwned, !entry.tab.isPopup, !entry.view.isLoading,
              entry.recoverySettledGeneration == entry.tab.documentGeneration,
              let provider = entry.tab.setupProvider, let url = entry.view.url,
              provider.accepts(url.absoluteString), !EmbeddedBrowserURLPolicy.isSignInAddress(url) else { return }
        onSetupPageReady?(tabID, entry.tab.documentGeneration)
    }

    func openProviderSignIn(_ provider: EmbeddedWebModelTransport.Provider) throws {
        if provider == .kimi, kimiModelProfileID != nil {
            try openKimiSetup(usingDedicatedProfile: true)
        } else {
            try openSharedProviderSetup(provider)
        }
    }

    func openKimiSetup(usingDedicatedProfile: Bool) throws {
        if usingDedicatedProfile {
            let id = try openKimiModelSignIn(loadHome: true)
            guard let tab = humanTab(id: id) else { throw Failure.tabClosed }
            tab.setupProvider = .kimi
            onWorkspacePageChanged?()
        } else {
            try openSharedProviderSetup(.kimi)
            useSharedKimiModelProfile()
        }
    }

    private func openSharedProviderSetup(_ provider: EmbeddedWebModelTransport.Provider) throws {
        if let tab = humanTabs.first(where: { !$0.isPopup && $0.setupProvider == provider && $0.kimiProfileID == nil }) {
            selectTab(tab.id)
            return
        }
        let id = try createTab(url: nil, select: true, modelOwned: false, suppressHumanCookiePolicy: true)
        guard let tab = humanTab(id: id) else { throw Failure.tabClosed }
        tab.setupProvider = provider
        if let entry = entries[id] { applyHumanCookieRuleList(to: entry) }
        onWorkspacePageChanged?()
        tab.isWebInspectorAvailable = false
        do { try navigate(tabID: id, to: provider.startURL) }
        catch { closeTab(id); throw error }
    }

    func cliSignInTab(for route: String) -> EmbeddedBrowserTab? {
        humanTabs.first { !$0.isPopup && $0.cliSignInRoute == route }
    }

    /// Open a provider CLI's OAuth flow inside Kolmogor's built-in browser.
    /// Account switches use an ephemeral data store so a fresh sign-in screen
    /// appears without logging out existing human tabs in the shared profile.
    @discardableResult
    func openCLISignIn(route: String, name: String, url: URL, ephemeral: Bool) throws -> UUID {
        try EmbeddedBrowserURLPolicy.validate(url)
        guard url.scheme?.lowercased() == "https" else { throw EmbeddedBrowserURLPolicy.Rejection.unsupportedScheme }
        if let existing = cliSignInTab(for: route) { closeTab(existing.id) }
        let store = ephemeral ? WKWebsiteDataStore.nonPersistent() : nil
        let id = try createTab(url: nil, select: true, modelOwned: false, ephemeralSignInStore: store, suppressHumanCookiePolicy: true)
        guard let tab = humanTab(id: id) else { throw Failure.tabClosed }
        tab.cliSignInRoute = route
        if let entry = entries[id] { applyHumanCookieRuleList(to: entry) }
        tab.cliSignInName = name
        tab.cliSignInLaunchURL = url
        tab.isWebInspectorAvailable = false
        onWorkspacePageChanged?()
        do { try navigate(tabID: id, to: url) }
        catch { closeTab(id); throw error }
        return id
    }

    func useSharedKimiModelProfile() {
        guard !isShutdown, kimiModelProfileID != nil else { return }
        kimiModelProfileID = nil
        saveKimiModelProfile()
    }

    private func openKimiModelSignIn(loadHome: Bool) throws -> UUID {
        let profileID = kimiDedicatedProfileID ?? UUID()
        let existing = humanTabs.first { !$0.isPopup && $0.kimiProfileID == profileID }
        if let existing { try wakeTabIfNeeded(existing.id) }
        let profile = try kimiProfile(id: profileID)
        let tabID: UUID
        if let tab = existing {
            guard entries[tab.id]?.view.configuration.websiteDataStore === profile.store else { throw Failure.kimiProfileUnavailable }
            selectTab(tab.id)
            tabID = tab.id
        } else {
            tabID = try createTab(select: true, modelOwned: false, kimiProfile: profile)
            do {
                if loadHome { try navigate(tabID: tabID, to: EmbeddedWebModelTransport.Provider.kimi.startURL) }
            } catch {
                closeTab(tabID)
                throw error
            }
        }
        kimiDedicatedProfileID = profile.id
        kimiDedicatedStore = profile.store
        kimiModelProfileID = profile.id
        saveKimiModelProfile()
        return tabID
    }

    private func kimiProfile(id: UUID) throws -> KimiProfile {
        guard !isShutdown else { throw Failure.sessionClosed }
        guard kimiDedicatedProfileID == nil || kimiDedicatedProfileID == id,
              !persistent || id != persistentProfileIdentifier() else { throw Failure.kimiProfileUnavailable }
        let store = kimiDedicatedStore ?? (persistent ? WKWebsiteDataStore(forIdentifier: id) : .nonPersistent())
        guard store !== websiteDataStore else { throw Failure.kimiProfileUnavailable }
        return KimiProfile(id: id, store: store)
    }

    private func saveKimiModelProfile() {
        guard persistent, let id = kimiDedicatedProfileID else { return }
        let saved: [String: Any] = ["identifier": id.uuidString, "enabled": kimiModelProfileID == id]
        defaults.set(saved, forKey: Self.kimiProfileKey(sharedProfileID: persistentProfileIdentifier()))
    }

    var savedHumanVerificationCheckpointIDs: [String: UUID] {
        guard persistent else { return transientHumanVerificationCheckpoints }
        return EmbeddedHumanVerificationStore(defaults: defaults, profileID: persistentProfileIdentifier()).load()
    }

    var savedHumanVerificationProviders: Set<String> { Set(savedHumanVerificationCheckpointIDs.keys) }

    struct HumanVerificationRecoveryCandidate: Equatable, Sendable {
        let id = UUID()
        let provider: String
        let checkpointID: UUID
        let tabID: UUID
        let committedDocumentID: UUID
        let documentID: UUID
        let documentGeneration: UUID
    }

    /// A settled normal human landing is recovery intent, never authentication
    /// proof. The transport separately requires its exact cached sign-in gate.
    struct ProviderSignInRecoveryCandidate: Equatable, Sendable {
        let id = UUID()
        let provider: String
        let tabID: UUID
        let committedDocumentID: UUID
        let documentID: UUID
        let documentGeneration: UUID
    }

    func isProviderSignInRecoveryCandidateCurrent(_ candidate: ProviderSignInRecoveryCandidate) -> Bool {
        guard !isShutdown,
              let entry = entries[candidate.tabID], entry.isDesktopHumanRecoverySource,
              !entry.recoveryToolUsed, entry.toolPopupContext == nil,
              entry.humanCommittedDocumentID == candidate.committedDocumentID,
              entry.tab.documentID == candidate.documentID, entry.tab.documentGeneration == candidate.documentGeneration,
              entry.recoveryCommittedGeneration == candidate.documentGeneration,
              entry.recoverySettledGeneration == candidate.documentGeneration,
              entry.navigation == nil, !entry.view.isLoading, !entry.tab.isLoading, entry.tab.error == nil,
              signInRecoveryProvider(for: entry)?.rawValue == candidate.provider else { return false }
        return true
    }

    private func signInRecoveryProvider(for entry: Entry) -> EmbeddedWebModelTransport.Provider? {
        if entry.view.url == EmbeddedWebModelTransport.Provider.deepseek.startURL { return .deepseek }
        guard !entry.tab.isPopup,
              entry.view.url == EmbeddedWebModelTransport.Provider.chatgpt.startURL else { return nil }
        return .chatgpt
    }

    private func observeProviderSignInRecovery(_ entry: Entry) {
        guard let callback = onProviderSignInRecoveryCandidate,
              let provider = signInRecoveryProvider(for: entry) else { return }
        let candidate = ProviderSignInRecoveryCandidate(provider: provider.rawValue, tabID: entry.tab.id,
            committedDocumentID: entry.humanCommittedDocumentID, documentID: entry.tab.documentID,
            documentGeneration: entry.tab.documentGeneration)
        guard isProviderSignInRecoveryCandidateCurrent(candidate),
              entry.providerSignInRecoveryAttemptedDocumentID != entry.tab.documentID else { return }
        entry.providerSignInRecoveryAttemptedDocumentID = entry.tab.documentID
        callback(candidate)
    }

    var humanVerificationRecoveryReports: [String: EmbeddedHumanVerificationStore.RecoveryReport] {
        guard persistent else { return transientRecoveryReports }
        return EmbeddedHumanVerificationStore(defaults: defaults, profileID: persistentProfileIdentifier()).loadRecoveryReports()
    }

    func recordHumanVerificationRecovery(_ candidate: HumanVerificationRecoveryCandidate,
        phase: EmbeddedHumanVerificationStore.RecoveryReport.Phase,
        reason: EmbeddedHumanVerificationStore.RecoveryReport.Reason) {
        var reports = humanVerificationRecoveryReports
        // A late completion must not replace a newer candidate's diagnostic.
        guard phase == .requested || reports[candidate.provider]?.recoveryID == candidate.id else { return }
        reports[candidate.provider] = .init(checkpointID: candidate.checkpointID, recoveryID: candidate.id, phase: phase, reason: reason)
        if persistent {
            EmbeddedHumanVerificationStore(defaults: defaults, profileID: persistentProfileIdentifier()).saveRecoveryReports(reports)
        } else { transientRecoveryReports = reports }
    }

    func isHumanVerificationRecoveryCandidateCurrent(_ candidate: HumanVerificationRecoveryCandidate) -> Bool {
        isHumanVerificationRecoverySourceCurrent(candidate)
            && savedHumanVerificationCheckpointIDs[candidate.provider] == candidate.checkpointID
    }

    /// Freshness only after a separately verified discovery and cleanup. This
    /// does not clear a checkpoint, authorize a probe or establish recovery.
    func isHumanVerificationRecoverySourceCurrentAfterDiscovery(_ candidate: HumanVerificationRecoveryCandidate) -> Bool {
        isHumanVerificationRecoverySourceCurrent(candidate)
            && savedHumanVerificationCheckpointIDs[candidate.provider] == nil
    }

    private func isHumanVerificationRecoverySourceCurrent(_ candidate: HumanVerificationRecoveryCandidate) -> Bool {
        guard !isShutdown, let entry = entries[candidate.tabID], entry.isDesktopHumanRecoverySource,
              !entry.recoveryToolUsed, entry.toolPopupContext == nil,
              entry.humanCommittedDocumentID == candidate.committedDocumentID,
              entry.tab.documentID == candidate.documentID, entry.tab.documentGeneration == candidate.documentGeneration,
              entry.recoveryCommittedGeneration == candidate.documentGeneration,
              entry.recoverySettledGeneration == candidate.documentGeneration,
              entry.geminiRecoveryNavigationStart?.generation == candidate.documentGeneration,
              entry.geminiRecoveryNavigationStart?.checkpointID == candidate.checkpointID,
              entry.geminiRecoveryHTTPFailureGeneration != candidate.documentGeneration,
              entry.navigation == nil, !entry.view.isLoading, !entry.tab.isLoading, entry.tab.error == nil,
              EmbeddedHumanVerificationStore.recoveryProvider(forTrustedHumanURL: entry.view.url) == candidate.provider else { return false }
        return true
    }

    private func observeHumanVerificationRecovery(_ entry: Entry) {
        guard let callback = onHumanVerificationRecoveryCandidate,
              let provider = EmbeddedHumanVerificationStore.recoveryProvider(forTrustedHumanURL: entry.view.url),
              let checkpointID = entry.geminiRecoveryNavigationStart?.checkpointID else { return }
        let candidate = HumanVerificationRecoveryCandidate(provider: provider, checkpointID: checkpointID,
            tabID: entry.tab.id, committedDocumentID: entry.humanCommittedDocumentID,
            documentID: entry.tab.documentID, documentGeneration: entry.tab.documentGeneration)
        guard isHumanVerificationRecoveryCandidateCurrent(candidate),
              entry.recoveryAttemptedCheckpointID != checkpointID || entry.recoveryAttemptedDocumentID != entry.humanCommittedDocumentID else { return }
        entry.recoveryAttemptedCheckpointID = checkpointID
        entry.recoveryAttemptedDocumentID = entry.humanCommittedDocumentID
        recordHumanVerificationRecovery(candidate, phase: .requested, reason: .healthyHumanDocument)
        callback(candidate)
    }

    /// Re-observing a saved gate in the model transport does not make it newer.
    func recordHumanVerificationRequired(provider: String) {
        recordHumanVerificationRequired(provider: provider, renewObservation: false)
    }

    private func recordHumanVerificationRequired(provider: String, renewObservation: Bool) {
        guard EmbeddedHumanVerificationStore.providers.contains(provider) else { return }
        var checkpoints = savedHumanVerificationCheckpointIDs
        guard renewObservation || checkpoints[provider] == nil else { return }
        checkpoints[provider] = UUID()
        saveHumanVerificationCheckpoints(checkpoints)
    }

    func clearHumanVerificationRequired(provider: String) {
        guard EmbeddedHumanVerificationStore.providers.contains(provider) else { return }
        var checkpoints = savedHumanVerificationCheckpointIDs
        guard checkpoints.removeValue(forKey: provider) != nil else { return }
        saveHumanVerificationCheckpoints(checkpoints)
    }

    private func saveHumanVerificationCheckpoints(_ checkpoints: [String: UUID]) {
        if persistent {
            EmbeddedHumanVerificationStore(defaults: defaults, profileID: persistentProfileIdentifier()).save(checkpoints)
        } else {
            transientHumanVerificationCheckpoints = checkpoints
        }
        for entry in entries.values where entry.isModelOwned { signalModelChange(entry) }
    }

    private func dataStore() -> WKWebsiteDataStore {
        if let websiteDataStore { return websiteDataStore }
        let store: WKWebsiteDataStore
        if persistent {
            store = WKWebsiteDataStore(forIdentifier: persistentProfileIdentifier())
        } else {
            store = .nonPersistent()
        }
        websiteDataStore = store
        let timeline = GeminiVerificationCookieTimeline(store: store.httpCookieStore, sink: { [weak self] event in
            self?.recordGeminiDiagnosticCookieEvent(event)
            if let data = try? event.logData(), data.count <= 1_000 {
                Self.inferencePrewarmLog.notice("geminiVerificationCookieTimeline \(String(decoding: data, as: UTF8.self), privacy: .public)")
            }
            #if DEBUG
            self?.geminiCookieTimelineSinkForTesting?(event)
            #endif
        })
        geminiCookieTimeline = timeline
        timeline.start()
        if persistent {
            // ComputaApp creates one session and injects it into AppState; that
            // session owns this profile and one migration shared by all tabs.
            #if DEBUG
            if let removal = cacheIdentityRemovalForTesting {
                cacheIdentity = EmbeddedBrowserCacheIdentity(profileID: persistentProfileIdentifier(),
                    identity: EmbeddedBrowserIdentity.currentCacheIdentity, defaults: defaults, remove: removal)
            } else {
                cacheIdentity = EmbeddedBrowserCacheIdentity(profileID: persistentProfileIdentifier(), store: store, defaults: defaults)
            }
            #else
            cacheIdentity = EmbeddedBrowserCacheIdentity(profileID: persistentProfileIdentifier(), store: store, defaults: defaults)
            #endif
        }
        let registry: ChatGPTTemporaryCookieRegistry?
        if persistent {
            let profile = persistentProfileIdentifier()
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            let directory = cookieRetirementDirectory ?? support
                .appendingPathComponent("Computa/BrowserCookieRetirement-v1/" + profile.uuidString.lowercased(), isDirectory: true)
            registry = ChatGPTTemporaryCookieRegistry(directory: directory, profileID: profile)
        } else { registry = nil }
        temporaryCookieRetirement = ChatGPTTemporaryCookieRetirement(store: ChatGPTWKTemporaryCookieStore(store.httpCookieStore),
            registry: registry, initiallySuspended: exclusiveCookieMaintenance != nil,
            protection: { [weak self] in self?.protectedChatGPTConversationIDs() })
        return store
    }

    /// Only admitted native temporary first-message lineage may call this.
    /// Page selection IDs and cookie-name deltas never enter this path.
    func recordOwnedTemporaryChatGPTRoutes(_ ids: Set<UUID>, tabID: UUID, view: WKWebView,
                                         ownerToken: String, generation: UUID, firstUserFingerprint: String) {
        guard !isShutdown, !ids.isEmpty, ids.count <= 2, let entry = entries[tabID], entry.isModelOwned,
              entry.view === view, entry.modelChanges?.ownerToken == ownerToken,
              entry.tab.documentGeneration == generation, Self.inspectorOriginAllowed(view.url),
              firstUserFingerprint.utf8.count == 64,
              firstUserFingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              entry.ownedTemporaryChatGPTRoutes.union(ids).count <= 2 else { return }
        entry.ownedTemporaryChatGPTRoutes.formUnion(ids)
    }

    func settleChatGPTTemporaryCookieRetirement(until deadline: ContinuousClock.Instant) async -> Bool {
        guard !isShutdown else { return false }
        _ = dataStore()
        return await temporaryCookieRetirement?.settle(until: deadline) ?? false
    }

    func admitChatGPTAfterCookieCallbacks(until deadline: ContinuousClock.Instant) async -> Bool {
        guard !isShutdown, exclusiveCookieMaintenance == nil else { return false }
        _ = dataStore()
        _ = await temporaryCookieRetirement?.settle(until: deadline)
        return temporaryCookieRetirement?.canAdmit == true
    }

    /// Startup-only native maintenance. The operation must await every issued
    /// store callback before returning, including cancellation/timeout paths.
    /// The lease cannot be granted while any tab or retirement callback exists.
    func withExclusiveCookieMaintenance<Result>(
        _ operation: @MainActor (WKHTTPCookieStore, UUID, @escaping @MainActor () -> Bool) async -> Result
    ) async -> Result? {
        guard !isShutdown, tabs.isEmpty, inferenceCookieSeeds.isEmpty, inferenceCookieValidations.isEmpty, exclusiveCookieMaintenance == nil else { return nil }
        let lease = UUID(), revision = chatGPTResumeProtectionRevision
        exclusiveCookieMaintenance = lease
        var suspended = false
        defer {
            if exclusiveCookieMaintenance == lease { exclusiveCookieMaintenance = nil }
            if suspended { _ = temporaryCookieRetirement?.setSuspended(false) }
        }
        let store = dataStore()
        guard temporaryCookieRetirement?.setSuspended(true) == true else { return nil }
        suspended = true
        _ = await temporaryCookieRetirement?.settle(until: .now + .seconds(2))
        guard !isShutdown, tabs.isEmpty, exclusiveCookieMaintenance == lease,
              temporaryCookieRetirement?.hasPendingCallback == false else { return nil }
        let profile = persistent ? persistentProfileIdentifier() : (profileID ?? transientProfileID)
        return await operation(store.httpCookieStore, profile, { [weak self] in
            guard let self else { return false }
            return !self.isShutdown && self.tabs.isEmpty && self.exclusiveCookieMaintenance == lease
                && self.websiteDataStore === store && self.chatGPTResumeProtectionRevision == revision
        })
    }

    func cookieMaintenanceProtectedIDs() -> Set<UUID>? {
        guard tabs.isEmpty, exclusiveCookieMaintenance != nil else { return nil }
        return protectedChatGPTConversationIDs()
    }

    /// Native future resume owners reserve IDs before allowing an admission.
    /// Unknown or over-bound inventories conservatively defer maintenance.
    func holdChatGPTConversationResumeIDs(_ ids: Set<UUID>?, owner: UUID) {
        chatGPTResumeProtectionRevision &+= 1
        guard chatGPTResumeProtections[owner] != nil || uncertainChatGPTResumeProtections.contains(owner)
                || chatGPTResumeProtections.count + uncertainChatGPTResumeProtections.count < 32 else {
            chatGPTResumeProtectionOverflow = true; return
        }
        if let ids, ids.count <= 512, chatGPTResumeProtections.count < 32 || chatGPTResumeProtections[owner] != nil {
            chatGPTResumeProtections[owner] = ids; uncertainChatGPTResumeProtections.remove(owner)
        } else { uncertainChatGPTResumeProtections.insert(owner) }
    }

    func releaseChatGPTConversationResumeIDs(owner: UUID) {
        chatGPTResumeProtectionRevision &+= 1
        chatGPTResumeProtections.removeValue(forKey: owner); uncertainChatGPTResumeProtections.remove(owner)
        temporaryCookieRetirement?.requestSweep()
    }

    private func protectedChatGPTConversationIDs() -> Set<UUID>? {
        guard !isShutdown, !chatGPTResumeProtectionOverflow, uncertainChatGPTResumeProtections.isEmpty else { return nil }
        var ids = chatGPTResumeProtections.values.reduce(into: Set<UUID>()) { $0.formUnion($1) }
        guard ids.count <= 512 else { return nil }
        func add(_ url: URL?) -> Bool {
            if let id = ChatGPTTemporaryConversationRoutes.id(from: url) { ids.insert(id) }
            else if let url, EmbeddedWebModelTransport.Provider.chatgpt.conversationURL(url.absoluteString) != nil { return false }
            return ids.count <= 512
        }
        for tab in tabs where tab.isDormant {
            guard add(tab.url) else { return nil }
        }
        for entry in entries.values {
            ids.formUnion(entry.ownedTemporaryChatGPTRoutes)
            let history = entry.view.backForwardList
            let back = history.backList, forward = history.forwardList
            guard back.count <= 256, forward.count <= 256 else { return nil }
            // A human/tool SPA can switch routes without a navigation delegate.
            // History may restore that writer. Defer maintenance for its whole
            // ChatGPT lifetime; never guess which IDs it might use next.
            let humanURLs = [entry.view.url, entry.tab.url, entry.pendingConversationURL, history.currentItem?.url]
                + back.map { Optional($0.url) } + forward.map { Optional($0.url) }
            if !entry.isModelOwned, humanURLs.contains(where: { $0?.host?.lowercased() == "chatgpt.com" }) { return nil }
            if (entry.view.isLoading || entry.tab.isLoading), entry.view.url == nil || entry.pendingConversationURL?.host == "chatgpt.com"
                || entry.view.url?.host == "chatgpt.com" { return nil }
            if entry.view.url?.host == "chatgpt.com", ChatGPTTemporaryConversationRoutes.id(from: entry.view.url) == nil { return nil }
            guard add(entry.view.url), add(entry.tab.url), add(entry.pendingConversationURL), add(history.currentItem?.url) else { return nil }
            for item in back + forward { guard add(item.url) else { return nil } }
            guard ids.count <= 512 else { return nil }
        }
        return ids
    }

    @discardableResult
    func createTab(url: URL? = nil, select: Bool = true, requestsMobileSite: Bool = false,
                   fromAddressBar: Bool = false, choice: ChromeProfileLibrary.AddressChoice? = nil) throws -> UUID {
        let id = try createTab(url: url, select: select, modelOwned: false, requestsMobileSite: requestsMobileSite)
        if fromAddressBar, let url, let entry = entries[id] { markAddressLoad(entry, url: url, choice: choice) }
        return id
    }

    private func createTab(url: URL? = nil, select: Bool, modelOwned: Bool, toolOwned: Bool = false,
                           requestsMobileSite: Bool = false, workspaceID: UUID = UUID(), isolatedChatGPTStore: WKWebsiteDataStore? = nil, ephemeralSignInStore: WKWebsiteDataStore? = nil, kimiProfile: KimiProfile? = nil, waking: EmbeddedBrowserTab? = nil, linkSourcePage: UUID? = nil, suppressHumanCookiePolicy: Bool = false) throws -> UUID {
        do {
            guard !isShutdown else { throw Failure.sessionClosed }
            guard !(modelOwned || toolOwned) || occupiedAgentSlots < maximumAgentTabs else { throw Failure.tabLimit(maximumAgentTabs) }
            if let url { try EmbeddedBrowserURLPolicy.validate(url) }
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = kimiProfile?.store ?? ephemeralSignInStore ?? isolatedChatGPTStore ?? dataStore()
            // This fresh controller has no native script handlers, scripts, or UI resource scheme.
            configuration.userContentController = WKUserContentController()
            // OAuth can open a window after an asynchronous response, beyond
            // the original click's gesture. Human popups still use bounded capacity
            // and navigation policy; inference-owned pages cannot open them.
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = !modelOwned && !toolOwned
            if modelOwned {
                // Inference pages must keep executing while privately hosted.
                // This public macOS 14 policy controls inactive/detached view
                // scheduling; it grants no browser or model authority.
                configuration.preferences.inactiveSchedulingPolicy = .none
            }
            if modelOwned, isolatedChatGPTStore != nil {
                let arm = defaults.object(forKey: "ComputaRendererFailureDiagnosticExpiresAt")
                if let script = Self.rendererStartupDiagnosticScript(armedUntil: arm, source: {
                    Self.rendererDiagnosticSource(named: "chatgpt-renderer-startup-diagnostic")
                }) { configuration.userContentController.addUserScript(script) }
                for script in Self.rendererRegexDiagnosticScripts(armedUntil: arm, source: {
                    Self.rendererDiagnosticSource(named: "chatgpt-regex-diagnostic")
                }) { configuration.userContentController.addUserScript(script) }
            }
            configuration.defaultWebpagePreferences.allowsContentJavaScript = true
            let entry = try registerTab(configuration: configuration, select: select, modelOwned: modelOwned, toolOwned: toolOwned,
                                        usesIsolatedChatGPTProfile: isolatedChatGPTStore != nil, kimiProfileID: kimiProfile?.id,
                                        requestsMobileSite: requestsMobileSite, workspaceID: workspaceID, waking: waking,
                                        linkSourcePage: linkSourcePage, suppressHumanCookiePolicy: suppressHumanCookiePolicy)
            if toolOwned { mountModelView(entry) }
            // Empty tabs intentionally do not load a homepage or trigger any network request.
            if let url {
                try navigate(entry, to: url, initialRequest: true)
            }
            return entry.tab.id
        } catch {
            if !modelOwned { errorMessage = error.localizedDescription }
            throw error
        }
    }

    private func registerTab(configuration: WKWebViewConfiguration, select: Bool, modelOwned: Bool, toolOwned: Bool = false,
                             popupOpenerTabID: UUID? = nil, usesIsolatedChatGPTProfile: Bool = false,
                             kimiProfileID: UUID? = nil, requestsMobileSite: Bool = false, workspaceID: UUID = UUID(), waking: EmbeddedBrowserTab? = nil, linkSourcePage: UUID? = nil, suppressHumanCookiePolicy: Bool = false) throws -> Entry {
        guard !isShutdown else { throw Failure.sessionClosed }
        guard exclusiveCookieMaintenance == nil else { throw Failure.cookieMaintenancePending }
        if popupOpenerTabID != nil, entries.values.lazy.filter(\.countsAgainstPopupLimit).count >= maximumPopups {
            throw Failure.popupLimit(maximumPopups)
        }
        // Apply before construction/initial navigation for human, tool, model
        // and popup tabs. Keep WebKit's own platform/engine user-agent prefix.
        configuration.applicationNameForUserAgent = EmbeddedBrowserIdentity.currentApplicationName
        let ownsLoginMonitor = !modelOwned && !toolOwned && popupOpenerTabID == nil
        if !modelOwned && !toolOwned {
            // Let WebKit traverse page links and controls before focus leaves for the toolbar.
            configuration.preferences.tabFocusesLinks = true
            EmbeddedBrowserFindHighlight.prepare(configuration.userContentController)
        }
        if ownsLoginMonitor {
            if persistent { revalidation.install(on: configuration.userContentController) }
            if persistent && !suppressHumanCookiePolicy && !usesIsolatedChatGPTProfile && kimiProfileID == nil && PhonePasskey.helper != nil {
                PhonePasskey.install(on: configuration.userContentController, handler: EmbeddedPhonePasskeyHandler(self))
            }
            configuration.userContentController.addUserScript(WKUserScript(
                source: BrowserLoginControls.loginMonitorScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: .defaultClient
            ))
            configuration.userContentController.add(
                EmbeddedLoginMonitorHandler(session: self),
                contentWorld: .defaultClient,
                name: BrowserLoginControls.loginMonitorHandlerName
            )
        }
        let tab = waking ?? EmbeddedBrowserTab(workspaceID: workspaceID, isPopup: popupOpenerTabID != nil, kimiProfileID: kimiProfileID, requestsMobileSite: requestsMobileSite)
        let view: WKWebView
        #if DEBUG
        if modelOwned, let factory = modelViewFactoryForTesting { view = factory(configuration) }
        else {
            view = EmbeddedModelWebView(frame: modelOwned || toolOwned ? NSRect(x: 0, y: 0, width: 1_024, height: 768) : .zero,
                                        configuration: configuration)
        }
        #else
        view = EmbeddedModelWebView(frame: modelOwned || toolOwned ? NSRect(x: 0, y: 0, width: 1_024, height: 768) : .zero,
                                    configuration: configuration)
        #endif
        if requestsMobileSite { view.customUserAgent = EmbeddedBrowserIdentity.mobileSiteUserAgent }
        if kimiProfileID != nil, view.configuration.websiteDataStore !== configuration.websiteDataStore {
            throw Failure.kimiProfileUnavailable
        }
        (view as? EmbeddedModelWebView)?.protectsNativeFocus = modelOwned || toolOwned
        // Inspection is an explicit, ephemeral choice for each human tab.
        // An inspectable opener must not grant it to a new popup.
        view.isInspectable = false
        tab.isWebInspectorAvailable = !modelOwned && !toolOwned && kimiProfileID == nil && tab.setupProvider == nil && tab.cliSignInRoute == nil
        let delegate = EmbeddedBrowserDelegate(session: self, tabID: tab.id)
        view.navigationDelegate = delegate
        view.uiDelegate = delegate
        view.allowsBackForwardNavigationGestures = true
        let entry = Entry(tab: tab, view: view, delegate: delegate, isModelOwned: modelOwned, isToolOwned: toolOwned,
                          popupOpenerTabID: popupOpenerTabID, usesIsolatedChatGPTProfile: usesIsolatedChatGPTProfile,
                          ownsLoginMonitor: ownsLoginMonitor, suppressesHumanCookiePolicy: suppressHumanCookiePolicy)
        entries[tab.id] = entry
        applyHumanCookieRuleList(to: entry)
        (view as? EmbeddedModelWebView)?.nativeWidthChanged = { [weak entry] in
            guard let entry, entry.pageFit != .manual else { return }
            entry.pageFit.cancelMeasurement()
            entry.applyPresentedZoom()
        }
        tab.isDormant = false
        if waking == nil { tabs.append(tab) }
        // Inactive creation stays inactive, including the first inference tab.
        if waking == nil && !modelOwned && !toolOwned {
            onWorkspaceTabOpened?(tab.workspaceID, linkSourcePage ?? popupOpenerTabID.flatMap { entries[$0]?.tab.workspaceID })
        }
        if select {
            pendingHumanFocusTabID = nil
            updateSelection(to: tab.id)
        }
        observe(entry)
        if !modelOwned { errorMessage = nil }
        return entry
    }

    /// WebKit reports a primary mouse click as button 1 in a navigation action
    /// (unlike NSEvent.buttonNumber). Scripted DOM activations are not gestures.
    /// Cancel at the policy boundary for both in-frame and target=_blank links:
    /// the original page must neither navigate nor open a second, OAuth-style popup.
    fileprivate func openModifiedLink(_ action: WKNavigationAction, from view: WKWebView, tabID: UUID) -> Bool {
        let keys = action.modifierFlags.intersection([.command, .shift, .control, .option])
        guard action.navigationType == .linkActivated, action.buttonNumber == 1,
              keys == [.command] || keys == [.command, .shift], !action.shouldPerformDownload,
              action.request.httpMethod == "GET", let url = action.request.url,
              let source = entries[tabID], source.view === view,
              source.isAvailableToBrowserTools, !source.isToolOwned,
              source.toolRenderLeases.isEmpty, source.toolPopupContext?.documentID != source.humanCommittedDocumentID
        else { return false }
        do {
            // A fresh top-level GET in the regular human profile. No script
            // opener, form body, popup lifecycle, or cross-window focus transfer.
            _ = try createTab(url: url, select: keys.contains(.shift), modelOwned: false,
                              requestsMobileSite: source.tab.requestsMobileSite, linkSourcePage: source.tab.workspaceID)
        } catch {
            report(error.localizedDescription, tabID: tabID)
        }
        return true
    }

    fileprivate func createPopup(from source: WKWebView, tabID: UUID,
                                 configuration: WKWebViewConfiguration, request: URLRequest) -> WKWebView? {
        guard let opener = entries[tabID], opener.view === source else { return nil }
        do {
            guard !opener.isModelOwned else { throw Failure.modelPopupUnsupported }
            guard !opener.isToolOwned else { throw Failure.toolPopupUnsupported }
            if opener.toolPopupContext?.documentID == opener.humanCommittedDocumentID {
                opener.toolPopupContext?.rejected = true
                // A rejected task popup must not poison the borrowed human
                // document's error state or prevent a subsequent read.
                return nil
            }
            // window.open('', name) supplies an empty relative URL rather than
            // nil/about:blank. WebKit owns that initial blank document.
            if let url = request.url, !url.absoluteString.isEmpty { try EmbeddedBrowserURLPolicy.validate(url) }
            guard configuration.websiteDataStore === source.configuration.websiteDataStore else {
                throw Failure.popupProfileMismatch
            }
            // Preserve WebKit's configuration, opener and initial navigation.
            // Registration adds the same browser identity; never load again.
            let popup = try registerTab(configuration: configuration, select: true, modelOwned: false,
                                        popupOpenerTabID: tabID, kimiProfileID: opener.tab.kimiProfileID,
                                        requestsMobileSite: opener.tab.requestsMobileSite,
                                        suppressHumanCookiePolicy: opener.suppressesHumanCookiePolicy || opener.tab.setupProvider != nil || opener.tab.cliSignInRoute != nil)
            if case .signIn = opener.popupPinNavigation { popup.popupPinNavigation = .signIn }
            popup.popupPinNavigation.request(request)
            popup.tab.setupProvider = opener.tab.setupProvider
            popup.tab.cliSignInRoute = opener.tab.cliSignInRoute
            popup.tab.cliSignInName = opener.tab.cliSignInName
            popup.tab.cliSignInLaunchURL = opener.tab.cliSignInLaunchURL
            applyHumanCookieRuleList(to: popup)
            opener.openedPopup = true
            opener.tab.error = nil
            if popup.tab.setupProvider != nil || popup.tab.cliSignInRoute != nil { popup.tab.isWebInspectorAvailable = false }
            return popup.view
        } catch {
            report(error.localizedDescription, tabID: tabID)
            return nil
        }
    }

    fileprivate func closePopup(_ view: WKWebView, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view, !entry.isModelOwned,
              entry.popupOpenerTabID != nil else { return }
        closeTab(tabID)
    }

    private func updateSelection(to id: UUID, notifyWorkspace: Bool = true) {
        let previous = selectedTabID
        if let previous, previous != id {
            entries[previous]?.delegate.filePicker.cancel()
            entries[previous]?.phoneActivation = .init()
            entries[previous]?.tab.phonePasskey?.cancel()
        }
        if let previous, previous != id, let tab = entries[previous]?.tab, tab.phoneSignInArmed {
            cancelPhoneSignIn(tab, message: "Phone sign-in stopped when you switched tabs. Reload to try again.")
        }
        selectedTabID = id
        if notifyWorkspace, let page = humanTab(id: id), entries[id]?.isToolOwned != true {
            onWorkspacePageSelected?(page.workspaceID)
        }
        if let previous, previous != id, let old = entries[previous] { applyMemoryPolicy(to: old) }
    }

    func selectTab(_ id: UUID, notifyWorkspace: Bool = true, focusPage: Bool = false) {
        if entries[id] == nil, humanTab(id: id)?.isChatGPTWorkspace == true {
            pendingHumanFocusTabID = nil
            updateSelection(to: id, notifyWorkspace: notifyWorkspace)
            errorMessage = nil
            onWorkspacePageChanged?()
            return
        }
        do { try wakeTabIfNeeded(id) } catch { errorMessage = error.localizedDescription; return }
        guard let entry = entries[id] else { errorMessage = Failure.tabClosed.localizedDescription; return }
        guard !entry.isModelOwned else { return }
        if focusPage && !entry.isToolOwned {
            pendingHumanFocusTabID = id
        } else if !focusPage {
            pendingHumanFocusTabID = nil
        }
        updateSelection(to: id, notifyWorkspace: notifyWorkspace)
        applyMemoryPolicy(to: entry)
        onWorkspacePageChanged?()
        errorMessage = entry.tab.error
        if focusPage, !entry.isToolOwned,
           let container = entry.presentationHost as? EmbeddedBrowserPageContainer,
           entry.view.superview === container,
           container.window != nil,
           container.focusPageIfAllowed(webView: entry.view, session: self, tabID: id, clearCommandFocus: true),
           pendingHumanFocusTabID == id {
            pendingHumanFocusTabID = nil
        }
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if tabs[index].isChatGPTWorkspace {
            let tab = tabs[index]
            let position = workspaceBrowserTabs.firstIndex(where: { $0 === tab }) ?? 0
            tabs.remove(at: index)
            #if KOLMOGOR_CHATGPT_BROWSER
            tab.closeChatGPTBrowser()
            #endif
            if selectedTabID == id {
                selectedTabID = nil
                let remaining = workspaceBrowserTabs
                if !isShutdown, !remaining.isEmpty {
                    selectTab(remaining[min(position, remaining.count - 1)].id, notifyWorkspace: false)
                }
            }
            if !isShutdown { onWorkspaceTabClosed?(tab.workspaceID, nil) }
            return
        }
        if tabs[index].isDormant {
            let tab = tabs.remove(at: index)
            if !isShutdown { onWorkspaceTabClosed?(tab.workspaceID, nil) }
            return
        }
        guard let entry = entries[id] else { return }
        entry.tab.phonePasskey?.cancel()
        cancelPhoneSignIn(entry.tab)
        // Freeze and sync evidence while this exact page, generation and its
        // delegates still exist. Failure to save never changes cleanup authority.
        if EmbeddedHumanVerificationStore.provider(forTrustedHumanURL: entry.view.url) == "gemini"
            || entry.geminiDiagnosticIncident != nil {
            captureGeminiCAPTCHA(tabID: id, view: entry.view, trigger: .beforeClose)
        }
        entry.pageFit = .manual
        entries.removeValue(forKey: id)
        entry.toolRenderLeases.removeAll()
        entry.frameBeforeToolRendering = nil
        removeResponseCompletionObserver(entry)
        revokeRequestMetadata(entry)
        revokeClaudeResponseStream(entry)
        removeGroqStatus(entry)
        removeQwenMarker(entry)
        let postBlockObservation = entry.geminiPostBlockObservation
        entry.geminiPostBlockObservation = nil
        revokeModelInspector(entry, reason: isShutdown ? .shutdown : .closed)
        revokeGroqFixtureInspector(entry, reason: isShutdown ? .shutdown : .closed)
        let wasSelected = selectedTabID == id
        let humanIndex = tabs.prefix(index).filter { $0.isChatGPTWorkspace || $0.isDormant || (entries[$0.id]?.isModelOwned == false && entries[$0.id]?.isToolOwned == false) }.count
        entry.view.isInspectable = false
        entry.tab.isWebInspectorEnabled = false
        entry.tab.isWebInspectorAvailable = false
        entry.tab.documentID = UUID()
        entry.tab.documentGeneration = UUID()
        entry.modelChanges?.close()
        entry.navigationChanges.close()
        cancelModelClocks(entry)
        if entry.ownsLoginMonitor {
            revalidation.uninstall(from: entry.view.configuration.userContentController)
            entry.view.configuration.userContentController.removeScriptMessageHandler(
                forName: PhonePasskeyScript.activationHandler, contentWorld: PhonePasskeyScript.activationWorld)
            entry.view.configuration.userContentController.removeScriptMessageHandler(
                forName: PhonePasskeyScript.handler, contentWorld: .page)
            entry.view.configuration.userContentController.removeScriptMessageHandler(
                forName: BrowserLoginControls.loginMonitorHandlerName,
                contentWorld: .defaultClient
            )
        }
        if entry.ownsCookieConsentHandler {
            entry.view.configuration.userContentController.removeScriptMessageHandler(
                forName: BrowserCookieConsentBlocker.messageHandlerName,
                contentWorld: BrowserCookieConsentBlocker.contentWorld
            )
            entry.ownsCookieConsentHandler = false
        }
        entry.cookieConsentUserScript = nil
        if pendingHumanFocusTabID == id { pendingHumanFocusTabID = nil }
        dismissedAutofillDocuments.removeValue(forKey: id)
        rememberedLoginUsernames.removeValue(forKey: id)
        if autofillPromptTabID == id { autofillPromptTabID = nil }
        if pendingLoginSave?.tabID == id { pendingLoginSave = nil }
        if let world = entry.modelSignalWorld {
            entry.view.configuration.userContentController.removeScriptMessageHandler(forName: Self.modelSignalName, contentWorld: world)
            entry.view.configuration.userContentController.removeScriptMessageHandler(forName: Self.modelDiagnosticName, contentWorld: world)
            entry.view.configuration.userContentController.removeScriptMessageHandler(forName: Self.modelClockName, contentWorld: world)
        }
        entry.delegate.invalidate()
        entry.observations.forEach { $0.invalidate() }
        entry.observations.removeAll()
        entry.navigation = nil
        entry.view.navigationDelegate = nil
        entry.view.uiDelegate = nil
        let hadNativeFocus: Bool
        if wasSelected,
           let host = entry.presentationHost as? EmbeddedBrowserPageContainer,
           entry.view.superview === host,
           let window = host.window,
           let responder = window.firstResponder as? NSView {
            hadNativeFocus = responder === entry.view || responder.isDescendant(of: host)
        } else {
            hadNativeFocus = false
        }
        entry.view.stopLoading()
        entry.view.removeFromSuperview()
        tabs.remove(at: index)
        let opener = entry.popupOpenerTabID.flatMap { entries[$0] }
        if wasSelected {
            if let opener, !opener.isModelOwned {
                if hadNativeFocus && !opener.isToolOwned {
                    pendingHumanFocusTabID = opener.tab.id
                }
                updateSelection(to: opener.tab.id, notifyWorkspace: false)
            } else {
                let remaining = workspaceBrowserTabs
                selectedTabID = nil
                if !isShutdown, !remaining.isEmpty {
                    selectTab(remaining[min(humanIndex, remaining.count - 1)].id, notifyWorkspace: false, focusPage: hadNativeFocus)
                }
            }
        }
        if !entry.isModelOwned && !entry.isToolOwned && !isShutdown { onWorkspaceTabClosed?(entry.tab.workspaceID, opener?.tab.workspaceID) }
        if !isShutdown, !entry.tab.isPopup, let route = entry.tab.cliSignInRoute {
            let childPopups = entries.values.filter { $0.popupOpenerTabID == id }.map(\.tab.id)
            for childID in childPopups { closeTab(childID) }
            onCLISignInTabClosed?(route, id)
        }
        if wasSelected, entry.tab.isPopup, let opener, entry.tab.setupProvider != nil {
            checkSetupLanding(tabID: opener.tab.id)
        }
        if !entry.isModelOwned { errorMessage = selectedTabID.flatMap { entries[$0]?.tab.error } }
        if let observation = postBlockObservation {
            observation.lease.exactViewClosed = true
            observation.callback(.closed)
        }
        if entry.usesIsolatedChatGPTProfile {
            // Its cookies never belonged to the human store; closing it grants
            // no authority to retire an ID in that separate profile.
        } else if entry.isModelOwned, !entry.ownedTemporaryChatGPTRoutes.isEmpty {
            _ = temporaryCookieRetirement?.registerClosedOwnedIDs(entry.ownedTemporaryChatGPTRoutes)
        } else { temporaryCookieRetirement?.requestSweep() }
        if !isShutdown, entry.isModelOwned, entry.view.configuration.websiteDataStore === websiteDataStore {
            geminiCookieTimeline?.observe(.modelClosed)
        }
    }

    func navigate(tabID: UUID, to url: URL, fromAddressBar: Bool = false,
                  choice: ChromeProfileLibrary.AddressChoice? = nil, automated: Bool = false) throws {
        let entry = try entry(tabID)
        entry.addressLoad = nil
        if fromAddressBar, entry.tab.isPopup, entry.tab.setupProvider == nil {
            try EmbeddedBrowserURLPolicy.validate(url)
            // Explicitly leaving a sign-in flow starts an independent human navigation in the same tab.
            entry.popupPinNavigation = .pending
            updatePopupAddress(nil, for: entry)
        }
        try navigate(entry, to: url, initialRequest: false)
        if automated { entry.automatedNavigation = entry.navigation }
        else if fromAddressBar { markAddressLoad(entry, url: url, choice: choice) }
    }

    private func markAddressLoad(_ entry: Entry, url: URL, choice: ChromeProfileLibrary.AddressChoice?) {
        guard persistent, entry.isRestorable, entry.toolRenderLeases.isEmpty,
              let navigation = entry.navigation else { return }
        entry.addressLoad = (navigation, url, choice)
    }

    private func navigate(_ entry: Entry, to url: URL, initialRequest: Bool) throws {
        do {
            try EmbeddedBrowserURLPolicy.validate(url)
            entry.initialReadOnlyRequest = initialRequest && entry.isRestorable ? url : nil
            entry.readOnlyResponse = nil
            prepareNavigation(entry, replacesDocument: true)
            entry.pendingConversationURL = url
            (entry.view as? EmbeddedModelWebView)?.captureNativeFocus()
            entry.navigation = entry.view.load(URLRequest(url: url))
            if entry.isRestorable {
                entry.restoreURL = EmbeddedBrowserURLPolicy.workspaceAddress(url)
                if persistent { onWorkspacePageChanged?() }
            }
        } catch {
            report(error.localizedDescription, tabID: entry.tab.id)
            throw error
        }
    }

    func goBack(tabID: UUID) {
        #if KOLMOGOR_CHATGPT_BROWSER
        if let tab = humanTab(id: tabID), tab.isChatGPTWorkspace { tab.chatGPTBrowser.view.goBack(); return }
        #endif
        guard let entry = entries[tabID], entry.view.canGoBack else { return }
        prepareNavigation(entry)
        entry.pendingConversationURL = entry.view.backForwardList.backItem?.url
        entry.navigation = entry.view.goBack()
    }

    func goForward(tabID: UUID) {
        guard let entry = entries[tabID], entry.view.canGoForward else { return }
        prepareNavigation(entry)
        entry.pendingConversationURL = entry.view.backForwardList.forwardItem?.url
        entry.navigation = entry.view.goForward()
    }

    func changePageZoom(_ command: BrowserPageZoomCommand, tabID: UUID) {
        guard let entry = entries[tabID], entry.isHumanPresented else { return }
        let current: CGFloat
        if case .fitted = entry.pageFit { current = entry.view.pageZoom }
        else { current = entry.tab.userPageZoom }
        entry.tab.userPageZoom = command.scale(from: current)
        entry.discardDocumentFit()
    }

    /// Capture a single natural layout in response to the menu command. The
    /// website cannot request another measurement, even if it reacts to zoom
    /// by resizing a canvas, loading content or crossing a media breakpoint.
    func fitPageToPane(tabID: UUID) {
        guard let entry = entries[tabID], entry.isHumanPresented, entry.view.bounds.width >= 1, !entry.view.isLoading,
              entry.pageFit == .manual else { return }
        let request = UUID(), document = entry.tab.documentGeneration
        entry.pageFit = .measuring(request)
        entry.applyPresentedZoom()
        entry.view.callAsyncJavaScript(EmbeddedBrowserPageFit.measureWidth, arguments: [:],
                                       in: nil, in: EmbeddedBrowserPageFit.world) { [weak entry] result in
            guard let entry, entry.pageFit == .measuring(request) else { return }
            entry.pageFit = .manual
            if entry.isHumanPresented, entry.tab.documentGeneration == document, !entry.view.isLoading,
               case let .success(value) = result, let width = value as? Double, width.isFinite, width > 0 {
                entry.pageFit = .fitted(documentWidth: width)
            }
            entry.applyPresentedZoom()
        }
    }

    func reload(tabID: UUID) {
        #if KOLMOGOR_CHATGPT_BROWSER
        if let tab = humanTab(id: tabID), tab.isChatGPTWorkspace { tab.chatGPTBrowser.view.reload(); return }
        #endif
        guard let entry = entries[tabID], entry.view.url != nil else { return }
        prepareNavigation(entry, replacesDocument: true)
        entry.pendingConversationURL = entry.view.url
        entry.navigation = entry.view.reload()
    }

    func stop(tabID: UUID) {
        guard let entry = entries[tabID] else { return }
        entry.addressLoad = nil
        entry.pendingCacheAdmission = nil
        entry.delegate.filePicker.cancel()
        entry.delegate.cancelCacheAdmission()
        revokeResponseCompletion(entry)
        removeGroqStatus(entry)
        removeQwenMarker(entry)
        revokeClaudeResponseStream(entry)
        revokeModelInspector(entry, reason: .navigation)
        revokeGroqFixtureInspector(entry, reason: .navigation)
        resetModelNavigationDiagnostic(entry)
        entry.geminiRecoveryNavigationStart = nil
        entry.pendingGeminiRecoveryHTTPFailure = nil
        entry.navigation = nil
        entry.preparedDocumentNavigation = false
        entry.tab.documentID = UUID()
        entry.tab.documentGeneration = UUID()
        entry.view.stopLoading()
        entry.tab.isLoading = false
        signalModelChange(entry)
    }

    func webView(for id: UUID) -> WKWebView? { entries[id]?.view }

    func canInspect(tabID: UUID) -> Bool {
        guard !isShutdown, let entry = entries[tabID] else { return false }
        return entry.tab.isWebInspectorAvailable && entry.isAvailableToBrowserTools && !entry.isToolOwned
            && entry.toolPopupContext?.documentID != entry.humanCommittedDocumentID
    }

    /// Public WebKit inspection only; no inspector is opened and no page data is captured.
    func setWebInspectorEnabled(_ enabled: Bool, for tabID: UUID) throws {
        let entry = try entry(tabID)
        guard !enabled || canInspect(tabID: tabID) else { throw Failure.inspectionUnavailable }
        if enabled { entry.everInspected = true }
        entry.view.isInspectable = enabled
        entry.tab.isWebInspectorEnabled = enabled
    }

    enum ModelInspectorRevocation: String {
        case navigation, origin, closed, shutdown, expired, nativeContext = "native_context", finished
    }
    private static let inspectorDiagnosticLog = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "ModelInspectorDiagnostic")

    /// Captures one explicitly armed synthetic inference. A separately admitted
    /// experiment may set tool_choice:none; it never supplies response text,
    /// ownership, provider completion or tool-dispatch authority.
    @MainActor private final class GroqStatusProbe {
        let lease: GroqOwnedStatusLease
        let key = UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
        let secret = UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
        let url: URL
        let source: String
        var initialStart = false
        var initialPreparation = false
        var generation: UUID?
        var owner: String?
        var fingerprint: String?
        var armed = false
        var earlyScript: WKUserScript?
        var expiry: Task<Void, Never>?
        init?(lease:GroqOwnedStatusLease, url:URL) {
            self.lease=lease; self.url=url
            guard EmbeddedWebModelTransport.Provider.groq.acceptsGroqModelQuery(url,expectedKey:lease.modelChoice.key),
                  let source=EmbeddedBrowserSession.rendererDiagnosticSource(named:"groq-owned-status"),
                  source.components(separatedBy:"__GROQ_OWNED_SYNTHETIC_CONFIG__").count==2 else{return nil}
            let remaining=(lease.deadline - ContinuousClock.now).components
            let milliseconds=Int(min(390_000,max(0,Double(remaining.seconds)*1000+Double(remaining.attoseconds)/1e15)))
            guard milliseconds>0 else{return nil}
            self.source = source
        }
        // Late mode captures the current page fetch in the verified arm call.
        // Explicit early mode captures it once before initial navigation only.
        func installationSource() -> String? {
            guard lease.isCurrent else { return nil }
            let remaining=(lease.deadline - ContinuousClock.now).components
            let milliseconds=Int(min(390_000,max(0,Double(remaining.seconds)*1000+Double(remaining.attoseconds)/1e15)))
            var config:[String:Any]=["key":key,"secret":secret,"durationMs":milliseconds,"profile":lease.profile.rawValue]
            if lease.isFixture { config["setupDiagnostics"] = true }
            if lease.installationMode == .earlyPassive { config["earlyPassive"] = true }
            var installedSource = source
            if lease.capturesResponseStreamMetadata {
                let marker = "null /*__GROQ_RESPONSE_STREAM_FACTORY__*/"
                guard installedSource.components(separatedBy: marker).count == 2,
                      let factory = EmbeddedBrowserSession.rendererDiagnosticSource(named: "groq-response-stream-metadata"),
                      factory.utf8.count <= 32_768 else { return nil }
                installedSource = installedSource.replacingOccurrences(of: marker, with: "(" + factory + ")")
                guard let purpose = lease.responseStreamMetadataPurpose else { return nil }
                config["streamMetadata"] = true
                config["streamMetadataPurpose"] = purpose
            }
            if lease.permitsRequestTransformForTesting {
                guard lease.capturesResponseStreamMetadata, lease.responseStreamMetadataVersion == 2,
                      lease.installationMode == .earlyPassive else { return nil }
                config["toolChoiceNoneForTesting"] = true
            }
            guard milliseconds>0,let bytes=try? JSONSerialization.data(withJSONObject:config) else{return nil}
            return installedSource.replacingOccurrences(of:"__GROQ_OWNED_SYNTHETIC_CONFIG__",with:String(decoding:bytes,as:UTF8.self))
        }
    }
    func createGroqStatusTab(url:URL,lease:GroqOwnedStatusLease) throws -> UUID {
        let id=try createModelTab(initialURL:nil)
        do {
            if let entry=entries[id],entry.isModelOwned,!entry.isToolOwned,entry.view.url==nil,entry.modelChanges==nil,
               let probe=GroqStatusProbe(lease:lease,url:url),lease.isCurrent {
                entry.groqStatus=probe
                if lease.installationMode == .earlyPassive, !installEarlyGroqStatus(entry, probe:probe) {
                    removeGroqStatus(entry)
                }
            } else {lease.revoke()}
            try navigate(tabID:id,to:url);return id
        } catch {closeTab(id);lease.revoke();throw error}
    }
    private func installEarlyGroqStatus(_ entry: Entry, probe: GroqStatusProbe) -> Bool {
        guard entry.groqStatus === probe, entry.isModelOwned, !entry.isToolOwned, entry.view.url == nil,
              probe.lease.installationMode == .earlyPassive, probe.lease.isCurrent, probe.earlyScript == nil,
              let source = probe.installationSource() else { return false }
        let id = entry.tab.id
        guard probe.lease.onEarlyObserverRevocation({ [weak self, weak probe] in
            Task { @MainActor [weak self, weak probe] in
                guard let self, let probe, let current = self.entries[id], current.groqStatus === probe else { return }
                self.removeGroqStatus(current)
            }
        }) else { return false }
        let script = WKUserScript(source:source,injectionTime:.atDocumentStart,forMainFrameOnly:true,in:.page)
        probe.earlyScript = script
        entry.view.configuration.userContentController.addUserScript(script)
        let deadline = min(probe.lease.deadline, ContinuousClock.now + .seconds(390))
        probe.expiry = Task { @MainActor [weak self, weak probe] in
            do { try await Task.sleep(until:deadline) } catch { return }
            guard let self, let probe, let current = self.entries[id], current.groqStatus === probe else { return }
            self.removeGroqStatus(current)
        }
        guard probe.lease.isCurrent else { removeGroqStatus(entry); return false }
        return true
    }

    private func removeGroqStatus(_ entry:Entry, preserveFixtureFailureScope:Bool=false) {
        guard let probe=entry.groqStatus else{return}
        entry.groqStatus=nil
        probe.expiry?.cancel(); probe.expiry=nil
        if let script = probe.earlyScript {
            let controller = entry.view.configuration.userContentController
            // Public WebKit removes all scripts; preserve every unrelated object/order.
            let surviving = controller.userScripts.filter { $0 !== script }
            controller.removeAllUserScripts(); surviving.forEach(controller.addUserScript)
            probe.earlyScript=nil
        }
        if entry.view.url==probe.url && (probe.generation==nil || entry.tab.documentGeneration==probe.generation) {
            entry.view.callAsyncJavaScript("if(document.URL===url)window[key]?.(secret,'dispose'); return null",
                arguments:["url":probe.url.absoluteString,"key":"__computaGroqStatus_"+probe.key,"secret":probe.secret],in:nil,in:.page,completionHandler:nil)
        }
        // Failed observer setup grants nothing. A fixture-only native scope can
        // still report not-armed at the original failure, under native joins.
        if !preserveFixtureFailureScope || !probe.lease.isFixture { probe.lease.revoke() }
    }
    private func groqStatusCurrent(_ entry:Entry,_ probe:GroqStatusProbe,view:WKWebView,owner:String,generation:UUID)->Bool {
        !isShutdown && !Task.isCancelled && entries[entry.tab.id]===entry && entry.groqStatus===probe && probe.initialStart
        && entry.view===view && entry.isModelOwned && !entry.isToolOwned && view.url==probe.url && entry.tab.documentGeneration==generation
        && entry.modelChanges?.ownerToken==owner && entry.modelSignalOriginHost=="chat.groq.com"
    }
    func prepareGroqStatus(_ id:UUID, view:WKWebView, owner:String, generation:UUID, outbound:String, fingerprint:String,
                           lease: GroqOwnedStatusLease) async {
        guard let e=entries[id],let p=e.groqStatus,p.lease.isCurrent,p.owner==nil,
              groqStatusCurrent(e,p,view:view,owner:owner,generation:generation) else {
            var reason: GroqOwnedStatusLease.SetupReason = .nativePrepareGuardSkipped
            // Failed-guard diagnostics read only this exact current owned view;
            // probe flags additionally require the same native fixture lease.
            if lease.isFixture, !isShutdown, !Task.isCancelled, lease.isCurrent, let entry=entries[id],
               entry.view===view, entry.isModelOwned, !entry.isToolOwned, entry.tab.documentGeneration==generation {
                if let probe=entry.groqStatus, probe.lease===lease {
                    if !probe.initialStart { reason = .nativeInitialStartMissing }
                    else if probe.owner != nil { reason = .nativeOwnerAlreadySet }
                    else if entry.modelChanges?.ownerToken != owner { reason = .nativeSignalOwnerMismatch }
                    else if entry.modelSignalOriginHost != "chat.groq.com" { reason = .nativeSignalOriginMismatch }
                } else if entry.groqStatus == nil { reason = .nativeProbeAbsent }
            }
            lease.recordSetupReason(reason); return
        }
        p.owner=owner;p.generation=generation;p.fingerprint=fingerprint
        let result=await callGroqStatus(p,view:view,command:"arm",args:["model":p.lease.modelChoice.key,"label":p.lease.modelChoice.label,"prompt":outbound])
        guard p.lease.isCurrent,groqStatusCurrent(e,p,view:view,owner:owner,generation:generation) else {
            lease.recordSetupReason(.postAwaitContextRetired)
            removeGroqStatus(e,preserveFixtureFailureScope:true); return
        }
        guard case .returned("ready") = result else {
            let reason: GroqOwnedStatusLease.SetupReason
            switch result {
            case .returned(let value): reason = .javaScriptArmReason(value) ?? .armFalse
            case .javascriptException: reason = .armException
            case .timedOut: reason = .armTimeout
            case .unavailable: reason = .armFalse
            }
            lease.recordSetupReason(reason)
            removeGroqStatus(e,preserveFixtureFailureScope:true); return
        }
        p.armed=true;p.lease.recordObserverArmed()
    }
    func groqStatusResult(_ id:UUID,view:WKWebView,owner:String,generation:UUID,fingerprint:String) async -> String? {
        guard let e=entries[id],let p=e.groqStatus,p.lease.isCurrent,p.armed,p.owner==owner,p.generation==generation,p.fingerprint==fingerprint,
              groqStatusCurrent(e,p,view:view,owner:owner,generation:generation) else{return nil}
        p.armed=false
        let result=await callGroqStatus(p,view:view,command:"finish",args:[:])
        guard p.lease.isCurrent,groqStatusCurrent(e,p,view:view,owner:owner,generation:generation) else{return nil}
        guard case .returned(let value) = result, GroqOwnedStatusLease.stages.contains(value) else { return nil }
        return value
    }
    struct GroqResponseStreamStatus {
        let stage: String
        let metadata: GroqOwnedStatusLease.ResponseStreamMetadata?

        static func parse(_ text: String, expectedVersion: Int = 1) -> Self? {
            guard [1, 2].contains(expectedVersion), text.utf8.count <= 2_048 else { return nil }
            let data = Data(text.utf8)
            guard APIModelCorrectionJSON.isUnambiguous(data),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(value.keys) == ["stage", "responseStream"],
                  let stage = value["stage"] as? String, GroqOwnedStatusLease.stages.contains(stage) else { return nil }
            let metadata: GroqOwnedStatusLease.ResponseStreamMetadata?
            if value["responseStream"] is NSNull { metadata = nil }
            else {
                guard stage == "http_2xx_opened",
                      let parsed = GroqOwnedStatusLease.ResponseStreamMetadata.parse(value["responseStream"]),
                      parsed.version == expectedVersion else { return nil }
                metadata = parsed
            }
            return .init(stage: stage, metadata: metadata)
        }
    }

    func groqResponseStreamStatusResult(_ id: UUID, view: WKWebView, owner: String, generation: UUID,
                                       fingerprint: String) async -> GroqResponseStreamStatus? {
        guard let e = entries[id], let p = e.groqStatus, p.lease.capturesResponseStreamMetadata,
              let expectedVersion = p.lease.responseStreamMetadataVersion,
              p.armed, p.owner == owner, p.generation == generation, p.fingerprint == fingerprint,
              groqStatusCurrent(e, p, view: view, owner: owner, generation: generation) else { return nil }
        p.armed = false
        let result = await callGroqStatus(p, view: view, command: "finish_metadata", args: [:])
        guard p.lease.capturesResponseStreamMetadata,
              groqStatusCurrent(e, p, view: view, owner: owner, generation: generation),
              case .returned(let text) = result else { return nil }
        return GroqResponseStreamStatus.parse(text, expectedVersion: expectedVersion)
    }

    private enum GroqStatusCallOutcome {
        case returned(String), javascriptException, timedOut, unavailable
    }
    private enum GroqStatusCallFailure: Error { case javascriptException, timedOut, invalidReturn }
    private func callGroqStatus(_ probe:GroqStatusProbe,view:WKWebView,command:String,args:[String:Any]) async -> GroqStatusCallOutcome {
        let maximumBytes: Int
        if command == "finish_metadata" {
            guard probe.lease.capturesResponseStreamMetadata else { return .unavailable }
            maximumBytes = 2_048
        } else { maximumBytes = 42 }
        let installation: String
        if command == "arm", probe.lease.installationMode == .late {
            guard let source = probe.installationSource() else { return .unavailable }
            installation = source + ";\n"
        } else { installation = "" }
        let result=EmbeddedScriptResult(),deadline=min(probe.lease.deadline,ContinuousClock.now + .milliseconds(500))
        do {
            let bytes: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    result.install(continuation)
                    result.setTimeout(Task { do { try await Task.sleep(until:deadline) } catch{return};result.complete(.failure(GroqStatusCallFailure.timedOut)) })
                    guard !Task.isCancelled,ContinuousClock.now<deadline else{result.complete(.failure(CancellationError()));return}
                    view.callAsyncJavaScript("""
                        if(document.URL!==url)return command==='arm'?'js_route_unavailable':null;
                        \(installation)
                        if(typeof window[key]!=='function')return command==='arm'?'controller_absent':null;
                        const r=window[key](secret,command,args);
                        return r===true?'ready':typeof r==='string'&&r.length<=\(maximumBytes)?r:command==='arm'?'arm_false':null;
                        """,arguments:["url":probe.url.absoluteString,"key":"__computaGroqStatus_"+probe.key,"secret":probe.secret,"command":command,"args":args],
                        in:nil,in:.page){ reply in
                            switch reply {
                            case .success(let value):
                                if let string=value as? String,string.utf8.count<=maximumBytes {result.complete(.success(Data(string.utf8)))}
                                else {result.complete(.failure(GroqStatusCallFailure.invalidReturn))}
                            case .failure: result.complete(.failure(GroqStatusCallFailure.javascriptException))
                            }
                        }
                }
            } onCancel: { result.complete(.failure(CancellationError())) }
            guard ContinuousClock.now<deadline else { return .timedOut }
            return .returned(String(decoding:bytes,as:UTF8.self))
        } catch GroqStatusCallFailure.timedOut { return .timedOut }
        catch GroqStatusCallFailure.javascriptException { return .javascriptException }
        catch { return .unavailable }
    }

    @MainActor private final class QwenMarkerProbe {
        let lease: QwenMarkerWireLease
        let key = "__computaQwenMarker_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let secret = UUID().uuidString
        let script: WKUserScript
        var initialStart = false
        var initialPreparation = false
        var canonical: String?
        var reachedProvisional = false
        var generation: UUID?
        var prepareResult: String?
        var expiry: Task<Void, Never>?

        init?(lease: QwenMarkerWireLease, label: String) {
            self.lease = lease
            let duration = min(60_000, lease.remainingMilliseconds)
            let config: [String: Any] = ["origin":"https://chat.qwen.ai", "key":key, "secret":secret, "visibleModel":label,
                "expiresAt":Date().timeIntervalSince1970 * 1_000 + Double(duration)]
            guard duration > 0, let source = EmbeddedBrowserSession.rendererDiagnosticSource(named: "qwen-marker-wire"),
                  source.components(separatedBy: "__COMPUTA_QWEN_MARKER_CONFIG__").count == 2,
                  let json = try? JSONSerialization.data(withJSONObject: config) else { return nil }
            script = .init(source: source.replacingOccurrences(of: "__COMPUTA_QWEN_MARKER_CONFIG__", with: String(decoding: json, as: UTF8.self)),
                           injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
        }
        func allows(_ url: URL) -> Bool {
            let raw = url.absoluteString
            if let canonical { return raw == canonical }
            if raw == "https://chat.qwen.ai/" { return !reachedProvisional }
            guard generation != nil else { return false }
            if raw == "https://chat.qwen.ai/c/new-chat" { reachedProvisional = true; return true }
            guard let id = UUID(uuidString: url.lastPathComponent), raw == "https://chat.qwen.ai/c/" + id.uuidString.lowercased() else { return false }
            canonical = raw
            return true
        }
    }

    private func installQwenCodePayload(tabID: UUID) throws {
        guard let entry = entries[tabID], entry.isModelOwned, !entry.isToolOwned,
              entry.view.url == nil, entry.qwenCodePayloadChannel == nil,
              let source = Self.rendererDiagnosticSource(named:"qwen-code-payload"),
              let rawSource = Self.rendererDiagnosticSource(named:"qwen-authored-source"),
              [source,rawSource].allSatisfy({ $0.components(separatedBy: "__COMPUTA_QWEN_CODE_PAYLOAD_CONFIG__").count == 2 }) else { throw Failure.tabClosed }
        let channel = ["dispatch": UUID().uuidString.lowercased(), "result": UUID().uuidString.lowercased(),
                       "secret": UUID().uuidString.lowercased()]
        let bytes = try JSONSerialization.data(withJSONObject: channel)
        for template in [source,rawSource] {
            let script = WKUserScript(source: template.replacingOccurrences(of: "__COMPUTA_QWEN_CODE_PAYLOAD_CONFIG__",
                with: String(decoding: bytes, as: UTF8.self)), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
            entry.view.configuration.userContentController.addUserScript(script)
        }
        entry.qwenCodePayloadChannel = channel
    }

    func qwenCodePayloadChannel(tabID: UUID, view: WKWebView, owner: String, generation: UUID) -> [String: String]? {
        guard let entry = entries[tabID], entry.isModelOwned, !entry.isToolOwned, entry.view === view,
              entry.modelChanges?.ownerToken == owner, entry.modelSignalOriginHost == "chat.qwen.ai",
              entry.tab.documentGeneration == generation, view.url?.host == "chat.qwen.ai" else { return nil }
        return entry.qwenCodePayloadChannel
    }

    func createQwenMarkerTab(url: URL, label: String, lease: QwenMarkerWireLease) throws -> UUID {
        let id = try createModelTab(initialURL: nil)
        do { try installQwenCodePayload(tabID:id) } catch { closeTab(id); lease.revoke(); throw error }
        do {
            if url.absoluteString == "https://chat.qwen.ai/", let entry = entries[id], entry.isModelOwned, !entry.isToolOwned,
               entry.view.url == nil, !entry.view.isLoading, entry.modelChanges == nil,
               let probe = QwenMarkerProbe(lease: lease, label: label), lease.claim(view: ObjectIdentifier(entry.view)) {
                entry.qwenMarkerProbe = probe
                entry.view.configuration.userContentController.addUserScript(probe.script)
                probe.expiry = Task { @MainActor [weak self, weak probe] in
                    guard let probe else { return }
                    do { try await Task.sleep(for: .milliseconds(min(60_000, lease.remainingMilliseconds))) } catch { return }
                    if let self, let current = self.entries[id], current.qwenMarkerProbe === probe { self.removeQwenMarker(current) }
                }
            } else { lease.revoke() }
            try navigate(tabID: id, to: url)
            return id
        } catch { closeTab(id); lease.revoke(); throw error }
    }

    private func removeQwenMarker(_ entry: Entry, preserveStagedLease: Bool = false) {
        guard let probe = entry.qwenMarkerProbe else { return }
        entry.qwenMarkerProbe = nil
        probe.expiry?.cancel()
        let controller = entry.view.configuration.userContentController
        if controller.userScripts.contains(where: { $0 === probe.script }) {
            let surviving = controller.userScripts.filter { $0 !== probe.script }
            controller.removeAllUserScripts(); surviving.forEach(controller.addUserScript)
        }
        if let url = entry.view.url, url.scheme == "https", url.host == "chat.qwen.ai", url.port == nil,
           url.user == nil, url.password == nil, probe.generation == nil || probe.generation == entry.tab.documentGeneration {
            entry.view.callAsyncJavaScript("if (location.origin===origin && document.URL===url) { try { window[key]?.(secret,'retire',null) } catch {} } return null",
                arguments: ["origin":"https://chat.qwen.ai","url":url.absoluteString,"key":probe.key,"secret":probe.secret],
                in:nil, in:.page, completionHandler:nil)
        }
        if !preserveStagedLease { probe.lease.revoke() }
    }

    private func qwenMarkerCurrent(_ entry: Entry, _ probe: QwenMarkerProbe, view: WKWebView, owner: String, generation: UUID) -> Bool {
        !isShutdown && !Task.isCancelled && entries[entry.tab.id] === entry && entry.qwenMarkerProbe === probe
            && entry.isModelOwned && !entry.isToolOwned && entry.view === view && entry.modelChanges?.ownerToken == owner
            && entry.modelSignalOriginHost == "chat.qwen.ai" && entry.tab.documentGeneration == generation
            && probe.generation == generation && probe.initialStart && view.url.map(probe.allows) == true
            && probe.lease.matches(view: ObjectIdentifier(view), ownerToken: owner, generation: generation)
    }

    func prepareQwenMarker(tabID: UUID, view: WKWebView, owner: String, turn: String, label: String,
                           generation: UUID, outbound: String, fingerprint: String) async {
        guard let entry = entries[tabID], let probe = entry.qwenMarkerProbe,
              entry.isModelOwned, !entry.isToolOwned, entry.view === view, entry.modelChanges?.ownerToken == owner,
              entry.modelSignalOriginHost == "chat.qwen.ai", entry.tab.documentGeneration == generation,
              view.url?.absoluteString == "https://chat.qwen.ai/", probe.initialStart, probe.generation == nil,
              probe.lease.bind(view: ObjectIdentifier(view), ownerToken: owner, generation: generation, outboundFingerprint: fingerprint)
        else { return }
        probe.generation = generation
        guard qwenMarkerCurrent(entry, probe, view:view, owner:owner, generation:generation) else { removeQwenMarker(entry); return }
        let tag = await callQwenMarker(probe, view:view, command:"prepare", packet:["turn":turn,"generation":generation.uuidString.lowercased(),
            "visibleModel":label,"pickerVerified":true,"prompt":outbound])
        guard qwenMarkerCurrent(entry, probe, view:view, owner:owner, generation:generation),
              view.url?.absoluteString == "https://chat.qwen.ai/" else { return }
        if let tag, ["ready","catalog_not_seen","catalog_pending","catalog_path_unverified","catalog_missing","catalog_ambiguous",
            "catalog_binding","catalog_binding_scope","catalog_open_changed","catalog_send_changed","catalog_held_changed",
            "catalog_send_unobserved","catalog_not_done","catalog_final_url","catalog_non_200","catalog_response_type",
            "catalog_size","catalog_request","catalog_response","catalog_reused","catalog_accessor","catalog_mime","catalog_shape","stream_unavailable"].contains(tag) {
            probe.prepareResult = tag
        }
    }

    func finishQwenMarker(tabID: UUID, view: WKWebView, owner: String, generation: UUID, packet: [String: Any]) async -> String? {
        guard let entry = entries[tabID], let probe = entry.qwenMarkerProbe,
              qwenMarkerCurrent(entry, probe, view:view, owner:owner, generation:generation),
              let canonical = probe.canonical, canonical == view.url?.absoluteString, let prepared = probe.prepareResult else { return nil }
        let tag: String?
        if prepared == "ready" { tag = await callQwenMarker(probe, view:view, command:"finish", packet:packet) }
        else { tag = prepared }
        guard qwenMarkerCurrent(entry, probe, view:view, owner:owner, generation:generation),
              view.url?.absoluteString == canonical else { return nil }
        removeQwenMarker(entry, preserveStagedLease:true)
        return tag
    }

    private func callQwenMarker(_ probe: QwenMarkerProbe, view: WKWebView, command: String, packet: [String: Any]) async -> String? {
        guard let url = view.url?.absoluteString, probe.lease.isCurrent else { return nil }
        let deadline = ContinuousClock.now + .milliseconds(min(750, probe.lease.remainingMilliseconds))
        let result = EmbeddedScriptResult()
        let bytes: Data? = try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result.install(continuation)
                result.setTimeout(Task {
                    do { try await Task.sleep(until: deadline) } catch { return }
                    result.complete(.failure(Failure.tabClosed))
                })
                guard result.isPending, !Task.isCancelled, ContinuousClock.now < deadline else {
                    result.complete(.failure(CancellationError())); return
                }
                view.callAsyncJavaScript("""
                    if(document.URL!==url || typeof window[key]!=='function')return null;
                    const r=window[key](secret,command,packet);
                    return r && Object.keys(r).length===1 && typeof r.stage==='string' && r.stage.length<=48 ? r.stage : null;
                    """, arguments:["url":url,"key":probe.key,"secret":probe.secret,"command":command,"packet":packet], in:nil, in:.page) { reply in
                    if case .success(let value) = reply, let tag = value as? String, tag.utf8.count <= 48 {
                        result.complete(.success(Data(tag.utf8)))
                    } else { result.complete(.failure(Failure.tabClosed)) }
                }
            }
        } onCancel: { result.complete(.failure(CancellationError())) }
        return ContinuousClock.now < deadline ? bytes.map { String(decoding:$0,as:UTF8.self) } : nil
    }

    private final class ClaudeResponseStreamDiagnosticState {
        let authorization: ClaudeResponseStreamLease
        let key: String
        let script: WKUserScript
        var initialNavigationPrepared = false
        var initialNavigationStarted = false
        var generation: UUID?
        var conversationURL: String?
        var expiry: Task<Void, Never>?
        init(authorization: ClaudeResponseStreamLease, key: String, script: WKUserScript) {
            self.authorization = authorization; self.key = key; self.script = script
        }
    }

    func createModelTab(url: URL, claudeResponseStream authorization: ClaudeResponseStreamLease) throws -> UUID {
        let id = try createModelTab(initialURL: nil)
        do {
            if Self.claudeResponseStreamFreshURL(url) { _ = installClaudeResponseStream(authorization, tabID: id) }
            else { authorization.revoke() }
            // A failed diagnostic cannot fail or replay the ordinary navigation.
            try navigate(tabID: id, to: url)
            return id
        } catch { closeTab(id); authorization.revoke(); throw error }
    }

    @discardableResult
    func installClaudeResponseStream(_ authorization: ClaudeResponseStreamLease, tabID: UUID) -> Bool {
        guard !isShutdown, !Task.isCancelled, let entry = entries[tabID], entry.isModelOwned, !entry.isToolOwned,
              entry.claudeResponseStreamDiagnostic == nil, entry.claudeResponseStreamLease == nil,
              entry.view.url == nil, !entry.view.isLoading,
              entry.modelChanges == nil, authorization.isCurrent,
              authorization.claim(view: ObjectIdentifier(entry.view)) else { authorization.revoke(); return false }
        let duration = min(60_000, authorization.remainingMilliseconds)
        let key = "__computaClaudeResponseStream_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        guard duration > 0, let source = Self.claudeResponseStreamSource(),
              let config = try? JSONSerialization.data(withJSONObject: ["key": key, "durationMs": duration]),
              let text = String(data: config, encoding: .utf8) else { authorization.revoke(); return false }
        let script = WKUserScript(source: source.replacingOccurrences(of: "__COMPUTA_CLAUDE_RESPONSE_STREAM_CONFIG__", with: text),
                                  injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
        let diagnostic = ClaudeResponseStreamDiagnosticState(authorization: authorization, key: key, script: script)
        entry.claudeResponseStreamDiagnostic = diagnostic
        entry.claudeResponseStreamLease = authorization
        entry.view.configuration.userContentController.addUserScript(script)
        diagnostic.expiry = Task { @MainActor [weak self, weak diagnostic] in
            do { try await Task.sleep(for: .milliseconds(duration)) } catch { return }
            guard let self, let diagnostic, let current = self.entries[tabID],
                  current.claudeResponseStreamDiagnostic === diagnostic else { return }
            self.revokeClaudeResponseStream(current)
        }
        return true
    }

    func armClaudeResponseStream(tabID: UUID, view: WKWebView, ownerToken: String, expectedPrompt: String) async -> Bool {
        guard !Task.isCancelled, !isShutdown, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.modelChanges?.ownerToken == ownerToken,
              entry.modelSignalOriginHost == "claude.ai", Self.claudeResponseStreamFreshURL(view.url),
              let diagnostic = entry.claudeResponseStreamDiagnostic, diagnostic.generation == nil,
              diagnostic.initialNavigationStarted, diagnostic.authorization.isCurrent,
              !expectedPrompt.isEmpty, expectedPrompt.utf16.count <= 131_072 else { return false }
        let generation = entry.tab.documentGeneration
        guard diagnostic.authorization.bind(view: ObjectIdentifier(view), ownerToken: ownerToken, generation: generation) else { return false }
        diagnostic.generation = generation
        let bytes = await callClaudeResponseStream(command: "arm", entry: entry, diagnostic: diagnostic,
                                                  arguments: ["expectedPrompt": expectedPrompt,
                                                              "expectedMarker": diagnostic.authorization.expectedMarker])
        guard claudeResponseStreamCurrent(entry, diagnostic: diagnostic, view: view, ownerToken: ownerToken, generation: generation),
              bytes == Data("true".utf8) else {
            if entries[tabID] === entry, entry.claudeResponseStreamDiagnostic === diagnostic { revokeClaudeResponseStream(entry) }
            return false
        }
        return true
    }

    func stopClaudeResponseStream(tabID: UUID, view: WKWebView, ownerToken: String) async -> ClaudeResponseStreamSnapshot? {
        guard !isShutdown, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.modelChanges?.ownerToken == ownerToken,
              entry.modelSignalOriginHost == "claude.ai", let diagnostic = entry.claudeResponseStreamDiagnostic else { return nil }
        // Removal is unconditional for this exact caller, even if no arm or
        // snapshot succeeded. Persistence belongs to transport before revoke.
        defer { removeClaudeResponseStream(entry, diagnostic: diagnostic) }
        guard let generation = diagnostic.generation,
              claudeResponseStreamCurrent(entry, diagnostic: diagnostic, view: view, ownerToken: ownerToken, generation: generation) else { return nil }
        let bytes = await callClaudeResponseStream(command: "stop", entry: entry, diagnostic: diagnostic)
        guard claudeResponseStreamCurrent(entry, diagnostic: diagnostic, view: view, ownerToken: ownerToken, generation: generation),
              let bytes else { return nil }
        return try? ClaudeResponseStreamSnapshot.parse(bytes)
    }

    func revokeClaudeResponseStream(tabID: UUID, ownerToken: String) {
        guard let entry = entries[tabID], entry.modelChanges?.ownerToken == ownerToken else { return }
        revokeClaudeResponseStream(entry)
    }

    private func claudeResponseStreamCurrent(_ entry: Entry, diagnostic: ClaudeResponseStreamDiagnosticState,
                                            view: WKWebView, ownerToken: String, generation: UUID) -> Bool {
        !Task.isCancelled && !isShutdown && entries[entry.tab.id] === entry && entry.view === view
            && entry.claudeResponseStreamDiagnostic === diagnostic && diagnostic.generation == generation
            && entry.tab.documentGeneration == generation && entry.modelChanges?.ownerToken == ownerToken
            && entry.modelSignalOriginHost == "claude.ai"
            && diagnostic.authorization.matches(view: ObjectIdentifier(view), ownerToken: ownerToken, generation: generation)
            && claudeResponseStreamRouteCurrent(entry, diagnostic: diagnostic)
    }

    private static func claudeResponseStreamFreshURL(_ url: URL?) -> Bool {
        ["https://claude.ai/new", "https://claude.ai/new?incognito"].contains(url?.absoluteString ?? "")
    }

    private func claudeResponseStreamRouteCurrent(_ entry: Entry, diagnostic: ClaudeResponseStreamDiagnosticState) -> Bool {
        guard let url = entry.view.url, url.scheme == "https", url.host == "claude.ai",
              url.port == nil, url.user == nil, url.password == nil, url.fragment == nil else { return false }
        if let pinned = diagnostic.conversationURL { return url.absoluteString == pinned }
        if Self.claudeResponseStreamFreshURL(url) { return true }
        guard diagnostic.generation != nil, url.query == nil, url.path.hasPrefix("/chat/"),
              let id = UUID(uuidString: String(url.path.dropFirst(6))),
              url.absoluteString == "https://claude.ai/chat/" + id.uuidString.lowercased() else { return false }
        diagnostic.conversationURL = url.absoluteString
        return true
    }

    private func callClaudeResponseStream(command: String, entry: Entry, diagnostic: ClaudeResponseStreamDiagnosticState,
                                          arguments: [String: Any] = [:]) async -> Data? {
        guard let expectedURL = entry.view.url?.absoluteString, diagnostic.authorization.isCurrent else { return nil }
        let deadline = ContinuousClock.now + .milliseconds(min(1_000, diagnostic.authorization.remainingMilliseconds))
        let result = EmbeddedScriptResult()
        let bytes: Data? = try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result.install(continuation)
                let timeout = Task {
                    do { try await Task.sleep(until: deadline) } catch { return }
                    result.complete(.failure(Failure.tabClosed))
                }
                result.setTimeout(timeout)
                guard result.isPending, !Task.isCancelled, ContinuousClock.now < deadline else {
                    result.complete(.failure(CancellationError())); return
                }
                var values = arguments
                values["key"] = diagnostic.key; values["command"] = command; values["expectedURL"] = expectedURL
                values["expectedPrompt"] = values["expectedPrompt"] ?? NSNull()
                values["expectedMarker"] = values["expectedMarker"] ?? NSNull()
                entry.view.callAsyncJavaScript("""
                    if (document.URL !== expectedURL || typeof window[key] !== 'function') return null;
                    try {
                      const value = await window[key](command, expectedPrompt, expectedMarker);
                      const text = JSON.stringify(value);
                      return typeof text === 'string' && text.length <= 81920 ? text : null;
                    } catch { return null; }
                    """, arguments: values, in: nil, in: .page) { reply in
                    switch reply {
                    case .success(let value):
                        if let text = value as? String, text.utf8.count <= ClaudeResponseStreamSnapshot.maximumEncodedBytes {
                            result.complete(.success(Data(text.utf8)))
                        } else { result.complete(.failure(Failure.tabClosed)) }
                    case .failure: result.complete(.failure(Failure.tabClosed))
                    }
                }
            }
        } onCancel: { result.complete(.failure(CancellationError())) }
        return ContinuousClock.now < deadline ? bytes : nil
    }

    private func removeClaudeResponseStream(_ entry: Entry, diagnostic: ClaudeResponseStreamDiagnosticState) {
        guard entry.claudeResponseStreamDiagnostic === diagnostic else { return }
        entry.claudeResponseStreamDiagnostic = nil; diagnostic.expiry?.cancel()
        let controller = entry.view.configuration.userContentController
        let surviving = controller.userScripts.filter { $0 !== diagnostic.script }
        controller.removeAllUserScripts(); surviving.forEach(controller.addUserScript)
        // No snapshot or authority is retained by this best-effort disposal.
        entry.view.callAsyncJavaScript("""
            if (typeof window[key] === 'function') { try { window[key]('stop'); } catch {} }
            try { delete window[key]; } catch {} return null;
            """, arguments: ["key": diagnostic.key], in: nil, in: .page, completionHandler: nil)
    }

    private func revokeClaudeResponseStream(_ entry: Entry) {
        if let diagnostic = entry.claudeResponseStreamDiagnostic { removeClaudeResponseStream(entry, diagnostic: diagnostic) }
        entry.claudeResponseStreamLease?.revoke()
        entry.claudeResponseStreamLease = nil
    }

    private static func claudeResponseStreamSource() -> String? {
        #if SWIFT_PACKAGE
        let bundles = [Bundle.module, Bundle.main]
        #else
        let bundles = [Bundle.main]
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: "claude-response-stream-diagnostic", withExtension: "js", subdirectory: "BrowserModels"),
               let source = try? String(contentsOf: url, encoding: .utf8),
               source.components(separatedBy: "__COMPUTA_CLAUDE_RESPONSE_STREAM_CONFIG__").count == 2 { return source }
        }
        return nil
    }

    private final class RequestMetadataDiagnostic {
        let authorization: ChatGPTRequestMetadataLease
        let key: String
        let script: WKUserScript
        var generation: UUID?
        var expiry: Task<Void, Never>?
        init(authorization: ChatGPTRequestMetadataLease, key: String, script: WKUserScript) {
            self.authorization = authorization; self.key = key; self.script = script
        }
    }

    /// Only an explicitly armed native start takes this path. Ordinary model,
    /// discovery, human and tool views receive no page-world fetch observer.
    func createModelTab(url: URL, requestMetadata authorization: ChatGPTRequestMetadataLease) throws -> UUID {
        let id = try createModelTab(initialURL: nil)
        do {
            // A missing/expired diagnostic cannot fail or replay the original
            // inference. This is still its one newly created view/navigation.
            if Self.inspectorOriginAllowed(url) { _ = installModelRequestMetadata(authorization, tabID: id) }
            else { authorization.revoke() }
            try navigate(tabID: id, to: url)
            return id
        } catch {
            closeTab(id); authorization.revoke(); throw error
        }
    }

    @discardableResult
    func installModelRequestMetadata(_ authorization: ChatGPTRequestMetadataLease, tabID: UUID) -> Bool {
        guard !isShutdown, !Task.isCancelled, let entry = entries[tabID], entry.isModelOwned, !entry.isToolOwned,
              entry.requestMetadataDiagnostic == nil, entry.view.url == nil, !entry.view.isLoading,
              authorization.isCurrent, authorization.claim(view: ObjectIdentifier(entry.view)) else {
            authorization.revoke(); return false
        }
        let key = "__computaRequestMetadata_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let duration = authorization.remainingMilliseconds
        var configuration: [String: Any] = ["key": key, "durationMs": duration]
        if authorization.capturesDecodedEvents {
            installResponseCompletionObserver(entry, allowsDiagnostics: true)
            guard let completion = entry.responseCompletionObserver else { authorization.revoke(); return false }
            configuration["captureDecodedEvents"] = true
            configuration["completionKey"] = completion.key
        }
        guard duration > 0, let source = Self.requestMetadataSource(),
              let config = try? JSONSerialization.data(withJSONObject: configuration),
              let configText = String(data: config, encoding: .utf8) else { authorization.revoke(); return false }
        let script = WKUserScript(source: source.replacingOccurrences(of: "__COMPUTA_REQUEST_METADATA_CONFIG__", with: configText),
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
        let diagnostic = RequestMetadataDiagnostic(authorization: authorization, key: key, script: script)
        entry.hadChatRootDiagnostic = true
        entry.requestMetadataDiagnostic = diagnostic
        entry.view.configuration.userContentController.addUserScript(script)
        diagnostic.expiry = Task { @MainActor [weak self, weak diagnostic] in
            do { try await Task.sleep(for: .milliseconds(duration)) } catch { return }
            guard let self, let diagnostic, let current = self.entries[tabID],
                  current.requestMetadataDiagnostic === diagnostic else { return }
            self.revokeRequestMetadata(current)
        }
        return true
    }

    func modelRequestMetadata(command: String, tabID: UUID, view: WKWebView, ownerToken: String) async -> ChatGPTRequestMetadataSnapshot? {
        guard ["activate", "snapshot", "stop"].contains(command), !Task.isCancelled, !isShutdown,
              let entry = entries[tabID], entry.view === view, entry.isModelOwned, !entry.isToolOwned,
              entry.modelChanges?.ownerToken == ownerToken, entry.modelSignalOriginHost == "chatgpt.com",
              Self.inspectorOriginAllowed(view.url), let expectedURL = view.url?.absoluteString,
              let diagnostic = entry.requestMetadataDiagnostic,
              diagnostic.authorization.isCurrent else { return nil }
        let generation = entry.tab.documentGeneration
        if command == "activate" {
            guard diagnostic.generation == nil else { return nil }
            diagnostic.generation = generation
        } else { guard diagnostic.generation == generation else { return nil } }
        // Both read-only observations share the existing diagnostic budget.
        // Activation does not inspect cookies; an optional cookie-store timeout
        // yields unknown without discarding a valid page observation.
        let deadline = ContinuousClock.now + .milliseconds(min(1_000, diagnostic.authorization.remainingMilliseconds))
        async let cookieBytes: Data? = command == "activate" ? Data() : requestProfileCookieBudget(
            store: view.configuration.websiteDataStore.httpCookieStore, deadline: deadline)
        let result = EmbeddedScriptResult()
        let bytes: Data? = try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result.install(continuation)
                let timeout = Task {
                    do { try await Task.sleep(until: deadline) }
                    catch { return }
                    result.complete(.failure(Failure.tabClosed))
                }
                result.setTimeout(timeout)
                guard result.isPending, !Task.isCancelled else { return }
                view.callAsyncJavaScript("""
                    if (document.URL !== expectedURL || typeof window[key] !== 'function') return null;
                    try {
                      const snapshot = await window[key](command);
                      const text = JSON.stringify(snapshot);
                      return typeof text === 'string' && text.length <= 8192 ? text : null;
                    } catch { return null; }
                    """, arguments: ["key": diagnostic.key, "command": command, "expectedURL": expectedURL], in: nil, in: .page) { reply in
                    switch reply {
                    case .success(let value):
                        if let text = value as? String, text.utf8.count <= 8_192 {
                            let data = Data(text.utf8)
                            result.complete(.success(data))
                        } else { result.complete(.failure(Failure.tabClosed)) }
                    case .failure: result.complete(.failure(Failure.tabClosed))
                    }
                }
            }
        } onCancel: { result.complete(.failure(CancellationError())) }
        let nativeCookieBytes = await cookieBytes
        guard !Task.isCancelled, ContinuousClock.now < deadline, entries[tabID] === entry, entry.view === view,
              entry.requestMetadataDiagnostic === diagnostic, diagnostic.authorization.isCurrent,
              entry.tab.documentGeneration == generation, diagnostic.generation == generation,
              entry.modelChanges?.ownerToken == ownerToken, Self.inspectorOriginAllowed(view.url),
              view.url?.absoluteString == expectedURL,
              let bytes, let snapshot = try? ChatGPTRequestMetadataSnapshot.parse(bytes),
              snapshot.schemaVersion == (diagnostic.authorization.capturesDecodedEvents ? 2 : 1) else { return nil }
        let cookieBudget = nativeCookieBytes.flatMap { try? JSONDecoder().decode(ChatGPTProfileCookieBudget.self, from: $0) }
        if command == "stop" { removeRequestMetadata(entry, diagnostic: diagnostic) }
        return snapshot.attachingProfileCookieBudget(cookieBudget)
    }

    /// WKHTTPCookieStore offers a completion callback, not cancellation. Only a
    /// bounded, secret-free aggregate crosses this callback; the one-shot result
    /// ignores late completions after timeout/cancellation. Empty bytes mean a
    /// completed read whose profile exceeded aggregation bounds (unknown).
    private func requestProfileCookieBudget(store: WKHTTPCookieStore, deadline: ContinuousClock.Instant) async -> Data? {
        let result = EmbeddedScriptResult()
        return try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result.install(continuation)
                let timeout = Task {
                    do { try await Task.sleep(until: deadline) } catch { return }
                    result.complete(.failure(Failure.tabClosed))
                }
                result.setTimeout(timeout)
                guard result.isPending, !Task.isCancelled, ContinuousClock.now < deadline else {
                    result.complete(.failure(CancellationError())); return
                }
                store.getAllCookies { cookies in
                    guard result.isPending else { return }
                    guard ContinuousClock.now < deadline else {
                        result.complete(.failure(Failure.tabClosed)); return
                    }
                    let budget = ChatGPTProfileCookieBudget.estimate(cookies: cookies)
                    let bytes = budget.flatMap { try? JSONEncoder().encode($0) } ?? Data()
                    guard result.isPending, ContinuousClock.now < deadline else {
                        result.complete(.failure(Failure.tabClosed)); return
                    }
                    result.complete(.success(bytes))
                }
            }
        } onCancel: { result.complete(.failure(CancellationError())) }
    }

    func revokeModelRequestMetadata(tabID: UUID, ownerToken: String) {
        guard let entry = entries[tabID], entry.modelChanges?.ownerToken == ownerToken else { return }
        revokeRequestMetadata(entry)
    }

    private func removeRequestMetadata(_ entry: Entry, diagnostic: RequestMetadataDiagnostic) {
        guard entry.requestMetadataDiagnostic === diagnostic else { return }
        entry.requestMetadataDiagnostic = nil
        diagnostic.expiry?.cancel()
        let controller = entry.view.configuration.userContentController
        let surviving = controller.userScripts.filter { $0 !== diagnostic.script }
        controller.removeAllUserScripts()
        surviving.forEach(controller.addUserScript)
    }

    private func revokeRequestMetadata(_ entry: Entry) {
        guard let diagnostic = entry.requestMetadataDiagnostic else { return }
        removeRequestMetadata(entry, diagnostic: diagnostic)
        diagnostic.authorization.revoke()
        // Stop is best effort only. It returns no data, waits for nothing and
        // cannot keep an inference or cleanup alive after the native deadline.
        if let expectedURL = entry.view.url?.absoluteString {
            entry.view.callAsyncJavaScript("if (document.URL === expectedURL && typeof window[key] === 'function') window[key]('stop'); return null;",
                arguments: ["key": diagnostic.key, "expectedURL": expectedURL], in: nil, in: .page, completionHandler: nil)
        }
    }

    private static func requestMetadataSource() -> String? {
        #if SWIFT_PACKAGE
        let bundles = [Bundle.module, Bundle.main]
        #else
        let bundles = [Bundle.main]
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: "chatgpt-request-metadata", withExtension: "js", subdirectory: "BrowserModels"),
               let source = try? String(contentsOf: url, encoding: .utf8),
               source.components(separatedBy: "__COMPUTA_REQUEST_METADATA_CONFIG__").count == 2 { return source }
        }
        return nil
    }

    static let responseCompletionName = "computaChatGPTCompletion"

    private static func responseCompletionURLAllowed(_ url: URL?) -> Bool {
        guard inspectorOriginAllowed(url), let url else { return false }
        return url.path.isEmpty || url.path == "/" || ChatGPTTemporaryConversationRoutes.id(from: url) != nil
    }

    private final class ResponseCompletionObserver {
        let key: String
        let script: WKUserScript
        let allowsDiagnostics: Bool
        init(key: String, script: WKUserScript, allowsDiagnostics: Bool) {
            self.key = key; self.script = script; self.allowsDiagnostics = allowsDiagnostics
        }
    }

    /// The main-world API is inert until a native current submission arms it.
    /// Install before any model navigation, including prompt-free prewarming.
    private func installResponseCompletionObserver(_ entry: Entry, allowsDiagnostics: Bool = false) {
        let previous = entry.responseCompletionObserver
        guard entry.isModelOwned, !entry.isToolOwned,
              previous == nil || allowsDiagnostics && previous?.allowsDiagnostics == false,
              entry.view.url == nil, !entry.view.isLoading,
              let source = responseCompletionSource(), source.utf8.count <= 65_536,
              source.components(separatedBy: "__COMPUTA_COMPLETION_CONFIG__").count == 2 else { return }
        let key = previous?.key ?? "__computaCompletion_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        var configuration: [String: Any] = ["key": key, "handlerName": Self.responseCompletionName]
        if allowsDiagnostics { configuration["allowsDiagnosticSubscribers"] = true }
        guard let data = try? JSONSerialization.data(withJSONObject: configuration),
              let config = String(data: data, encoding: .utf8) else { return }
        let script = WKUserScript(source: source.replacingOccurrences(of: "__COMPUTA_COMPLETION_CONFIG__", with: config),
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
        let controller = entry.view.configuration.userContentController
        if let previous {
            // Materialize the replacement before mutating WebKit's script
            // collection; its bridged getter can otherwise become empty when
            // removeAllUserScripts() changes the underlying collection.
            guard controller.userScripts.filter({ $0 === previous.script }).count == 1 else { return }
            let scripts = controller.userScripts.map { $0 === previous.script ? script : $0 }
            controller.removeAllUserScripts()
            scripts.forEach(controller.addUserScript)
        } else {
            controller.add(EmbeddedResponseCompletionHandler(session: self, tabID: entry.tab.id),
                contentWorld: .page, name: Self.responseCompletionName)
            controller.addUserScript(script)
        }
        entry.responseCompletionObserver = ResponseCompletionObserver(key: key, script: script, allowsDiagnostics: allowsDiagnostics)
    }

    /// Content-free observation of one preparation attempt. It is retained after
    /// revocation so cancellation diagnostics can distinguish a silent armed
    /// observer from a missing/failed observer; it never participates in proof.
    private final class ResponseCompletionPreparation {
        enum Outcome: String {
            case preparing, armed
            case observerUnavailable = "observer_unavailable", bindingRejected = "binding_rejected"
            case expired, pageRejected = "page_rejected", evaluationFailed = "evaluation_failed"
            case timedOut = "timed_out", contextChanged = "context_changed", cancelled
        }
        enum Signal: String { case terminal, terminalFailure = "terminal_failure", invalidated }
        let owner: String
        let generation: UUID
        let sequence: Int
        var correlationID: UUID?
        var outcome: Outcome = .preparing
        var diagnostic: ChatGPTResponseCompletion.Diagnostic?
        var signal: Signal?
        init(owner: String, generation: UUID, sequence: Int) {
            self.owner = owner; self.generation = generation; self.sequence = sequence
        }
    }

    /// Does not evaluate the page or test receipt authority. Deliberately usable
    /// after task cancellation/lease expiry, but never across owners or documents.
    func chatGPTResponseObserverDiagnostic(tabID: UUID, view: WKWebView, ownerToken: String,
                                          generation: UUID, sequence: Int) -> [String: Any]? {
        guard !isShutdown, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.modelChanges?.ownerToken == ownerToken,
              entry.tab.documentGeneration == generation, let record = entry.responseCompletionPreparation,
              record.owner == ownerToken, record.generation == generation, record.sequence == sequence else { return nil }
        return ["outcome": record.outcome.rawValue,
                "reason": record.diagnostic.map { $0.reason.rawValue as Any } ?? NSNull(),
                "calls": record.diagnostic.map { $0.calls as Any } ?? NSNull(),
                "instances": record.diagnostic.map { $0.instances as Any } ?? NSNull(),
                "signal": record.signal.map { $0.rawValue as Any } ?? NSNull()]
    }

    /// Arming is a bounded preparation, never a Send or a response proof. A
    /// missing/changed decoder simply leaves the ordinary completion fallback.
    func prepareChatGPTResponseCompletion(tabID: UUID, view: WKWebView, ownerToken: String, generation: UUID,
                                         sequence: Int, outboundSHA256: String, outboundUTF8Bytes: Int,
                                         deadline: ContinuousClock.Instant) async -> Bool {
        guard !isShutdown, !Task.isCancelled, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.modelChanges?.ownerToken == ownerToken,
              entry.modelSignalOriginHost == "chatgpt.com", entry.tab.documentGeneration == generation,
              Self.responseCompletionURLAllowed(view.url), let expectedURL = view.url?.absoluteString else { return false }
        let preparation = ResponseCompletionPreparation(owner: ownerToken, generation: generation, sequence: sequence)
        entry.responseCompletionPreparation = preparation
        guard let observer = entry.responseCompletionObserver else { preparation.outcome = .observerUnavailable; return false }
        revokeResponseCompletion(entry)
        guard let lease = ChatGPTResponseCompletion(view: ObjectIdentifier(view), ownerToken: ownerToken,
            generation: generation, sequence: sequence, inputSHA256: outboundSHA256,
            inputUTF8Bytes: outboundUTF8Bytes, deadline: deadline) else {
            preparation.outcome = ContinuousClock.now >= deadline ? .expired : .bindingRejected
            return false
        }
        let parts = (deadline - .now).components
        let duration = Int(max(0, min(600_000, Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)))
        guard duration > 0 else { preparation.outcome = .expired; return false }
        entry.responseCompletion = lease
        preparation.correlationID = lease.correlationID
        entry.responseCompletionDiagnosticLogged = false
        let evaluationDeadline = min(deadline, ContinuousClock.now + .seconds(1))
        let result = EmbeddedScriptResult()
        let reply: Data? = try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result.install(continuation)
                let timeout = Task {
                    do { try await Task.sleep(until: evaluationDeadline, clock: .continuous) }
                    catch { return }
                    result.complete(.failure(Failure.tabClosed))
                }
                result.setTimeout(timeout)
                guard result.isPending, !Task.isCancelled else { return }
                view.callAsyncJavaScript("""
                    if (document.URL !== expectedURL || window !== window.top || location.origin !== 'https://chatgpt.com') return false;
                    const api = window[key];
                    if (!api || typeof api.arm !== 'function' || typeof api.stop !== 'function') return false;
                    const reply = await api.arm(arm);
                    const valid = !!reply && typeof reply === 'object' && !Array.isArray(reply)
                      && Object.keys(reply).length === 1 && reply.armed === true;
                    return valid && window[key] === api && document.URL === expectedURL && window === window.top
                      && location.origin === 'https://chatgpt.com';
                    """, arguments: ["key": observer.key, "expectedURL": expectedURL,
                        "arm": ["correlationID": lease.correlationID.uuidString.lowercased(), "sequence": sequence,
                            "inputSHA256": outboundSHA256, "inputUTF8Bytes": outboundUTF8Bytes, "durationMs": duration]],
                    in: nil, in: .page) { value in
                    switch value {
                    case .success(let value): result.complete(.success(Data([value as? Bool == true ? 1 : 0])))
                    case .failure: result.complete(.failure(Failure.tabClosed))
                    }
                }
            }
        } onCancel: { result.complete(.failure(CancellationError())) }
        let current = !isShutdown && !Task.isCancelled && ContinuousClock.now < evaluationDeadline
            && entries[tabID] === entry && entry.view === view && entry.responseCompletionObserver === observer
            && entry.responseCompletion === lease && entry.modelChanges?.ownerToken == ownerToken
            && entry.tab.documentGeneration == generation && view.url?.absoluteString == expectedURL
            && Self.responseCompletionURLAllowed(view.url)
            && lease.isCurrent(view: ObjectIdentifier(view), ownerToken: ownerToken, generation: generation, sequence: sequence)
        guard current, reply == Data([1]) else {
            preparation.outcome = Task.isCancelled ? .cancelled : ContinuousClock.now >= evaluationDeadline ? .timedOut
                : !current ? .contextChanged : reply == nil ? .evaluationFailed : .pageRejected
            if entry.responseCompletion === lease { revokeResponseCompletion(entry) }
            else { lease.revoke() }
            return false
        }
        preparation.outcome = .armed
        return true
    }

    func chatGPTResponseCompletionReceipt(tabID: UUID, view: WKWebView, ownerToken: String,
                                         generation: UUID, sequence: Int) -> ChatGPTResponseCompletion.Receipt? {
        guard !isShutdown, !Task.isCancelled, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.modelChanges?.ownerToken == ownerToken,
              entry.modelSignalOriginHost == "chatgpt.com", entry.tab.documentGeneration == generation,
              Self.responseCompletionURLAllowed(view.url), let lease = entry.responseCompletion,
              let receipt = lease.receipt(view: ObjectIdentifier(view), ownerToken: ownerToken,
                generation: generation, sequence: sequence) else { return nil }
        if view.url?.path.hasPrefix("/c/local-chatgpt") != true,
           let currentConversation = ChatGPTTemporaryConversationRoutes.id(from: view.url),
           currentConversation.uuidString.lowercased() != receipt.conversationID {
            revokeResponseCompletion(entry); return nil
        }
        return receipt
    }

    func chatGPTResponseFailureReceipt(tabID: UUID, view: WKWebView, ownerToken: String,
                                      generation: UUID, sequence: Int) -> ChatGPTResponseCompletion.FailureReceipt? {
        guard !isShutdown, !Task.isCancelled, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.modelChanges?.ownerToken == ownerToken,
              entry.modelSignalOriginHost == "chatgpt.com", entry.tab.documentGeneration == generation,
              Self.responseCompletionURLAllowed(view.url), let lease = entry.responseCompletion,
              let receipt = lease.failureReceipt(view: ObjectIdentifier(view), ownerToken: ownerToken,
                generation: generation, sequence: sequence) else { return nil }
        if view.url?.path.hasPrefix("/c/local-chatgpt") != true,
           let currentConversation = ChatGPTTemporaryConversationRoutes.id(from: view.url),
           currentConversation.uuidString.lowercased() != receipt.conversationID {
            revokeResponseCompletion(entry); return nil
        }
        return receipt
    }

    func revokeChatGPTResponseCompletion(tabID: UUID, ownerToken: String) {
        guard let entry = entries[tabID], entry.modelChanges?.ownerToken == ownerToken else { return }
        revokeResponseCompletion(entry)
    }

    fileprivate func receivedResponseCompletion(_ message: WKScriptMessage, tabID: UUID) {
        guard !isShutdown, let entry = entries[tabID], entry.view === message.webView,
              entry.isModelOwned, !entry.isToolOwned, message.frameInfo.isMainFrame,
              entry.modelSignalOriginHost == "chatgpt.com", Self.responseCompletionURLAllowed(entry.view.url),
              let lease = entry.responseCompletion,
              lease.view == ObjectIdentifier(entry.view), lease.ownerToken == entry.modelChanges?.ownerToken,
              lease.generation == entry.tab.documentGeneration else { return }
        let origin = message.frameInfo.securityOrigin
        guard origin.`protocol` == "https", origin.host == "chatgpt.com", origin.port == 0 || origin.port == 443 else { return }
        if let body = message.body as? [String: Any], body["kind"] as? String == "diagnostic" {
            // Diagnostic packets are never passed to the authoritative receipt
            // parser, even when malformed or foreign to the current lease.
            guard let diagnostic = lease.diagnostic(body), !entry.responseCompletionDiagnosticLogged else { return }
            entry.responseCompletionDiagnosticLogged = true
            if let record = entry.responseCompletionPreparation, record.owner == lease.ownerToken,
               record.generation == lease.generation, record.sequence == lease.sequence,
               record.correlationID == lease.correlationID {
                record.diagnostic = diagnostic
            }
            Self.inferencePrewarmLog.notice("completionObserver version=1 session=\(lease.ownerToken, privacy: .public) sequence=\(lease.sequence) reason=\(diagnostic.reason.rawValue, privacy: .public) calls=\(diagnostic.calls) instances=\(diagnostic.instances)")
            return
        }
        guard lease.isCurrent(view: ObjectIdentifier(entry.view), ownerToken: entry.modelChanges?.ownerToken ?? "",
            generation: entry.tab.documentGeneration, sequence: lease.sequence) else { return }
        if lease.receive(message.body) {
            let failure = lease.failureReceipt(view: ObjectIdentifier(entry.view), ownerToken: entry.modelChanges?.ownerToken ?? "",
                generation: entry.tab.documentGeneration, sequence: lease.sequence)
            let state = lease.invalidated ? "invalidated" : failure == nil ? "terminal" : "terminal_failure"
            if let record = entry.responseCompletionPreparation, record.owner == lease.ownerToken,
               record.generation == lease.generation, record.sequence == lease.sequence,
               record.correlationID == lease.correlationID {
                record.signal = .init(rawValue: state)
            }
            Self.inferencePrewarmLog.notice("completionSignal version=1 session=\(lease.ownerToken, privacy: .public) sequence=\(lease.sequence) state=\(state, privacy: .public)")
            if let failure {
                Self.inferencePrewarmLog.notice("completionFailure version=1 session=\(lease.ownerToken, privacy: .public) sequence=\(lease.sequence) reason=\(failure.reason.rawValue, privacy: .public) calls=\(failure.calls) assistantMessages=\(failure.assistantMessages) messageTerminalCount=\(failure.messageTerminalCount) mainTerminalCount=\(failure.mainTerminalCount)")
            }
            entry.modelChanges?.signal()
        }
    }

    private func revokeResponseCompletion(_ entry: Entry) {
        guard let lease = entry.responseCompletion else { return }
        entry.responseCompletion = nil
        lease.revoke()
        guard let observer = entry.responseCompletionObserver, let url = entry.view.url,
              Self.inspectorOriginAllowed(url) else { return }
        // Native revocation is immediate. Late page stop cannot revive a lease,
        // overwrite a newer correlation, or keep cleanup waiting.
        entry.view.callAsyncJavaScript("""
            if (document.URL === expectedURL && typeof window[key]?.stop === 'function') window[key].stop(correlationID);
            return null;
            """, arguments: ["key": observer.key, "expectedURL": url.absoluteString,
                "correlationID": lease.correlationID.uuidString.lowercased()], in: nil, in: .page, completionHandler: nil)
    }

    private func removeResponseCompletionObserver(_ entry: Entry) {
        revokeResponseCompletion(entry)
        guard let observer = entry.responseCompletionObserver else { return }
        entry.responseCompletionObserver = nil
        let controller = entry.view.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.responseCompletionName, contentWorld: .page)
        let surviving = controller.userScripts.filter { $0 !== observer.script }
        controller.removeAllUserScripts(); surviving.forEach(controller.addUserScript)
    }

    private func responseCompletionSource() -> String? {
        #if DEBUG
        if let responseCompletionSourceForTesting { return responseCompletionSourceForTesting }
        #endif
        #if SWIFT_PACKAGE
        let bundles = [Bundle.module, Bundle.main]
        #else
        let bundles = [Bundle.main]
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: "chatgpt-completion", withExtension: "js", subdirectory: "BrowserModels"),
               let source = try? String(contentsOf: url, encoding: .utf8) { return source }
        }
        return nil
    }

    /// An explicit, short-lived diagnostic opt-in applies only to new isolated
    /// inference views. Installation does not consume the failure capture arm.
    static func rendererStartupDiagnosticScript(armedUntil: Any?, now: TimeInterval = Date().timeIntervalSince1970,
                                                source: () -> String?) -> WKUserScript? {
        guard let expiry = armedUntil as? NSNumber, CFGetTypeID(expiry) != CFBooleanGetTypeID(),
              expiry.doubleValue.isFinite, expiry.doubleValue > now, expiry.doubleValue <= now + 600,
              let source = source(), source.utf8.count <= 65_536,
              source.components(separatedBy: "__COMPUTA_RENDERER_STARTUP_DIAGNOSTIC_CONFIG__").count == 2,
              let data = try? JSONSerialization.data(withJSONObject: ["expiresAtUnixSeconds": expiry.doubleValue]),
              let config = String(data: data, encoding: .utf8) else { return nil }
        return WKUserScript(source: source.replacingOccurrences(of: "__COMPUTA_RENDERER_STARTUP_DIAGNOSTIC_CONFIG__", with: config),
            injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    static func rendererRegexDiagnosticScripts(armedUntil: Any?, now: TimeInterval = Date().timeIntervalSince1970,
                                               source: () -> String?) -> [WKUserScript] {
        guard let expiry = armedUntil as? NSNumber, CFGetTypeID(expiry) != CFBooleanGetTypeID(),
              expiry.doubleValue.isFinite, expiry.doubleValue > now, expiry.doubleValue <= now + 600,
              let source = source(), source.utf8.count <= 65_536,
              source.components(separatedBy: "__COMPUTA_RENDERER_REGEX_DIAGNOSTIC_CONFIG__").count == 2,
              let data = try? JSONSerialization.data(withJSONObject: ["expiresAtUnixSeconds": expiry.doubleValue]),
              let config = String(data: data, encoding: .utf8) else { return [] }
        let script = source.replacingOccurrences(of: "__COMPUTA_RENDERER_REGEX_DIAGNOSTIC_CONFIG__", with: config)
        // The two realms have separate RegExp intrinsics and diagnostic state.
        // Both probes precede any provider or adapter code in this owned view.
        return [WKContentWorld.page, WKContentWorld.world(name: "computa-chatgpt-model-v1")].map {
            WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: $0)
        }
    }

    private static func rendererDiagnosticSource(named name: String) -> String? {
        #if SWIFT_PACKAGE
        let bundles = [Bundle.module, Bundle.main]
        #else
        let bundles = [Bundle.main]
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: name, withExtension: "js", subdirectory: "BrowserModels"),
               let source = try? String(contentsOf: url, encoding: .utf8) { return source }
        }
        return nil
    }

    /// Native-only, one-use capability. Human inspector policy/flags stay unchanged.
    /// This toggles public WebKit inspection only; it does not open or capture it.
    func grantModelInspectorDiagnostic(_ binding: ChatGPTInspectorLease.Binding, tabID: UUID,
                                       view: WKWebView, ownerToken: String, generation: UUID) -> Bool {
        guard !isShutdown, !Task.isCancelled, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.inspectorDiagnostic == nil,
              entry.modelChanges?.ownerToken == ownerToken, entry.modelSignalOriginHost == "chatgpt.com",
              entry.tab.documentGeneration == generation, Self.inspectorOriginAllowed(view.url) else { return false }
        let id = UUID()
        let activated = binding.activate(view: ObjectIdentifier(view), ownerToken: ownerToken, generation: generation,
            onRevocation: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, let current = self.entries[tabID], current.inspectorDiagnostic?.id == id else { return }
                    self.revokeModelInspector(current, reason: .nativeContext)
                }
            }, action: {
                view.isInspectable = true
            })
        guard activated else { return false }
        let expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: binding.deadline, clock: .continuous) }
            catch { return }
            guard let self, let current = self.entries[tabID], current.inspectorDiagnostic?.id == id else { return }
            self.revokeModelInspector(current, reason: .expired)
        }
        entry.hadChatRootDiagnostic = true
        entry.inspectorDiagnostic = (id, binding, expiry)
        Self.inspectorDiagnosticLog.notice("inspectorDiagnostic disposition=granted")
        return true
    }

    /// A separate, explicitly manual fixture purpose. Existing human policy and
    /// ChatGPT inspection guards are independent and unchanged.
    func grantGroqFixtureInspectorDiagnostic(_ binding: GroqOwnedStatusLease.InspectorBinding, tabID: UUID,
                                            view: WKWebView, ownerToken: String, generation: UUID) -> Bool {
        guard !isShutdown, !Task.isCancelled, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.inspectorDiagnostic == nil,
              entry.groqFixtureInspectorDiagnostic == nil,
              entry.modelChanges?.ownerToken == ownerToken, entry.modelSignalOriginHost == "chat.groq.com",
              entry.tab.documentGeneration == generation, Self.groqFixtureInspectorURLAllowed(view.url) else { return false }
        let id = UUID()
        let activated = binding.activate(view: ObjectIdentifier(view), ownerToken: ownerToken, generation: generation,
            onRevocation: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, let current = self.entries[tabID], current.groqFixtureInspectorDiagnostic?.id == id else { return }
                    self.revokeGroqFixtureInspector(current, reason: .nativeContext)
                }
            }, action: { view.isInspectable = true })
        guard activated else { return false }
        let expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: binding.deadline, clock: .continuous) }
            catch { return }
            guard let self, let current = self.entries[tabID], current.groqFixtureInspectorDiagnostic?.id == id else { return }
            self.revokeGroqFixtureInspector(current, reason: .expired)
        }
        entry.groqFixtureInspectorDiagnostic = (id, binding, expiry)
        Self.inspectorDiagnosticLog.notice("groqFixtureInspectorDiagnostic disposition=granted")
        return true
    }

    func revokeGroqFixtureInspectorDiagnostic(tabID: UUID, ownerToken: String) {
        guard let entry = entries[tabID], entry.modelChanges?.ownerToken == ownerToken else { return }
        revokeGroqFixtureInspector(entry, reason: .finished)
    }

    private static func groqFixtureInspectorURLAllowed(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url == EmbeddedWebModelTransport.Provider.groq.startURL(choice: GroqOwnedStatusLease.Profile.gptoss120b.choice)
    }

    private func revokeGroqFixtureInspector(_ entry: Entry, reason: ModelInspectorRevocation) {
        guard let diagnostic = entry.groqFixtureInspectorDiagnostic else { return }
        entry.groqFixtureInspectorDiagnostic = nil
        diagnostic.expiry.cancel()
        entry.view.isInspectable = false
        diagnostic.binding.revoke()
        Self.inspectorDiagnosticLog.notice("groqFixtureInspectorDiagnostic disposition=revoked reason=\(reason.rawValue, privacy: .public)")
    }

    #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
    /// The exact active synthetic capture admits one native focus experiment,
    /// before insertion. No Inspector, website, request or tool grant is involved.
    @discardableResult
    func grantSyntheticBenchmarkNativeFocusDiagnostic(_ binding: WebsiteBenchmarkCaptureLease.NativeFocusBinding,
        tabID: UUID, view: WKWebView, ownerToken: String, generation: UUID) -> Bool {
        guard modelNativeFocusDiagnosticRequested, !isShutdown, !Task.isCancelled,
              modelNativeFocusDiagnosticTabID == nil, let entry = entries[tabID], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.syntheticNativeFocusDiagnostic == nil,
              entry.inspectorDiagnostic == nil, entry.requestMetadataDiagnostic == nil,
              entry.modelChanges?.ownerToken == ownerToken, entry.modelSignalOriginHost == "chatgpt.com",
              entry.tab.documentGeneration == generation, Self.inspectorOriginAllowed(view.url),
              view.url?.path == "/", let model = view as? EmbeddedModelWebView else { return false }
        let id = UUID()
        let activated = binding.activate(view: ObjectIdentifier(view), ownerToken: ownerToken, generation: generation,
            onRevocation: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, let current = self.entries[tabID],
                          current.syntheticNativeFocusDiagnostic?.id == id else { return }
                    self.endModelNativeFocusDiagnostic(current)
                }
            }, action: {
                modelNativeFocusDiagnosticRequested = false
                guard model.beginNativeFocusDiagnostic(onEnd: { [weak self] in
                    guard let self, let current = self.entries[tabID],
                          current.syntheticNativeFocusDiagnostic?.id == id else { return }
                    self.endModelNativeFocusDiagnostic(current)
                }) else {
                    modelNativeFocusDiagnosticDisposition = .rejected
                    Self.inspectorDiagnosticLog.notice("syntheticNativeFocusDiagnostic version=1 nonce=\(binding.nonce.uuidString.lowercased(), privacy: .public) sessionID=\(binding.ownerToken.lowercased(), privacy: .public) generation=\(binding.generation.uuidString.lowercased(), privacy: .public) disposition=rejected reason=\(model.nativeFocusDiagnosticRejection.rawValue, privacy: .public)")
                    return false
                }
                modelNativeFocusDiagnosticTabID = tabID
                modelNativeFocusDiagnosticDisposition = .acquired
                return true
            })
        guard activated else { return false }
        let expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: binding.deadline, clock: .continuous) }
            catch { return }
            guard let self, let current = self.entries[tabID],
                  current.syntheticNativeFocusDiagnostic?.id == id else { return }
            self.endModelNativeFocusDiagnostic(current)
        }
        entry.hadChatRootDiagnostic = true
        entry.syntheticNativeFocusDiagnostic = (id, binding, expiry)
        Self.inspectorDiagnosticLog.notice("syntheticNativeFocusDiagnostic version=1 nonce=\(binding.nonce.uuidString.lowercased(), privacy: .public) sessionID=\(binding.ownerToken.lowercased(), privacy: .public) generation=\(binding.generation.uuidString.lowercased(), privacy: .public) disposition=acquired")
        return true
    }
    #endif

    func revokeModelInspectorDiagnostic(tabID: UUID, ownerToken: String) {
        guard let entry = entries[tabID], entry.modelChanges?.ownerToken == ownerToken else { return }
        revokeModelInspector(entry, reason: .finished)
    }

    private static func inspectorOriginAllowed(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == "chatgpt.com" && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443)
    }

    private func revokeModelInspector(_ entry: Entry, reason: ModelInspectorRevocation) {
        #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
        endModelNativeFocusDiagnostic(entry)
        #endif
        guard let diagnostic = entry.inspectorDiagnostic else { return }
        entry.inspectorDiagnostic = nil
        diagnostic.expiry.cancel()
        entry.view.isInspectable = false
        diagnostic.binding.revoke()
        Self.inspectorDiagnosticLog.notice("inspectorDiagnostic disposition=revoked reason=\(reason.rawValue, privacy: .public)")
    }

    /// Binding a human page always performs a native backend observation before
    /// publishing its broker lease. Keep this document ineligible even after
    /// release; a new committed human document can offer a new recovery intent.
    func markHumanDocumentUsedByTool(tabID: UUID, generation: UUID) throws {
        let entry = try entry(tabID)
        guard entry.isAvailableToBrowserTools, entry.tab.documentGeneration == generation else { throw BrowserTabBrokerError.staleDocument }
        entry.recoveryToolUsed = true
    }

    /// Called only inside the one-use mutation permit's successful enqueue.
    /// A provisional/failed load or Stop does not replace the retained document.
    func prepareToolMutation(tabID: UUID, generation: UUID) throws -> UUID {
        let entry = try entry(tabID)
        guard entry.isAvailableToBrowserTools, entry.tab.documentGeneration == generation else {
            throw BrowserTabBrokerError.staleDocument
        }
        entry.view.isInspectable = false
        entry.tab.isWebInspectorEnabled = false
        entry.tab.isWebInspectorAvailable = false
        let context = ToolMutationPopupContext(documentID: entry.humanCommittedDocumentID)
        entry.toolPopupContext = context
        entry.recoveryToolUsed = true
        return context.operationID
    }

    func toolPopupWasRejected(tabID: UUID, operationID: UUID) -> Bool {
        guard let entry = entries[tabID], let context = entry.toolPopupContext,
              context.operationID == operationID, context.documentID == entry.humanCommittedDocumentID else { return false }
        return context.rejected
    }

    func captureModelNativeFocus(tabID: UUID) {
        (entries[tabID]?.view as? EmbeddedModelWebView)?.captureNativeFocus()
    }

    func restoreModelNativeFocus(tabID: UUID) {
        (entries[tabID]?.view as? EmbeddedModelWebView)?.restoreNativeFocus()
    }

    /// The SwiftUI workspace keeps this host attached even when Browser or
    /// Settings is hidden. It is a render surface, never an input destination.
    func installModelRenderHost(_ host: NSView) {
        modelRenderHosts.removeAll { $0.view == nil }
        if !modelRenderHosts.contains(where: { $0.view === host }) { modelRenderHosts.append(ModelRenderHostReference(host)) }
        // WindowGroup shares this session. Updating another window must not
        // move live pages away from a surviving designated render host.
        if modelRenderHost == nil { modelRenderHost = modelRenderHosts.first?.view }
        for entry in entries.values where entry.shouldMountInBackground {
            mountModelView(entry)
        }
    }

    func removeModelRenderHost(_ host: NSView) {
        modelRenderHosts.removeAll { $0.view == nil || $0.view === host }
        if modelRenderHost === host {
            modelRenderHost = modelRenderHosts.first?.view
            for entry in entries.values where entry.shouldMountInBackground {
                if modelRenderHost != nil { mountModelView(entry) }
                else if entry.view.superview === host {
                    #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
                    endModelNativeFocusDiagnostic(entry)
                    #endif
                    entry.view.removeFromSuperview()
                }
            }
        }
    }

    func protectCommandField(_ field: NSTextField, on tabID: UUID, active: Bool) {
        if !active {
            for entry in entries.values {
                (entry.view as? EmbeddedModelWebView)?.protectCommandField(field, active: false)
            }
            return
        }
        for (id, other) in entries where id != tabID {
            (other.view as? EmbeddedModelWebView)?.protectCommandField(field, active: false)
        }
        guard let entry = entries[tabID], !entry.isModelOwned, !entry.isToolOwned else { return }
        (entry.view as? EmbeddedModelWebView)?.protectCommandField(field, active: true)
    }

    func focusPageAfterEditing(_ tabID: UUID) {
        guard let entry = entries[tabID], !entry.isModelOwned, !entry.isToolOwned,
              let host = entry.presentationHost, entry.view.superview === host else { return }
        (entry.view as? EmbeddedModelWebView)?.endCommandFocus()
        entry.view.window?.makeFirstResponder(entry.view)
    }

    func consumePendingHumanFocus(for tabID: UUID) -> Bool {
        guard pendingHumanFocusTabID == tabID else { return false }
        pendingHumanFocusTabID = nil
        return true
    }

    func clearCommandFocusForTabSwitch(_ tabID: UUID) {
        guard let entry = entries[tabID], !entry.isModelOwned, !entry.isToolOwned else { return }
        (entry.view as? EmbeddedModelWebView)?.endCommandFocus()
    }

    func presentTab(_ id: UUID, in host: NSView) throws {
        try wakeTabIfNeeded(id)
        let entry = try entry(id)
        guard !entry.isModelOwned else { throw Failure.modelTabPrivate }
        if entry.presentationHost !== host {
            entry.delegate.filePicker.cancel()
            entry.pageFit.cancelMeasurement()
        }
        entry.presentationHost = host
        applyMemoryPolicy(to: entry)
        if !entry.toolRenderLeases.isEmpty {
            // The workspace may update or replace its selected pane while a
            // task borrows this exact page. Remember the latest human host,
            // but keep the task's viewport stable until its final lease ends.
            rememberPresentedFrame(entry, host: host)
            mountModelView(entry)
            return
        }
        mountPresentedView(entry, in: host)
    }

    private func mountPresentedView(_ entry: Entry, in host: NSView) {
        let isMoving = entry.view.superview !== host
        if isMoving { entry.view.removeFromSuperview() }
        entry.frameBeforeToolRendering = nil
        (entry.view as? EmbeddedModelWebView)?.protectsNativeFocus = entry.isModelOwned || entry.isToolOwned
        if let container = host as? EmbeddedBrowserPageContainer {
            entry.view.frame = container.presentedWebViewFrame
            entry.view.autoresizingMask = []
        } else {
            entry.view.frame = host.bounds
            entry.view.autoresizingMask = [.width, .height]
        }
        (entry.view as? EmbeddedModelWebView)?.captureNativeFocus(in: host.window)
        // The page is the back plane. A re-presentation notification neither
        // detaches a healthy page nor raises it over native controls like Find.
        if isMoving { host.addSubview(entry.view, positioned: .below, relativeTo: nil) }
        entry.applyPresentedZoom()
    }

    func detachPresentedTab(_ id: UUID, from host: NSView) {
        guard let entry = entries[id], entry.presentationHost === host else { return }
        entry.delegate.filePicker.cancel()
        entry.phoneActivation = .init()
        entry.tab.phonePasskey?.cancel()
        if !entry.toolRenderLeases.isEmpty { rememberPresentedFrame(entry, host: host) }
        entry.pageFit.cancelMeasurement()
        entry.presentationHost = nil
        if entry.view.superview === host { entry.view.removeFromSuperview() }
        if entry.needsBackgroundRendering { mountModelView(entry) }
        applyMemoryPolicy(to: entry)
    }

    /// A revocable render lease borrows the exact human view. It cannot select,
    /// navigate, close, or change the ownership of that tab. A selected narrow
    /// human pane cannot shrink the task viewport; final release restores it.
    func acquireToolRendering(tabID: UUID) throws -> UUID {
        try wakeTabIfNeeded(tabID)
        let entry = try entry(tabID)
        guard entry.isAvailableToBrowserTools else { throw Failure.modelTabPrivate }
        guard modelRenderHost?.window != nil else {
            throw BrowserTabBrokerError.browserUnavailable("The background browser render host is unavailable. No page action was dispatched.")
        }
        let lease = UUID()
        entry.toolRenderLeases.insert(lease)
        applyMemoryPolicy(to: entry)
        mountModelView(entry)
        return lease
    }

    func releaseToolRendering(tabID: UUID, lease: UUID) {
        guard let entry = entries[tabID], entry.toolRenderLeases.remove(lease) != nil,
              entry.toolRenderLeases.isEmpty else { return }
        if let host = entry.presentationHost {
            mountPresentedView(entry, in: host)
            return
        }
        guard !entry.needsBackgroundRendering else { return }
        entry.view.removeFromSuperview()
        if let saved = entry.frameBeforeToolRendering {
            entry.view.frame = saved.frame
            entry.view.autoresizingMask = saved.autoresizing
        }
        entry.frameBeforeToolRendering = nil
        (entry.view as? EmbeddedModelWebView)?.protectsNativeFocus = false
        applyMemoryPolicy(to: entry)
    }

    /// A retained lease is not evidence that its render surface still exists.
    /// Check immediately before tool dispatch, without moving or replaying it.
    func requireToolRendering(tabID: UUID) throws {
        let entry = try entry(tabID)
        guard entry.isAvailableToBrowserTools else { throw Failure.modelTabPrivate }
        guard !entry.toolRenderLeases.isEmpty else { return }
        guard let host = modelRenderHost, let window = host.window,
              entry.view.superview === host, entry.view.window === window,
              entry.view.bounds.width >= 1_024, entry.view.bounds.height >= 768 else {
            throw BrowserTabBrokerError.browserUnavailable("The background browser render host is unavailable. No page action was dispatched.")
        }
    }

    private func rememberPresentedFrame(_ entry: Entry, host: NSView) {
        guard !entry.isModelOwned, !entry.isToolOwned else { return }
        entry.frameBeforeToolRendering = (host.bounds, [.width, .height])
    }

    private func mountModelView(_ entry: Entry) {
        guard let host = modelRenderHost else { return }
        entry.pageFit.cancelMeasurement()
        entry.setWebZoom(1)
        if !entry.isModelOwned, !entry.isToolOwned, entry.frameBeforeToolRendering == nil {
            entry.frameBeforeToolRendering = (entry.view.frame, entry.view.autoresizingMask)
        }
        (entry.view as? EmbeddedModelWebView)?.protectsNativeFocus = true
        if entry.view.superview !== host {
            #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
            endModelNativeFocusDiagnostic(entry)
            #endif
            entry.view.removeFromSuperview()
        }
        entry.view.autoresizingMask = []
        entry.view.frame = NSRect(x: 0, y: 0, width: 1_024, height: 768)
        (entry.view as? EmbeddedModelWebView)?.captureNativeFocus(in: host.window)
        if entry.view.superview !== host { host.addSubview(entry.view) }
    }

    func documentGeneration(for id: UUID) -> UUID? { entries[id]?.tab.documentGeneration }

    /// A provisional load may invalidate capabilities without replacing the
    /// rendered document. Retry accounting uses only an observed native commit.
    func committedHumanDocumentID(for id: UUID, generation: UUID) -> UUID? {
        guard let entry = entries[id], entry.isAvailableToBrowserTools,
              entry.tab.documentGeneration == generation,
              entry.humanCommittedNavigation != nil else { return nil }
        return entry.humanCommittedDocumentID
    }


    /// Diagnostic-only native observation/disposal authority for one exact
    /// private view. It never grants provider/page or conversation authority.
    enum GeminiPostBlockNativeEvent: String {
        case changed, started, redirected, committed, finished, failed, terminated, closed
    }

    @MainActor final class GeminiPostBlockNativeLease {
        let id = UUID()
        fileprivate let tabID: UUID
        fileprivate let view: WKWebView
        fileprivate let ownerToken: String
        fileprivate(set) var exactViewClosed = false
        fileprivate(set) var ended = false

        fileprivate init(tabID: UUID, view: WKWebView, ownerToken: String) {
            self.tabID = tabID; self.view = view; self.ownerToken = ownerToken
        }
    }

    var hasConsumedGeminiPostBlockDiagnostic: Bool { geminiPostBlockDiagnosticConsumed }

    /// Caller must already have latched its original checkpoint failure. No
    /// setting/RPC or page script can arm this initializer-only diagnostic.
    func beginGeminiPostBlockNativeObservation(tabID: UUID, view: WKWebView, ownerToken: String,
        callback: @escaping @MainActor (GeminiPostBlockNativeEvent) -> Void) -> GeminiPostBlockNativeLease? {
        guard !isShutdown, !geminiPostBlockDiagnosticConsumed,
              let entry = entries[tabID], entry.isModelOwned, !entry.isToolOwned,
              entry.view === view, entry.modelChanges?.ownerToken == ownerToken,
              entry.geminiPostBlockObservation == nil else { return nil }
        let lease = GeminiPostBlockNativeLease(tabID: tabID, view: view, ownerToken: ownerToken)
        geminiPostBlockDiagnosticConsumed = true
        entry.geminiPostBlockObservation = (lease, callback)
        return lease
    }

    func isGeminiPostBlockNativeLeaseCurrent(_ lease: GeminiPostBlockNativeLease) -> Bool {
        guard !isShutdown, !lease.ended, let entry = entries[lease.tabID], entry.isModelOwned,
              !entry.isToolOwned, entry.view === lease.view,
              entry.modelChanges?.ownerToken == lease.ownerToken,
              entry.geminiPostBlockObservation?.lease === lease else { return false }
        return true
    }

    func endGeminiPostBlockNativeObservation(_ lease: GeminiPostBlockNativeLease) {
        if let entry = entries[lease.tabID], entry.view === lease.view,
           entry.geminiPostBlockObservation?.lease === lease { entry.geminiPostBlockObservation = nil }
        lease.ended = true
    }

    /// Separate from the unchanged checkpoint generation/URL receipt. This
    /// closes only the originally leased, still-private physical view.
    func disposeGeminiPostBlockDiagnosticView(_ lease: GeminiPostBlockNativeLease) -> Bool {
        guard isGeminiPostBlockNativeLeaseCurrent(lease) else { return false }
        closeTab(lease.tabID)
        return lease.exactViewClosed && entries[lease.tabID] == nil
    }

    private func emitGeminiPostBlockNativeEvent(_ entry: Entry, _ event: GeminiPostBlockNativeEvent) {
        guard entries[entry.tab.id] === entry, let observation = entry.geminiPostBlockObservation,
              isGeminiPostBlockNativeLeaseCurrent(observation.lease) else { return }
        observation.callback(event)
    }

    #if DEBUG
    func emitGeminiPostBlockNativeEventForTesting(tabID: UUID, view: WKWebView, event: GeminiPostBlockNativeEvent) {
        guard let entry = entries[tabID], entry.view === view else { return }
        emitGeminiPostBlockNativeEvent(entry, event)
    }
    #endif

    struct ModelNavigationDiagnostic: Equatable {
        let viewLoading: Bool
        let tabLoading: Bool
        let navigationPending: Bool
        let generationCommitted: Bool
        let generationFinished: Bool
        let navigationError: Bool
        let geminiDocumentCommitObserved: Bool
        let serverRedirectObservedInCurrentNavigation: Bool

        var settled: Bool {
            generationCommitted && generationFinished && !viewLoading && !tabLoading
                && !navigationPending && !navigationError
        }

        var logDescription: String {
            "known=true viewLoading=\(viewLoading) tabLoading=\(tabLoading) navigationPending=\(navigationPending) generationCommitted=\(generationCommitted) generationFinished=\(generationFinished) navigationError=\(navigationError) settled=\(settled) geminiDocumentCommitObserved=\(geminiDocumentCommitObserved) serverRedirectObservedInCurrentNavigation=\(serverRedirectObservedInCurrentNavigation)"
        }

        static let unknownLogDescription = "known=false viewLoading=unknown tabLoading=unknown navigationPending=unknown generationCommitted=unknown generationFinished=unknown navigationError=unknown settled=unknown geminiDocumentCommitObserved=unknown serverRedirectObservedInCurrentNavigation=unknown"
    }

    /// Native-only observation of the exact private view. Neither a URL nor a
    /// document body is captured, and unknown ownership never becomes false facts.
    func modelNavigationDiagnostic(tabID: UUID, view: WKWebView) -> ModelNavigationDiagnostic? {
        guard !isShutdown, let entry = entries[tabID], entry.isModelOwned, entry.view === view else { return nil }
        let generation = entry.tab.documentGeneration
        return .init(viewLoading: view.isLoading, tabLoading: entry.tab.isLoading,
                     navigationPending: entry.navigation != nil,
                     generationCommitted: entry.modelCommittedGeneration == generation,
                     generationFinished: entry.modelFinishedGeneration == generation,
                     navigationError: entry.modelFailedGeneration == generation,
                     geminiDocumentCommitObserved: entry.geminiDocumentCommitObserved,
                     serverRedirectObservedInCurrentNavigation: entry.serverRedirectObservedInCurrentNavigation)
    }

    /// Waiting is allowed only for a current native provisional navigation on
    /// the exact private view. A committed, failed, idle, or unknown document
    /// must take the normal blocker/readiness path instead.
    func hasUncommittedModelNavigation(tabID: UUID, view: WKWebView) -> Bool {
        guard let facts = modelNavigationDiagnostic(tabID: tabID, view: view) else { return false }
        return facts.viewLoading && facts.tabLoading && facts.navigationPending
            && !facts.generationCommitted && !facts.generationFinished && !facts.navigationError
    }

    fileprivate func invalidateChatRootRequest(_ view: WKWebView, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view, entry.usesIsolatedChatGPTProfile else { return }
        entry.authorizedChatRootRequest = nil
        entry.initialChatRootTransition = nil
    }

    fileprivate func noteAllowedChatRootRequest(_ action: WKNavigationAction, view: WKWebView, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view, entry.usesIsolatedChatGPTProfile, entry.isModelOwned,
              action.targetFrame?.isMainFrame == true else { return }
        entry.authorizedChatRootRequest = nil
        entry.initialChatRootTransition = nil
        if action.sourceFrame.isMainFrame, action.request.httpMethod == "GET",
           action.navigationType == .other || action.navigationType == .reload,
           action.request.url?.absoluteString == "https://chatgpt.com/", view.url?.absoluteString == "https://chatgpt.com/" {
            entry.authorizedChatRootRequest = entry.tab.documentGeneration
        }
    }

    enum InitialChatRootTransition { case provisional, settled }

    func initialChatRootTransition(tabID: UUID, view: WKWebView, owner: String,
                                   from: UUID, to: UUID) -> InitialChatRootTransition? {
        guard !isShutdown, let entry = entries[tabID], entry.isModelOwned, !entry.isToolOwned,
              entry.usesIsolatedChatGPTProfile, !entry.hadChatRootDiagnostic, !entry.view.isInspectable, entry.view === view, entry.modelChanges?.ownerToken == owner,
              entry.modelSignalOriginHost == "chatgpt.com", entry.tab.documentGeneration == to, from != to,
              let edge = entry.initialChatRootTransition, edge.from == from, edge.to == to,
              let facts = modelNavigationDiagnostic(tabID: tabID, view: view), !facts.navigationError,
              !facts.serverRedirectObservedInCurrentNavigation else { return nil }
        if facts.settled {
            return view.url?.absoluteString == "https://chatgpt.com/" ? .settled : nil
        }
        guard entry.pendingConversationURL?.absoluteString == "https://chatgpt.com/", facts.navigationPending else { return nil }
        return .provisional
    }

    static let modelSignalName = "computaChatGPTSignal"
    static let modelDiagnosticName = "computaModelDiagnostic"
    static let modelClockName = "computaModelClock"

    private struct ModelClockWait {
        let task: Task<Void, Never>
        let reply: @MainActor @Sendable (Any?, String?) -> Void
    }

    /// Fixed categories only. Diagnostics never change revisions or grant page authority.
    enum ModelAdapterPhase: String, CaseIterable {
        case adapterEntry = "adapter_entry"
        case modelProof = "model_proof"
        case modelWait = "model_wait"
        case modelWaitInitialDisabled = "model_wait_initial_disabled"
        case modelWaitDone = "model_wait_done"
        case firstUserHash = "first_user_hash"
        case firstUserExpand = "first_user_expand"
        case firstUserExpandWait = "first_user_expand_wait"
        case firstUserExposureWait = "first_user_exposure_wait"
        case firstUserExposureDone = "first_user_exposure_done"
        case pageAction = "page_action"
        case finalModelGuard = "final_model_guard"
    }

    private enum ModelDiagnosticRejection: String {
        case frame, generation, payload, origin
    }

    /// Install private-world notifications, diagnostics and bounded deadline
    /// replies for one inference-owned view.
    func installModelChangeSignal(tabID: UUID, ownerToken: String, world: WKContentWorld,
                                  originHost: String = "chatgpt.com") throws {
        let entry = try entry(tabID)
        guard UUID(uuidString: ownerToken) != nil, entry.modelChanges == nil,
              ["chatgpt.com", "claude.ai", "gemini.google.com", "chat.groq.com", "grok.com", "www.kimi.ai", "chat.qwen.ai", "chat.deepseek.com"].contains(originHost) else { throw Failure.tabClosed }
        entry.modelChanges = EmbeddedModelChangeChannel(ownerToken: ownerToken)
        entry.modelSignalWorld = world
        entry.modelSignalOriginHost = originHost
        entry.view.configuration.userContentController.add(EmbeddedModelSignalHandler(session: self, tabID: tabID),
                                                           contentWorld: world, name: Self.modelSignalName)
        entry.view.configuration.userContentController.add(EmbeddedModelDiagnosticHandler(session: self, tabID: tabID),
                                                           contentWorld: world, name: Self.modelDiagnosticName)
        entry.view.configuration.userContentController.addScriptMessageHandler(EmbeddedModelClockHandler(session: self, tabID: tabID),
                                                                                contentWorld: world, name: Self.modelClockName)
    }

    func beginModelDiagnostic(tabID: UUID, ownerToken: String, operationID: UUID) throws {
        let entry = try entry(tabID)
        guard entry.modelChanges?.ownerToken == ownerToken else { throw Failure.tabClosed }
        // Scope diagnostics and native clocks to one operation. A newer
        // operation expires older waits without supplying positive proof.
        cancelModelClocks(entry)
        entry.modelDiagnosticOperation = operationID
        entry.modelDiagnosticGeneration = entry.tab.documentGeneration
        entry.modelDiagnosticStarted = .now
        entry.modelDiagnosticPhaseStarted = nil
        entry.modelDiagnosticPhases.removeAll(keepingCapacity: true)
        entry.modelDiagnosticReceived = 0
        entry.modelDiagnosticAccepted = 0
        entry.modelDiagnosticLastRejection = nil
        entry.modelDOMReceivedAtOperationStart = entry.modelDOMSignalsReceived
    }

    func endModelDiagnostic(tabID: UUID, operationID: UUID) {
        guard let entry = entries[tabID], entry.modelDiagnosticOperation == operationID else { return }
        entry.modelDiagnosticOperation = nil
        entry.modelDiagnosticGeneration = nil
        cancelModelClocks(entry)
    }

    /// A synchronous native snapshot remains available when JavaScript is stalled.
    /// Values are bounded geometry, booleans, counters and enum names, never page data.
    func modelDiagnosticSnapshot(tabID: UUID, operationID: UUID? = nil) -> String {
        guard let entry = entries[tabID] else { return "state=closed" }
        if let operationID, entry.modelDiagnosticOperation != operationID { return "state=superseded" }
        func dimension(_ value: CGFloat) -> Int { value.isFinite ? Int(max(0, min(16_384, value.rounded()))) : 0 }
        func milliseconds(since instant: ContinuousClock.Instant?) -> Int {
            guard let instant else { return 0 }
            let parts = (ContinuousClock.now - instant).components
            return Int(max(0, min(45_000, Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)))
        }
        let view = entry.view, window = view.window
        let phases = entry.modelDiagnosticPhases.map(\.rawValue).joined(separator: ",")
        let url = view.url
        let originCurrent = url?.scheme == "https" && url?.host == entry.modelSignalOriginHost
            && (url?.port == nil || url?.port == 443)
        return "phases=\(phases.isEmpty ? "not_started" : phases) active=\(entry.modelDiagnosticOperation != nil)"
            + " operationAgeMs=\(milliseconds(since: entry.modelDiagnosticStarted)) phaseAgeMs=\(milliseconds(since: entry.modelDiagnosticPhaseStarted)) clocksPending=\(entry.modelClockWaits.count)"
            + " generationCurrent=\(entry.modelDiagnosticGeneration == entry.tab.documentGeneration) originCurrent=\(originCurrent)"
            + " diagnosticsReceived=\(entry.modelDiagnosticReceived) diagnosticsAccepted=\(entry.modelDiagnosticAccepted) diagnosticRejected=\(entry.modelDiagnosticLastRejection?.rawValue ?? "none")"
            + " domDuringOperation=\(max(0, Int(entry.modelDOMSignalsReceived) - Int(entry.modelDOMReceivedAtOperationStart)))"
            + " domReceived=\(entry.modelDOMSignalsReceived) domAccepted=\(entry.modelDOMSignalsAccepted) revision=\((try? entry.modelChanges?.currentRevision()) ?? 0)"
            + " attached=\(view.superview != nil) hidden=\(view.isHiddenOrHasHiddenAncestor) window=\(window != nil)"
            + " visible=\(window?.isVisible == true) occluded=\(window != nil && window?.occlusionState.contains(.visible) != true)"
            + " width=\(dimension(view.bounds.width)) height=\(dimension(view.bounds.height))"
            + " visibleWidth=\(dimension(view.visibleRect.width)) visibleHeight=\(dimension(view.visibleRect.height))"
            + " hostWidth=\(dimension(view.superview?.bounds.width ?? 0)) hostHeight=\(dimension(view.superview?.bounds.height ?? 0))"
    }

    fileprivate func receivedModelDiagnostic(_ message: WKScriptMessage, tabID: UUID) {
        guard let entry = entries[tabID] else { return }
        entry.modelDiagnosticReceived = entry.modelDiagnosticReceived == .max ? .max : entry.modelDiagnosticReceived + 1
        guard message.webView === entry.view, message.frameInfo.isMainFrame else {
            entry.modelDiagnosticLastRejection = .frame; return
        }
        guard entry.modelDiagnosticGeneration == entry.tab.documentGeneration else {
            entry.modelDiagnosticLastRejection = .generation; return
        }
        guard let operation = entry.modelDiagnosticOperation,
              let body = message.body as? [String: String], Set(body.keys) == ["ownerToken", "operationID", "phase"],
              body["ownerToken"] == entry.modelChanges?.ownerToken,
              body["operationID"].flatMap(UUID.init(uuidString:)) == operation,
              let rawPhase = body["phase"], let phase = ModelAdapterPhase(rawValue: rawPhase) else {
            entry.modelDiagnosticLastRejection = .payload; return
        }
        let origin = message.frameInfo.securityOrigin
        guard origin.`protocol` == "https", origin.host == entry.modelSignalOriginHost,
              origin.port == 0 || origin.port == 443 else { entry.modelDiagnosticLastRejection = .origin; return }
        entry.modelDiagnosticAccepted = entry.modelDiagnosticAccepted == .max ? .max : entry.modelDiagnosticAccepted + 1
        entry.modelDiagnosticPhaseStarted = .now
        if entry.modelDiagnosticPhases.last != phase {
            entry.modelDiagnosticPhases.append(phase)
            if entry.modelDiagnosticPhases.count > 8 { entry.modelDiagnosticPhases.removeFirst() }
        }
    }

    /// A bounded one-shot deadline, independent of website timers. Its reply can
    /// only expire a JavaScript wait; it cannot supply model or ownership proof.
    fileprivate func receivedModelClock(_ message: WKScriptMessage, tabID: UUID,
                                       reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let entry = entries[tabID], message.webView === entry.view, message.frameInfo.isMainFrame,
              entry.modelDiagnosticGeneration == entry.tab.documentGeneration,
              let operation = entry.modelDiagnosticOperation,
              let body = message.body as? [String: Any], Set(body.keys) == ["ownerToken", "operationID", "milliseconds"],
              body["ownerToken"] as? String == entry.modelChanges?.ownerToken,
              (body["operationID"] as? String).flatMap(UUID.init(uuidString:)) == operation,
              let number = body["milliseconds"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, (1...10_000).contains(number.doubleValue),
              number.doubleValue.rounded(.towardZero) == number.doubleValue, entry.modelClockWaits.count < 32 else {
            reply(nil, "model_clock_rejected"); return
        }
        let origin = message.frameInfo.securityOrigin
        guard origin.`protocol` == "https", origin.host == entry.modelSignalOriginHost,
              origin.port == 0 || origin.port == 443 else { reply(nil, "model_clock_rejected"); return }
        let id = UUID()
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(number.intValue))
                self?.finishModelClock(tabID: tabID, operationID: operation, id: id)
            } catch { }
        }
        entry.modelClockWaits[id] = ModelClockWait(task: task, reply: reply)
    }

    private func finishModelClock(tabID: UUID, operationID: UUID, id: UUID) {
        guard let entry = entries[tabID], let wait = entry.modelClockWaits.removeValue(forKey: id) else { return }
        guard entry.modelDiagnosticOperation == operationID, entry.modelDiagnosticGeneration == entry.tab.documentGeneration else {
            wait.reply(nil, "model_clock_cancelled"); return
        }
        wait.reply(true, nil)
    }

    private func cancelModelClocks(_ entry: Entry) {
        let waits = Array(entry.modelClockWaits.values)
        entry.modelClockWaits.removeAll(keepingCapacity: true)
        for wait in waits { wait.task.cancel(); wait.reply(nil, "model_clock_cancelled") }
    }

    /// A native-memory observation only. This does not inspect the provider,
    /// signal/rearm its observer, advance a revision, or grant page authority.
    struct ModelSignalProgress: Sendable {
        let received: Int
        let accepted: Int
        let revision: Int
        let saturated: Bool
        let attached: Bool
        let hidden: Bool
        let windowPresent: Bool
        let visible: Bool
        let occluded: Bool
    }

    func modelSignalProgress(tabID: UUID, view: WKWebView, ownerToken: String,
                             generation: UUID) -> ModelSignalProgress? {
        guard let entry = entries[tabID], entry.isModelOwned, !entry.isToolOwned,
              entry.view === view, let channel = entry.modelChanges,
              channel.ownerToken == ownerToken, entry.tab.documentGeneration == generation,
              let revision = try? channel.currentRevision() else { return nil }
        let cap = UInt64(UInt16.max)
        let received = Int(entry.modelDOMSignalsReceived)
        let accepted = Int(entry.modelDOMSignalsAccepted)
        let window = view.window
        return ModelSignalProgress(received: received, accepted: accepted,
            revision: Int(min(revision, cap)),
            saturated: UInt64(received) >= cap || UInt64(accepted) >= cap || revision >= cap,
            attached: view.superview != nil, hidden: view.isHiddenOrHasHiddenAncestor,
            windowPresent: window != nil, visible: window?.isVisible == true,
            occluded: window != nil && window?.occlusionState.contains(.visible) != true)
    }

    func modelChangeRevision(for id: UUID) throws -> UInt64 {
        guard let channel = try entry(id).modelChanges else { throw Failure.tabClosed }
        return try channel.currentRevision()
    }

    /// Native profile state can invalidate an inference without a DOM change.
    /// This only wakes its existing notification channel; it grants no page authority.
    func notifyModelSessionChange(tabID: UUID) {
        entries[tabID]?.modelChanges?.signal()
    }

    func waitForModelChange(tabID: UUID, after revision: UInt64,
                            until deadline: ContinuousClock.Instant) async throws -> UInt64 {
        guard let channel = try entry(tabID).modelChanges else { throw Failure.tabClosed }
        return try await channel.wait(after: revision, until: deadline)
    }

    fileprivate func receivedModelSignal(_ message: WKScriptMessage, tabID: UUID) {
        guard let entry = entries[tabID], message.webView === entry.view else { return }
        if entry.modelDOMSignalsReceived < .max { entry.modelDOMSignalsReceived += 1 }
        guard message.frameInfo.isMainFrame, let channel = entry.modelChanges,
              let body = message.body as? [String: String], body.count == 2, Set(body.keys) == ["ownerToken", "kind"],
              body["ownerToken"] == channel.ownerToken, body["kind"] == "dom_changed" else { return }
        let origin = message.frameInfo.securityOrigin
        guard origin.`protocol` == "https", origin.host == entry.modelSignalOriginHost,
              origin.port == 0 || origin.port == 443 else { return }
        if entry.modelDOMSignalsAccepted < .max { entry.modelDOMSignalsAccepted += 1 }
        channel.signalDOMChange()
    }

    private func signalModelChange(_ entry: Entry) {
        entry.modelChanges?.signal()
        entry.navigationChanges.signal()
    }

    /// Tool tabs share the human profile and can be inspected by the user, but
    /// keep a render surface and never select or acquire native keyboard focus.
    func createToolTab(url: URL) throws -> UUID {
        try createTab(url: url, select: false, modelOwned: false, toolOwned: true)
    }

    func humanTab(id: UUID) -> EmbeddedBrowserTab? {
        if entries[id] == nil { return tabs.first { $0.id == id && ($0.isDormant || $0.isChatGPTWorkspace) } }
        guard let entry = entries[id], !entry.isModelOwned else { return nil }
        return entry.tab
    }

    /// Dedicated sign-in and OAuth pages remain visible to the person only.
    func browserToolTab(id: UUID) -> EmbeddedBrowserTab? {
        if entries[id] == nil {
            return tabs.first {
                $0.id == id && !$0.isChatGPTWorkspace && $0.isDormant && $0.setupProvider == nil
                    && $0.cliSignInRoute == nil && $0.kimiProfileID == nil
            }
        }
        guard let entry = entries[id], entry.isAvailableToBrowserTools else { return nil }
        return entry.tab
    }

    func waitForHumanTabReady(id: UUID, until deadline: ContinuousClock.Instant) async throws {
        while true {
            try Task.checkCancellation()
            let entry = try entry(id)
            guard entry.isAvailableToBrowserTools else { throw Failure.modelTabPrivate }
            let revision = try entry.navigationChanges.currentRevision()
            if let error = entry.tab.error { throw BrowserTabBrokerError.browserUnavailable(error) }
            if !entry.tab.isLoading, !entry.view.isLoading, entry.view.url != nil { return }
            guard ContinuousClock.now < deadline else {
                throw BrowserTabBrokerError.browserUnavailable("The built-in tab did not finish navigation before its deadline; no action was replayed.")
            }
            _ = try await entry.navigationChanges.wait(after: revision, until: deadline)
        }
    }

    #if DEBUG
    var documentChangeWaitRegisteredForTesting: (() -> Void)?
    #endif

    /// Metadata-only future-change predicate. One absolute deadline covers
    /// both waiting for a change and any navigation that follows it.
    func waitForHumanTabDocumentChange(id: UUID, loaderID: String, url: URL,
                                      until deadline: ContinuousClock.Instant,
                                      authorization: () throws -> Void) async throws -> BrowserDocumentChangeResult {
        let original = try entry(id)
        guard original.isAvailableToBrowserTools else { throw Failure.modelTabPrivate }
        let view = original.view
        var changed = false
        while true {
            try Task.checkCancellation()
            let current = try entry(id)
            guard current.isAvailableToBrowserTools else { throw Failure.modelTabPrivate }
            guard current.view === view else { throw BrowserTabBrokerError.targetReplaced }
            try authorization()
            // Register against the revision obtained before examining state;
            // an event between inspection and suspension cannot be missed.
            let revision = try current.navigationChanges.currentRevision()
            changed = changed || current.tab.documentGeneration.uuidString != loaderID || current.view.url != url
            if let error = current.tab.error { throw BrowserTabBrokerError.browserUnavailable(error) }
            guard ContinuousClock.now < deadline else {
                return .init(changed: changed, navigationReady: false)
            }
            if changed, !current.tab.isLoading, !current.view.isLoading, current.view.url != nil {
                return .init(changed: true, navigationReady: true)
            }
            #if DEBUG
            documentChangeWaitRegisteredForTesting?()
            #endif
            _ = try await current.navigationChanges.wait(after: revision, until: deadline)
        }
    }

    /// Model pages share the sign-in profile, but never reuse a human's tab.
    func createModelTab(url: URL) throws -> UUID {
        try createModelTab(initialURL: url)
    }

    func createKimiModelTab(url: URL, profileID: UUID) throws -> UUID {
        guard url.absoluteString == EmbeddedWebModelTransport.Provider.kimi.startURL.absoluteString else {
            throw Failure.kimiProfileUnavailable
        }
        return try createKimiModelTab(initialURL: url, profileID: profileID)
    }

    private func createKimiModelTab(initialURL: URL?, profileID: UUID) throws -> UUID {
        guard kimiModelProfileID == profileID else { throw Failure.kimiProfileUnavailable }
        let profile = try kimiProfile(id: profileID)
        let tabID = try createModelTab(initialURL: initialURL, kimiProfile: profile)
        kimiDedicatedStore = profile.store
        return tabID
    }

    private static let inferencePrewarmLog = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "EmbeddedWebModel")

    struct GeminiVerificationCookieObservation: Encodable, Equatable, Sendable {
        enum Role: String, Encodable, Equatable, Sendable { case human, model }
        enum Phase: String, Encodable, Equatable, Sendable { case requested, callback }
        enum Status: String, Encodable, Equatable, Sendable { case pending, available, unavailable }
        enum Reason: String, Encodable, Equatable, Sendable {
            case sessionClosed = "session_closed", entryChanged = "entry_changed", documentChanged = "document_changed"
            case toolUsed = "tool_used", unsettled, storeChanged = "store_changed", routeChanged = "route_changed"
        }
        let kind = "gemini_verification_cookie_observation_v1"
        let evidence = "callback_time_native_metadata_not_request_cookie_proof"
        let request: Int
        let role: Role
        let destination: GeminiVerificationCookieDiagnostic.Destination
        let sharedStore: Bool
        let phase: Phase
        let status: Status
        let reason: Reason?
        let metadata: GeminiVerificationCookieDiagnostic.Snapshot?
    }

    static let geminiCookieObservationLimit = 16
    @MainActor private final class GeminiCookieObservationTicket { var completed = false }

    private static func geminiCookieDestination(_ url: URL?) -> GeminiVerificationCookieDiagnostic.Destination? {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return nil }
        switch (url.host?.lowercased(), url.path) {
        case ("gemini.google.com", "/app"): return .geminiApp
        case ("google.com", "/sorry"): return .googleSorry
        case ("google.com", "/sorry/"): return .googleSorrySlash
        case ("google.com", "/sorry/index"): return .googleSorryIndex
        case ("www.google.com", "/sorry"): return .googleWWWSorry
        case ("www.google.com", "/sorry/"): return .googleWWWSorrySlash
        case ("www.google.com", "/sorry/index"): return .googleWWWSorryIndex
        default: return nil
        }
    }

    /// Observation only, after a successful committed navigation. Never awaits
    /// WebKit, retains cookies, clears a checkpoint, or grants model authority.
    private func observeGeminiVerificationCookies(_ entry: Entry) {
        guard !isShutdown, entries[entry.tab.id] === entry, entry.tab.kimiProfileID == nil,
              !entry.isToolOwned, !entry.recoveryToolUsed, entry.toolPopupContext == nil,
              entry.toolRenderLeases.isEmpty, entry.navigation == nil, !entry.view.isLoading, !entry.tab.isLoading,
              entry.tab.error == nil, let destination = Self.geminiCookieDestination(entry.view.url),
              entry.geminiCookieObservationGeneration != entry.tab.documentGeneration,
              geminiCookieObservationRequests < Self.geminiCookieObservationLimit else { return }
        let view = entry.view, store = view.configuration.websiteDataStore, shared = websiteDataStore
        let generation = entry.tab.documentGeneration, documentID = entry.tab.documentID
        let committedID = entry.humanCommittedDocumentID, url = view.url, tabID = entry.tab.id
        entry.geminiCookieObservationGeneration = generation
        geminiCookieObservationRequests += 1
        let ordinal = geminiCookieObservationRequests, role: GeminiVerificationCookieObservation.Role = entry.isModelOwned ? .model : .human
        let emit: @MainActor @Sendable (GeminiVerificationCookieObservation.Phase, GeminiVerificationCookieObservation.Reason?,
                                       GeminiVerificationCookieDiagnostic.Snapshot?) -> Void = { [weak self] phase, reason, metadata in
            let value = GeminiVerificationCookieObservation(request: ordinal, role: role, destination: destination,
                sharedStore: store === shared, phase: phase,
                status: phase == .requested ? .pending : metadata?.status == .available ? .available : .unavailable,
                reason: reason, metadata: metadata)
            if let data = try? JSONEncoder().encode(value), data.count <= 2_048 {
                Self.inferencePrewarmLog.notice("geminiVerificationCookieObservation \(String(decoding: data, as: UTF8.self), privacy: .public)")
            }
            #if DEBUG
            self?.geminiCookieObservationSinkForTesting?(value)
            #endif
        }
        emit(.requested, nil, nil)
        let ticket = GeminiCookieObservationTicket()
        let completion: @MainActor @Sendable ([HTTPCookie]) -> Void = { [weak self, weak entry, weak view] cookies in
            guard !ticket.completed else { return }
            ticket.completed = true
            guard let self, !self.isShutdown else { emit(.callback, .sessionClosed, nil); return }
            guard let entry, let view, self.entries[tabID] === entry, entry.view === view else {
                emit(.callback, .entryChanged, nil); return
            }
            guard entry.tab.documentGeneration == generation, entry.tab.documentID == documentID,
                  entry.humanCommittedDocumentID == committedID else { emit(.callback, .documentChanged, nil); return }
            guard !entry.recoveryToolUsed, entry.toolPopupContext == nil, entry.toolRenderLeases.isEmpty else {
                emit(.callback, .toolUsed, nil); return
            }
            guard entry.navigation == nil, !view.isLoading, !entry.tab.isLoading, entry.tab.error == nil else {
                emit(.callback, .unsettled, nil); return
            }
            guard view.configuration.websiteDataStore === store, self.websiteDataStore === shared else {
                emit(.callback, .storeChanged, nil); return
            }
            guard view.url == url, Self.geminiCookieDestination(view.url) == destination else {
                emit(.callback, .routeChanged, nil); return
            }
            emit(.callback, nil, GeminiVerificationCookieDiagnostic.project(cookies, destination: destination, now: Date()))
        }
        #if DEBUG
        if let reader = geminiCookieObservationReaderForTesting { reader(store.httpCookieStore, completion); return }
        #endif
        store.httpCookieStore.getAllCookies(completion)
    }

    /// Store-level diagnostics survive model-view closure. They never authorize
    /// navigation, recovery, model selection, or publication of a response.
    private func observeGeminiCookieTimelineAfterNavigation(_ entry: Entry) {
        guard !isShutdown, entries[entry.tab.id] === entry, !entry.isToolOwned, !entry.recoveryToolUsed,
              entry.toolPopupContext == nil, entry.toolRenderLeases.isEmpty, entry.navigation == nil,
              !entry.view.isLoading, !entry.tab.isLoading, entry.tab.error == nil,
              entry.view.configuration.websiteDataStore === websiteDataStore,
              let destination = Self.geminiCookieDestination(entry.view.url) else { return }
        geminiCookieTimeline?.observe(destination == .geminiApp ? .navigationSettled : .challengeSettled)
    }

    /// Called before runtime teardown, without waiting for a diagnostic read.
    /// A missing callback is unknown; this is not a disk-flush acknowledgement.
    func observeGeminiCookieShutdownRequested() {
        guard !isShutdown else { return }
        geminiCookieTimeline?.observe(.shutdownRequested)
    }
    // Keep one prompt-free root through normal pauses between tasks. Expiring
    // it sooner repeatedly discards a hydrated page just before the next Send.
    // Adoption still validates current cookies, view, generation and route;
    // the transport establishes fresh product/model/readiness proofs afterward.
    private static let inferencePrewarmLifetime: Duration = .seconds(600)

    func setChatGPTInferencePrewarmingEnabled(_ enabled: Bool, preserveUnusedRoot: Bool = false,
                                            admit: @escaping @MainActor () throws -> Void) {
        let wasEnabled = chatGPTInferencePrewarmingEnabled
        // Only a published, unclaimed pristine root may survive a draft pause.
        // Pausing grants no creation/adoption permission and renews no deadline.
        let retained = !enabled && preserveUnusedRoot && chatGPTInferencePrewarm.map {
            !$0.claimed && inferencePrewarmIdentityIsCurrent($0)
        } == true
        chatGPTInferencePrewarmingEnabled = enabled && !isShutdown
        chatGPTInferencePrewarmAdmission = chatGPTInferencePrewarmingEnabled ? admit : nil
        if chatGPTInferencePrewarmingEnabled {
            if !wasEnabled { validateResumedInferencePrewarmIfNeeded() }
            prepareChatGPTInferencePrewarmIfNeeded()
        } else if let warm = chatGPTInferencePrewarm {
            warm.resumeTask?.cancel(); warm.resumeValidation?.cancel()
            if !retained { discardInferencePrewarm(warm) }
        }
    }

    private static func recordInferenceCookieValidation(_ phase: InferenceCookieValidationPhase,
                                                       _ outcome: InferenceCookieValidationOutcome) {
        inferencePrewarmLog.notice("inferencePrewarm validationPhase=\(phase.rawValue, privacy: .public) validationOutcome=\(outcome.rawValue, privacy: .public)")
    }

    /// An explicit resume may replace a stale, still-unclaimed standby before
    /// Start. This read never grants adoption: every claim reads again below.
    private func validateResumedInferencePrewarmIfNeeded() {
        guard let warm = chatGPTInferencePrewarm, !warm.claimed, inferencePrewarmIsCurrent(warm),
              warm.resumeValidation == nil, inferenceCookieValidations.isEmpty,
              let source = warm.source, let cookies = warm.sourceCookies,
              let admit = chatGPTInferencePrewarmAdmission else { return }
        do { try admit() } catch { return }
        let reservation = UUID()
        let reader: any ChatGPTInferenceCookieSource
        #if DEBUG
        reader = cookieValidationSourceForTesting?(source) ?? ChatGPTWKInferenceCookieStore(source)
        #else
        reader = ChatGPTWKInferenceCookieStore(source)
        #endif
        let validation = ChatGPTInferenceCookieValidation(source: reader)
        warm.resumeValidation = validation
        inferenceCookieValidations[reservation] = validation
        warm.resumeTask = Task { @MainActor [weak self, weak warm, validation] in
            guard let self, let warm else { validation.cancel(); return }
            defer {
                if warm.resumeValidation === validation {
                    warm.resumeTask = nil
                    // Cancellation may finish the waiter before the native
                    // callback drains. Do not allow another resume read yet.
                    if self.inferenceCookieValidations[reservation] !== validation { warm.resumeValidation = nil }
                }
            }
            let isCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak warm, weak validation = validation] in
                guard let self, let warm, let validation else { return false }
                return !warm.claimed && warm.resumeValidation === validation && self.inferencePrewarmIsCurrent(warm)
            }
            let matches: Bool
            do {
                matches = try await validation.run(expected: cookies, until: min(warm.deadline, .now + .seconds(2)),
                    isCurrent: isCurrent, onDrained: { [weak self, weak warm, weak validation = validation] in
                        guard let self, let validation, self.inferenceCookieValidations[reservation] === validation else { return }
                        self.inferenceCookieValidations.removeValue(forKey: reservation)
                        if let warm, warm.resumeValidation === validation, warm.resumeTask == nil { warm.resumeValidation = nil }
                    })
            } catch {
                Self.recordInferenceCookieValidation(.resume, error is CancellationError ? .cancelled : .unavailable)
                guard !(error is CancellationError), !Task.isCancelled, isCurrent() else { return }
                warm.resumeTask = nil; warm.resumeValidation = nil
                self.discardInferencePrewarm(warm)
                return
            }
            Self.recordInferenceCookieValidation(.resume, matches ? .match : .mismatch)
            guard !Task.isCancelled, isCurrent() else { return }
            do { try admit() } catch {
                if isCurrent() {
                    warm.resumeTask = nil; warm.resumeValidation = nil
                    self.discardInferencePrewarm(warm)
                }
                return
            }
            guard !Task.isCancelled, isCurrent(), !matches else { return }
            // Detach this completed check before disposing its old slot. The
            // replacement still passes normal admission, seeding and capacity.
            warm.resumeTask = nil; warm.resumeValidation = nil
            self.discardInferencePrewarm(warm)
            self.prepareChatGPTInferencePrewarmIfNeeded()
        }
    }

    /// An explicit demand trigger, never a timer-based refresh or retry loop.
    func prepareChatGPTInferencePrewarmIfNeeded() {
        guard chatGPTInferencePrewarmingEnabled, !isShutdown, chatGPTInferencePrewarm == nil,
              inferenceCookieValidations.isEmpty, exclusiveCookieMaintenance == nil,
              let admit = chatGPTInferencePrewarmAdmission,
              occupiedAgentSlots < maximumAgentTabs else { return }
        do { try admit() } catch { return }
        let warm: InferencePrewarm
        #if DEBUG
        warm = InferencePrewarm(lifetime: prewarmLifetimeForTesting ?? Self.inferencePrewarmLifetime)
        #else
        warm = InferencePrewarm(lifetime: Self.inferencePrewarmLifetime)
        #endif
        chatGPTInferencePrewarm = warm
        warm.expiry = Task { @MainActor [weak self, weak warm] in
            guard let warm else { return }
            do { try await Task.sleep(until: warm.deadline) } catch { return }
            self?.discardInferencePrewarm(warm)
        }
        warm.task = Task { @MainActor [weak self, weak warm] in
            guard let self, let warm else { return nil }
            do {
                let id = try await self.createChatGPTInferenceTab(until: min(warm.deadline, .now + .seconds(10)),
                    admit: {
                        guard self.chatGPTInferencePrewarm === warm, self.chatGPTInferencePrewarmingEnabled else {
                            throw ChatGPTInferenceCookieSeed.Failure.unavailable
                        }
                        try admit()
                    }, sourceSelection: { source, cookies in warm.source = source; warm.sourceCookies = cookies })
                warm.tabID = id
                warm.view = self.entries[id]?.view
                warm.generation = self.entries[id]?.tab.documentGeneration
                guard !Task.isCancelled, self.chatGPTInferencePrewarm === warm,
                      self.chatGPTInferencePrewarmingEnabled, self.inferencePrewarmIsCurrent(warm) else {
                    self.rejectInferencePrewarm(warm, reason: self.inferencePrewarmClaimFailure(warm) ?? .identity)
                    // Disable/cancellation may already have removed the slot
                    // before this newly published exact page was recorded.
                    if self.entries[id]?.view === warm.view { self.closeTab(id) }
                    return nil
                }
                let elapsed = (ContinuousClock.now - warm.created).components
                let milliseconds = max(0, min(120_000, elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
                Self.inferencePrewarmLog.notice("inferencePrewarm created=true creationMs=\(milliseconds)")
                return id
            } catch { self.discardInferencePrewarm(warm); return nil }
        }
    }

    /// Claim before awaiting an in-flight seed. No second Start or refill may
    /// adopt that slot; all adapter/product/model proofs are established later.
    func takePrewarmedChatGPTInferenceTab(until deadline: ContinuousClock.Instant,
                                        discardIfUnmarked: @MainActor (WKWebView, ContinuousClock.Instant) async -> Bool = { _, _ in false },
                                        admit: @MainActor () throws -> Void) async throws -> UUID? {
        try Task.checkCancellation()
        var hit = false
        let age = chatGPTInferencePrewarm.map { warm -> Int64 in
            let duration = (ContinuousClock.now - warm.created).components
            return min(600_000, max(0, min(600, max(0, duration.seconds)) * 1_000 + duration.attoseconds / 1_000_000_000_000_000))
        } ?? 0
        defer { Self.inferencePrewarmLog.notice("inferencePrewarm hit=\(hit) ageMs=\(age)") }
        guard chatGPTInferencePrewarmingEnabled, let warm = chatGPTInferencePrewarm, !warm.claimed else {
            return nil
        }
        warm.claimed = true
        // Start supersedes an optional preflight, but never reuses its result.
        // Its outstanding callback remains capacity-accounted until drained.
        warm.resumeTask?.cancel(); warm.resumeValidation?.cancel()
        let waitDeadline = min(deadline, warm.deadline)
        let timeout = Task { @MainActor [weak self, weak warm] in
            do { try await Task.sleep(until: waitDeadline) } catch { return }
            guard let self, let warm else { return }
            self.discardInferencePrewarm(warm)
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            do {
                guard ContinuousClock.now < min(deadline, warm.deadline), let task = warm.task,
                      let id = await task.value else { discardInferencePrewarm(warm); return nil }
                try Task.checkCancellation()
                try admit()
                guard ContinuousClock.now < min(deadline, warm.deadline) else {
                    discardInferencePrewarm(warm); return nil
                }
                if let failure = inferencePrewarmClaimFailure(warm) { rejectInferencePrewarm(warm, reason: failure); return nil }
                // Inspect only an unused root, before the final cookie check. A
                // rejected slot falls through to the sole cold Start, never a Send retry.
                if let view = warm.view, view.url == URL(string: "https://chatgpt.com/") {
                    let discard = await discardIfUnmarked(view, waitDeadline)
                    try Task.checkCancellation()
                    guard ContinuousClock.now < waitDeadline, inferencePrewarmIsCurrent(warm) else {
                        discardInferencePrewarm(warm); return nil
                    }
                    if discard { rejectInferencePrewarm(warm, reason: .unmarkedComposer); return nil }
                }
                guard let source = warm.source, let cookies = warm.sourceCookies else {
                    rejectInferencePrewarm(warm, reason: .identity); return nil
                }
                let reservation = UUID()
                let reader: any ChatGPTInferenceCookieSource
                #if DEBUG
                reader = cookieValidationSourceForTesting?(source) ?? ChatGPTWKInferenceCookieStore(source)
                #else
                reader = ChatGPTWKInferenceCookieStore(source)
                #endif
                let validation = ChatGPTInferenceCookieValidation(source: reader)
                warm.validation = validation
                inferenceCookieValidations[reservation] = validation
                let matches: Bool
                do {
                    matches = try await validation.run(expected: cookies, until: min(deadline, warm.deadline),
                        isCurrent: { [weak self, weak warm] in
                            guard let self, let warm else { return false }
                            return self.inferencePrewarmIsCurrent(warm)
                        }, onDrained: { [weak self, weak validation] in
                            guard let self, let validation, self.inferenceCookieValidations[reservation] === validation else { return }
                            self.inferenceCookieValidations.removeValue(forKey: reservation)
                        })
                } catch {
                    Self.recordInferenceCookieValidation(.claim, error is CancellationError ? .cancelled : .unavailable)
                    throw error
                }
                Self.recordInferenceCookieValidation(.claim, matches ? .match : .mismatch)
                try Task.checkCancellation()
                try admit()
                guard ContinuousClock.now < min(deadline, warm.deadline), matches else {
                    discardInferencePrewarm(warm); return nil
                }
                if let failure = inferencePrewarmClaimFailure(warm) { rejectInferencePrewarm(warm, reason: failure); return nil }
                chatGPTInferencePrewarm = nil
                warm.expiry?.cancel(); warm.expiry = nil
                warm.sourceCookies = nil
                hit = true
                return id
            } catch {
                let internallyDisposed = chatGPTInferencePrewarm !== warm
                if !internallyDisposed, let failure = inferencePrewarmClaimFailure(warm) { rejectInferencePrewarm(warm, reason: failure) }
                else { discardInferencePrewarm(warm) }
                if Task.isCancelled { throw CancellationError() }
                if error is CancellationError, internallyDisposed { return nil }
                if error is ChatGPTInferenceCookieSeed.Failure { return nil }
                throw error
            }
        } onCancel: {
            Task { @MainActor [weak self, weak warm] in
                guard let self, let warm else { return }
                self.discardInferencePrewarm(warm)
            }
        }
    }

    private func inferencePrewarmIsCurrent(_ warm: InferencePrewarm) -> Bool {
        chatGPTInferencePrewarmingEnabled && inferencePrewarmIdentityIsCurrent(warm)
    }

    // A plain root may inherit the Work composer without exposing a mode switch.
    // Ask the site to open Chat in the private view. This fixed link contains
    // no prompt and confers no product, model or temporary-session proof.
    static let chatGPTInferenceEntryURL = URL(string: "https://chatgpt.com/?model=auto&disable_auto_send=1")!

    /// Retention alone may use this identity check while adoption is paused.
    /// Every actual claim still requires inferencePrewarmIsCurrent above.
    private func inferencePrewarmIdentityIsCurrent(_ warm: InferencePrewarm) -> Bool {
        guard !isShutdown, chatGPTInferencePrewarm === warm,
              exclusiveCookieMaintenance == nil, ContinuousClock.now < warm.deadline,
              let source = warm.source, websiteDataStore === source, let id = warm.tabID,
              let view = warm.view, let entry = entries[id], entry.view === view,
              entry.isModelOwned, !entry.isToolOwned, entry.usesIsolatedChatGPTProfile,
              !view.configuration.websiteDataStore.isPersistent, view.configuration.websiteDataStore !== source,
              entry.tab.documentGeneration == warm.generation, entry.modelChanges == nil,
              entry.requestMetadataDiagnostic == nil, entry.inspectorDiagnostic == nil, entry.tab.error == nil,
              entry.ownedTemporaryChatGPTRoutes.isEmpty, entry.modelFailedGeneration != entry.tab.documentGeneration else { return false }
        let root = URL(string: "https://chatgpt.com/")!
        return view.url == root || view.url == Self.chatGPTInferenceEntryURL
            || view.url == nil && entry.pendingConversationURL == Self.chatGPTInferenceEntryURL
    }

    /// An issued load request is not readiness. Only the real root or an
    /// actually loading native navigation may leave the optional standby slot.
    /// Actual Start still establishes all document/product/model proofs.
    private func inferencePrewarmClaimFailure(_ warm: InferencePrewarm) -> InferencePrewarmUnavailable? {
        guard let id = warm.tabID, let view = warm.view, let entry = entries[id], entry.view === view else { return .identity }
        if entry.tab.error != nil || entry.modelFailedGeneration == entry.tab.documentGeneration { return .navigationError }
        guard inferencePrewarmIsCurrent(warm) else { return .identity }
        let root = URL(string: "https://chatgpt.com/")!
        if view.url == root { return nil }
        if view.url == nil, entry.pendingConversationURL == Self.chatGPTInferenceEntryURL,
           entry.navigation != nil, view.isLoading { return nil }
        return view.url == nil ? .blankIdle : .unexpectedRoute
    }

    private func rejectInferencePrewarm(_ warm: InferencePrewarm, reason: InferencePrewarmUnavailable) {
        let entry = warm.tabID.flatMap { entries[$0] }
        let exact = entry?.view === warm.view && entry != nil
        let urlPresent = exact && warm.view?.url != nil
        let loading = exact && warm.view?.isLoading == true
        let navigationPending = exact && entry?.navigation != nil
        let tabError = exact && entry?.tab.error != nil
        let failedGeneration = exact && entry?.modelFailedGeneration == entry?.tab.documentGeneration
        let generationCurrent = exact && entry?.tab.documentGeneration == warm.generation
        let diagnostic = "reason=\(reason.rawValue) viewPresent=\(exact) urlPresent=\(urlPresent) loading=\(loading) navigationPending=\(navigationPending) tabError=\(tabError) failedGeneration=\(failedGeneration) generationCurrent=\(generationCurrent)"
        Self.inferencePrewarmLog.notice("inferencePrewarmUnavailable \(diagnostic, privacy: .public)")
        #if DEBUG
        lastInferencePrewarmUnavailableForTesting = diagnostic
        #endif
        discardInferencePrewarm(warm)
    }

    private func discardInferencePrewarm(_ warm: InferencePrewarm) {
        guard chatGPTInferencePrewarm === warm else { return }
        chatGPTInferencePrewarm = nil
        warm.task?.cancel(); warm.expiry?.cancel()
        warm.validation?.cancel()
        warm.resumeTask?.cancel(); warm.resumeValidation?.cancel()
        warm.sourceCookies = nil
        if let id = warm.tabID, entries[id]?.view === warm.view { closeTab(id) }
    }

    /// Independent inference pages need authentication, not the human profile's
    /// accumulated conversation keys. Publication/navigation follows complete
    /// seeding; failure never falls back to the shared store.
    func createChatGPTInferenceTab(requestMetadata: ChatGPTRequestMetadataLease? = nil,
                                   until deadline: ContinuousClock.Instant = .now + .seconds(10),
                                   admit: @MainActor () throws -> Void) async throws -> UUID {
        // An armed document-start diagnostic always receives a cold view;
        // an optional unused page must not consume its publication capacity.
        if requestMetadata != nil, let warm = chatGPTInferencePrewarm { discardInferencePrewarm(warm) }
        return try await createChatGPTInferenceTab(requestMetadata: requestMetadata, until: deadline, admit: admit, sourceSelection: nil)
    }

    private func createChatGPTInferenceTab(requestMetadata: ChatGPTRequestMetadataLease? = nil,
                                          until deadline: ContinuousClock.Instant,
                                          admit: @MainActor () throws -> Void,
                                          sourceSelection: ((WKWebsiteDataStore, [HTTPCookie]) -> Void)?) async throws -> UUID {
        try Task.checkCancellation()
        guard !isShutdown else { throw Failure.sessionClosed }
        guard exclusiveCookieMaintenance == nil else { throw Failure.cookieMaintenancePending }
        guard occupiedAgentSlots < maximumAgentTabs else { throw Failure.tabLimit(maximumAgentTabs) }
        let source = dataStore(), isolated = WKWebsiteDataStore.nonPersistent(), reservation = UUID()
        let seed: ChatGPTInferenceCookieSeed
        #if DEBUG
        seed = cookieSeedFactoryForTesting?(source, isolated)
            ?? ChatGPTInferenceCookieSeed(source: ChatGPTWKInferenceCookieStore(source), destination: ChatGPTWKInferenceCookieStore(isolated))
        #else
        seed = ChatGPTInferenceCookieSeed(source: ChatGPTWKInferenceCookieStore(source), destination: ChatGPTWKInferenceCookieStore(isolated))
        #endif
        inferenceCookieSeeds[reservation] = seed
        try await seed.run(until: deadline, isCurrent: { [weak self, weak seed] in
            guard let self, let seed else { return false }
            return !self.isShutdown && self.exclusiveCookieMaintenance == nil && self.websiteDataStore === source
                && self.inferenceCookieSeeds[reservation] === seed
        }, onDrained: { [weak self, weak seed] in
            guard let self, let seed, self.inferenceCookieSeeds[reservation] === seed else { return }
            self.inferenceCookieSeeds.removeValue(forKey: reservation)
        })
        #if DEBUG
        if let afterCookieSeedForTesting { await afterCookieSeedForTesting() }
        #endif
        try Task.checkCancellation()
        guard !isShutdown, exclusiveCookieMaintenance == nil, websiteDataStore === source else {
            throw ChatGPTInferenceCookieSeed.Failure.unavailable
        }
        // The consumer's provider gate may have changed while native cookie
        // callbacks ran. It must pass before publication or any provider load.
        try admit()
        let id = try createModelTab(initialURL: nil, isolatedChatGPTStore: isolated)
        do {
            guard let summary = seed.verifiedSummary, let entry = entries[id], entry.usesIsolatedChatGPTProfile,
                  entry.view.configuration.websiteDataStore === isolated, isolated !== source, !isolated.isPersistent else {
                throw ChatGPTInferenceCookieSeed.Failure.verificationFailed
            }
            entry.inferenceCookieSummary = summary
            if let sourceSelection, let cookies = seed.verifiedSourceCookies { sourceSelection(source, cookies) }
            if let requestMetadata { _ = installModelRequestMetadata(requestMetadata, tabID: id) }
            try navigate(tabID: id, to: Self.chatGPTInferenceEntryURL)
            return id
        } catch { closeTab(id); requestMetadata?.revoke(); throw error }
    }

    func chatGPTInferenceCookieSummary(tabID: UUID, view: WKWebView) -> ChatGPTInferenceCookieSeed.Summary? {
        guard let entry = entries[tabID], entry.isModelOwned, entry.usesIsolatedChatGPTProfile, entry.view === view,
              entry.view.configuration.websiteDataStore !== websiteDataStore else { return nil }
        return entry.inferenceCookieSummary
    }

    #if DEBUG
    private var geminiCookieObservationReaderForTesting: (@MainActor (WKHTTPCookieStore, @escaping @MainActor @Sendable ([HTTPCookie]) -> Void) -> Void)?
    private var geminiCookieObservationSinkForTesting: (@MainActor (GeminiVerificationCookieObservation) -> Void)?
    private var geminiCookieTimelineSinkForTesting: (@MainActor (GeminiVerificationCookieTimeline.Event) -> Void)?

    func setGeminiCookieTimelineSinkForTesting(_ sink: @escaping @MainActor (GeminiVerificationCookieTimeline.Event) -> Void) {
        geminiCookieTimelineSinkForTesting = sink
    }

    func setGeminiCookieObservationForTesting(
        reader: @escaping @MainActor (WKHTTPCookieStore, @escaping @MainActor @Sendable ([HTTPCookie]) -> Void) -> Void,
        sink: @escaping @MainActor (GeminiVerificationCookieObservation) -> Void) {
        geminiCookieObservationReaderForTesting = reader
        geminiCookieObservationSinkForTesting = sink
    }

    private var modelViewFactoryForTesting: (@MainActor (WKWebViewConfiguration) -> WKWebView)?
    private var responseCompletionSourceForTesting: String?
    private var cookieSeedFactoryForTesting: (@MainActor (WKWebsiteDataStore, WKWebsiteDataStore) -> ChatGPTInferenceCookieSeed)?
    private var afterCookieSeedForTesting: (@MainActor () async -> Void)?
    private var cookieValidationSourceForTesting: (@MainActor (WKWebsiteDataStore) -> any ChatGPTInferenceCookieSource)?
    private var prewarmLifetimeForTesting: Duration?
    private(set) var lastInferencePrewarmUnavailableForTesting: String?
    var afterChatGPTNavigationGateForTesting: (@MainActor () -> Void)?
    var cacheIdentityRemovalForTesting: EmbeddedBrowserCacheIdentity.Removal?
    private(set) var lastChatGPTNavigationDenialForTesting: String?

    /// Changes only the fixture's page observer source. All native admission,
    /// message, generation and final response guards remain the real path.
    func setChatGPTResponseCompletionSourceForTesting(_ source: String?) {
        responseCompletionSourceForTesting = source
    }

    func admitChatGPTNavigationForTesting(tabID: UUID, view: WKWebView, url: URL) async -> Bool {
        guard let admission = beginChatGPTNavigationAdmission(view, tabID: tabID, url: url) else { return false }
        return await admitChatGPTNavigation(view, tabID: tabID, url: url, admission: admission)
    }

    func admitCacheIdentityForTesting(tabID: UUID, view: WKWebView, url: URL,
                                      until deadline: ContinuousClock.Instant) async -> CacheNavigationAdmission {
        protectPendingConversation(view, tabID: tabID, url: url)
        return await admitCacheIdentity(view, tabID: tabID, url: url, until: deadline)
    }

    func setCookieValidationSourceForTesting(_ factory: (@MainActor (WKWebsiteDataStore) -> any ChatGPTInferenceCookieSource)?) {
        cookieValidationSourceForTesting = factory
    }

    func awaitChatGPTInferencePrewarmForTesting() async -> UUID? { await chatGPTInferencePrewarm?.task?.value }
    func awaitChatGPTInferencePrewarmResumeForTesting() async -> UUID? {
        await chatGPTInferencePrewarm?.resumeTask?.value
        return await chatGPTInferencePrewarm?.task?.value
    }
    var chatGPTInferencePrewarmClaimedForTesting: Bool { chatGPTInferencePrewarm?.claimed == true }
    func setChatGPTInferencePrewarmLifetimeForTesting(_ lifetime: Duration) { prewarmLifetimeForTesting = lifetime }
    func expireChatGPTInferencePrewarmForTesting() {
        if let warm = chatGPTInferencePrewarm { discardInferencePrewarm(warm) }
    }

    func setAfterCookieSeedForTesting(_ hook: (@MainActor () async -> Void)?) { afterCookieSeedForTesting = hook }

    var pendingInferenceCookieSeedsForTesting: Int { inferenceCookieSeeds.count }
    func setCookieSeedFactoryForTesting(_ factory: (@MainActor (WKWebsiteDataStore, WKWebsiteDataStore) -> ChatGPTInferenceCookieSeed)?) {
        cookieSeedFactoryForTesting = factory
    }

    func setModelViewFactoryForTesting(_ factory: (@MainActor (WKWebViewConfiguration) -> WKWebView)?) {
        modelViewFactoryForTesting = factory
    }

    /// Fixtures load one local document themselves. Starting about:blank first
    /// would leave two competing provisional navigations in the same WebView.
    func createUnloadedModelTabForTesting(isolatedChatGPTProfile: Bool = false, qwenCodePayload: Bool = false,
                                         viewFactory: (@MainActor (WKWebViewConfiguration) -> WKWebView)? = nil) throws -> UUID {
        modelViewFactoryForTesting = viewFactory
        defer { modelViewFactoryForTesting = nil }
        let id = try createModelTab(initialURL: nil, isolatedChatGPTStore: isolatedChatGPTProfile ? .nonPersistent() : nil)
        if qwenCodePayload { try installQwenCodePayload(tabID:id) }
        return id
    }

    func openKimiModelSignInForTesting() throws -> UUID { try openKimiModelSignIn(loadHome: false) }

    func createUnloadedKimiModelTabForTesting(profileID: UUID) throws -> UUID {
        try createKimiModelTab(initialURL: nil, profileID: profileID)
    }
    #endif

    private func createModelTab(initialURL: URL?, isolatedChatGPTStore: WKWebsiteDataStore? = nil, kimiProfile: KimiProfile? = nil) throws -> UUID {
        let id = try createTab(select: false, modelOwned: true, isolatedChatGPTStore: isolatedChatGPTStore, kimiProfile: kimiProfile)
        do {
            guard let view = webView(for: id) else { throw Failure.tabClosed }
            if let entry = entries[id] { installResponseCompletionObserver(entry) }
            view.frame = NSRect(x: 0, y: 0, width: 1_024, height: 768)
            if let entry = entries[id] { mountModelView(entry) }
            if let initialURL {
                if initialURL.absoluteString == "https://chat.qwen.ai/" { try installQwenCodePayload(tabID:id) }
                try navigate(tabID: id, to: initialURL)
            }
            return id
        } catch {
            closeTab(id)
            throw error
        }
    }

    /// Only application termination retains these stores beyond normal teardown.
    /// Enumerate existing profiles without opening one or retaining any web view.
    var persistentDataStoresForApplicationTermination: [WKWebsiteDataStore] {
        [websiteDataStore, kimiDedicatedStore].compactMap { $0 }.filter(\.isPersistent)
    }

    func shutdown() {
        guard !isShutdown else { return }
        #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
        cancelModelNativeFocusDiagnostic()
        #endif
        isShutdown = true
        cookieRuleCompilationTask?.cancel()
        cookieRuleCompilationTask = nil
        humanCookieRuleList = nil
        cookieRuleListStore = nil
        if let tempDir = cookieRuleListTempDirectory {
            cookieRuleListTempDirectory = nil
            try? FileManager.default.removeItem(at: tempDir)
        }
        autofillPromptTabID = nil
        pendingLoginSave = nil
        pendingHumanFocusTabID = nil
        dismissedAutofillDocuments.removeAll()
        rememberedLoginUsernames.removeAll()
        pressureSource?.cancel()
        pressureSource = nil
        geminiCookieTimeline?.stop()
        geminiCookieTimeline = nil
        cacheIdentity?.close()
        chatGPTInferencePrewarmingEnabled = false
        chatGPTInferencePrewarmAdmission = nil
        if let warm = chatGPTInferencePrewarm { discardInferencePrewarm(warm) }
        for seed in Array(inferenceCookieSeeds.values) { seed.cancel() }
        for validation in Array(inferenceCookieValidations.values) { validation.cancel() }
        onHumanVerificationRecoveryCandidate = nil
        onSetupPageReady = nil
        onProviderSignInRecoveryCandidate = nil
        for id in tabs.map(\.id) { closeTab(id) }
        downloads.shutdown()
        temporaryCookieRetirement?.stop()
        modelRenderHost = nil
        modelRenderHosts.removeAll()
        websiteDataStore = nil
        cacheIdentity = nil
    }

    /// Keep rich documents and their unsaved JavaScript/DOM state in their original view.
    /// A pending callback cannot unload a replacement document: all admission and release runs on the main actor.
    func handleMemoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
        guard !isShutdown else { return }
        memoryPressure = event
        for entry in Array(entries.values) { applyMemoryPolicy(to: entry) }
        if event.contains(.critical) {
            // Drop only re-fetchable RAM cache. Cookies, local storage and disk cache keep their lifetimes.
            websiteDataStore?.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
        }
    }

    private func applyMemoryPolicy(to entry: Entry) {
        guard entry.isRestorable, entries[entry.tab.id] === entry else { return }
        let underPressure = !memoryPressure.intersection([.warning, .critical]).isEmpty
        let idle = selectedTabID != entry.tab.id && entry.presentationHost == nil && entry.view.window == nil &&
            entry.toolRenderLeases.isEmpty && !entry.openedPopup && !entry.everInspected && !entry.recoveryToolUsed
        let preferences = entry.view.configuration.preferences
        let scheduling: WKPreferences.InactiveSchedulingPolicy = underPressure && idle ? .suspend : entry.defaultSchedulingPolicy
        if preferences.inactiveSchedulingPolicy != scheduling { preferences.inactiveSchedulingPolicy = scheduling }
        guard underPressure, idle, !entry.view.isLoading, entry.navigation == nil, entry.tab.error == nil,
              entry.view.backForwardList.backList.isEmpty, entry.view.backForwardList.forwardList.isEmpty,
              let url = entry.readOnlyResponse, url == entry.view.url, url == entry.restoreURL else { return }
        entry.pageFit = .manual
        entry.observations.forEach { $0.invalidate() }
        entry.delegate.invalidate()
        entry.view.navigationDelegate = nil
        entry.view.uiDelegate = nil
        entry.navigationChanges.close()
        entry.tab.isDormant = true
        entry.tab.isWebInspectorAvailable = false
        entry.tab.documentID = UUID()
        entry.tab.documentGeneration = UUID()
        entry.tab.pendingFaviconGeneration = nil
        entries.removeValue(forKey: entry.tab.id)
    }

    fileprivate func recordMainRequest(_ request: URLRequest, view: WKWebView, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view else { return }
        if entry.tab.isPopup {
            entry.popupPinNavigation.request(request)
            updatePopupAddress(nil, for: entry)
        }
        entry.mainRequestIsGET = request.httpMethod == "GET"
        entry.readOnlyGET = request.httpMethod == "GET" && request.url == entry.initialReadOnlyRequest ? request.url : nil
        entry.initialReadOnlyRequest = nil
        entry.readOnlyResponse = nil
    }

    fileprivate func revalidationSite(_ response: URLResponse, view: WKWebView, tabID: UUID) -> BrowserSiteDocument? {
        guard persistent, !isShutdown, let entry = entries[tabID], entry.view === view,
              entry.isRestorable, entry.mainRequestIsGET, !entry.suppressesHumanCookiePolicy,
              entry.toolRenderLeases.isEmpty, entry.automatedNavigation == nil, entry.tab.phonePasskey == nil,
              view.configuration.websiteDataStore === websiteDataStore,
              let http = response as? HTTPURLResponse, EmbeddedBrowserRevalidation.applies(to: http),
              let url = http.url, !EmbeddedBrowserURLPolicy.isSignInAddress(url) else { return nil }
        entry.observeScriptCache = true
        return BrowserSiteDocument(tabID: tabID, documentID: entry.tab.documentID, url: url)
    }

    fileprivate func recordMainResponse(_ response: URLResponse, view: WKWebView, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view, let http = response as? HTTPURLResponse else { return }
        if (200...299).contains(http.statusCode), http.statusCode != 204, http.statusCode != 205 {
            entry.phonePolicy = PhonePasskey.Policy(response: http)
            entry.successfulResponse = http.url
        } else {
            entry.failedResponse = true
            entry.addressLoad = nil
        }
        if entry.tab.isPopup { entry.popupPinNavigation.receive(http) }
        defer { entry.readOnlyGET = nil }
        let readOnlyTypes = ["text/plain", "image/png", "image/jpeg", "image/webp", "image/gif"]
        guard let url = http.url, url == entry.readOnlyGET, http.statusCode == 200,
              readOnlyTypes.contains(http.mimeType?.lowercased() ?? ""),
              http.value(forHTTPHeaderField: "Cache-Control")?.lowercased().contains("no-store") != true
        else { return }
        entry.readOnlyResponse = url
    }

    func wakeTabIfNeeded(_ id: UUID) throws {
        guard entries[id] == nil, let tab = tabs.first(where: { $0.id == id && $0.isDormant }) else { return }
        let profile = try tab.kimiProfileID.map { try kimiProfile(id: $0) }
        _ = try createTab(url: tab.setupProvider?.startURL ?? tab.url, select: false, modelOwned: false,
                          requestsMobileSite: tab.requestsMobileSite, workspaceID: tab.workspaceID,
                          kimiProfile: profile, waking: tab)
        if let profile { kimiDedicatedStore = profile.store }
    }

    private func entry(_ id: UUID) throws -> Entry {
        guard !isShutdown else { throw Failure.sessionClosed }
        guard let entry = entries[id] else { throw Failure.tabClosed }
        return entry
    }

    private func prepareNavigation(_ entry: Entry, replacesDocument: Bool = false, claudeInitialStart: Bool = false) {
        entry.delegate.filePicker.cancel()
        entry.phoneActivation = .init()
        entry.tab.phonePasskey?.cancel()
        if entry.tab.phoneSignInArmed { cancelPhoneSignIn(entry.tab) }
        entry.tab.phoneSignInMessage = nil
        entry.phonePolicy = nil
        entry.successfulResponse = nil
        entry.observeScriptCache = false
        entry.failedResponse = false
        if !claudeInitialStart {
            entry.addressLoad = nil
            entry.automatedNavigation = nil
        }
        entry.pageFit.cancelMeasurement()
        entry.applyPresentedZoom()
        entry.pendingCacheAdmission = nil
        entry.delegate.cancelCacheAdmission()
        entry.pendingConversationAdmission = nil
        revokeResponseCompletion(entry)
        if entry.requestMetadataDiagnostic?.generation != nil { revokeRequestMetadata(entry) }
        if let probe = entry.groqStatus {
            if claudeInitialStart && !probe.initialStart {probe.initialStart=true}
            else if !probe.initialPreparation && !probe.initialStart && entry.view.url==nil && entry.navigation==nil {probe.initialPreparation=true}
            else {removeGroqStatus(entry)}
        }
        if let probe = entry.qwenMarkerProbe {
            if claudeInitialStart && !probe.initialStart { probe.initialStart = true }
            else if !probe.initialPreparation && !probe.initialStart && entry.view.url == nil && entry.navigation == nil { probe.initialPreparation = true }
            else { removeQwenMarker(entry) }
        }
        if let diagnostic = entry.claudeResponseStreamDiagnostic {
            if claudeInitialStart, !diagnostic.initialNavigationStarted {
                // The one initial owned navigation injects the dormant script.
                diagnostic.initialNavigationStarted = true
            } else if !diagnostic.initialNavigationPrepared, !diagnostic.initialNavigationStarted,
                      entry.view.url == nil, entry.navigation == nil {
                diagnostic.initialNavigationPrepared = true
            } else { revokeClaudeResponseStream(entry) }
        } else if entry.claudeResponseStreamLease != nil {
            revokeClaudeResponseStream(entry)
        }
        revokeModelInspector(entry, reason: .navigation)
        revokeGroqFixtureInspector(entry, reason: .navigation)
        resetModelNavigationDiagnostic(entry)
        entry.geminiRecoveryNavigationStart = nil
        entry.pendingGeminiRecoveryHTTPFailure = nil
        entry.recoverySettledGeneration = nil
        entry.tab.documentID = UUID()
        entry.preparedDocumentNavigation = replacesDocument
        if replacesDocument { entry.tab.documentGeneration = UUID() }
        entry.tab.error = nil
        entry.tab.isLoading = true
        signalModelChange(entry)
        if selectedTabID == entry.tab.id { errorMessage = nil }
    }

    private func resetModelNavigationDiagnostic(_ entry: Entry) {
        entry.modelCommittedGeneration = nil
        entry.modelFinishedGeneration = nil
        entry.modelFailedGeneration = nil
        entry.modelNavigationGeneration = nil
        entry.serverRedirectObservedInCurrentNavigation = false
    }

    private func observe(_ entry: Entry) {
        let id = entry.tab.id
        let refresh: @Sendable () -> Void = { [weak self, weak view = entry.view] in
            Task { @MainActor in
                guard let self, let view, self.entries[id]?.view === view else { return }
                self.refresh(id, view: view)
            }
        }
        entry.observations = [
            entry.view.observe(\.title, options: [.new]) { _, _ in refresh() },
            entry.view.observe(\.url, options: [.new]) { _, _ in refresh() },
            entry.view.observe(\.isLoading, options: [.new]) { _, _ in refresh() },
            entry.view.observe(\.hasOnlySecureContent, options: [.new]) { _, _ in refresh() },
            entry.view.observe(\.canGoBack, options: [.new]) { _, _ in refresh() },
            entry.view.observe(\.canGoForward, options: [.new]) { _, _ in refresh() },
        ]
    }

    private func refresh(_ id: UUID, view: WKWebView, committedNavigation: Bool = false) {
        guard let entry = entries[id], entry.view === view else { return }
        if let probe=entry.groqStatus,let url=view.url,url != probe.url {removeGroqStatus(entry)}
        if let probe = entry.qwenMarkerProbe, let url = view.url, !probe.allows(url) { removeQwenMarker(entry) }
        if let diagnostic = entry.claudeResponseStreamDiagnostic, view.url != nil,
           !claudeResponseStreamRouteCurrent(entry, diagnostic: diagnostic) { revokeClaudeResponseStream(entry) }
        if entry.responseCompletion != nil, !Self.responseCompletionURLAllowed(view.url) { revokeResponseCompletion(entry) }
        if entry.inspectorDiagnostic != nil, !Self.inspectorOriginAllowed(view.url) { revokeModelInspector(entry, reason: .origin) }
        if entry.groqFixtureInspectorDiagnostic != nil, !Self.groqFixtureInspectorURLAllowed(view.url) { revokeGroqFixtureInspector(entry, reason: .origin) }
        let title = view.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let nextTitle = title.isEmpty ? (view.url?.host ?? "New tab") : String(title.prefix(512))
        let titleChanged = entry.tab.title != nextTitle
        entry.tab.title = nextTitle
        // Includes history.pushState/fragment navigation. This is intentionally conservative;
        // a document identity is not proof that arbitrary DOM content has remained unchanged.
        if entry.tab.addingChatGPTAccount, committedNavigation,
           !ChatGPTBrowserSignIn.isLogin(view.url), !ChatGPTBrowserSignIn.isAccountSwitchLanding(view.url) {
            entry.tab.addingChatGPTAccount = false
        }
        // Keep the one-use address out of the tab model and workspace snapshot.
        if ChatGPTBrowserSignIn.isCallback(view.url) {
            entry.tab.url = nil
            entry.tab.title = "Finishing ChatGPT sign-in"
            entry.tab.siteConnection = .unknown
            entry.tab.isLoading = view.isLoading
            entry.restoreURL = nil
            return
        }
        if entry.tab.url?.host != view.url?.host || committedNavigation { entry.tab.favicon = nil }
        let changedLocation = entry.tab.url != view.url
        if changedLocation {
            if entry.tab.phoneSignInArmed { cancelPhoneSignIn(entry.tab) }
            entry.tab.documentID = UUID()
        }
        entry.tab.url = view.url
        if entry.tab.isPopup {
            if committedNavigation { entry.popupPinNavigation.commit(view.url) }
            if !view.isLoading, case .document = entry.popupPinNavigation {
                entry.popupPinNavigation.observe(view.url)
            }
            updatePopupAddress(entry.popupPinNavigation.address(view.url), for: entry)
        }
        entry.tab.isLoading = view.isLoading
        if !entry.isModelOwned && !entry.isToolOwned {
            entry.tab.siteConnection = BrowserSiteConnection.classify(url: view.url,
                settled: !view.isLoading && entry.tab.error == nil && entry.recoveryCommittedGeneration == entry.tab.documentGeneration,
                trusted: view.serverTrust != nil, onlySecureContent: view.hasOnlySecureContent)
        }
        entry.tab.canGoBack = view.canGoBack
        entry.tab.canGoForward = view.canGoForward
        if changedLocation && !committedNavigation { checkSetupLanding(tabID: id) }
        // A provisional load can still expose the old page URL. Observe the
        // committed document or settled native URL without inspecting its DOM.
        if entry.isRestorable, committedNavigation || !view.isLoading, let url = view.url {
            let nextRestoreURL = EmbeddedBrowserURLPolicy.workspaceAddress(url)
            if entry.restoreURL != nextRestoreURL || (titleChanged && nextRestoreURL != nil) {
                entry.restoreURL = nextRestoreURL
                if persistent { onWorkspacePageChanged?() }
            }
            if titleChanged, !view.isLoading, entry.lastRecordedHistoryURL == url,
               entry.tab.kimiProfileID == nil, entry.tab.setupProvider == nil, entry.tab.cliSignInRoute == nil,
               let library = persistentPlacesLibrary() {
                let updatedTitle = entry.tab.title
                Self.historyWriteQueue.async {
                    try? library.updateTitle(updatedTitle, for: url)
                }
            }
        }
        if entry.isRegularBrowserTab, committedNavigation || !view.isLoading {
            observeHumanVerificationCheckpoint(entry)
            if entry.recoverySettledGeneration == entry.tab.documentGeneration {
                observeHumanVerificationRecovery(entry)
                observeProviderSignInRecovery(entry)
            }
        }
        signalModelChange(entry)
        emitGeminiPostBlockNativeEvent(entry, .changed)
        temporaryCookieRetirement?.requestSweep()
    }

    private func observeHumanVerificationCheckpoint(_ entry: Entry) {
        guard let provider = EmbeddedHumanVerificationStore.provider(forTrustedHumanURL: entry.view.url) else {
            entry.humanCheckpointDocumentID = nil
            entry.humanCheckpointURL = nil
            return
        }
        guard entry.humanCheckpointDocumentID != entry.humanCommittedDocumentID
                || entry.humanCheckpointURL != entry.view.url else { return }
        entry.humanCheckpointDocumentID = entry.humanCommittedDocumentID
        entry.humanCheckpointURL = entry.view.url
        recordHumanVerificationRequired(provider: provider, renewObservation: true)
        if provider == "gemini" {
            captureGeminiCAPTCHA(tabID: entry.tab.id, view: entry.view, trigger: .humanCheckpoint)
        }
    }

    fileprivate func owns(_ view: WKWebView, tabID: UUID) -> Bool { entries[tabID]?.view === view }

    // Both PDF saves and file uploads require an interactive, user-controlled document.
    // The file picker checks key status separately because its sheet takes focus.
    fileprivate func interactiveFileDocument(view: WKWebView, tabID: UUID) -> UUID? {
        guard !isShutdown, selectedTabID == tabID, let entry = entries[tabID], entry.view === view,
              entry.isHumanPresented, entry.ordinaryBrowsing, entry.tab.phonePasskey == nil,
              entry.toolPopupContext == nil, entry.automatedNavigation == nil,
              entry.recoveryCommittedGeneration == entry.tab.documentGeneration,
              let url = view.url, EmbeddedBrowserURLPolicy.acceptsExternalWebURL(url),
              view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor,
              (entry.presentationHost as? EmbeddedBrowserPageContainer)?.interactionBlocked != true else { return nil }
        return entry.humanCommittedDocumentID
    }

    /// Only interactive human tabs (not inference tabs, background browser-tool tabs,
    /// tool-leased tabs, tool-touched documents, or dedicated sign-in tabs) may download.
    fileprivate func canPerformDownload(view: WKWebView, tabID: UUID) -> Bool {
        guard !isShutdown, let entry = entries[tabID], entry.view === view else { return false }
        guard !entry.isModelOwned, !entry.isToolOwned,
              entry.toolRenderLeases.isEmpty,
              entry.toolPopupContext?.documentID != entry.humanCommittedDocumentID,
              entry.tab.setupProvider == nil,
              entry.tab.cliSignInRoute == nil else { return false }
        return true
    }

    fileprivate func isHumanFacingTab(view: WKWebView, tabID: UUID) -> Bool {
        guard let entry = entries[tabID], entry.view === view else { return false }
        return !entry.isModelOwned && !entry.isToolOwned
    }

    fileprivate func downloadPageURL(view: WKWebView, tabID: UUID) -> URL? {
        if let url = view.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            return url
        }
        if let entry = entries[tabID], entry.tab.isPopup,
           let openerID = entry.popupOpenerTabID, let openerURL = entries[openerID]?.view.url,
           ["http", "https"].contains(openerURL.scheme?.lowercased() ?? "") {
            return openerURL
        }
        return nil
    }

    fileprivate func markConvertedNavigationToDownload(view: WKWebView, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view else { return }
        entry.addressLoad = nil
        entry.convertedNavigationToDownload = true
    }

    fileprivate func admitDownload(_ download: WKDownload, from view: WKWebView, tabID: UUID) {
        guard canPerformDownload(view: view, tabID: tabID), let entry = entries[tabID] else {
            download.cancel { _ in }
            return
        }
        let pageURL = downloadPageURL(view: view, tabID: tabID)
        entry.tab.error = nil
        if selectedTabID == tabID { errorMessage = nil }

        // Blank target=_blank / window.open('about:blank') popups created purely to serve a download
        // return selection to their opener immediately and auto-close once the download settles.
        let isBlankURL = view.url == nil || view.url?.absoluteString == "about:blank"
        let isBlankDownloadPopup = entry.tab.isPopup && entry.humanCommittedNavigation == nil && isBlankURL
        if isBlankDownloadPopup, let openerID = entry.popupOpenerTabID, entries[openerID] != nil, selectedTabID == tabID {
            selectTab(openerID, notifyWorkspace: true, focusPage: false)
        }
        let onTerminal: (@MainActor () -> Void)? = isBlankDownloadPopup ? { @MainActor [weak self] in
            guard let self, !self.isShutdown,
                  let current = self.entries[tabID],
                  current.tab.isPopup,
                  current.humanCommittedNavigation == nil,
                  (current.view.url == nil || current.view.url?.absoluteString == "about:blank") else { return }
            self.closeTab(tabID)
        } : nil

        downloads.attach(download: download, pageURL: pageURL, onTerminal: onTerminal)
    }

    enum CacheNavigationAdmission { case allowed, cancelled, timedOut }

    fileprivate func needsCacheIdentityAdmission(_ view: WKWebView, url: URL) -> Bool {
        persistent && view.configuration.websiteDataStore === websiteDataStore
            && ["http", "https"].contains(url.scheme?.lowercased() ?? "") && cacheIdentity?.ready == false
    }

    fileprivate func admitCacheIdentity(_ view: WKWebView, tabID: UUID, url: URL,
                                        until deadline: ContinuousClock.Instant) async -> CacheNavigationAdmission {
        guard !isShutdown, !Task.isCancelled, let entry = entries[tabID], entry.view === view else { return .cancelled }
        // Isolated model profiles and nonpersistent sessions have no legacy
        // shared-profile HTTP responses. Never clear a supplied foreign store.
        guard needsCacheIdentityAdmission(view, url: url), let cacheIdentity else { return .allowed }
        let ticket = UUID(), generation = entry.tab.documentGeneration
        entry.pendingCacheAdmission = (ticket, generation)
        let ready = await cacheIdentity.wait(until: deadline)
        guard !isShutdown, !Task.isCancelled, entries[tabID] === entry, entry.view === view,
              entry.pendingCacheAdmission?.id == ticket, entry.tab.documentGeneration == generation,
              entry.pendingConversationURL == url else { return .cancelled }
        entry.pendingCacheAdmission = nil
        guard ready else {
            entry.tab.isLoading = false
            entry.navigation = nil
            entry.preparedDocumentNavigation = false
            report("The browser cache update did not finish in time. Try opening the page again. No navigation was replayed.", tabID: tabID)
            signalModelChange(entry)
            return .timedOut
        }
        return .allowed
    }

    fileprivate func protectPendingConversation(_ view: WKWebView, tabID: UUID, url: URL) {
        guard let entry = entries[tabID], entry.view === view else { return }
        entry.pendingConversationURL = url
        entry.pendingConversationAdmission = nil
    }

    fileprivate func beginChatGPTNavigationAdmission(_ view: WKWebView, tabID: UUID, url: URL) -> UUID? {
        guard let entry = entries[tabID], entry.view === view else { return nil }
        let id = UUID()
        entry.pendingConversationURL = url
        entry.pendingConversationAdmission = (id, entry.tab.documentGeneration)
        return id
    }

    fileprivate func admitChatGPTNavigation(_ view: WKWebView, tabID: UUID, url: URL, admission: UUID) async -> Bool {
        guard let entry = entries[tabID], entry.view === view else {
            recordChatGPTNavigationDenial(reason: "entry_or_view", gateChecked: false); return false
        }
        guard let pending = entry.pendingConversationAdmission, pending.id == admission else {
            recordChatGPTNavigationDenial(reason: "ticket", gateChecked: false, entryCurrent: true); return false
        }
        let permitted = await admitChatGPTAfterCookieCallbacks(until: .now + .seconds(2))
        #if DEBUG
        afterChatGPTNavigationGateForTesting?()
        #endif
        let entryCurrent = entries[tabID] === entry && entry.view === view
        let targetMatches = entryCurrent && entry.pendingConversationURL == url
        let ticketMatches = entryCurrent && entry.pendingConversationAdmission?.id == admission
        let generationMatches = entryCurrent && entry.tab.documentGeneration == pending.generation
        if permitted && entryCurrent && targetMatches && ticketMatches && generationMatches { return true }
        let reason = !permitted ? "cookie_gate" : !entryCurrent ? "entry_or_view"
            : !targetMatches ? "pending_target" : !ticketMatches ? "ticket" : "generation"
        recordChatGPTNavigationDenial(reason: reason, gateChecked: true, cookieGatePermitted: permitted,
            entryCurrent: entryCurrent, targetMatches: targetMatches, ticketMatches: ticketMatches, generationMatches: generationMatches)
        return false
    }

    private func recordChatGPTNavigationDenial(reason: String, gateChecked: Bool, cookieGatePermitted: Bool = false,
                                              entryCurrent: Bool = false, targetMatches: Bool = false,
                                              ticketMatches: Bool = false, generationMatches: Bool = false) {
        let diagnostic = "reason=\(reason) gateChecked=\(gateChecked) cookieGatePermitted=\(cookieGatePermitted) entryCurrent=\(entryCurrent) pendingTargetMatches=\(targetMatches) ticketMatches=\(ticketMatches) generationMatches=\(generationMatches)"
        Self.inferencePrewarmLog.notice("chatGPTNavigationAdmissionDenied \(diagnostic, privacy: .public)")
        #if DEBUG
        lastChatGPTNavigationDenialForTesting = diagnostic
        #endif
    }

    fileprivate func report(_ message: String, tabID: UUID) {
        guard let entry = entries[tabID] else { return }
        entry.tab.error = message
        if selectedTabID == tabID { errorMessage = message }
    }

    private func recordGeminiDiagnosticCookieEvent(_ event: GeminiVerificationCookieTimeline.Event) {
        // Historical metadata only. Never start an extra cookie read or wait
        // for one here; an absent/currently pending sample remains unknown.
        geminiDiagnosticCookieEvents.append(.init(date: Date(), event: event))
        if geminiDiagnosticCookieEvents.count > GeminiCAPTCHADiagnostic.maximumCookieEvents {
            geminiDiagnosticCookieEvents.removeFirst()
            if geminiDiagnosticCookieEventsDropped < Int.max { geminiDiagnosticCookieEventsDropped += 1 }
        }
    }

    fileprivate func observeGeminiNavigationRequest(_ request: URLRequest, isMainFrame: Bool,
                                                    view: WKWebView, tabID: UUID) {
        guard !isShutdown, isMainFrame, let entry = entries[tabID], entry.tab.kimiProfileID == nil, entry.view === view else { return }
        entry.geminiDiagnosticJournal.recordRequest(request, generation: entry.tab.documentGeneration, now: Date())
    }

    /// Observation, not admission/cleanup authority. Call only for an observed
    /// challenge on this exact view, never for propagation of a saved gate.
    /// Synchronous persistence makes the save acknowledgment precede teardown,
    /// including cancellation and shutdown; no page evaluation or retry occurs.
    func captureGeminiCAPTCHA(tabID: UUID, view: WKWebView, trigger: GeminiCAPTCHADiagnostic.Trigger) {
        guard let entry = entries[tabID], entry.tab.kimiProfileID == nil, entry.view === view else { return }
        #if DEBUG
        guard geminiDiagnosticDirectory != nil || geminiDiagnosticWriterForTesting != nil else { return }
        #else
        guard geminiDiagnosticDirectory != nil else { return }
        #endif
        let generation = entry.tab.documentGeneration
        let closingPreviousIncident = trigger == .beforeClose && entry.geminiDiagnosticIncident != nil
        // A transport/native observation can win the race with a response
        // callback. Preserve its first report, then save at most one linked
        // supplement if the actual challenge response arrives before teardown.
        let precedingCaptureID = trigger == .response
            && entry.geminiDiagnosticIncident?.generation == generation
            && entry.geminiDiagnosticIncident?.report.trigger != .response
            ? entry.geminiDiagnosticIncident?.report.id : nil
        if (entry.geminiDiagnosticIncident?.generation != generation && !closingPreviousIncident)
            || precedingCaptureID != nil {
            let native: GeminiCAPTCHADiagnostic.NativeState? = entry.isModelOwned ? .init(
                loading: view.isLoading, pending: entry.navigation != nil,
                committed: entry.modelCommittedGeneration == generation,
                finished: entry.modelFinishedGeneration == generation,
                navigationError: entry.modelFailedGeneration == generation) : nil
            let report = entry.geminiDiagnosticJournal.report(tabID: tabID, generation: generation,
                role: entry.isToolOwned ? .tool : entry.isModelOwned ? .model : .human,
                trigger: trigger, now: Date(), cookieEvents: geminiDiagnosticCookieEvents, nativeState: native,
                earlierCookieEventsDropped: geminiDiagnosticCookieEventsDropped, precedingCaptureID: precedingCaptureID)
            entry.geminiDiagnosticIncident = (generation, report, 0, false)
        }
        guard var incident = entry.geminiDiagnosticIncident, !incident.saved, incident.attempts < 2 else { return }
        // A disk failure gets one retry at teardown, with the same immutable
        // evidence. Repeated polls cannot repeatedly write or extend page life.
        guard incident.attempts == 0 || trigger == .beforeClose else { return }
        let now = ContinuousClock.now
        geminiDiagnosticSaveInstants.removeAll { now - $0 >= .seconds(60) }
        guard geminiDiagnosticSaveInstants.count < 8 else {
            Self.inferencePrewarmLog.error("geminiCAPTCHADiagnostic result=not_saved reason=rate_limit trigger=\(trigger.rawValue, privacy: .public)")
            return
        }
        geminiDiagnosticSaveInstants.append(now)
        incident.attempts += 1
        do {
            #if DEBUG
            if let writer = geminiDiagnosticWriterForTesting { _ = try writer(incident.report) }
            else if let directory = geminiDiagnosticDirectory {
                _ = try GeminiCAPTCHADiagnosticStore(directory: directory).save(incident.report)
            }
            #else
            if let directory = geminiDiagnosticDirectory {
                _ = try GeminiCAPTCHADiagnosticStore(directory: directory).save(incident.report)
            }
            #endif
            incident.saved = true
            Self.inferencePrewarmLog.notice("geminiCAPTCHADiagnostic incident=\(incident.report.id.uuidString.lowercased(), privacy: .public) result=saved trigger=\(trigger.rawValue, privacy: .public) beforeTeardown=true")
        } catch {
            // Never include arbitrary filesystem error text, paths or page
            // content, and never replace the original model/verification error.
            Self.inferencePrewarmLog.error("geminiCAPTCHADiagnostic incident=\(incident.report.id.uuidString.lowercased(), privacy: .public) result=not_saved reason=storage_failure trigger=\(trigger.rawValue, privacy: .public)")
        }
        entry.geminiDiagnosticIncident = incident
    }

    #if DEBUG
    func setGeminiCAPTCHADiagnosticWriterForTesting(_ writer: @escaping (GeminiCAPTCHADiagnostic.Report) throws -> URL) {
        geminiDiagnosticWriterForTesting = writer
    }

    func observeGeminiNavigationRequestForTesting(_ request: URLRequest, isMainFrame: Bool,
                                                view: WKWebView, tabID: UUID) {
        observeGeminiNavigationRequest(request, isMainFrame: isMainFrame, view: view, tabID: tabID)
    }
    #endif

    fileprivate func recordGeminiRecoveryHTTPFailure(_ response: URLResponse, isMainFrame: Bool,
                                                     view: WKWebView, tabID: UUID) {
        guard !isShutdown, isMainFrame, let entry = entries[tabID], entry.view === view,
              entry.isDesktopHumanRecoverySource, let navigation = entry.navigation,
              entry.recoveryCommittedGeneration != entry.tab.documentGeneration,
              let response = response as? HTTPURLResponse, (400..<600).contains(response.statusCode),
              let url = response.url, EmbeddedHumanVerificationStore.recoveryProvider(forTrustedHumanURL: url) == "gemini" else { return }
        // WebKit's response callback has no navigation token. Treat this only
        // as a veto, and only if the current navigation commits this resource.
        entry.pendingGeminiRecoveryHTTPFailure = (navigation, entry.tab.documentGeneration, url)
    }

    /// A small callback-time sample, not a complete redirect trace. WebKit's
    /// response-policy callback supplies neither a navigation token nor cache
    /// provenance or the outgoing Cookie header. No observation affects policy.
    fileprivate func observeGeminiNavigationResponse(_ response: URLResponse, isMainFrame: Bool,
                                                     view: WKWebView, tabID: UUID) {
        guard !isShutdown, isMainFrame, let entry = entries[tabID], entry.tab.kimiProfileID == nil, entry.view === view else { return }
        let generation = entry.tab.documentGeneration
        // The bounded durable journal is independent of the OSLog rate limit.
        // A busy log window must not hide the response that actually failed.
        entry.geminiDiagnosticJournal.recordResponse(response, generation: generation, now: Date())
        if EmbeddedHumanVerificationStore.provider(forTrustedHumanURL: response.url) == "gemini" {
            captureGeminiCAPTCHA(tabID: tabID, view: view, trigger: .response)
        }
        if entry.geminiResponseObservationGeneration != generation {
            entry.geminiResponseObservationGeneration = generation
            entry.geminiResponseObservationsInGeneration = 0
        }
        guard entry.geminiResponseObservationsInGeneration < 2 else { return }
        let instant = geminiResponseObservationClock()
        geminiResponseObservationInstants.removeAll { instant - $0 >= .seconds(60) }
        guard geminiResponseObservationInstants.count < 12,
              let snapshot = GeminiNavigationResponseDiagnostic.project(response: response, now: Date()),
              let data = snapshot.logData() else { return }
        let sample = entry.geminiResponseObservationsInGeneration + 1
        let role = entry.isToolOwned ? "tool" : entry.isModelOwned ? "model" : "human"
        let message = "geminiNavigationResponse tab=\(tabID.uuidString.lowercased()) generation=\(generation.uuidString.lowercased()) role=\(role) sample=\(sample) \(String(decoding: data, as: UTF8.self))"
        guard message.utf8.count <= 1_000 else { return }
        entry.geminiResponseObservationsInGeneration = sample
        geminiResponseObservationInstants.append(instant)
        Self.inferencePrewarmLog.notice("\(message, privacy: .public)")
        #if DEBUG
        geminiResponseObserverForTesting?(message)
        #endif
    }

    #if DEBUG
    func setGeminiNavigationResponseObserverForTesting(_ observer: (@MainActor (String) -> Void)?) {
        geminiResponseObserverForTesting = observer
    }

    func setGeminiNavigationResponseClockForTesting(_ clock: @escaping @MainActor () -> ContinuousClock.Instant) {
        geminiResponseObservationClock = clock
    }

    func recordGeminiRecoveryHTTPFailureForTesting(_ response: URLResponse, isMainFrame: Bool,
                                                   view: WKWebView, tabID: UUID) {
        recordGeminiRecoveryHTTPFailure(response, isMainFrame: isMainFrame, view: view, tabID: tabID)
    }

    func observeGeminiNavigationResponseForTesting(response: URLResponse, isMainFrame: Bool,
                                                  view: WKWebView, tabID: UUID) {
        observeGeminiNavigationResponse(response, isMainFrame: isMainFrame, view: view, tabID: tabID)
    }
    #endif

    fileprivate func started(_ view: WKWebView, navigation: WKNavigation?, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view else { return }
        // A native load/reload invalidates synchronously, before WebKit starts it.
        // Page-initiated full navigations advance here; pushState does not arrive here.
        if entry.addressLoad?.navigation !== navigation { entry.addressLoad = nil }
        if entry.automatedNavigation !== navigation { entry.automatedNavigation = nil }
        let prepared = entry.preparedDocumentNavigation && entry.navigation === navigation
        let prior = entry.tab.documentGeneration
        let exactRoot = !prepared && navigation != nil && entry.isModelOwned && entry.usesIsolatedChatGPTProfile
            && !entry.hadChatRootDiagnostic && !entry.view.isInspectable && entry.authorizedChatRootRequest == prior
            && entry.pendingConversationURL?.absoluteString == "https://chatgpt.com/"
            && entry.view.url?.absoluteString == "https://chatgpt.com/"
        prepareNavigation(entry, claudeInitialStart: true)
        entry.convertedNavigationToDownload = false
        if !prepared { entry.tab.documentGeneration = UUID() }
        entry.authorizedChatRootRequest = nil
        entry.initialChatRootTransition = exactRoot ? (prior, entry.tab.documentGeneration) : nil
        entry.navigation = navigation
        if navigation != nil {
            if entry.isModelOwned {
                entry.modelNavigationGeneration = entry.tab.documentGeneration
            } else if entry.isDesktopHumanRecoverySource,
                      let checkpointID = savedHumanVerificationCheckpointIDs["gemini"] {
                // Title and same-document URL changes cannot pair an older
                // landing page with a checkpoint seen after navigation started.
                entry.geminiRecoveryNavigationStart = (checkpointID, entry.tab.documentGeneration)
            }
        }
        refresh(tabID, view: view)
        emitGeminiPostBlockNativeEvent(entry, .started)
    }

    fileprivate func serverRedirected(_ view: WKWebView, navigation: WKNavigation?, tabID: UUID) {
        if let entry = entries[tabID], entry.view === view, entry.addressLoad?.navigation === navigation {
            entry.addressLoad = nil
        }
        if let entry = entries[tabID], entry.view === view, entry.tab.isPopup, entry.navigation === navigation {
            entry.popupPinNavigation.observe(view.url)
        }
        if let entry = entries[tabID], entry.view === view, let navigation, entry.navigation === navigation,
           GeminiNavigationResponseDiagnostic.destination(entry.pendingConversationURL ?? view.url) != nil {
            entry.geminiDiagnosticJournal.recordRedirect(generation: entry.tab.documentGeneration, now: Date())
        }
        guard let entry = entries[tabID], entry.isModelOwned, entry.view === view,
              let navigation, entry.navigation === navigation,
              entry.modelNavigationGeneration == entry.tab.documentGeneration,
              entry.modelCommittedGeneration != entry.tab.documentGeneration,
              entry.modelFinishedGeneration != entry.tab.documentGeneration,
              entry.modelFailedGeneration != entry.tab.documentGeneration else { return }
        removeGroqStatus(entry)
        removeQwenMarker(entry)
        entry.initialChatRootTransition = nil
        entry.serverRedirectObservedInCurrentNavigation = true
        emitGeminiPostBlockNativeEvent(entry, .redirected)
    }

    func enableWorkspaceFavicons() {
        guard !workspaceFaviconsEnabled else { return }
        workspaceFaviconsEnabled = true
        for entry in entries.values where !entry.view.isLoading { readFaviconIfNeeded(entry) }
    }

    private func readFaviconIfNeeded(_ entry: Entry) {
        guard workspaceFaviconsEnabled, !entry.isModelOwned, !entry.isToolOwned,
              let url = entry.view.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              entry.faviconRequestedGeneration != entry.tab.documentGeneration else { return }
        let generation = entry.tab.documentGeneration
        entry.faviconRequestedGeneration = generation
        entry.tab.pendingFaviconGeneration = generation
        Task { @MainActor [weak self, weak entry, weak view = entry.view] in
            guard let view else { return }
            let data = await BrowserFavicon.read(in: view)
            guard let entry, entry.tab.documentGeneration == generation else { return }
            entry.tab.pendingFaviconGeneration = nil
            guard view.url?.host == url.host else { return }
            entry.tab.favicon = data
            if let self, self.persistent, entry.tab.kimiProfileID == nil, !EmbeddedBrowserURLPolicy.isSignInAddress(url) {
                if let data { self.persistentFaviconCache()?.store(data, for: url) }
                else { self.persistentFaviconCache()?.remove(for: url) }
            }
        }
    }

    private func recordHistoryVisitIfEligible(_ entry: Entry, view: WKWebView) {
        let load = entry.addressLoad
        entry.addressLoad = nil
        guard persistent, !entry.isModelOwned, !entry.isToolOwned, !entry.convertedNavigationToDownload,
              !entry.failedResponse, let navigation = entry.navigation, navigation !== entry.automatedNavigation,
              navigation === entry.humanCommittedNavigation, entry.toolRenderLeases.isEmpty,
              entry.tab.kimiProfileID == nil, entry.tab.setupProvider == nil, entry.tab.cliSignInRoute == nil,
              let url = view.url, EmbeddedBrowserURLPolicy.workspaceAddress(url) != nil,
              !EmbeddedBrowserURLPolicy.isSignInAddress(url),
              let library = persistentPlacesLibrary() else { return }
        let sameAddress = load.map { submission in
            if submission.url == url { return true }
            // WebKit serializes a bare origin with a trailing slash.
            return submission.url.path.isEmpty && submission.url.absoluteString + "/" == url.absoluteString
        } ?? false
        let wasTyped = load?.navigation === navigation && sameAddress && entry.successfulResponse == url
        let choice = wasTyped && entry.isRestorable && !entry.tab.hasLoginForm ? load?.choice : nil
        let title = (view.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? entry.tab.title
        entry.lastRecordedHistoryURL = url
        Self.historyWriteQueue.async {
            try? library.recordVisit(url: url, title: title, typed: wasTyped, choice: choice)
        }
    }

    fileprivate func completed(_ view: WKWebView, navigation: WKNavigation?, tabID: UUID, error: Error? = nil) {
        guard let entry = entries[tabID], entry.view === view, entry.navigation === navigation else { return }
        defer { applyMemoryPolicy(to: entry) }
        let returningToBrowser = entry.awaitingChatGPTReturn
        if returningToBrowser {
            entry.awaitingChatGPTReturn = false
            if error != nil || entry.failedResponse || ChatGPTBrowserSignIn.isCallback(view.url) {
                entry.tab.phoneSignInMessage = "ChatGPT couldn’t finish sign-in. Please try again."
            }
        }
        if entry.isModelOwned, navigation != nil {
            if error == nil, entry.modelCommittedGeneration == entry.tab.documentGeneration {
                entry.modelFinishedGeneration = entry.tab.documentGeneration
            } else if error != nil {
                entry.modelFailedGeneration = entry.tab.documentGeneration
            }
        }
        if error == nil, !returningToBrowser, !ChatGPTBrowserSignIn.isCallback(view.url) {
            readFaviconIfNeeded(entry)
            recordHistoryVisitIfEligible(entry, view: view)
        } else {
            entry.addressLoad = nil
        }
        entry.navigation = nil
        if error != nil { entry.geminiRecoveryNavigationStart = nil }
        entry.pendingGeminiRecoveryHTTPFailure = nil
        entry.pendingConversationURL = nil
        entry.preparedDocumentNavigation = false
        refresh(tabID, view: view)
        entry.tab.isLoading = false
        if !entry.isModelOwned && !entry.isToolOwned {
            refreshSavedLogins(for: tabID)
        }
        let wasConvertedToDownload = entry.convertedNavigationToDownload
        entry.convertedNavigationToDownload = false
        if let error {
            let nsError = error as NSError
            let isCancelled = nsError.code == NSURLErrorCancelled
            let isDownloadConversionInterrupt = wasConvertedToDownload
                && nsError.domain == "WebKitErrorDomain"
                && nsError.code == 102
            if !isCancelled && !isDownloadConversionInterrupt {
                report("The page could not load. \(error.localizedDescription)", tabID: tabID)
            }
        }
        if error == nil, let navigation, entry.humanCommittedNavigation === navigation,
           entry.recoveryCommittedGeneration == entry.tab.documentGeneration {
            entry.recoverySettledGeneration = entry.tab.documentGeneration
            checkSetupLanding(tabID: tabID)
            observeHumanVerificationRecovery(entry)
            observeProviderSignInRecovery(entry)
        }
        emitGeminiPostBlockNativeEvent(entry, error == nil ? .finished : .failed)
        if error == nil, navigation != nil,
           entry.isModelOwned ? entry.modelFinishedGeneration == entry.tab.documentGeneration
                : entry.recoverySettledGeneration == entry.tab.documentGeneration {
            observeGeminiVerificationCookies(entry)
            observeGeminiCookieTimelineAfterNavigation(entry)
        }
    }

    fileprivate func committed(_ view: WKWebView, navigation: WKNavigation?, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view, entry.navigation === navigation else { return }
        if entry.observeScriptCache { revalidation.observeScripts(in: view) }
        entry.tab.phonePasskey?.cancel()
        entry.convertedNavigationToDownload = false
        if entry.isModelOwned, navigation != nil {
            entry.modelCommittedGeneration = entry.tab.documentGeneration
            if entry.modelNavigationGeneration == entry.tab.documentGeneration,
               let url = view.url, EmbeddedWebModelTransport.Provider.gemini.accepts(url.absoluteString) {
                entry.geminiDocumentCommitObserved = true
            }
        }
        if !entry.isModelOwned, let navigation, entry.humanCommittedNavigation !== navigation {
            let generation = entry.tab.documentGeneration
            if let failure = entry.pendingGeminiRecoveryHTTPFailure,
               failure.navigation === navigation, failure.generation == generation,
               let url = view.url, var resource = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                resource.fragment = nil
                if resource.url == failure.url { entry.geminiRecoveryHTTPFailureGeneration = generation }
            }
            entry.pendingGeminiRecoveryHTTPFailure = nil
            entry.humanCommittedNavigation = navigation
            entry.humanCommittedDocumentID = UUID()
            entry.recoveryCommittedGeneration = entry.tab.documentGeneration
            entry.recoveryToolUsed = entry.toolPopupContext != nil
            entry.toolPopupContext = nil
            entry.tab.isWebInspectorAvailable = entry.isAvailableToBrowserTools && !entry.isToolOwned
        }
        entry.discardDocumentFit()
        refresh(tabID, view: view, committedNavigation: true)
        if !entry.isModelOwned && !entry.isToolOwned {
            entry.tab.hasLoginForm = false
            entry.tab.dismissedCookieBannerCount = 0
            if autofillPromptTabID == tabID { autofillPromptTabID = nil }
            let newOrigin = BrowserSavedLogins.origin(for: view.url)
            if let pending = pendingLoginSave, pending.tabID == tabID, pending.origin != newOrigin {
                pendingLoginSave = nil
            }
            if let remembered = rememberedLoginUsernames[tabID], remembered.origin != newOrigin {
                rememberedLoginUsernames.removeValue(forKey: tabID)
            }
            refreshSavedLogins(for: tabID)
        }
        emitGeminiPostBlockNativeEvent(entry, .committed)
    }

    fileprivate func terminated(_ view: WKWebView, tabID: UUID) {
        guard let entry = entries[tabID], entry.view === view else { return }
        entry.delegate.filePicker.cancel()
        entry.tab.phonePasskey?.cancel()
        entry.discardDocumentFit()
        revokeResponseCompletion(entry)
        removeGroqStatus(entry)
        removeQwenMarker(entry)
        revokeClaudeResponseStream(entry)
        revokeModelInspector(entry, reason: .navigation)
        revokeGroqFixtureInspector(entry, reason: .navigation)
        resetModelNavigationDiagnostic(entry)
        entry.geminiRecoveryNavigationStart = nil
        entry.pendingGeminiRecoveryHTTPFailure = nil
        entry.navigation = nil
        entry.preparedDocumentNavigation = false
        entry.tab.documentID = UUID()
        entry.tab.documentGeneration = UUID()
        entry.tab.isLoading = false
        report("The web content process stopped. Reload this tab to recover; no action was replayed.", tabID: tabID)
        signalModelChange(entry)
        emitGeminiPostBlockNativeEvent(entry, .terminated)
    }
}

/// DOM focus is needed for the fixed editor adapter, but must never acquire
/// the application's native first responder, including during reparenting.
@MainActor
private final class EmbeddedModelWebView: WKWebView {
    var nativeWidthChanged: (() -> Void)?
    override func setFrameSize(_ newSize: NSSize) {
        let oldWidth = frame.width
        super.setFrameSize(newSize)
        if oldWidth != frame.width { nativeWidthChanged?() }
    }
    /// Human tabs use normal WebKit focus until a render lease temporarily
    /// borrows the same view. Final release restores ordinary presentation.
    var protectsNativeFocus = true {
        didSet { releaseUnusedFocusSnapshot() }
    }
    private weak var commandField: NSTextField?
    private var shouldProtectNativeFocus: Bool {
        protectsNativeFocus || (commandField?.window != nil && (window == nil || commandField?.window === window))
    }

    // A loading website can request native focus after the address field is already editing.
    // Use the same responder and selection preservation as a background render lease.
    func protectCommandField(_ field: NSTextField, active: Bool) {
        if active {
            guard !restoringFocus else { return }
            guard let target = field.window, let editor = field.currentEditor(), editor === target.firstResponder else { return }
            commandField = field
            captureNativeFocus(in: target)
        } else if commandField === field {
            endCommandFocus()
        }
    }

    func endCommandFocus() {
        commandField = nil
        releaseUnusedFocusSnapshot()
    }

    private func releaseUnusedFocusSnapshot() {
        guard !shouldProtectNativeFocus else { return }
        NotificationCenter.default.removeObserver(self, name: NSText.didChangeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: nil)
        focusWindow = nil; focusResponder = nil; focusField = nil; focusFieldEditor = nil
        focusFieldText = nil; focusFieldSelection = nil
    }
    private weak var focusWindow: NSWindow?
    private weak var focusResponder: NSResponder?
    private weak var focusField: NSTextField?
    private weak var focusFieldEditor: NSTextView?
    private var focusFieldText: String?
    private var focusFieldSelection: NSRange?
    private var restoringFocus = false

    #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
    private var nativeFocusDiagnosticActive = false
    private var nativeFocusDiagnosticOnEnd: (() -> Void)?
    enum NativeFocusDiagnosticRejection: String {
        case none, active, unattached, hidden, notKeyWindow = "not_key_window"
        case responderUnavailable = "responder_unavailable", alreadyOwned = "already_owned"
        case snapshotChanged = "snapshot_changed", acquisitionFailed = "acquisition_failed"
    }
    private(set) var nativeFocusDiagnosticRejection: NativeFocusDiagnosticRejection = .none

    /// The session calls this only inside one exact synthetic capture's activation.
    /// Neither the window nor this view is activated, reordered or reparented.
    func beginNativeFocusDiagnostic(onEnd: @escaping () -> Void) -> Bool {
        nativeFocusDiagnosticRejection = .none
        guard !nativeFocusDiagnosticActive else { nativeFocusDiagnosticRejection = .active; return false }
        guard let target = window else { nativeFocusDiagnosticRejection = .unattached; return false }
        guard target.isKeyWindow else { nativeFocusDiagnosticRejection = .notKeyWindow; return false }
        guard !isHiddenOrHasHiddenAncestor else { nativeFocusDiagnosticRejection = .hidden; return false }
        guard let responder = target.firstResponder else { nativeFocusDiagnosticRejection = .responderUnavailable; return false }
        guard !ownsResponder(responder) else { nativeFocusDiagnosticRejection = .alreadyOwned; return false }
        captureNativeFocus(in: target)
        guard focusWindow === target, focusResponder === responder else {
            nativeFocusDiagnosticRejection = .snapshotChanged; return false
        }
        nativeFocusDiagnosticActive = true
        guard target.makeFirstResponder(self), nativeFocusDiagnosticActive, window === target, target.isKeyWindow,
              let current = target.firstResponder, ownsResponder(current) else {
            // A failed AppKit acquisition can leave the window itself as
            // responder. Restore that fallback without replacing a newer human.
            nativeFocusDiagnosticRejection = .acquisitionFailed
            finishNativeFocusDiagnostic(allowWindowFallback: true)
            return false
        }
        nativeFocusDiagnosticOnEnd = onEnd
        return true
    }

    func endNativeFocusDiagnostic() {
        guard nativeFocusDiagnosticActive else { return }
        finishNativeFocusDiagnostic(allowWindowFallback: false)
    }

    private func finishNativeFocusDiagnostic(allowWindowFallback: Bool) {
        let onEnd = nativeFocusDiagnosticOnEnd
        nativeFocusDiagnosticOnEnd = nil
        nativeFocusDiagnosticActive = false
        restoreNativeFocus(allowWindowFallback: allowWindowFallback)
        // A detached/disabled original control must not leave the page as the
        // responder after its diagnostic grant ends. Respect every newer human.
        if let target = window, let current = target.firstResponder, ownsResponder(current) {
            _ = target.makeFirstResponder(nil)
        }
        onEnd?()
    }
    #endif

    override var acceptsFirstResponder: Bool {
        if !shouldProtectNativeFocus { return super.acceptsFirstResponder }
        #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
        return nativeFocusDiagnosticActive
        #else
        return false
        #endif
    }

    #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if nativeFocusDiagnosticActive, newWindow !== window { endNativeFocusDiagnostic() }
        super.viewWillMove(toWindow: newWindow)
    }
    #endif

    func captureNativeFocus(in targetWindow: NSWindow? = nil) {
        guard shouldProtectNativeFocus else { return }
        guard let target = targetWindow ?? window, let responder = target.firstResponder,
              !ownsResponder(responder) else { return }
        focusWindow = target
        focusResponder = responder
        NotificationCenter.default.removeObserver(self, name: NSText.didChangeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: nil)
        focusField = nil
        focusFieldEditor = nil
        focusFieldText = nil
        focusFieldSelection = nil
        guard let editor = responder as? NSTextView, editor.isFieldEditor,
              let field = editingField(for: editor, in: target) else { return }
        // The window's shared editor detaches when WebKit takes native focus.
        // Keep its stable control and current editing buffer instead of trying
        // to make that detached editor a responder again.
        focusField = field
        focusFieldEditor = editor
        rememberFieldEditing()
        for name in [NSText.didChangeNotification, NSTextView.didChangeSelectionNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(fieldEditingChanged(_:)),
                                                   name: name, object: editor)
        }
    }

    func restoreNativeFocus(allowWindowFallback: Bool = false) {
        guard shouldProtectNativeFocus else { return }
        #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
        guard !nativeFocusDiagnosticActive else { return }
        #endif
        guard !restoringFocus, let target = window, target === focusWindow else { return }
        let current = target.firstResponder
        guard current.map({ ownsResponder($0) }) == true
                || (allowWindowFallback && (current == nil || current === target)) else { return }
        if let field = focusField {
            guard field.window === target, !field.isHiddenOrHasHiddenAncestor,
                  field.isEnabled, field.isEditable,
                  let selection = focusFieldSelection else { return }
            restoringFocus = true
            defer { restoringFocus = false }
            field.selectText(nil)
            guard let editor = field.currentEditor() as? NSTextView,
                  target.firstResponder === editor else { return }
            if let text = focusFieldText, editor.string != text {
                // Reenter the normal editing path so SwiftUI's binding receives
                // the unsent buffer too. Restoring focus is not an undoable edit.
                let undo = editor.undoManager
                let undoWasEnabled = undo?.isUndoRegistrationEnabled == true
                if undoWasEnabled { undo?.disableUndoRegistration() }
                editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                if undoWasEnabled { undo?.enableUndoRegistration() }
            }
            let length = editor.textStorage?.length ?? 0
            let location = min(selection.location, length)
            editor.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
            if focusFieldEditor !== editor {
                NotificationCenter.default.removeObserver(self, name: NSText.didChangeNotification, object: nil)
                NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: nil)
                focusFieldEditor = editor
                for name in [NSText.didChangeNotification, NSTextView.didChangeSelectionNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(fieldEditingChanged(_:)),
                                                           name: name, object: editor)
                }
            }
            rememberFieldEditing()
            return
        }
        guard let responder = focusResponder, !ownsResponder(responder) else { return }
        // An old control detached during an await is no longer an admissible
        // focus destination; never redirect into another window.
        if let view = responder as? NSView, view.window !== target { return }
        if let responderWindow = responder as? NSWindow, responderWindow !== target { return }
        restoringFocus = true
        defer { restoringFocus = false }
        _ = target.makeFirstResponder(responder)
    }

    @objc private func fieldEditingChanged(_ notification: Notification) {
        guard !restoringFocus, let editor = notification.object as? NSTextView,
              editor === focusFieldEditor, let target = focusWindow,
              target === window, target.firstResponder === editor else { return }
        if focusField?.currentEditor() !== editor {
            // The human reused this window's shared editor for another field
            // during an awaited website action. Follow its exact current owner,
            // rather than restoring the earlier control over that newer choice.
            captureNativeFocus(in: target)
            return
        }
        rememberFieldEditing()
    }

    private func rememberFieldEditing() {
        guard let field = focusField, let editor = focusFieldEditor,
              field.window === focusWindow, field.currentEditor() === editor else { return }
        // A secure control retains its own contents. Never copy its plaintext
        // into a model view's focus snapshot or synthesize a password insertion.
        focusFieldText = field is NSSecureTextField ? nil : editor.string
        focusFieldSelection = editor.selectedRange()
    }

    private func editingField(for editor: NSTextView, in target: NSWindow) -> NSTextField? {
        if let field = editor.delegate as? NSTextField, field.window === target,
           field.currentEditor() === editor { return field }
        // SwiftUI may use a delegate proxy. Match the actual current editor in
        // this window, rather than guessing a control from its class or label.
        var pending = target.contentView.map { [$0] } ?? []
        var inspected = 0
        while let view = pending.popLast(), inspected < 2_048 {
            inspected += 1
            if let field = view as? NSTextField, field.currentEditor() === editor { return field }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }

    override func becomeFirstResponder() -> Bool {
        if !shouldProtectNativeFocus { return super.becomeFirstResponder() }
        #if DEBUG || COMPUTA_NATIVE_FOCUS_DIAGNOSTIC
        if nativeFocusDiagnosticActive { return super.becomeFirstResponder() }
        #endif
        // NSWindow has already installed this responder at this point. A
        // refusal falls back to the window, clearing the human's input. Restore
        // the exact captured responder synchronously before another key event.
        restoreNativeFocus()
        return true
    }

    private func ownsResponder(_ responder: NSResponder) -> Bool {
        responder === self || (responder as? NSView)?.isDescendant(of: self) == true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let paste = #selector(NSTextView.pasteAsPlainText(_:))
        guard BrowserPlainTextPaste.matches(event), !shouldProtectNativeFocus, !isHiddenOrHasHiddenAncestor,
              let window, window.attachedSheet == nil, let responder = window.firstResponder,
              ownsResponder(responder), responds(to: paste) else { return super.performKeyEquivalent(with: event) }
        // Let WebKit paste into the focused document/frame. Don't read, convert or
        // rewrite the system clipboard, or send its contents through JavaScript.
        return tryToPerform(paste, with: self)
    }
}

@MainActor
private final class EmbeddedPhonePasskeyHandler: NSObject, WKScriptMessageHandlerWithReply {
    private weak var session: EmbeddedBrowserSession?
    init(_ session: EmbeddedBrowserSession) { self.session = session }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let session else { replyHandler(["name":"AbortError"], nil); return }
        session.receivedPasskey(message, reply: replyHandler)
    }
}

@MainActor
private final class EmbeddedLoginMonitorHandler: NSObject, WKScriptMessageHandler {
    private weak var session: EmbeddedBrowserSession?

    init(session: EmbeddedBrowserSession) { self.session = session }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        session?.receivedLoginMonitorMessage(message)
    }
}

@MainActor
private final class EmbeddedCookieConsentHandler: NSObject, WKScriptMessageHandler {
    private weak var session: EmbeddedBrowserSession?

    init(session: EmbeddedBrowserSession) { self.session = session }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        session?.receivedCookieConsentMessage(message)
    }
}

@MainActor
private final class EmbeddedResponseCompletionHandler: NSObject, WKScriptMessageHandler {
    private weak var session: EmbeddedBrowserSession?
    private let tabID: UUID

    init(session: EmbeddedBrowserSession, tabID: UUID) { self.session = session; self.tabID = tabID }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        session?.receivedResponseCompletion(message, tabID: tabID)
    }
}

@MainActor
private final class EmbeddedModelSignalHandler: NSObject, WKScriptMessageHandler {
    private weak var session: EmbeddedBrowserSession?
    private let tabID: UUID

    init(session: EmbeddedBrowserSession, tabID: UUID) { self.session = session; self.tabID = tabID }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        session?.receivedModelSignal(message, tabID: tabID)
    }
}

@MainActor
private final class EmbeddedModelDiagnosticHandler: NSObject, WKScriptMessageHandler {
    private weak var session: EmbeddedBrowserSession?
    private let tabID: UUID

    init(session: EmbeddedBrowserSession, tabID: UUID) { self.session = session; self.tabID = tabID }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        session?.receivedModelDiagnostic(message, tabID: tabID)
    }
}

@MainActor
private final class EmbeddedModelClockHandler: NSObject, WKScriptMessageHandlerWithReply {
    private weak var session: EmbeddedBrowserSession?
    private let tabID: UUID

    init(session: EmbeddedBrowserSession, tabID: UUID) { self.session = session; self.tabID = tabID }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let session else { replyHandler(nil, "model_clock_cancelled"); return }
        session.receivedModelClock(message, tabID: tabID, reply: replyHandler)
    }
}

/// Revision is recorded before inspection. A change between inspection and
/// registration returns immediately instead of disappearing into a missed wakeup.
@MainActor
final class EmbeddedModelChangeChannel {
    let ownerToken: String
    private var revision: UInt64 = 0
    private var closed = false
    private struct Waiter {
        let continuation: CheckedContinuation<UInt64, Error>
        let timeout: Task<Void, Never>
    }
    private var waiters: [UUID: Waiter] = [:]
    private var pendingDOMSignal: Task<Void, Never>?

    init(ownerToken: String) { self.ownerToken = ownerToken }
    func currentRevision() throws -> UInt64 {
        guard !closed else { throw EmbeddedBrowserSession.Failure.tabClosed }
        return revision
    }

    /// Website timers may be suspended in an inactive view. Deliver its
    /// notification immediately; batch DOM bursts on the native monotonic clock.
    /// Navigation/profile signals still wake readers synchronously via signal().
    func signalDOMChange() {
        guard !closed, pendingDOMSignal == nil else { return }
        pendingDOMSignal = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
            guard let self, !self.closed else { return }
            self.pendingDOMSignal = nil
            self.signal()
        }
    }

    func signal() {
        guard !closed else { return }
        guard revision < UInt64.max else { close(); return }
        revision += 1
        let pending = Array(waiters.values)
        waiters.removeAll()
        for waiter in pending { waiter.timeout.cancel(); waiter.continuation.resume(returning: revision) }
    }

    func close() {
        closed = true
        pendingDOMSignal?.cancel()
        pendingDOMSignal = nil
        let pending = Array(waiters.values)
        waiters.removeAll()
        for waiter in pending {
            waiter.timeout.cancel()
            waiter.continuation.resume(throwing: EmbeddedBrowserSession.Failure.tabClosed)
        }
    }

    func wait(after expected: UInt64, until deadline: ContinuousClock.Instant) async throws -> UInt64 {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard !closed else { throw EmbeddedBrowserSession.Failure.tabClosed }
            if revision != expected || ContinuousClock.now >= deadline { return revision }
            return try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let timeout = Task {
                    do {
                        // Callers choose the absolute deadline, including any
                        // required quiet interval; avoid extra timer leeway.
                        try await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous)
                        self.complete(id, cancelled: false)
                    } catch { }
                }
                waiters[id] = Waiter(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.complete(id, cancelled: true) }
        }
    }

    private func complete(_ id: UUID, cancelled: Bool) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        if cancelled { waiter.continuation.resume(throwing: CancellationError()) }
        else { waiter.continuation.resume(returning: revision) }
    }
}

@MainActor
private final class EmbeddedBrowserDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    private static let policyLog = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "EmbeddedBrowserPolicy")
    private weak var session: EmbeddedBrowserSession?
    private let tabID: UUID
    private var cacheAdmission: (id: UUID, task: Task<Void, Never>)?
    let filePicker = BrowserFilePicker()

    init(session: EmbeddedBrowserSession, tabID: UUID) { self.session = session; self.tabID = tabID }

    func invalidate() {
        cancelCacheAdmission()
        session = nil
        filePicker.cancel()
    }

    func cancelCacheAdmission() {
        cacheAdmission?.task.cancel()
        cacheAdmission = nil
    }

    private func admitCacheIdentity(_ url: URL, view: WKWebView,
                                    completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        cancelCacheAdmission()
        guard session?.needsCacheIdentityAdmission(view, url: url) == true else { completion(true); return }
        let id = UUID()
        let task = Task { @MainActor [weak self, weak view] in
            guard let self, let view, let session = self.session else { completion(false); return }
            let outcome = await session.admitCacheIdentity(view, tabID: self.tabID, url: url, until: .now + .seconds(5))
            if self.cacheAdmission?.id == id { self.cacheAdmission = nil }
            // Every policy callback resolves once, including cancellation. A
            // late native clear only releases a new request, never this one.
            completion(outcome == .allowed && !Task.isCancelled)
        }
        cacheAdmission = (id, task)
    }

    private func deny(_ message: String, view: WKWebView) {
        guard session?.owns(view, tabID: tabID) == true else { return }
        session?.report(message, tabID: tabID)
    }

    private func admitChatGPT(_ url: URL, view: WKWebView,
                             completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard url.host?.lowercased() == "chatgpt.com" else { completion(true); return }
        guard let session, let ticket = session.beginChatGPTNavigationAdmission(view, tabID: tabID, url: url) else {
            completion(false); return
        }
        Task { @MainActor [weak self, weak view] in
            guard let self, let view, let session = self.session else { completion(false); return }
            let permitted = await session.admitChatGPTNavigation(view, tabID: self.tabID, url: url, admission: ticket)
            if !permitted { self.deny("The previous ChatGPT browser operation is still closing. No navigation was replayed.", view: view) }
            completion(permitted)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard session?.owns(webView, tabID: tabID) == true else { decisionHandler(.cancel); return }
        #if KOLMOGOR_CHATGPT_BROWSER
        if session?.interceptPhoneSignIn(navigationAction, view: webView, tabID: tabID) == true {
            decisionHandler(.cancel)
            return
        }
        #endif
        if session?.openModifiedLink(navigationAction, from: webView, tabID: tabID) == true {
            decisionHandler(.cancel)
            return
        }
        session?.observeGeminiNavigationRequest(navigationAction.request,
            isMainFrame: navigationAction.targetFrame?.isMainFrame == true, view: webView, tabID: tabID)
        if navigationAction.targetFrame?.isMainFrame ?? true {
            cancelCacheAdmission()
            session?.invalidateChatRootRequest(webView, tabID: tabID)
        }
        if navigationAction.shouldPerformDownload {
            guard let session, session.canPerformDownload(view: webView, tabID: tabID) else {
                if session?.isHumanFacingTab(view: webView, tabID: tabID) == true {
                    deny("Downloads are not available on this tab.", view: webView)
                }
                decisionHandler(.cancel)
                return
            }
            do {
                guard let url = navigationAction.request.url else { throw EmbeddedBrowserURLPolicy.Rejection.invalidAddress }
                let pageURL = session.downloadPageURL(view: webView, tabID: tabID)
                try EmbeddedBrowserURLPolicy.validateDownload(url, from: pageURL)
                if navigationAction.targetFrame?.isMainFrame ?? true {
                    session.markConvertedNavigationToDownload(view: webView, tabID: tabID)
                }
                decisionHandler(.download)
            } catch {
                deny(error.localizedDescription, view: webView)
                decisionHandler(.cancel)
            }
            return
        }
        do {
            guard let url = navigationAction.request.url else { throw EmbeddedBrowserURLPolicy.Rejection.invalidAddress }
            try EmbeddedBrowserURLPolicy.validateNavigation(url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true, mainDocumentURL: webView.url)
            if navigationAction.targetFrame?.isMainFrame == true {
                session?.recordMainRequest(navigationAction.request, view: webView, tabID: tabID)
            }
            if navigationAction.targetFrame?.isMainFrame ?? true {
                session?.protectPendingConversation(webView, tabID: tabID, url: url)
            }
            if navigationAction.targetFrame?.isMainFrame ?? true {
                admitCacheIdentity(url, view: webView) { [weak self, weak webView] permitted in
                    guard permitted, let self, let webView else { decisionHandler(.cancel); return }
                    self.admitChatGPT(url, view: webView) { allowed in
                        if allowed { self.session?.noteAllowedChatRootRequest(navigationAction, view: webView, tabID: self.tabID) }
                        decisionHandler(allowed ? .allow : .cancel)
                    }
                }
            } else { decisionHandler(.allow) }
        } catch {
            let kind = EmbeddedBrowserURLPolicy.diagnosticAddressKind(navigationAction.request.url)
            let target = navigationAction.targetFrame.map { $0.isMainFrame ? "main" : "subframe" } ?? "new_window"
            Self.policyLog.error("navigationRejected addressKind=\(kind, privacy: .public) target=\(target, privacy: .public)")
            deny(error.localizedDescription, view: webView)
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        guard session?.owns(webView, tabID: tabID) == true else { decisionHandler(.cancel); return }
        let disposition = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let wantsDownload = !navigationResponse.canShowMIMEType || EmbeddedBrowserURLPolicy.isAttachmentDisposition(disposition)
        if wantsDownload {
            guard let session, session.canPerformDownload(view: webView, tabID: tabID) else {
                if session?.isHumanFacingTab(view: webView, tabID: tabID) == true {
                    deny("Downloads are not available on this tab.", view: webView)
                }
                decisionHandler(.cancel)
                return
            }
            do {
                guard let url = navigationResponse.response.url else { throw EmbeddedBrowserURLPolicy.Rejection.invalidAddress }
                let pageURL = session.downloadPageURL(view: webView, tabID: tabID)
                try EmbeddedBrowserURLPolicy.validateDownload(url, from: pageURL)
                if navigationResponse.isForMainFrame {
                    session.markConvertedNavigationToDownload(view: webView, tabID: tabID)
                }
                decisionHandler(.download)
            } catch {
                deny(error.localizedDescription, view: webView)
                decisionHandler(.cancel)
            }
            return
        }
        do {
            guard let url = navigationResponse.response.url else { throw EmbeddedBrowserURLPolicy.Rejection.invalidAddress }
            try EmbeddedBrowserURLPolicy.validateNavigation(url,
                isMainFrame: navigationResponse.isForMainFrame, mainDocumentURL: webView.url)
            if navigationResponse.isForMainFrame {
                session?.observeGeminiNavigationResponse(navigationResponse.response, isMainFrame: true,
                                                         view: webView, tabID: tabID)
                session?.protectPendingConversation(webView, tabID: tabID, url: url)
            }
        } catch {
            deny(error.localizedDescription, view: webView)
            decisionHandler(.cancel)
            return
        }
        if navigationResponse.isForMainFrame, let url = navigationResponse.response.url {
            session?.recordMainResponse(navigationResponse.response, view: webView, tabID: tabID)
            session?.recordGeminiRecoveryHTTPFailure(navigationResponse.response, isMainFrame: true,
                                                     view: webView, tabID: tabID)
            guard let session, let site = session.revalidationSite(navigationResponse.response, view: webView, tabID: tabID) else {
                admitChatGPT(url, view: webView) { decisionHandler($0 ? .allow : .cancel) }
                return
            }
            cancelCacheAdmission()
            let id = UUID()
            let task = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, !Task.isCancelled else { decisionHandler(.cancel); return }
                await session.revalidation.prepare(site, in: webView.configuration.websiteDataStore)
                guard !Task.isCancelled, self.cacheAdmission?.id == id,
                      session.owns(webView, tabID: self.tabID) else { decisionHandler(.cancel); return }
                self.cacheAdmission = nil
                self.admitChatGPT(url, view: webView) { decisionHandler($0 ? .allow : .cancel) }
            }
            cacheAdmission = (id, task)
        } else { decisionHandler(.allow) }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        session?.started(webView, navigation: navigation, tabID: tabID)
    }
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        session?.serverRedirected(webView, navigation: navigation, tabID: tabID)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        session?.committed(webView, navigation: navigation, tabID: tabID)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        session?.completed(webView, navigation: navigation, tabID: tabID)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        session?.completed(webView, navigation: navigation, tabID: tabID, error: error)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        session?.completed(webView, navigation: navigation, tabID: tabID, error: error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { session?.terminated(webView, tabID: tabID) }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        guard let session, session.owns(webView, tabID: tabID) else {
            download.cancel { _ in }
            return
        }
        session.admitDownload(download, from: webView, tabID: tabID)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        guard let session, session.owns(webView, tabID: tabID) else {
            download.cancel { _ in }
            return
        }
        session.admitDownload(download, from: webView, tabID: tabID)
    }

    // WebKit's PDF toolbar delivers the displayed bytes via this optional macOS
    // WKUIDelegate SPI, outside WKDownload. Never replay an authenticated URL or POST.
    @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
    func webView(_ webView: WKWebView, saveDataToFile data: Data?, suggestedFilename: String?,
                 mimeType: String?, originatingURL: URL?) {
        guard let session, session.canPerformDownload(view: webView, tabID: tabID),
              session.interactiveFileDocument(view: webView, tabID: tabID) != nil,
              let pageURL = webView.url, mimeType?.lowercased() == "application/pdf" else { return }
        session.downloads.saveDisplayedPDF(data, suggestedFilename: suggestedFilename,
                                           originatingURL: originatingURL, pageURL: pageURL)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        session?.createPopup(from: webView, tabID: tabID, configuration: configuration,
                             request: navigationAction.request)
    }

    func webViewDidClose(_ webView: WKWebView) { session?.closePopup(webView, tabID: tabID) }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        deny("Camera and microphone access are not enabled for this browser.", view: webView)
        decisionHandler(.deny)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        let site = frame.securityOrigin
        guard let session, frame.webView === webView, let window = webView.window,
              let document = session.interactiveFileDocument(view: webView, tabID: tabID),
              let origin = BrowserFilePicker.origin(scheme: site.protocol, host: site.host, port: site.port) else {
            completionHandler(nil)
            return
        }
        filePicker.choose(in: window, origin: origin, multiple: parameters.allowsMultipleSelection,
                          directories: parameters.allowsDirectories, present: session.presentFilePicker,
                          stillCurrent: { [weak self, weak webView, weak window] in
            guard let self, let webView, let window, webView.window === window else { return false }
            return self.session?.interactiveFileDocument(view: webView, tabID: self.tabID) == document
        }, reply: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        deny("A page alert was dismissed. This browser does not open modal page dialogs.", view: webView)
        completionHandler()
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        deny("A page confirmation was declined. This browser does not open modal page dialogs.", view: webView)
        completionHandler(false)
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        deny("A page input dialog was declined. No input was submitted.", view: webView)
        completionHandler(nil)
    }
}
