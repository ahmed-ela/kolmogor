import AppKit
import Combine
import Foundation
import WebKit

@MainActor
final class WebBridge: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    static let quotaHandler = "agentCLIUsage"
    static let handlerName = "localCodex"
    static var diagnosticsEnabled: Bool {
        ProcessInfo.processInfo.environment["COMPUTA_WEBUI_DIAGNOSTICS"] == "1"
    }
    static let diagnosticBootstrapScript = """
    window.addEventListener('error', event => {
      window.webkit.messageHandlers.localCodex.postMessage({
        action: 'webClientFailure', kind: event.error?.name || 'ResourceError',
        line: Number(event.lineno || 0)
      });
    }, true);
    window.addEventListener('unhandledrejection', event => {
      window.webkit.messageHandlers.localCodex.postMessage({
        action: 'webClientFailure', kind: event.reason?.name || 'PromiseRejection', line: 0
      });
    });
    """

    private weak var state: AppState?
    private let windowTabs: WorkspaceTabs
    private weak var webView: WKWebView?
    private var latestSnapshot: WebUISnapshot?
    private var lastDeliveredSnapshot: WebUISnapshot?
    private var nextRevision: UInt64 = 0
    private var replySubscription: AnyCancellable?
    private var dictationLevelSubscription: AnyCancellable?
    private var dictationLevelInFlight = false
    private var dictationStreamSubscription: AnyCancellable?
    private var dictationStreamInFlight = false
    private var pendingDictationStreamEvents: [VoiceDictationLiveEvent] = []
    private var inFlight = false
    private var fullPending = false
    private var pendingAppend: (task: String, item: String, offset: Int, text: String)?
    var onComposerReady: ((UUID) -> Void)?
    var onThreadTitleBounds: ((String, CGRect?) -> Void)?
    private var pageIsReady = false
    private let consumeLauncherChat: (String, UUID) -> Bool
    private let showAccessModeSettings: () -> Void
    private let openPrivacySettings: (URL) -> Bool

    static let screenRecordingSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"
    )!
    static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
    )!
    static let microphoneSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"
    )!
    static let systemSettingsAppURL = URL(fileURLWithPath: "/System/Applications/System Settings.app")

    init(
        state: AppState,
        window: WorkspaceTabs? = nil,
        openPrivacySettings: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        consumeLauncherChat: @escaping (String, UUID) -> Bool = { _, _ in false },
        showAccessModeSettings: @escaping () -> Void = {}
    ) {
        self.state = state
        windowTabs = window ?? state.workspaceTabs
        self.consumeLauncherChat = consumeLauncherChat
        self.showAccessModeSettings = showAccessModeSettings
        self.openPrivacySettings = openPrivacySettings
        super.init()
        replySubscription = state.replyAppends.sink { [weak self] append in self?.receive(append) }
        dictationLevelSubscription = state.voiceDictation.levels.sink { [weak self] level in
            self?.receiveDictationLevel(level)
        }
        dictationStreamSubscription = state.voiceDictation.liveEvents.sink { [weak self] event in
            self?.receiveDictationStreamEvent(event)
        }
    }

    private static func workspaceTab(_ value: Any?) -> WorkspaceTabID? {
        guard let fields = value as? [String: String], let id = fields["id"],
              let kind = WorkspaceTabID.Kind(rawValue: fields["kind"] ?? "") else { return nil }
        return .init(kind: kind, id: id)
    }

    var presentTabMenu: (NSMenu) -> Void = { $0.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }
    var presentSpaceNameSheet: (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = {
        $0.beginSheetModal(for: $1, completionHandler: $2)
    }

    private func spaceItem(_ title: String, _ payload: Any) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(chooseSpace(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = payload
        return item
    }

    private func spacesMenu() -> NSMenu {
        let menu = NSMenu(title: "Spaces")
        for space in windowTabs.spaces {
            let item = spaceItem(space.name, space.id)
            item.state = space.id == windowTabs.activeSpace.id ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let current = windowTabs.activeSpace.id
        menu.addItem(spaceItem("New Space…", ("new", current)))
        menu.addItem(spaceItem("Rename Space…", ("rename", current)))
        if windowTabs.activeIndex != 0 && windowTabs.visibleOrder.isEmpty && windowTabs.newAgentDraft == nil {
            menu.addItem(spaceItem("Remove Empty Space", ("remove", current)))
        }
        return menu
    }

    @objc private func chooseSpace(_ item: NSMenuItem) {
        guard let state else { return }
        state.workspaceWindows.withWindow(windowTabs) {
            guard state.canChangeSpace else { return }
            if let id = item.representedObject as? UUID { state.selectSpace(id); return }
            if let (tab, space) = item.representedObject as? (WorkspaceTabID, UUID) {
                state.moveTab(tab, toSpace: space); return
            }
            let initial = windowTabs.activeSpace
            guard let (operation, source) = item.representedObject as? (String, UUID), initial.id == source else { return }
            if operation == "remove" { state.removeEmptySpace(initial.id); return }
            let rename = operation == "rename"
            guard let window = webView?.window, window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = rename ? "Rename Space" : "New Space"
            alert.informativeText = "A space keeps a set of agents and browser tabs together."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            field.placeholderString = "e.g. Research"
            field.setAccessibilityLabel("Space name")
            field.stringValue = rename ? initial.name : ""
            alert.accessoryView = field
            alert.addButton(withTitle: rename ? "Rename" : "Create")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            @MainActor func present() {
                guard state.workspaceWindows.withWindow(windowTabs, { state.canChangeSpace && windowTabs.activeSpace.id == initial.id }),
                      window.attachedSheet == nil else { return }
                presentSpaceNameSheet(alert, window) { [weak self, weak state] response in
                    guard response == .alertFirstButtonReturn, let self, let state else { return }
                    state.workspaceWindows.withWindow(self.windowTabs) {
                        guard state.canChangeSpace, self.windowTabs.activeSpace.id == initial.id else { return }
                        guard let name = state.validSpaceName(field.stringValue, excluding: rename ? initial.id : nil) else {
                            alert.informativeText = "Choose a unique name between 1 and 48 characters."
                            DispatchQueue.main.async { present() }
                            return
                        }
                        if rename { state.renameSpace(initial.id, to: name) }
                        else { state.createSpace(named: name) }
                    }
                }
            }
            present()
        }
    }

    private func tabMenu(for tab: WorkspaceTabID) -> NSMenu {
        let menu = NSMenu()
        guard let state, let view = webView, view.window != nil else { return menu }
        if windowTabs.spacesEnabled && windowTabs.spaces.count > 1 && (windowTabs.visibleOrder.contains(tab) ||
            (windowTabs.activeIndex == 0 && tab.kind == .agent && state.workspaceWindows.owner(of: tab) == nil && state.tasks.contains(where: { $0.id == tab.id }))) {
            let entry = NSMenuItem(title: "Move to Space", action: nil, keyEquivalent: "")
            let destinations = NSMenu()
            for space in windowTabs.spaces where space.id != windowTabs.activeSpace.id {
                destinations.addItem(spaceItem(space.name, (tab, space.id)))
            }
            entry.submenu = destinations
            menu.addItem(entry)
            menu.addItem(.separator())
        }
        if tab.kind == .agent && !state.mixesBrowserTabsInSidebar {
            let changeAvatar = menu.addItem(withTitle: "Change Avatar…", action: #selector(chooseChangeAvatarAction(_:)), keyEquivalent: "")
            changeAvatar.target = self
            changeAvatar.representedObject = tab.id
            if state.agentAvatarWebURL(for: tab.id) != nil {
                let removeAvatar = menu.addItem(withTitle: "Remove Avatar", action: #selector(chooseRemoveAvatarAction(_:)), keyEquivalent: "")
                removeAvatar.target = self
                removeAvatar.representedObject = tab.id
            }
            menu.addItem(.separator())
            let deleteItem = menu.addItem(withTitle: "Delete Agent", action: #selector(chooseDeleteAgentAction(_:)), keyEquivalent: "")
            deleteItem.target = self
            deleteItem.representedObject = tab.id
            return menu
        }
        let pinned = windowTabs.pinnedTabs.contains(tab)
        let page = state.browserSession.workspaceBrowserTabs.first { .browser($0.workspaceID) == tab }
        let title = pinned ? "Unpin Tab" : (page?.pinIsTemporary == true ? "Pin Tab for This Session" : "Pin Tab")
        let item = menu.addItem(withTitle: title, action: #selector(choosePinAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = (tab, !pinned)
        return menu
    }

    @objc private func choosePinAction(_ item: NSMenuItem) {
        guard let (tab, pinned) = item.representedObject as? (WorkspaceTabID, Bool) else { return }
        setPinned(tab, pinned: pinned)
    }

    @objc private func chooseChangeAvatarAction(_ item: NSMenuItem) {
        guard let state, !windowTabs.isClosed, let id = item.representedObject as? String else { return }
        state.workspaceWindows.withWindow(windowTabs) {
            state.pickAgentAvatar(for: id, in: webView?.window)
        }
    }

    @objc private func chooseRemoveAvatarAction(_ item: NSMenuItem) {
        guard let state, !windowTabs.isClosed, let id = item.representedObject as? String else { return }
        state.workspaceWindows.withWindow(windowTabs) {
            _ = try? state.deleteAgentAvatar(id: id)
        }
    }

    @objc private func chooseDeleteAgentAction(_ item: NSMenuItem) {
        guard let state, !windowTabs.isClosed, let id = item.representedObject as? String else { return }
        state.workspaceWindows.withWindow(windowTabs) {
            _ = try? state.deleteAgent(id: id)
        }
    }

    private func setPinned(_ tab: WorkspaceTabID, pinned: Bool) {
        guard let state, !windowTabs.isClosed else { return }
        state.workspaceWindows.withWindow(windowTabs) {
            state.setWorkspaceTabPinned(tab, pinned: pinned)
        }
    }

    func attach(webView: WKWebView) {
        self.webView = webView
        Self.diagnostic("attached frame=\(webView.frame) bounds=\(webView.bounds) safeArea=\(webView.safeAreaInsets)")
    }

    func update(snapshot baseSnapshot: WebUISnapshot) {
        var contentSnapshot = baseSnapshot
        contentSnapshot.revision = 0

        guard latestSnapshot != contentSnapshot else { return }
        latestSnapshot = contentSnapshot
        Self.diagnostic("snapshot revision=\(nextRevision) tasks=\(contentSnapshot.tasks.count) ready=\(pageIsReady)")
        pushLatestSnapshotIfReady()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let state, !windowTabs.isClosed else { return }
        state.workspaceWindows.withWindow(windowTabs) { receive(message) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard message.name == Self.quotaHandler, message.frameInfo.isMainFrame,
              message.webView === webView, WebUIResourceLocator.contains(webView?.url),
              let state, let body = message.body as? [String: Any],
              let action = body["action"] as? String else { replyHandler(nil, "Unavailable quota request."); return }
        guard action == "readCLIUsage", Set(body.keys).isSubset(of: ["action", "model", "taskID"]) else {
            replyHandler(nil, "Unsupported quota request.")
            return
        }
        guard !windowTabs.isClosed, !state.approvalGateBlocksInteraction, let expected = body["model"] as? String
        else { replyHandler(nil, "Usage unavailable."); return }
        let selected: String?
        var directory: String?
        if let id = body["taskID"] as? String {
            let task = state.workspaceWindows.withWindow(windowTabs) { state.selectedTask }
            selected = task?.id == id ? task?.model : nil
            if let path = task?.workspace, path.hasPrefix("/") { directory = path }
            else if UUID(uuidString: id) != nil {
                // ProviderCLIChats uses this app-owned workspace when no project was picked.
                directory = URL(fileURLWithPath: CodexAppServerRuntime.Configuration.localQwen.codexHomePath)
                    .appendingPathComponent("ProviderCLIChats/Workspaces/" + id).path
            }
        } else {
            selected = state.defaultModel
            directory = URL(fileURLWithPath: CodexAppServerRuntime.Configuration.localQwen.codexHomePath)
                .appendingPathComponent("ProviderCLIChats/Discovery").path
        }
        guard expected == selected, InstalledCodexCLI.slug(expected) != nil || ProviderCLI(modelID: expected) != nil
        else { replyHandler(nil, "Model selection changed."); return }
        Task {
            do {
                let buckets = try await state.readSelectedCLIQuota(expected, directory: directory)
                replyHandler(try JSONSerialization.jsonObject(with: JSONEncoder().encode(buckets)), nil)
            } catch { replyHandler(nil, "Usage unavailable.") }
        }
    }

    private func receive(_ message: WKScriptMessage) {
        guard message.name == Self.handlerName,
              message.frameInfo.isMainFrame,
              message.webView === webView,
              WebUIResourceLocator.contains(webView?.url)
        else {
            return
        }
        guard let body = message.body as? [String: Any] else { return }
        receive(body: body)
    }

    #if DEBUG
    func receiveForTesting(_ body: [String: Any]) {
        guard let state, !windowTabs.isClosed else { return }
        state.workspaceWindows.withWindow(windowTabs) { receive(body: body) }
    }
    #endif

    private func receive(body: [String: Any]) {
        guard let action = body["action"] as? String else { return }
        guard let state else { return }

        if let taskID = body["taskID"] as? String,
           let owner = state.workspaceWindows.owner(of: .agent(taskID)), owner !== windowTabs { return }
        switch action {
        case "acknowledgeDraftHandoff":
            guard let id = body["id"] as? String, windowTabs.draftHandoff?.id.uuidString == id else { return }
            windowTabs.draftHandoff = nil
        case "setComposerDraft":
            guard let id = body["taskID"] as? String, windowTabs.newAgentDraft?.task.id == id || windowTabs.order.contains(.agent(id)),
                  let text = body["text"] as? String, text.utf16.count <= 200_000 else { return }
            state.composerDrafts[id] = text.isEmpty ? nil : text
        case "beginWorkspaceTabDrag":
            guard let tab = Self.workspaceTab(body["tab"]), let webView else { return }
            state.windowHosting.beginTabDrag(tab, from: windowTabs, sidebar: webView)
        case "ready":
            pageIsReady = true
            lastDeliveredSnapshot = nil
            if let webView {
                Self.diagnostic("client ready frame=\(webView.frame) bounds=\(webView.bounds) safeArea=\(webView.safeAreaInsets)")
            }
            pushLatestSnapshotIfReady()
            pumpDictationStreamEvents()
            state.refreshWebsiteModelsIfNeeded()

        case "webClientFailure":
            guard Self.diagnosticsEnabled else { return }
            let reported = body["kind"] as? String ?? "UnknownError"
            let allowed = ["Error", "TypeError", "RangeError", "SyntaxError", "ReferenceError", "EvalError", "URIError", "AggregateError", "ResourceError", "PromiseRejection"]
            let kind = allowed.contains(reported) ? reported : "UnknownError"
            let line = body["line"] as? Int ?? 0
            Self.diagnostic("client failure kind=\(kind) line=\(line)")

        case "openBrowserAddress":
            guard let id = body["id"] as? String, id == state.primaryBrowserID?.uuidString,
                  !state.approvalGateBlocksInteraction, state.presentedSheet == nil else { return }
            BrowserAddressPalette.request(in: webView?.window)

        case "browserNavigation":
            guard !state.approvalGateBlocksInteraction, state.presentedSheet == nil,
                  let id = body["id"] as? String, id == state.primaryBrowserID?.uuidString,
                  let tab = state.displayedBrowserTab,
                  tab.workspaceID.uuidString == id else { return }
            let tabID = tab.id
            let session = state.browserSession
            switch body["command"] as? String {
            case "back" where tab.canGoBack: session.goBack(tabID: tabID)
            case "forward" where tab.canGoForward: session.goForward(tabID: tabID)
            case "reload" where !tab.isLoading: session.reload(tabID: tabID)
            case "stop" where tab.isLoading: session.stop(tabID: tabID)
            default: break
            }

        case "openTabLauncher":
            WorkspaceTabLauncher.request(in: webView?.window)

        case "launcherChatReady":
            guard let id = body["taskID"] as? String, let raw = body["requestID"] as? String,
                  let request = UUID(uuidString: raw), consumeLauncherChat(id, request), let webView else { return }
            if webView.window?.makeFirstResponder(webView) == true { onComposerReady?(request) }

        case "closeConversationFind":
            guard let request = windowTabs.conversationFind, request.taskID == body["taskID"] as? String,
                  let raw = body["requestID"] as? String, UUID(uuidString: raw) == request.id else { return }
            windowTabs.conversationFind = nil

        case "newWorkspaceBrowserTab":
            state.newWorkspaceBrowserTab()

        case "showSpaces", "selectSpace":
            guard state.canChangeSpace, webView?.window?.attachedSheet == nil,
                  body["from"] as? String == windowTabs.activeSpace.id.uuidString else { return }
            if action == "showSpaces", Set(body.keys) == ["action", "from"], webView?.window != nil {
                presentTabMenu(spacesMenu())
            } else if action == "selectSpace", Set(body.keys) == ["action", "from", "id"],
                      let raw = body["id"] as? String, let id = UUID(uuidString: raw) {
                state.selectSpace(id)
            }

        case "selectWorkspaceTab", "closeWorkspaceTab", "moveWorkspaceTab", "setWorkspaceTabPinned", "showWorkspaceTabMenu":
            guard !state.approvalGateBlocksInteraction, state.presentedSheet == nil,
                  let tab = Self.workspaceTab(body["tab"]) else { return }
            let isSavedAgentMenu = action == "showWorkspaceTabMenu" && !state.mixesBrowserTabsInSidebar && tab.kind == .agent
                && (state.resolveAgentTask(id: tab.id) != nil || state.savedChats.contains { $0.id.lowercased() == tab.id.lowercased() })
            guard state.openWorkspaceTabs.contains(tab) || isSavedAgentMenu else { return }
            switch action {
            case "selectWorkspaceTab": state.selectWorkspaceTab(tab)
            case "closeWorkspaceTab": state.closeWorkspaceTab(tab)
            case "setWorkspaceTabPinned":
                if let pinned = body["pinned"] as? Bool { setPinned(tab, pinned: pinned) }
            case "showWorkspaceTabMenu":
                guard let view = webView, view.window != nil else { return }
                presentTabMenu(tabMenu(for: tab))
            default:
                guard let target = Self.workspaceTab(body["target"]), state.openWorkspaceTabs.contains(target) else { return }
                state.workspaceTabs.move(tab, to: target)
            }

        case "selectTask":
            guard let id = body["id"] as? String else { return }
            state.selectSidebarChat(id)

        case "acknowledgeTaskCompletion":
            // A rendered background web view is not evidence that the user
            // checked the answer. Bind acknowledgement to the exact completion
            // displayed in the active, unobscured conversation.
            guard Set(body.keys) == ["action", "taskID", "completionID"],
                  let taskID = body["taskID"] as? String,
                  let completionID = body["completionID"] as? String,
                  latestSnapshot?.canViewConversation == true,
                  NSApp.isActive, webView?.window?.isKeyWindow == true,
                  webView?.window?.isVisible == true,
                  webView?.isHiddenOrHasHiddenAncestor == false,
                  !state.isReviewPresented, state.presentedSheet == nil,
                  !state.isAPIProvidersPresented, !state.approvalGateBlocksInteraction
            else { return }
            state.acknowledgeTaskCompletion(taskID: taskID, completionID: completionID)

        case "selectEntry":
            guard let id = body["id"] as? String,
                  state.selectedTask?.entries.contains(where: { $0.id == id }) == true
            else { return }
            state.selectedEntryID = id

        case "startFresh":
            guard let id = body["taskID"] as? String else { return }
            state.startFresh(taskID: id)

        case "changeAgentMemory":
            guard let id = body["taskID"] as? String, let requestID = body["requestID"] as? String,
                  let rawScope = body["scope"] as? String, let scope = AgentMemoryStore.Scope(rawValue: rawScope),
                  let note = body["note"] as? String, let forget = body["forget"] as? Bool else { return }
            state.acceptMemoryChange(taskID: id, requestID: requestID, scope: scope, note: note, forget: forget, draft: body["draft"] as? String)

        case "threadTitleBounds":
            guard let id = body["taskID"] as? String else { return }
            if let rect = body["rect"] as? [String: CGFloat],
               let x = rect["x"], let y = rect["y"], let w = rect["width"], let h = rect["height"],
               x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0, h <= 64 {
                onThreadTitleBounds?(id, CGRect(x: x, y: y, width: w, height: h))
            } else {
                onThreadTitleBounds?(id, nil)
            }

        case "renameAgent":
            guard !state.approvalGateBlocksInteraction, state.presentedSheet == nil, !state.isAPIProvidersPresented,
                  let id = body["taskID"] as? String, let name = body["name"] as? String,
                  windowTabs.presentedTaskID == id || state.savedChatSelection?.id == id else { return }
            _ = try? state.renameAgent(id: id, name: name)

        case "saveAgentSettings":
            guard let id = body["taskID"] as? String, let name = body["name"] as? String,
                  let instructions = body["instructions"] as? String else { return }
            state.saveAgentSettings(taskID: id, name: name, instructions: instructions)

        case "pickAgentAvatar":
            guard !state.approvalGateBlocksInteraction, let id = body["taskID"] as? String else { return }
            state.pickAgentAvatar(for: id, in: webView?.window)

        case "deleteAgentAvatar":
            guard !state.approvalGateBlocksInteraction, let id = body["taskID"] as? String else { return }
            _ = try? state.deleteAgentAvatar(id: id)

        case "deleteAgent":
            guard !state.approvalGateBlocksInteraction, state.presentedSheet == nil,
                  let id = body["taskID"] as? String else { return }
            _ = try? state.deleteAgent(id: id)

        case "openAgentHistory":
            guard let id = body["taskID"] as? String, let conversation = body["conversationID"] as? String else { return }
            state.openAgentHistory(taskID: id, conversationID: conversation)

        case "createTask":
            state.presentNewAgent()

        case "prepareWebsiteModel":
            guard Set(body.keys) == ["action", "taskID"],
                  let taskID = body["taskID"] as? String, taskID == state.selectedTask?.id else { return }
            state.prepareWebsiteModel(taskID: taskID)

        case "refreshCodexCLIUsage":
            guard Set(body.keys) == ["action", "taskID"], let taskID = body["taskID"] as? String else { return }
            Task { await state.refreshCodexCLIUsage(taskID: taskID) }

        case "steerPrompt":
            guard Set(body.keys) == ["action", "taskID", "prompt", "requestID", "activityGroupID"],
                  let taskID = body["taskID"] as? String, let prompt = body["prompt"] as? String,
                  let requestID = body["requestID"] as? String,
                  let group = body["activityGroupID"] as? String else { return }
            _ = state.acceptPrompt(prompt: prompt, taskID: taskID, requestID: requestID, steeringInto: group)

        case "submitImagePrompt":
            guard let prompt = body["prompt"] as? String, let taskID = body["taskID"] as? String,
                  let modelID = body["modelID"] as? String, let requestID = body["requestID"] as? String,
                  let image = body["image"] as? String else { return }
            Task { await state.acceptImagePrompt(prompt: prompt, dataURL: image, taskID: taskID, modelID: modelID, requestID: requestID) }

        case "submitPrompt":
            guard let prompt = body["prompt"] as? String,
                  let taskID = body["taskID"] as? String,
                  let requestID = body["requestID"] as? String
            else { return }
            let profile = WebsiteDispatchProfile.begin(taskID: taskID,
                modelID: windowTabs.newAgentDraft.flatMap { $0.task.id == taskID ? $0.task.model : nil }
                    ?? state.tasks.first(where: { $0.id == taskID })?.model ?? "",
                requestID: requestID, origin: .webUI)
            profile?.mark(.bridgeReceived)
            WebsiteDispatchProfile.$current.withValue(profile) {
                _ = state.acceptPrompt(prompt: prompt, taskID: taskID, requestID: requestID)
            }

        case "beginQueueEdit", "setQueueEditDraft", "editQueuedPrompt", "cancelQueueEdit", "deleteQueuedPrompt", "moveQueuedPrompt", "sendQueuedPrompt", "steerQueuedPrompt":
            guard let taskID = body["taskID"] as? String,
                  let id = body["id"] as? String,
                  state.tasks.contains(where: { $0.id == taskID }) else { return }
            switch action {
            case "beginQueueEdit":
                state.beginQueueEdit(taskID: taskID, id: id)
            case "setQueueEditDraft":
                guard windowTabs.selectedTaskID == taskID, let text = body["text"] as? String else { return }
                state.updateQueueEditDraft(taskID: taskID, id: id, text: text)
            case "editQueuedPrompt":
                guard let prompt = body["prompt"] as? String else { return }
                state.editQueuedPrompt(taskID: taskID, id: id, prompt: prompt)
            case "cancelQueueEdit":
                state.cancelQueueEdit(taskID: taskID, id: id)
            case "deleteQueuedPrompt":
                state.deleteQueuedPrompt(taskID: taskID, id: id)
            case "moveQueuedPrompt":
                guard let before = body["beforeID"], before is String || before is NSNull else { return }
                state.moveQueuedPrompt(taskID: taskID, id: id, beforeID: before as? String)
            case "sendQueuedPrompt":
                state.requestSendQueuedPrompt(taskID: taskID, id: id)
            case "steerQueuedPrompt":
                state.requestSteerQueuedPrompt(taskID: taskID, id: id)
            default: break
            }

        case "continueInterruptedRequest":
            guard Set(body.keys) == ["action", "taskID", "turnID"], let taskID = body["taskID"] as? String,
                  let turnID = body["turnID"] as? String, state.manualRestartTurnID(for: taskID) == turnID else { return }
            Task { @MainActor [weak state] in await state?.continueInterruptedRequest(taskID: taskID, turnID: turnID) }

        case "leaveInterruptedQueuePaused":
            guard Set(body.keys) == ["action", "taskID", "token"], let taskID = body["taskID"] as? String,
                  let token = body["token"] as? String else { return }
            state.leaveInterruptedQueuePaused(taskID: taskID, token: token)

        case "resumeQueue":
            guard let taskID = body["taskID"] as? String,
                  state.tasks.contains(where: { $0.id == taskID }) else { return }
            Task { @MainActor [weak state] in await state?.resumeQueue(taskID: taskID) }

        case "retryWebsiteSessionCleanup":
            guard Set(body.keys) == ["action", "taskID"],
                  let taskID = body["taskID"] as? String else { return }
            state.requestWebsiteSessionCleanup(taskID: taskID)

        case "interruptTask":
            guard let taskID = body["taskID"] as? String,
                  state.tasks.contains(where: { $0.id == taskID && $0.status == .running })
            else { return }
            // Pause before yielding: completion cannot start a queued message
            // between receipt of Stop and the asynchronous interrupt operation.
            state.pauseQueue(taskID: taskID)
            Task { @MainActor [weak state] in
                await state?.interrupt(taskID: taskID)
            }

#if DEBUG
        case "toggleInspector":
            state.isInspectorPresented.toggle()
#endif

        case "setTaskSidebarCollapsed":
            guard !state.approvalGateBlocksInteraction, state.presentedSheet == nil,
                  let collapsed = body["collapsed"] as? Bool else { return }
            state.isTaskSidebarCollapsed = collapsed

        case "toggleBrowser":
            guard !state.approvalGateBlocksInteraction else { return }
            state.toggleWorkspaceBrowser()

        case "toggleReview":
            state.toggleReview()

        case "setReviewScope":
            guard let taskID = body["taskID"] as? String, let raw = body["scope"] as? String,
                  let scope = FileReviewScope(rawValue: raw) else { return }
            state.setReviewScope(scope, taskID: taskID)

        case "setReviewReference":
            guard let taskID = body["taskID"] as? String, let reference = body["reference"] as? String else { return }
            state.setReviewReference(reference, taskID: taskID)

        case "refreshReview":
            guard let taskID = body["taskID"] as? String else { return }
            state.requestReviewRefresh(taskID: taskID)

        case "reviewMutation":
            guard !state.approvalGateBlocksInteraction, let taskID = body["taskID"] as? String,
                  let snapshotID = body["snapshotID"] as? String, let raw = body["operation"] as? String,
                  let operation = FileReviewOperation(rawValue: raw), taskID == state.selectedTaskID,
                  state.review?.snapshot?.id == snapshotID, !state.isBusy(taskID: taskID) else { return }
            let fileID = body["fileID"] as? String
            let hunkID = body["hunkID"] as? String
            Task { @MainActor [weak state, weak self] in
                guard let state, let self else { return }
                if operation == .revert {
                    let target = fileID.flatMap { id in state.review?.snapshot?.files.first { $0.id == id }?.path } ?? "all displayed changes"
                    guard await self.confirmRevert(target: target, hunkOnly: hunkID != nil) else { return }
                }
                await state.mutateReview(taskID: taskID, snapshotID: snapshotID, operation: operation, fileID: fileID, hunkID: hunkID)
            }

        case "openReviewFile":
            guard let taskID = body["taskID"] as? String, let snapshotID = body["snapshotID"] as? String,
                  let fileID = body["fileID"] as? String else { return }
            Task { @MainActor [weak state] in
                guard let state else { return }
                do {
                    if let url = try await state.reviewFileURL(taskID: taskID, snapshotID: snapshotID, fileID: fileID) {
                        // An explicit text editor prevents executable file associations
                        // from turning an Open file action into program execution.
                        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                            configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
                    }
                } catch { state.reportReviewError(error.localizedDescription, taskID: taskID) }
            }

        case "chooseTaskWorkspace":
            guard let taskID = body["taskID"] as? String, taskID == state.selectedTaskID,
                  state.canChooseTaskWorkspace, !state.approvalGateBlocksInteraction else { return }
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Choose project"
            panel.message = "Choose the folder where this chat will read, edit and review code."
            panel.begin { [weak state] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in
                    do { try await state?.setTaskWorkspace(url, taskID: taskID) }
                    catch { state?.reportReviewError(error.localizedDescription, taskID: taskID) }
                }
            }

        case "showSettings":
            state.presentSettings()

        case "openWorkspaceAccount":
            guard Set(body.keys) == ["action"], state.presentedSheet == .settings,
                  !state.approvalGateBlocksInteraction else { return }
            WorkspaceAccountWindow.shared.open()

        case "signInWithGoogle":
            guard Set(body.keys) == ["action"], !state.approvalGateBlocksInteraction else { return }
            state.workspaceAccount.signInWithGoogle(anchor: webView?.window)

        case "cancelWorkspaceSignIn":
            guard Set(body.keys) == ["action"] else { return }
            state.workspaceAccount.cancelSignIn()

        case "signOutWorkspaceAccount":
            guard Set(body.keys) == ["action"], state.presentedSheet == .settings,
                  !state.approvalGateBlocksInteraction else { return }
            state.workspaceAccount.signOut()

        case "importChromeProfile":
            guard Set(body.keys) == ["action"], state.presentedSheet == .settings, !state.approvalGateBlocksInteraction else { return }
            guard let window = webView?.window else {
                state.chromeProfileImportStatus = "Reopen Settings in a Kolmogor window to import from Chrome."
                return
            }
            guard let profile = state.browserSession.workspaceProfileID, let library = ChromeProfileLibrary(profile: profile) else {
                state.chromeProfileImportStatus = "Open Settings in a window with a persistent browser profile to import from Chrome."
                return
            }
            Task { @MainActor in
                await ChromeProfileImport.run(in: window, state: state, root: state.chromeImportSourceRoot,
                                              library: library, vault: .forProfile(profile))
            }

        case "showAccessModeSettings":
            guard Set(body.keys) == ["action"], state.presentedSheet == .settings,
                  !state.approvalGateBlocksInteraction else { return }
            showAccessModeSettings()

        case "dismissSettings":
            state.presentedSheet = nil

        case "setBrowserTabLayout", "setBrowserRailBehavior":
            guard Set(body.keys) == ["action", "value"], state.presentedSheet == .settings,
                  !state.approvalGateBlocksInteraction, let value = body["value"] as? String else { return }
            switch (action, value) {
            case ("setBrowserTabLayout", "vertical"): state.usesVerticalBrowserTabs = true
            case ("setBrowserTabLayout", "horizontal"): state.usesVerticalBrowserTabs = false
            case ("setBrowserRailBehavior", "pinned"): state.keepsVerticalBrowserTabsExpanded = true
            case ("setBrowserRailBehavior", "hover"): state.keepsVerticalBrowserTabsExpanded = false
            default: return
            }

        case "setBrowserAddressPlacement":
            guard state.presentedSheet == .settings, !state.approvalGateBlocksInteraction,
                  let raw = body["value"] as? String, let placement = BrowserAddressPlacement(rawValue: raw) else { return }
            state.browserAddressPlacement = placement

        case "setAppearance":
            guard let value = body["value"] as? String,
                  let appearance = AppAppearance(rawValue: value)
            else { return }
            state.appearance = appearance

        case "setDefaultModel":
            guard let modelID = body["modelID"] as? String else { return }
            guard body["thinkingEffort"] == nil || body["thinkingEffort"] is String else { return }
            state.setDefaultModel(modelID, thinkingEffort: body["thinkingEffort"] as? String)

        case "refreshWebsiteModels":
            Task { @MainActor [weak self] in await self?.refreshWebsiteModels(body: body) }

        case "manageCLISetup":
            guard Set(body.keys) == ["action", "route", "operation"], let route = body["route"] as? String,
                  let operation = body["operation"] as? String else { return }
            state.manageCLISetup(route: route, operation: operation)

        case "connectModelProvider":
            guard Set(body.keys) == ["action", "route"], let route = body["route"] as? String else { return }
            state.connectModelProvider(route: route)

        case "showAPIProviders":
            guard Set(body.keys) == ["action"] else { return }
            state.presentAPIProviders()

        case "setTaskModel":
            guard let modelID = body["modelID"] as? String,
                  let taskID = body["taskID"] as? String
            else { return }
            guard body["thinkingEffort"] == nil || body["thinkingEffort"] is String else { return }
            state.setTaskModel(modelID, taskID: taskID, thinkingEffort: body["thinkingEffort"] as? String)

        case "setShowToolPayloads":
            guard let value = body["value"] as? Bool else { return }
            state.showToolPayloads = value

        case "refreshPermissions":
            state.refreshAutomationPermissions()

        case "requestAccessibilityPermission":
            guard Set(body.keys) == ["action"], state.presentedSheet == .settings else { return }
            requestAccessibilityPermission()

        case "revealRunningApp":
            guard Set(body.keys) == ["action"], state.presentedSheet == .settings,
                  !state.approvalGateBlocksInteraction else { return }
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])

        case "requestScreenRecordingPermission":
            requestScreenRecordingPermission()

        case "toggleVoiceDictation":
            guard !state.approvalGateBlocksInteraction, state.presentedSheet == nil,
                  let taskID = body["taskID"] as? String, !taskID.isEmpty else { return }
            state.voiceDictation.toggle(taskID: taskID)

        case "stopVoiceDictation":
            state.voiceDictation.stopAndTranscribe()

        case "cancelVoiceDictation":
            state.voiceDictation.cancel()

        case "acknowledgeDictationDelivery":
            guard let raw = body["id"] as? String, let id = UUID(uuidString: raw) else { return }
            state.voiceDictation.acknowledgeDelivery(id: id)

        case "clearVoiceDictationError":
            state.voiceDictation.clearError()

        case "openMicrophoneSettings":
            guard Set(body.keys) == ["action"], !state.approvalGateBlocksInteraction else { return }
            openPermissionPane(Self.microphoneSettingsURL)

        case "openWorkspaceAccountForDictation":
            guard Set(body.keys) == ["action"], !state.approvalGateBlocksInteraction else { return }
            state.workspaceAccount.signInWithGoogle(anchor: webView?.window)

        default:
            return
        }
    }

    private func confirmRevert(target: String, hunkOnly: Bool) async -> Bool {
        guard let window = webView?.window else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = hunkOnly ? "Revert this hunk?" : "Revert \(target)?"
        alert.informativeText = "This discards the displayed unstaged edits. Existing staged work is preserved. If the files changed since this review, Kolmogor will refuse and ask you to refresh."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Revert changes")
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0 == .alertSecondButtonReturn) }
        }
    }

    func refreshWebsiteModels(body: [String: Any]) async {
        guard body["action"] as? String == "refreshWebsiteModels" else { return }
        if Set(body.keys) == ["action"] {
            await state?.refreshWebsiteModels()
            return
        }
        guard Set(body.keys) == ["action", "provider"],
              let provider = body["provider"] as? String,
              WebsiteModelCatalog.discoveryProviders.contains(provider) else { return }
        await state?.refreshWebsiteModels(provider: provider)
    }

    /// Only the human-operated Settings action reaches this method. Opening
    /// System Settings does not change TCC authorization; the user must grant it.
    func requestAccessibilityPermission() {
        guard let state, !state.approvalGateBlocksInteraction else { return }
        state.requestAccessibilityPermission()
        if state.automationPermissions.accessibility == .notGranted { openPermissionPane(Self.accessibilitySettingsURL) }
    }

    func requestScreenRecordingPermission() {
        guard let state else { return }
        state.requestScreenRecordingPermission()
        guard state.automationPermissions.screenRecording == .notGranted else { return }
        openPermissionPane(Self.screenRecordingSettingsURL)
    }

    private func openPermissionPane(_ pane: URL) {
        if !openPrivacySettings(pane) { _ = openPrivacySettings(Self.systemSettingsAppURL) }
    }

    private func pushLatestSnapshotIfReady() {
        fullPending = true
        pendingAppend = nil
        pump()
    }

    private func receiveDictationLevel(_ level: Double) {
        guard pageIsReady, !dictationLevelInFlight, let webView else { return }
        let clamped = min(1.0, max(0.0, level))
        dictationLevelInFlight = true
        webView.callAsyncJavaScript(
            "window.__localCodexDictationLevel?.(level); return null",
            arguments: ["level": clamped],
            in: nil,
            in: .page
        ) { [weak self] _ in
            self?.dictationLevelInFlight = false
        }
    }

    private func receiveDictationStreamEvent(_ event: VoiceDictationLiveEvent) {
        if event.kind == .partial,
           let last = pendingDictationStreamEvents.last,
           last.kind == .partial,
           last.sessionID == event.sessionID {
            pendingDictationStreamEvents[pendingDictationStreamEvents.count - 1] = event
        } else {
            if pendingDictationStreamEvents.count >= 32 {
                pendingDictationStreamEvents.removeFirst()
            }
            pendingDictationStreamEvents.append(event)
        }
        pumpDictationStreamEvents()
    }

    private func pumpDictationStreamEvents() {
        guard pageIsReady, !dictationStreamInFlight, let webView,
              !pendingDictationStreamEvents.isEmpty else { return }
        let event = pendingDictationStreamEvents.removeFirst()
        dictationStreamInFlight = true
        var payload: [String: Any] = [
            "kind": event.kind.rawValue,
            "sessionID": event.sessionID.uuidString,
            "taskID": event.taskID,
        ]
        if let text = event.text {
            payload["text"] = text
        }
        webView.callAsyncJavaScript(
            "window.__localCodexDictationStream?.(event); return null",
            arguments: ["event": payload],
            in: nil,
            in: .page
        ) { [weak self] _ in
            self?.dictationStreamInFlight = false
            self?.pumpDictationStreamEvents()
        }
    }

    private func receive(_ append: AppState.ReplyAppend) {
        guard pageIsReady, !fullPending, let latestSnapshot, latestSnapshot.selectedTaskID == append.task,
              let entries = latestSnapshot.tasks.first(where: { $0.id == append.task })?.entries,
              entries.indices.contains(append.index), entries[append.index].id == append.item,
              entries[append.index].isStreaming else { return }
        if let pending = pendingAppend {
            guard pending.item == append.item, pending.task == append.task,
                  pending.offset + pending.text.utf8.count == append.offset else { pushLatestSnapshotIfReady(); return }
            pendingAppend?.text.append(contentsOf: append.text)
        } else { pendingAppend = (append.task, append.item, append.offset, append.text) }
        pump()
    }

    // One WK IPC in flight per window. During backpressure adjacent chunks
    // concatenate; an authoritative snapshot supersedes all pending chunks.
    private func pump() {
        guard !inFlight, pageIsReady, let webView else { return }
        if !fullPending {
            guard let p = pendingAppend else { return }
            pendingAppend = nil
            inFlight = true
            webView.callAsyncJavaScript("return window.__localCodexAppendReply?.(rev, task, item, offset, text) === true",
                arguments: ["rev": nextRevision, "task": p.task, "item": p.item, "offset": p.offset, "text": p.text],
                in: nil, in: .page) { [weak self] result in
                    guard let self else { return }
                    self.inFlight = false
                    if (try? result.get()) as? Bool != true { self.fullPending = true }
                    self.pump()
                }
            return
        }
        guard var snapshot = latestSnapshot else { return }
        fullPending = false
        pendingAppend = nil
        // A shell may become ready or resume after the last structural edit.
        // Hydrate from the same canonical buffer used for finalization and recovery.
        if let id = snapshot.selectedTaskID, let i = snapshot.tasks.firstIndex(where: { $0.id == id }),
           let live = state?.tasks.first(where: { $0.id == id })?.entries {
            for j in snapshot.tasks[i].entries.indices where snapshot.tasks[i].entries[j].isStreaming {
                if live.indices.contains(j), live[j].isStreaming, live[j].id == snapshot.tasks[i].entries[j].id {
                    snapshot.tasks[i].entries[j].body = live[j].body
                }
            }
        }
        nextRevision &+= 1
        snapshot.revision = nextRevision
        snapshot.nativeSidebarControls = webView.window?.styleMask.contains(.titled) == true
        do {
            if let previous = lastDeliveredSnapshot,
               let patch = WebSnapshotPatch.make(from: previous, to: snapshot) {
                let data = try JSONEncoder().encode(patch)
                inFlight = true
                webView.callAsyncJavaScript(
                    "return window.__localCodexPatchState?.(JSON.parse(json)) === true",
                    arguments: ["json": String(decoding: data, as: UTF8.self)],
                    in: nil,
                    in: .page
                ) { [weak self] result in
                    guard let self else { return }
                    self.inFlight = false
                    if (try? result.get()) as? Bool == true {
                        self.lastDeliveredSnapshot = snapshot
                    } else {
                        self.lastDeliveredSnapshot = nil
                        self.fullPending = true
                    }
                    self.pump()
                    guard Self.diagnosticsEnabled else { return }
                    if case .failure(let error) = result {
                        let value = error as NSError
                        Self.diagnostic("patch failed domain=\(value.domain) code=\(value.code)")
                    }
                }
                return
            }
            let data = try JSONEncoder().encode(snapshot)
            inFlight = true
            webView.callAsyncJavaScript(
                "window.__localCodexReceiveState?.(JSON.parse(json))",
                arguments: ["json": String(decoding: data, as: UTF8.self)],
                in: nil,
                in: .page
            ) { [weak self] result in
                guard let self else { return }
                self.inFlight = false
                if case .success = result {
                    self.lastDeliveredSnapshot = snapshot
                } else {
                    self.lastDeliveredSnapshot = nil
                }
                self.pump()
                guard Self.diagnosticsEnabled else { return }
                switch result {
                case .success: Self.diagnostic("snapshot applied revision=\(snapshot.revision)")
                case .failure(let error):
                    let value = error as NSError
                    Self.diagnostic("snapshot failed domain=\(value.domain) code=\(value.code)")
                }
                self.diagnosePage(webView)
            }
        } catch {
            assertionFailure("Could not send the Kolmogor web snapshot: \(error)")
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Self.diagnostic("navigation finished trusted=\(WebUIResourceLocator.contains(webView.url)) frame=\(webView.frame) bounds=\(webView.bounds) safeArea=\(webView.safeAreaInsets)")
        diagnosePage(webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let value = error as NSError
        Self.diagnostic("navigation failed domain=\(value.domain) code=\(value.code)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let value = error as NSError
        Self.diagnostic("provisional navigation failed domain=\(value.domain) code=\(value.code)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Self.diagnostic("web content process terminated")
    }

    private func diagnosePage(_ webView: WKWebView) {
        guard Self.diagnosticsEnabled else { return }
        webView.evaluateJavaScript("JSON.stringify({ready:document.readyState,rootNodes:document.getElementById('root')?.childNodes.length || 0,rootTextLength:document.getElementById('root')?.innerText.length || 0,appShell:!!document.querySelector('.app-shell'),receiver:typeof window.__localCodexReceiveState,width:innerWidth,height:innerHeight})") { value, error in
            if let value = value as? String { Self.diagnostic("page \(value)") }
            else if let error {
                let value = error as NSError
                Self.diagnostic("page probe failed domain=\(value.domain) code=\(value.code)")
            }
        }
    }

    private static func diagnostic(_ message: String) {
        guard diagnosticsEnabled else { return }
        NSLog("ComputaWebUI %@", message)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }

        if WebUIResourceLocator.contains(url) {
            return .allow
        }

        if url.scheme == "about" {
            return .allow
        }

        if ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           navigationAction.navigationType == .linkActivated,
           navigationAction.sourceFrame.isMainFrame, WebUIResourceLocator.contains(webView.url) {
            state?.newWorkspaceBrowserTab(url: url)
        }
        return .cancel
    }
}
