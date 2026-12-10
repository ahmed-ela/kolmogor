import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppState {
    struct AgentManagementSummary: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let title: String
        let instructions: String
        let status: String
        let hasCustomAvatar: Bool
        let avatarPath: String?
        let isCurrent: Bool
        let updatedAt: TimeInterval

        enum CodingKeys: String, CodingKey {
            case id, name, title, instructions, status
            case hasCustomAvatar = "has_custom_avatar"
            case avatarPath = "avatar_path"
            case isCurrent = "is_current"
            case updatedAt = "updated_at"
        }
    }

    enum AgentManagementError: LocalizedError, Equatable {
        case notFound(String)
        case invalidName
        case instructionsTooLong
        case cannotStartFresh(String)
        case unavailable

        var errorDescription: String? {
            switch self {
            case .notFound(let id): "Agent not found: \(id)."
            case .invalidName: "Agent name must be a non-empty single line up to 256 bytes."
            case .instructionsTooLong: "Agent instructions must be 4096 bytes or fewer."
            case .cannotStartFresh(let detail): detail
            case .unavailable: "Agent management is unavailable while shutting down or awaiting approval."
            }
        }
    }

    func agentAvatarWebURL(for id: String) -> String? {
        if let task = resolveAgentTask(id: id), let file = workspaceTabs.agent(for: task)?.avatarFile {
            return AgentAvatarStore.webURL(forFilename: file)
        }
        if let file = workspaceTabs.agent(forKey: id)?.avatarFile {
            return AgentAvatarStore.webURL(forFilename: file)
        }
        return nil
    }

    func agentAvatarWebURL(for task: AgentTask) -> String? {
        guard let file = workspaceTabs.agent(for: task)?.avatarFile else { return nil }
        return AgentAvatarStore.webURL(forFilename: file)
    }

    func resolveAgentTask(id: String) -> AgentTask? {
        let needle = id.lowercased()
        if let draft = workspaceTabs.newAgentDraft?.task,
           draft.id.lowercased() == needle || draft.runtimeThreadID?.lowercased() == needle {
            return draft
        }
        return tasks.first { task in
            task.id.lowercased() == needle || task.runtimeThreadID?.lowercased() == needle
        }
    }

    private func resolveAgentProfileTarget(id: String) -> (profileKey: String, defaultName: String, task: AgentTask?, savedChat: SavedChatSummary?)? {
        if let task = resolveAgentTask(id: id) {
            let key = (task.runtimeThreadID ?? task.id).lowercased()
            let fallback = task.title == "Untitled task" ? "New agent" : task.title
            return (key, fallback, task, nil)
        }
        let needle = id.lowercased()
        if let saved = savedChats.first(where: { $0.id.lowercased() == needle }) {
            return (saved.id.lowercased(), saved.title, nil, saved)
        }
        if let existing = workspaceTabs.agent(forKey: needle) {
            return (needle, existing.name, nil, nil)
        }
        return nil
    }

    func listAgents(callingTaskID: String? = nil) -> [AgentManagementSummary] {
        let currentID = (callingTaskID ?? selectedTaskID)?.lowercased()
        var seen = Set<String>()
        var result: [AgentManagementSummary] = []

        func summary(for task: AgentTask) -> AgentManagementSummary {
            let profile = workspaceTabs.agent(for: task)
            let name = profile?.name ?? (task.title == "Untitled task" ? "New agent" : task.title)
            let avatarFile = profile?.avatarFile
            let avatarPath = avatarFile.flatMap { agentAvatarStore.fileURL(forFilename: $0)?.path }
            let isCurrent = currentID == task.id.lowercased()
                || (task.runtimeThreadID != nil && currentID == task.runtimeThreadID?.lowercased())
            return AgentManagementSummary(
                id: task.id,
                name: name,
                title: task.title,
                instructions: profile?.instructions ?? "",
                status: task.status.rawValue,
                hasCustomAvatar: avatarFile != nil,
                avatarPath: avatarPath,
                isCurrent: isCurrent,
                updatedAt: task.updatedAt.timeIntervalSince1970
            )
        }

        for tab in openWorkspaceTabs where tab.kind == .agent {
            guard let task = resolveAgentTask(id: tab.id) else { continue }
            let key = (task.runtimeThreadID ?? task.id).lowercased()
            guard seen.insert(task.id.lowercased()).inserted else { continue }
            seen.insert(key)
            result.append(summary(for: task))
        }
        for task in tasks {
            let key = (task.runtimeThreadID ?? task.id).lowercased()
            guard !workspaceTabs.deletedAgentIDs.contains(task.id.lowercased()),
                  !workspaceTabs.deletedAgentIDs.contains(key),
                  seen.insert(task.id.lowercased()).inserted else { continue }
            seen.insert(key)
            result.append(summary(for: task))
        }
        for chat in savedChats {
            let key = chat.id.lowercased()
            guard !workspaceTabs.deletedAgentIDs.contains(key),
                  seen.insert(key).inserted else { continue }
            let profile = workspaceTabs.agent(forKey: key)
            let avatarFile = profile?.avatarFile
            let avatarPath = avatarFile.flatMap { agentAvatarStore.fileURL(forFilename: $0)?.path }
            result.append(AgentManagementSummary(
                id: chat.id,
                name: profile?.name ?? chat.title,
                title: chat.title,
                instructions: profile?.instructions ?? "",
                status: "Saved",
                hasCustomAvatar: avatarFile != nil,
                avatarPath: avatarPath,
                isCurrent: currentID == key,
                updatedAt: chat.updatedAt
            ))
        }
        return result
    }

    @discardableResult
    func createAgent(
        name: String? = nil,
        instructions: String? = nil,
        avatarFilename: String? = nil,
        select: Bool = false
    ) throws -> AgentManagementSummary {
        guard !isShuttingDown else { throw AgentManagementError.unavailable }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedName, !trimmedName.isEmpty {
            guard trimmedName.utf8.count <= 256, !trimmedName.contains(where: \.isNewline) else {
                throw AgentManagementError.invalidName
            }
        }
        let trimmedInstructions = instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmedInstructions.utf8.count <= 4096 else {
            throw AgentManagementError.instructionsTooLong
        }

        let displayTitle = (trimmedName?.isEmpty == false ? trimmedName! : "New agent")
        let task = AgentTask(
            title: displayTitle,
            summary: "A new local agent",
            status: .draft,
            workspace: selectedTask?.workspace ?? "No workspace selected",
            model: defaultModel,
            thinkingEffort: defaultThinkingEffort
        )
        tasks.insert(task, at: 0)
        var profile = SavedWorkspace.Agent(name: displayTitle, instructions: trimmedInstructions, avatarFile: avatarFilename)
        if trimmedName?.isEmpty != false && trimmedInstructions.isEmpty && avatarFilename == nil {
            profile = SavedWorkspace.Agent(name: displayTitle)
        }
        workspaceTabs.setAgent(profile, for: task)
        workspaceTabs.open(.agent(task.id))
        if select && workspaceTabs.toolSpaceIndex != workspaceTabs.activeIndex {
            workspaceTabs.spaces[workspaceTabs.toolSpaceIndex].agent = task.id
        } else if select {
            workspaceTabs.showsNewAgent = false
            workspaceTabs.browserIsPrimary = false
            savedChatSelection = nil
            updateSelectedConversation(task.id, acknowledging: false)
        }
        saveWorkspace()
        syncAgentProfileToServer(taskID: task.id)
        return AgentManagementSummary(
            id: task.id,
            name: profile.name,
            title: task.title,
            instructions: profile.instructions,
            status: task.status.rawValue,
            hasCustomAvatar: profile.avatarFile != nil,
            avatarPath: profile.avatarFile.flatMap { agentAvatarStore.fileURL(forFilename: $0)?.path },
            isCurrent: selectedTaskID == task.id,
            updatedAt: task.updatedAt.timeIntervalSince1970
        )
    }

    @discardableResult
    func selectAgent(id: String) async throws -> AgentManagementSummary {
        guard !isShuttingDown else { throw AgentManagementError.unavailable }
        if let task = resolveAgentTask(id: id) {
            let targetWindow = workspaceWindows.owner(of: .agent(task.id)) ?? workspaceTabs
            if targetWindow !== workspaceTabs {
                windowHosting.bringForward(targetWindow)
            }
            workspaceWindows.withWindow(targetWindow) {
                selectTask(task.id)
            }
            saveWorkspace()
            let profile = targetWindow.agent(for: task)
            let name = profile?.name ?? (task.title == "Untitled task" ? "New agent" : task.title)
            let avatarFile = profile?.avatarFile
            return AgentManagementSummary(
                id: task.id,
                name: name,
                title: task.title,
                instructions: profile?.instructions ?? "",
                status: task.status.rawValue,
                hasCustomAvatar: avatarFile != nil,
                avatarPath: avatarFile.flatMap { agentAvatarStore.fileURL(forFilename: $0)?.path },
                isCurrent: targetWindow.presentedTaskID == task.id,
                updatedAt: task.updatedAt.timeIntervalSince1970
            )
        }
        let needle = id.lowercased()
        guard let saved = savedChats.first(where: { $0.id.lowercased() == needle }) else {
            throw AgentManagementError.notFound(id)
        }
        guard let runtime = conversationRuntime else {
            throw AgentManagementError.unavailable
        }
        var chat = try await runtime.readSavedChat(saved.id)
        guard !isShuttingDown else { throw AgentManagementError.unavailable }
        stitchModelSwitchHistory(onto: &chat)
        restoreThreadSelection(&chat)
        if !tasks.contains(where: { $0.id == chat.id }) { tasks.append(chat) }
        removeSavedChats(matching: [saved.id.lowercased(), chat.id.lowercased()])
        selectTask(chat.id)
        saveWorkspace()
        let profile = workspaceTabs.agent(for: chat)
        let name = profile?.name ?? (chat.title == "Untitled task" ? "New agent" : chat.title)
        let avatarFile = profile?.avatarFile
        return AgentManagementSummary(
            id: chat.id,
            name: name,
            title: chat.title,
            instructions: profile?.instructions ?? "",
            status: chat.status.rawValue,
            hasCustomAvatar: avatarFile != nil,
            avatarPath: avatarFile.flatMap { agentAvatarStore.fileURL(forFilename: $0)?.path },
            isCurrent: selectedTaskID == chat.id,
            updatedAt: chat.updatedAt.timeIntervalSince1970
        )
    }

    @discardableResult
    func startFreshAgent(
        id: String,
        select: Bool? = nil,
        preserveInFlightTurn: Bool = false
    ) throws -> (previousID: String, agent: AgentManagementSummary) {
        guard !isShuttingDown else { throw AgentManagementError.unavailable }
        guard let old = resolveAgentTask(id: id) else {
            throw AgentManagementError.notFound(id)
        }
        if !preserveInFlightTurn, isBusy(taskID: old.id) {
            throw AgentManagementError.cannotStartFresh("Cannot start a fresh conversation while that agent is currently running.")
        }
        guard old.runtimeThreadID != nil || !old.entries.isEmpty else {
            throw AgentManagementError.cannotStartFresh("That agent already has a fresh empty conversation.")
        }
        let owner = workspaceWindows.owner(of: .agent(old.id)) ?? workspaceTabs
        let wasSelected = owner.selectedTaskID == old.id
        let fresh = AgentTask(
            title: "Untitled task",
            summary: "",
            status: .draft,
            workspace: old.workspace,
            model: old.model,
            thinkingEffort: old.thinkingEffort
        )
        if owner !== workspaceWindows.primary {
            owner.temporaryDraftIDs.insert(fresh.id)
        }
        tasks.insert(fresh, at: 0)
        if !owner.order.contains(.agent(old.id)) {
            owner.open(.agent(old.id))
        }
        owner.startConversation(after: old, newID: fresh.id)
        let shouldSelect = select ?? wasSelected
        if shouldSelect {
            workspaceWindows.withWindow(owner) {
                owner.browserIsPrimary = false
                updateSelectedConversation(fresh.id, acknowledging: false)
            }
        }
        saveWorkspace()
        syncStartFreshToServer(oldTask: old, newTask: fresh)
        let profile = owner.agent(for: fresh)
        let name = profile?.name ?? "New agent"
        let avatarFile = profile?.avatarFile
        return (
            old.id,
            AgentManagementSummary(
                id: fresh.id,
                name: name,
                title: fresh.title,
                instructions: profile?.instructions ?? "",
                status: fresh.status.rawValue,
                hasCustomAvatar: avatarFile != nil,
                avatarPath: avatarFile.flatMap { agentAvatarStore.fileURL(forFilename: $0)?.path },
                isCurrent: owner.presentedTaskID == fresh.id,
                updatedAt: fresh.updatedAt.timeIntervalSince1970
            )
        )
    }

    @discardableResult
    func renameAgent(id: String, name: String, instructions: String? = nil) throws -> AgentManagementSummary {
        guard !isShuttingDown else { throw AgentManagementError.unavailable }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.utf8.count <= 256, !trimmedName.contains(where: \.isNewline) else {
            throw AgentManagementError.invalidName
        }
        if let instructions, instructions.utf8.count > 4096 {
            throw AgentManagementError.instructionsTooLong
        }
        guard let target = resolveAgentProfileTarget(id: id) else {
            throw AgentManagementError.notFound(id)
        }
        var profile = target.task.flatMap { workspaceTabs.agent(for: $0) }
            ?? workspaceTabs.agent(forKey: target.profileKey)
            ?? SavedWorkspace.Agent(name: trimmedName)
        profile.name = trimmedName
        if let instructions {
            profile.instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let task = target.task {
            workspaceTabs.setAgent(profile, for: task)
        } else {
            workspaceTabs.setAgent(profile, forKey: target.profileKey)
        }
        saveWorkspace()
        if let task = target.task { syncAgentProfileToServer(taskID: task.id, includeAvatar: false) }
        return AgentManagementSummary(
            id: target.task?.id ?? target.savedChat?.id ?? id,
            name: profile.name,
            title: target.task?.title ?? target.savedChat?.title ?? profile.name,
            instructions: profile.instructions,
            status: target.task?.status.rawValue ?? "Saved",
            hasCustomAvatar: profile.avatarFile != nil,
            avatarPath: profile.avatarFile.flatMap { agentAvatarStore.fileURL(forFilename: $0)?.path },
            isCurrent: selectedTaskID?.lowercased() == (target.task?.id ?? id).lowercased(),
            updatedAt: target.task?.updatedAt.timeIntervalSince1970 ?? target.savedChat?.updatedAt ?? Date().timeIntervalSince1970
        )
    }

    @discardableResult
    func setAgentAvatar(id: String, filename: String) throws -> AgentManagementSummary {
        guard !isShuttingDown else { throw AgentManagementError.unavailable }
        guard AgentAvatarStore.isValidFilename(filename) else {
            throw AgentAvatarStore.Failure.invalidImage
        }
        guard let target = resolveAgentProfileTarget(id: id) else {
            agentAvatarStore.delete(filename: filename)
            throw AgentManagementError.notFound(id)
        }
        var profile = target.task.flatMap { workspaceTabs.agent(for: $0) }
            ?? workspaceTabs.agent(forKey: target.profileKey)
            ?? SavedWorkspace.Agent(name: target.defaultName)
        let previous = profile.avatarFile
        profile.avatarFile = filename
        if let task = target.task {
            workspaceTabs.setAgent(profile, for: task)
        } else {
            workspaceTabs.setAgent(profile, forKey: target.profileKey)
        }
        if let previous, previous != filename {
            agentAvatarStore.delete(filename: previous)
        }
        saveWorkspace()
        if let task = target.task { syncAgentProfileToServer(taskID: task.id, includeAvatar: true) }
        return AgentManagementSummary(
            id: target.task?.id ?? target.savedChat?.id ?? id,
            name: profile.name,
            title: target.task?.title ?? target.savedChat?.title ?? profile.name,
            instructions: profile.instructions,
            status: target.task?.status.rawValue ?? "Saved",
            hasCustomAvatar: true,
            avatarPath: agentAvatarStore.fileURL(forFilename: filename)?.path,
            isCurrent: selectedTaskID?.lowercased() == (target.task?.id ?? id).lowercased(),
            updatedAt: target.task?.updatedAt.timeIntervalSince1970 ?? target.savedChat?.updatedAt ?? Date().timeIntervalSince1970
        )
    }

    @discardableResult
    func deleteAgentAvatar(id: String) throws -> AgentManagementSummary {
        guard !isShuttingDown else { throw AgentManagementError.unavailable }
        guard let target = resolveAgentProfileTarget(id: id) else {
            throw AgentManagementError.notFound(id)
        }
        var profile = target.task.flatMap { workspaceTabs.agent(for: $0) }
            ?? workspaceTabs.agent(forKey: target.profileKey)
            ?? SavedWorkspace.Agent(name: target.defaultName)
        let previous = profile.avatarFile
        profile.avatarFile = nil
        if let task = target.task {
            workspaceTabs.setAgent(profile, for: task)
        } else {
            workspaceTabs.setAgent(profile, forKey: target.profileKey)
        }
        agentAvatarStore.delete(filename: previous)
        saveWorkspace()
        if let task = target.task { syncAgentProfileToServer(taskID: task.id, includeAvatar: true) }
        return AgentManagementSummary(
            id: target.task?.id ?? target.savedChat?.id ?? id,
            name: profile.name,
            title: target.task?.title ?? target.savedChat?.title ?? profile.name,
            instructions: profile.instructions,
            status: target.task?.status.rawValue ?? "Saved",
            hasCustomAvatar: false,
            avatarPath: nil,
            isCurrent: selectedTaskID?.lowercased() == (target.task?.id ?? id).lowercased(),
            updatedAt: target.task?.updatedAt.timeIntervalSince1970 ?? target.savedChat?.updatedAt ?? Date().timeIntervalSince1970
        )
    }

    @discardableResult
    func deleteAgent(id: String, preserveInFlightTurn: Bool = false) throws -> String {
        guard !isShuttingDown else { throw AgentManagementError.unavailable }
        guard let target = resolveAgentProfileTarget(id: id) else {
            throw AgentManagementError.notFound(id)
        }
        let canonicalID = target.task?.id ?? target.savedChat?.id ?? id
        var allIDs = [canonicalID, id]
        if let threadID = target.task?.runtimeThreadID { allIDs.append(threadID) }
        let profile = target.task.flatMap { workspaceTabs.agent(for: $0) }
            ?? workspaceTabs.agent(forKey: target.profileKey)
        if let history = profile?.history {
            allIDs.append(contentsOf: history.map(\.id))
        }
        agentAvatarStore.delete(filename: profile?.avatarFile)
        if let profile { agentMemory.delete(profile.id) }
        let remoteDeleteAgentID = profile?.id.uuidString.lowercased()
            ?? remoteSyncCache.agentIDByChatID[canonicalID.lowercased()]
            ?? (UUID(uuidString: canonicalID)?.uuidString.lowercased())

        if let runtime = conversationRuntime {
            if !preserveInFlightTurn, let task = target.task, isBusy(taskID: task.id) {
                let runtimeTaskID = backendTaskID(for: task.id)
                Task { try? await runtime.interrupt(taskID: runtimeTaskID) }
            }
            var runtimeIDs = Set(allIDs)
            if let task = target.task {
                runtimeIDs.insert(backendTaskID(for: task.id))
            }
            let idsToDelete = Array(runtimeIDs)
            Task {
                for runtimeID in idsToDelete {
                    await runtime.deleteTask(id: runtimeID, preserveInFlightTurn: preserveInFlightTurn)
                }
            }
        }

        allIDs.append(contentsOf: removeModelSwitchRecords(forKeys: allIDs))

        let lowerIDs = Set(allIDs.map { $0.lowercased() })
        for window in workspaceWindows.all {
            if let draftID = window.newAgentDraft?.task.id, lowerIDs.contains(draftID.lowercased()) {
                window.newAgentDraft = nil
                window.showsNewAgent = false
            }
            for tab in window.order where tab.kind == .agent && lowerIDs.contains(tab.id.lowercased()) {
                let wasSelected = window.selectedTaskID?.lowercased() == tab.id.lowercased()
                workspaceWindows.withWindow(window) {
                    removeWorkspaceTab(tab, wasSelected: wasSelected)
                }
            }
            if let selected = window.selectedTaskID, lowerIDs.contains(selected.lowercased()) {
                window.selectedTaskID = nil
            }
        }
        tasks.removeAll { task in
            lowerIDs.contains(task.id.lowercased())
                || task.runtimeThreadID.map { lowerIDs.contains($0.lowercased()) } == true
        }
        removeSavedChats(matching: lowerIDs)
        if let selection = savedChatSelection, lowerIDs.contains(selection.id.lowercased()) {
            savedChatSelection = nil
        }
        for key in allIDs {
            composerDrafts.removeValue(forKey: key)
            queuedPrompts.removeValue(forKey: key)
        }
        workspaceTabs.removeAgentProfiles(forKeys: allIDs)
        if let remoteDeleteAgentID { workspaceTabs.deletedRemoteAgentIDs.insert(remoteDeleteAgentID) }
        markDeletedAgentsAndRetireHandoffs(allIDs)

        if selectedTaskID == nil && !workspaceTabs.showsNewAgent {
            let nextID = openWorkspaceTabs.first(where: { $0.kind == .agent })?.id ?? (!workspaceTabs.spacesEnabled || workspaceTabs.spaces.count == 1 ? tasks.first?.id : nil)
            updateSelectedConversation(nextID, acknowledging: false)
        }
        saveWorkspace()
        if let remoteDeleteAgentID {
            syncDeleteAgentToServer(agentID: remoteDeleteAgentID)
        }
        return canonicalID
    }

    func pickAgentAvatar(for id: String, in window: NSWindow?) {
        guard !isShuttingDown, !approvalGateBlocksInteraction, resolveAgentProfileTarget(id: id) != nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Agent Profile Picture"
        panel.prompt = "Choose"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.png, .jpeg, .webP, .gif, .tiff, .heic, .svg]
        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            Task { @MainActor in
                guard let filename = try? await self.agentAvatarStore.saveImage(fromFilePath: url.path) else { return }
                _ = try? self.setAgentAvatar(id: id, filename: filename)
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    func executeAgentManagementTool(
        _ tool: String,
        argumentsData: Data,
        callingTaskID: AgentTask.ID?
    ) async throws -> String {
        return try await withToolWorkspace(callingTaskID: callingTaskID) {
            guard let arguments = try JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] else {
                throw AgentManagementTools.ValidationError.invalidArguments("Arguments must be a JSON object.")
            }
            try AgentManagementTools.validate(tool: tool, arguments: arguments)

            func encodeResponse(_ value: some Encodable) throws -> String {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(value)
                return String(decoding: data, as: UTF8.self)
            }

            func optionalString(_ key: String) -> String? {
                guard let raw = arguments[key] as? String else { return nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }

            @MainActor
            func targetID() throws -> String {
                if let explicit = optionalString("agent_id") { return explicit }
                if let callingTaskID { return callingTaskID }
                if let selected = selectedTaskID { return selected }
                throw AgentManagementError.notFound("current")
            }

            switch tool {
            case "agent_list":
                struct Response: Encodable {
                    let current_agent_id: String?
                    let agents: [AgentManagementSummary]
                }
                return try encodeResponse(Response(
                    current_agent_id: callingTaskID ?? selectedTaskID,
                    agents: listAgents(callingTaskID: callingTaskID)
                ))

            case "agent_create":
                let avatarFilename: String?
                if let path = optionalString("avatar_path") {
                    avatarFilename = try await agentAvatarStore.saveImage(fromFilePath: path)
                } else if let base64 = optionalString("avatar_base64") {
                    avatarFilename = try await agentAvatarStore.saveImage(fromBase64: base64)
                } else if let svg = optionalString("avatar_svg") {
                    avatarFilename = try await agentAvatarStore.saveSVG(svg)
                } else {
                    avatarFilename = nil
                }
                let select = (arguments["select"] as? Bool) ?? false
                do {
                    let agent = try createAgent(
                        name: optionalString("name"),
                        instructions: arguments["instructions"] as? String,
                        avatarFilename: avatarFilename,
                        select: select
                    )
                    struct Response: Encodable {
                        let success: Bool
                        let agent: AgentManagementSummary
                    }
                    return try encodeResponse(Response(success: true, agent: agent))
                } catch {
                    agentAvatarStore.delete(filename: avatarFilename)
                    throw error
                }

            case "agent_select":
                let id = optionalString("agent_id") ?? ""
                let agent = try await selectAgent(id: id)
                struct Response: Encodable {
                    let success: Bool
                    let agent: AgentManagementSummary
                }
                return try encodeResponse(Response(success: true, agent: agent))

            case "agent_start_fresh":
                let id = try targetID()
                let isSelf = callingTaskID.map { $0.lowercased() == id.lowercased() } == true
                let select = arguments["select"] as? Bool
                let result = try startFreshAgent(id: id, select: select, preserveInFlightTurn: isSelf)
                struct Response: Encodable {
                    let success: Bool
                    let previous_agent_id: String
                    let agent: AgentManagementSummary
                }
                return try encodeResponse(Response(
                    success: true,
                    previous_agent_id: result.previousID,
                    agent: result.agent
                ))

            case "agent_rename":
                let id = try targetID()
                let name = optionalString("name") ?? ""
                let agent = try renameAgent(id: id, name: name, instructions: arguments["instructions"] as? String)
                struct Response: Encodable {
                    let success: Bool
                    let agent: AgentManagementSummary
                }
                return try encodeResponse(Response(success: true, agent: agent))

            case "agent_delete":
                let id = optionalString("agent_id") ?? ""
                let isSelf = callingTaskID.map { $0.lowercased() == id.lowercased() } == true
                let deletedID = try deleteAgent(id: id, preserveInFlightTurn: isSelf)
                struct Response: Encodable {
                    let success: Bool
                    let deleted_agent_id: String
                }
                return try encodeResponse(Response(success: true, deleted_agent_id: deletedID))

            case "agent_set_avatar":
                let id = try targetID()
                let filename: String
                if let path = optionalString("image_path") {
                    filename = try await agentAvatarStore.saveImage(fromFilePath: path)
                } else if let base64 = optionalString("image_base64") {
                    filename = try await agentAvatarStore.saveImage(fromBase64: base64)
                } else if let svg = optionalString("svg") {
                    filename = try await agentAvatarStore.saveSVG(svg)
                } else {
                    throw AgentManagementTools.ValidationError.invalidArguments("Provide exactly one of image_path, image_base64, or svg.")
                }
                let agent = try setAgentAvatar(id: id, filename: filename)
                struct Response: Encodable {
                    let success: Bool
                    let agent: AgentManagementSummary
                }
                return try encodeResponse(Response(success: true, agent: agent))

            case "agent_delete_avatar":
                let id = try targetID()
                let agent = try deleteAgentAvatar(id: id)
                struct Response: Encodable {
                    let success: Bool
                    let agent: AgentManagementSummary
                }
                return try encodeResponse(Response(success: true, agent: agent))

            default:
                throw AgentManagementTools.ValidationError.unknownTool(tool)
            }
        }
    }
}
