import Foundation
import OSLog

@MainActor
extension AppState {
    struct ActiveMirroredTurn {
        let agentID: String
        let chatID: String
        let requestID: String
        let prompt: String
        var model: String
        var startedAt: Date = .now
        var createdAt: ContinuousClock.Instant = .now
        var latestReply: String = ""
        var lastActivitySignature: String = ""
        var lastStreamPush: ContinuousClock.Instant?
        var pendingDeltaTask: Task<Void, Never>?
        var heartbeatTask: Task<Void, Never>?
    }

    static let remoteSyncLog = Logger(subsystem: "com.ahmedelamin.LocalCodex", category: "RemoteAgentSync")

    // MARK: - Startup Cache & Lifecycle

    func loadCachedRemoteSyncedAgents() {
        guard let store = syncedAgentLocalStore else { return }
        remoteSyncCache = store.load()
        let deleted = workspaceWindows.primary.deletedAgentIDs
        for cached in remoteSyncCache.conversations.values.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let lowerChat = cached.chatID.lowercased()
            let lowerAgent = cached.agentID.lowercased()
            guard !deleted.contains(lowerChat), !workspaceTabs.deletedRemoteAgentIDs.contains(lowerAgent) else { continue }
            if cached.needsLocalContextHandoff {
                remoteSyncNeedsContextHandoff.insert(cached.chatID)
            }
            if !tasks.contains(where: { $0.id.lowercased() == lowerChat || $0.runtimeThreadID?.lowercased() == lowerChat }) {
                let task = AgentTask(
                    id: cached.chatID,
                    runtimeThreadID: nil,
                    title: cached.title,
                    summary: cached.entries.last(where: { $0.kind == .user })?.body ?? cached.title,
                    status: .completed,
                    updatedAt: Date(timeIntervalSince1970: cached.updatedAt),
                    workspace: "No workspace selected",
                    model: cached.model.isEmpty ? defaultModel : cached.model,
                    thinkingEffort: defaultThinkingEffort,
                    entries: cached.entries
                )
                tasks.append(task)
                remoteSyncedTaskIDs.insert(task.id)
                if !workspaceTabs.order.contains(.agent(task.id)) {
                    workspaceTabs.open(.agent(task.id), atEnd: true)
                }
            }
        }
    }

    func persistRemoteSyncCache() {
        syncedAgentLocalStore?.save(remoteSyncCache)
    }

    func handleWorkspaceAccountStatusChange(_ status: WorkspaceAccountSnapshot.Status) {
        switch status {
        case .signedIn:
            startRemoteAgentSync()
            startRemoteQueueSync()
        case .signedOut:
            stopRemoteAgentSync()
        case .signingIn:
            break
        }
    }

    func startRemoteAgentSync() {
        guard agentSyncTransport != nil, !isShuttingDown, !cookieMaintenanceOnlyLaunch, !checkingRestartQueues else { return }
        guard remoteSyncLifecycleTask == nil else { return }
        remoteSyncReconnectAttempt = 0
        remoteSyncLifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.reconcileAgentsWithServer()
            guard !Task.isCancelled, !self.isShuttingDown else { return }
            await self.connectRemoteAgentEventStream()
        }
    }

    func stopRemoteAgentSync() {
        remoteSyncLifecycleTask?.cancel()
        remoteSyncLifecycleTask = nil
        remoteReconcileTask?.cancel()
        remoteReconcileTask = nil
        remoteSyncReconnectTask?.cancel()
        remoteSyncReconnectTask = nil
        remoteSyncStream?.close()
        remoteSyncStream = nil
        syncedRemoteProfileAgentIDs.removeAll()
        for task in remoteSyncOutboundTasks.values { task.cancel() }
        remoteSyncOutboundTasks.removeAll()
        for active in activeMirroredTurns.values {
            active.pendingDeltaTask?.cancel()
            active.heartbeatTask?.cancel()
        }
        activeMirroredTurns.removeAll()
        pendingRemoteModelByTask.removeAll()
    }

    /// Called once local disk/runtime history finishes loading (after `loadWorkspaceHistory`),
    /// because `workspaceAccount.refresh()` often finishes earlier while `tasks` is still empty
    /// or while startup restart-recovery (`checkingRestartQueues`) is in progress.
    func triggerRemoteAgentReconcileAfterHistoryLoad() {
        guard agentSyncTransport != nil, !isShuttingDown, !cookieMaintenanceOnlyLaunch, !checkingRestartQueues else { return }
        guard workspaceAccount.snapshot.status == .signedIn || remoteSyncLifecycleTask != nil else { return }
        if remoteSyncLifecycleTask == nil {
            startRemoteAgentSync()
            return
        }
        let previous = remoteReconcileTask
        remoteReconcileTask = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled, !self.isShuttingDown else { return }
            await self.reconcileAgentsWithServer()
        }
    }

    private func connectRemoteAgentEventStream() async {
        guard let transport = agentSyncTransport, !isShuttingDown else { return }
        remoteSyncStream?.close()
        remoteSyncStream = nil
        do {
            let connection = try await transport.openEventStream(
                sinceSeq: remoteSyncCache.lastSyncSeq,
                onFrame: { [weak self] frame in
                    Task { @MainActor [weak self] in
                        self?.handleRemoteSyncFrame(frame)
                    }
                },
                onClose: { [weak self] error in
                    Task { @MainActor [weak self] in
                        self?.handleRemoteSyncStreamClosed(error: error)
                    }
                }
            )
            guard !Task.isCancelled, !isShuttingDown else {
                connection.close()
                return
            }
            remoteSyncStream = connection
        } catch is CancellationError {
            return
        } catch RemoteAgentSyncError.signedOut, RemoteAgentSyncError.sessionExpired {
            remoteSyncLifecycleTask = nil
            return
        } catch {
            scheduleRemoteSyncReconnect()
        }
    }

    private func handleRemoteSyncStreamClosed(error: RemoteAgentSyncError?) {
        remoteSyncStream = nil
        guard !isShuttingDown, agentSyncTransport != nil else { return }
        if error == .signedOut || error == .sessionExpired {
            remoteSyncLifecycleTask = nil
            return
        }
        scheduleRemoteSyncReconnect()
    }

    private func scheduleRemoteSyncReconnect() {
        guard !isShuttingDown, agentSyncTransport != nil else { return }
        remoteSyncReconnectTask?.cancel()
        let attempt = min(remoteSyncReconnectAttempt, 4)
        remoteSyncReconnectAttempt += 1
        let delaySeconds = min(15, 1 << attempt)
        remoteSyncReconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard let self, !Task.isCancelled, !self.isShuttingDown else { return }
            await self.connectRemoteAgentEventStream()
        }
    }

    // MARK: - Reconciliation (Mac <-> Server)

    func reconcileAgentsWithServer() async {
        guard let transport = agentSyncTransport, !isShuttingDown, !checkingRestartQueues else { return }
        let response: RemoteAgentListResponse
        do {
            response = try await transport.fetchAgents(includeDeleted: true, includeTurns: true)
        } catch is CancellationError {
            return
        } catch RemoteAgentSyncError.signedOut, RemoteAgentSyncError.sessionExpired {
            return
        } catch {
            Self.remoteSyncLog.debug("remote agent fetch skipped due to network error")
            return
        }
        guard !Task.isCancelled, !isShuttingDown, !checkingRestartQueues else { return }

        if response.syncSeq > remoteSyncCache.lastSyncSeq {
            remoteSyncCache.lastSyncSeq = response.syncSeq
        }

        var serverAgentIDs = Set<String>()
        var serverChatIDs = Set<String>()
        var paginatedActiveChats: [(agentID: String, chatID: String, nextCursor: Int)] = []
        withRemoteSyncSuppression {
            for remote in response.agents {
                serverAgentIDs.insert(remote.id.lowercased())
                if let activeId = remote.activeChatId?.lowercased() {
                    serverChatIDs.insert(activeId)
                }
                if let aliasId = remote.activeChatAlias?.lowercased() {
                    serverChatIDs.insert(aliasId)
                }
                for h in remote.history {
                    serverChatIDs.insert(h.id.lowercased())
                    if let alias = h.aliasId?.lowercased() { serverChatIDs.insert(alias) }
                }
                if remote.deleted {
                    let owned = ([remote.activeChat].compactMap { $0 } + remote.history)
                        .flatMap { [$0.id, $0.aliasId].compactMap { $0 } }
                    applyRemoteAgentDeleted(agentID: remote.id, chatIds: owned)
                } else {
                    applyRemoteAgentSnapshot(remote, includeTurns: true)
                    if let chatID = remote.activeChatId ?? remote.activeChat?.id,
                       let nextCursor = remote.activeChat?.next,
                       let idx = findLocalTask(agentID: remote.id, chatID: chatID, aliasID: remote.activeChatAlias) {
                        let localUserTurns = tasks[idx].entries.filter { $0.kind == .user }.count
                        let serverTurns = remote.activeChat?.turnCount ?? 0
                        if localUserTurns < serverTurns {
                            paginatedActiveChats.append((remote.id, chatID, nextCursor))
                        }
                    }
                }
            }
        }
        persistRemoteSyncCache()

        // Hydrate older pages for any remote conversation with >30 turns so a fresh Desktop
        // sees the complete chronological chat history immediately.
        for item in paginatedActiveChats {
            guard !Task.isCancelled, !isShuttingDown else { break }
            await hydrateOlderRemoteTurns(agentID: item.agentID, chatID: item.chatID, initialBefore: item.nextCursor)
        }

        // Push ALL local Mac agents (never crowded out by server-hydrated tasks!) and their
        // avatars, instructions, histories, and completed turns so Mobile & Desktop stay identical.
        let localCandidates = tasks
            .filter { !$0.matchesAnyAgentID(in: workspaceWindows.primary.deletedAgentIDs) }
            .sorted { lhs, rhs in
                let lhsLocal = !remoteSyncedTaskIDs.contains(lhs.id)
                let rhsLocal = !remoteSyncedTaskIDs.contains(rhs.id)
                if lhsLocal != rhsLocal { return lhsLocal }
                return lhs.updatedAt > rhs.updatedAt
            }
            .prefix(150)

        var syncedChatKeys = Set<String>()
        for task in localCandidates {
            guard !Task.isCancelled, !isShuttingDown else { break }
            let origin = runtimeHandoffOrigin(for: task)
            if let origin, workspaceTabs.deletedRemoteAgentIDs.contains(origin.agentID)
                || workspaceTabs.deletedAgentIDs.contains(origin.chatID) { continue }
            let profile = workspaceTabs.agent(for: task)
            // Skip completely empty unsent default drafts with no custom profile.
            if task.entries.isEmpty && profile == nil { continue }

            let identity = resolveSyncIdentity(for: task)
            syncedChatKeys.insert(identity.chatID.lowercased())
            syncedChatKeys.insert(task.id.lowercased())
            if let rt = task.runtimeThreadID { syncedChatKeys.insert(rt.lowercased()) }

            let remoteMatch = response.agents.first { $0.id.lowercased() == identity.agentID.lowercased() }
            if remoteMatch?.deleted == true { continue }

            let localAvatar = profile?.avatarFile.flatMap { encodeAvatarDataURL(filename: $0) }
            let remoteHasAvatar = remoteMatch?.avatarDataUrl?.isEmpty == false
            let missingAvatarOnServer = localAvatar != nil && !remoteHasAvatar
            let missingProfileMeta = profile.map { p in
                remoteMatch?.name != p.name
                    || (!p.instructions.isEmpty && remoteMatch?.instructions != p.instructions)
                    || p.history.contains { hist in
                        !(remoteMatch?.history.contains { $0.id.lowercased() == hist.id.lowercased() } ?? false)
                    }
            } ?? false
            let needsAgentPush = remoteMatch == nil
                || !serverChatIDs.contains(identity.chatID.lowercased())
                || missingAvatarOnServer
                || missingProfileMeta

            if needsAgentPush {
                let includeAvatar = !remoteHasAvatar || remoteMatch == nil
                let payload = makeAgentUpsertPayload(for: task, profile: profile, identity: identity, includeAvatar: includeAvatar)
                if (try? await transport.upsertAgent(agentID: identity.agentID, payload: payload)) != nil {
                    syncedRemoteProfileAgentIDs.insert(identity.agentID.lowercased())
                }
            } else {
                syncedRemoteProfileAgentIDs.insert(identity.agentID.lowercased())
            }

            // Backfill any completed local turns not yet present on the server (chunked cleanly).
            let remoteTurns = remoteMatch?.activeChat?.turns ?? []
            let existingRequests = Set(remoteTurns.map { $0.request.lowercased() })
            let existingPrompts = Set(remoteTurns.map { $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            let allLocalTurns = extractBackfillTurns(from: task, excludingRequests: [], excludingPrompts: [])
            let serverTurnCount = remoteMatch?.activeChat?.turnCount ?? 0
            if !allLocalTurns.isEmpty && serverTurnCount < allLocalTurns.count {
                let pendingTurns = extractBackfillTurns(
                    from: task,
                    excludingRequests: existingRequests,
                    excludingPrompts: existingPrompts
                )
                await uploadBackfillChunks(
                    agentID: identity.agentID,
                    chatID: identity.chatID,
                    title: task.title,
                    agentName: sanitizedRemoteAgentName(profile?.name ?? (task.title == "Untitled task" ? "New agent" : task.title)),
                    archived: false,
                    turns: pendingTurns,
                    transport: transport,
                    sourceTask: task
                )
            }

            // Also backfill archived prior conversations in `profile.history` (from Start Fresh)
            // whenever the server does not yet have their turns.
            if let profile, !profile.history.isEmpty {
                for hist in profile.history.prefix(24) {
                    guard !Task.isCancelled, !isShuttingDown,
                          let histUUID = UUID(uuidString: hist.id)?.uuidString.lowercased() else { continue }
                    let serverHistCount = remoteMatch?.history.first { $0.id.lowercased() == histUUID }?.turnCount ?? 0
                    guard serverHistCount == 0 else { continue }
                    let histTask: AgentTask?
                    if let inMemory = resolveAgentTask(id: hist.id), !inMemory.entries.isEmpty {
                        histTask = inMemory
                    } else if let runtime = conversationRuntime, var loaded = try? await runtime.readSavedChat(hist.id) {
                        stitchModelSwitchHistory(onto: &loaded)
                        histTask = loaded
                    } else {
                        histTask = nil
                    }
                    guard let histTask else { continue }
                    let histTurns = extractBackfillTurns(from: histTask, excludingRequests: [], excludingPrompts: [])
                    await uploadBackfillChunks(
                        agentID: identity.agentID,
                        chatID: histUUID,
                        title: hist.title.isEmpty ? histTask.title : hist.title,
                        agentName: sanitizedRemoteAgentName(profile.name),
                        archived: true,
                        turns: histTurns,
                        transport: transport
                    )
                }
            }
        }

        // Also ensure unopened local savedChats appear as server-side agents WITH their PFPs, names, AND chat histories.
        var savedBackfillBudget = 50
        for saved in savedChats.prefix(100) {
            guard !Task.isCancelled, !isShuttingDown else { break }
            let lowerSaved = saved.id.lowercased()
            let handoff = runtimeHandoffOrigins[lowerSaved]
            guard !workspaceWindows.primary.deletedAgentIDs.contains(lowerSaved),
                  !syncedChatKeys.contains(lowerSaved),
                  let chatUUID = handoff?.chatID ?? UUID(uuidString: saved.id)?.uuidString.lowercased() else { continue }
            let profile = workspaceTabs.agent(forKey: lowerSaved)
            let agentID = handoff?.agentID ?? (profile?.id.uuidString.lowercased())
                ?? remoteSyncCache.agentIDByChatID[chatUUID]
                ?? chatUUID
            guard !workspaceWindows.primary.deletedRemoteAgentIDs.contains(agentID) else { continue }
            let remoteMatch = response.agents.first { $0.id.lowercased() == agentID }
            if remoteMatch?.deleted == true { continue }

            let name = sanitizedRemoteAgentName(profile?.name ?? (saved.title.isEmpty ? "New agent" : saved.title))
            let localAvatar = profile?.avatarFile.flatMap { encodeAvatarDataURL(filename: $0) }
            let needsPush = remoteMatch == nil
                || !serverChatIDs.contains(chatUUID)
                || (localAvatar != nil && remoteMatch?.avatarDataUrl != localAvatar)
            if needsPush {
                let historyItems = (profile?.history ?? []).map {
                    RemoteAgentUpsertPayload.HistoryItem(id: $0.id.lowercased(), title: $0.title)
                }
                let payload = RemoteAgentUpsertPayload(
                    name: name,
                    instructions: profile?.instructions ?? "",
                    avatarDataUrl: localAvatar,
                    includeAvatarField: localAvatar != nil,
                    activeChatId: chatUUID,
                    activeChatAlias: handoff == nil || chatUUID == lowerSaved ? nil : lowerSaved,
                    model: nil,
                    title: saved.title.isEmpty ? name : saved.title,
                    updatedAt: Int64(saved.updatedAt * 1000),
                    history: historyItems.isEmpty ? nil : historyItems,
                    clientId: transport.clientID,
                    handoffOrigin: handoff
                )
                if (try? await transport.upsertAgent(agentID: agentID, payload: payload)) != nil {
                    remoteSyncCache.agentIDByChatID[chatUUID] = agentID
                    remoteSyncCache.serverChatIDByLocalKey[lowerSaved] = chatUUID
                    syncedRemoteProfileAgentIDs.insert(agentID)
                }
            }

            let serverTurnCount = remoteMatch?.activeChat?.turnCount ?? 0
            if serverTurnCount == 0, savedBackfillBudget > 0, let runtime = conversationRuntime {
                savedBackfillBudget -= 1
                if var loaded = try? await runtime.readSavedChat(saved.id) {
                    guard !Task.isCancelled, !isShuttingDown else { break }
                    stitchModelSwitchHistory(onto: &loaded)
                    let savedTurns = extractBackfillTurns(from: loaded, excludingRequests: [], excludingPrompts: [])
                    await uploadBackfillChunks(
                        agentID: agentID,
                        chatID: chatUUID,
                        title: saved.title.isEmpty ? loaded.title : saved.title,
                        agentName: name,
                        archived: false,
                        turns: savedTurns,
                        transport: transport,
                        sourceTask: loaded
                    )
                }
            }
        }
        persistRemoteSyncCache()
        await syncQueuesWithServer()
    }

    // MARK: - Inbound Real-Time Frame Handling

    func handleRemoteSyncFrame(_ frame: RemoteAgentSyncFrame) {
        switch frame {
        case .ready(let syncSeq):
            remoteSyncReconnectAttempt = 0
            if syncSeq > remoteSyncCache.lastSyncSeq {
                remoteSyncCache.lastSyncSeq = syncSeq
                persistRemoteSyncCache()
            }
        case .resync(let syncSeq):
            remoteSyncReconnectAttempt = 0
            if syncSeq > remoteSyncCache.lastSyncSeq {
                remoteSyncCache.lastSyncSeq = syncSeq
            }
            Task { @MainActor [weak self] in
                await self?.reconcileAgentsWithServer()
            }
        case .event(let event):
            if event.seq > remoteSyncCache.lastSyncSeq {
                remoteSyncCache.lastSyncSeq = event.seq
            }
            if let origin = event.originClientId, origin == agentSyncTransport?.clientID {
                persistRemoteSyncCache()
                return
            }
            applyRemoteSyncEvent(event)
            persistRemoteSyncCache()
        }
    }

    func applyRemoteSyncEvent(_ event: RemoteAgentSyncEvent) {
        withRemoteSyncSuppression {
            switch event.payload {
            case .agentUpserted(let agent):
                applyRemoteAgentSnapshot(agent, includeTurns: false)

            case .agentDeleted(let agentId, let chatIds):
                applyRemoteAgentDeleted(agentID: agentId, chatIds: chatIds)

            case .agentStartedFresh(let agent, let previousChatId, let activeChatId):
                applyRemoteAgentStartedFresh(agent: agent, previousChatId: previousChatId, activeChatId: activeChatId)

            case .turnStarted(_, let request, let prompt, let reply, let model, let source, let startedAt, let activity, let images):
                guard let chatId = event.chatId else { return }
                applyRemoteTurnStarted(
                    agentID: event.agentId,
                    chatID: chatId,
                    requestID: request,
                    prompt: prompt,
                    reply: reply,
                    model: model,
                    source: source,
                    startedAt: startedAt,
                    activity: activity,
                    images: images
                )

            case .turnDelta(let request, let delta, let text, let source, let startedAt, let activity):
                guard let chatId = event.chatId else { return }
                applyRemoteTurnDelta(
                    agentID: event.agentId,
                    chatID: chatId,
                    requestID: request,
                    delta: delta,
                    fullText: text,
                    source: source,
                    startedAt: startedAt,
                    activity: activity
                )

            case .turnPauseRequested(let request, _):
                applyRemoteTurnPauseRequested(
                    agentID: event.agentId,
                    chatID: event.chatId,
                    requestID: request
                )

            case .turnSettled(_, let request, let prompt, let reply, let error, let state, let model, _, let startedAt, let workedForSeconds, let activity, let images):
                guard let chatId = event.chatId else { return }
                applyRemoteTurnSettled(
                    agentID: event.agentId,
                    chatID: chatId,
                    requestID: request,
                    prompt: prompt,
                    reply: reply,
                    error: error,
                    state: state,
                    model: model,
                    startedAt: startedAt,
                    workedForSeconds: workedForSeconds,
                    activity: activity,
                    images: images
                )

            case .chatUpdated(let agentId, let chatId):
                if let agentId, let chatId {
                    Task { @MainActor [weak self] in
                        await self?.hydrateRemoteConversation(agentID: agentId, chatID: chatId)
                    }
                }

            case .queueUpdated(let chatId, let queueKey, let paused, let updatedAtMs, let items):
                let matchedTaskID = findLocalTask(
                    agentID: event.agentId,
                    chatID: chatId,
                    aliasID: queueKey
                ).map { tasks[$0].id }
                applyRemoteQueueUpdate(
                    taskID: matchedTaskID,
                    queueKey: queueKey,
                    paused: paused,
                    updatedAtMs: updatedAtMs,
                    items: items
                )

            case .unknown:
                break
            }
        }
    }

    private func withRemoteSyncSuppression(_ body: () -> Void) {
        let previous = isApplyingRemoteSync
        isApplyingRemoteSync = true
        defer { isApplyingRemoteSync = previous }
        body()
    }

    func findLocalTask(agentID: String?, chatID: String?, aliasID: String? = nil) -> Int? {
        var candidates: [String] = []
        if let chatID { candidates.append(chatID.lowercased()) }
        if let aliasID { candidates.append(aliasID.lowercased()) }
        if let chatID {
            let lower = chatID.lowercased()
            for (localKey, mappedServerChat) in remoteSyncCache.serverChatIDByLocalKey where mappedServerChat.lowercased() == lower {
                candidates.append(localKey.lowercased())
            }
        }
        let candidateSet = Set(candidates)
        if !candidateSet.isEmpty, let idx = tasks.firstIndex(where: { task in
            candidateSet.contains(task.id.lowercased())
                || task.runtimeThreadID.map { candidateSet.contains($0.lowercased()) } == true
        }) {
            return idx
        }
        if let agentID, candidateSet.isEmpty, let targetUUID = UUID(uuidString: agentID) {
            if let idx = tasks.firstIndex(where: { workspaceTabs.agent(for: $0)?.id == targetUUID }) {
                return idx
            }
        }
        return nil
    }

    private func applyRemoteAgentSnapshot(_ remote: RemoteSyncedAgent, includeTurns: Bool) {
        guard let chatID = remote.activeChatId ?? remote.activeChat?.id else { return }
        let lowerChat = chatID.lowercased()
        let lowerAgent = remote.id.lowercased()
        guard !workspaceWindows.primary.deletedRemoteAgentIDs.contains(lowerAgent),
              !workspaceWindows.primary.deletedAgentIDs.contains(lowerChat) else { return }

        remoteSyncCache.agentIDByChatID[lowerChat] = lowerAgent
        remoteSyncCache.serverChatIDByLocalKey[lowerChat] = lowerChat
        if let alias = remote.activeChatAlias?.lowercased() {
            remoteSyncCache.serverChatIDByLocalKey[alias] = lowerChat
            remoteSyncCache.agentIDByChatID[alias] = lowerAgent
        }

        let targetIndex: Int
        if let existing = findLocalTask(agentID: remote.id, chatID: chatID, aliasID: remote.activeChatAlias) {
            targetIndex = existing
        } else {
            let initialTitle = remote.activeChat?.title.isEmpty == false ? remote.activeChat!.title : remote.name
            let resolvedSelection = resolvedLocalModelSelection(from: remote.activeChat?.model ?? remote.model)
            let initialModel = resolvedSelection?.modelID ?? defaultModel
            let initialEffort = resolvedSelection?.thinkingEffort ?? defaultThinkingEffort
            let created = AgentTask(
                id: chatID,
                runtimeThreadID: nil,
                title: initialTitle,
                summary: remote.activeChat?.lastPrompt ?? remote.name,
                status: remote.activeChat?.working == true ? .running : (remote.activeChat?.turnCount ?? 0) > 0 ? .completed : .draft,
                updatedAt: Date(timeIntervalSince1970: Double(remote.updatedAt) / 1000.0),
                workspace: "No workspace selected",
                model: initialModel,
                thinkingEffort: initialEffort,
                entries: []
            )
            tasks.insert(created, at: 0)
            remoteSyncedTaskIDs.insert(created.id)
            workspaceTabs.open(.agent(created.id), atEnd: false)
            targetIndex = 0
        }

        let localTaskID = tasks[targetIndex].id
        remoteSyncCache.serverChatIDByLocalKey[localTaskID.lowercased()] = lowerChat
        if let rt = tasks[targetIndex].runtimeThreadID {
            remoteSyncCache.serverChatIDByLocalKey[rt.lowercased()] = lowerChat
        }

        // Update agent profile (name, instructions, history, and async avatar hydration if changed).
        let activeKeys = Set([chatID, remote.activeChatAlias, localTaskID, tasks[targetIndex].runtimeThreadID]
            .compactMap { $0?.lowercased() })
        let stableUUID = UUID(uuidString: remote.id) ?? UUID()
        let matchingProfile = workspaceTabs.agent(for: tasks[targetIndex]).flatMap { $0.id == stableUUID ? $0 : nil }
        let savedPhoto = workspaceTabs.agents.values.first { $0.id == stableUUID && $0.avatarFile != nil }
        let existingProfile = matchingProfile ?? savedPhoto
        var profile = existingProfile ?? SavedWorkspace.Agent(id: stableUUID, name: remote.name)
        if profile.avatarFile == nil { profile.avatarFile = savedPhoto?.avatarFile }
        profile.id = stableUUID
        profile.name = remote.name
        profile.instructions = remote.instructions
        let mergedHistory = remote.history.map { SavedWorkspace.Agent.Conversation(id: $0.id, title: $0.title) }
        if !mergedHistory.isEmpty {
            var seen = Set(mergedHistory.map { $0.id.lowercased() })
            let extraLocal = profile.history.filter { seen.insert($0.id.lowercased()).inserted }
            profile.history = mergedHistory + extraLocal
        }
        for key in activeKeys where workspaceTabs.agent(forKey: key) != profile { workspaceTabs.setAgent(profile, forKey: key) }

        if remote.activeChat?.working == true,
           !activeTurnTaskIDs.contains(localTaskID) {
            tasks[targetIndex].status = .running
            if let workingReq = remote.activeChat?.workingRequest,
               remoteActiveTurnTimings[localTaskID] == nil {
                let startedDate = remote.activeChat?.workingStartedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? Date.now
                remoteActiveTurnTimings[localTaskID] = RemoteActiveTurnTiming(
                    userEntryID: "remote-user-\(workingReq.lowercased())",
                    startedAt: startedDate,
                    agentID: remote.id,
                    chatID: chatID,
                    requestID: workingReq,
                    source: remote.activeChat?.workingSource
                )
            }
        }

        if let remoteModel = remote.activeChat?.model ?? remote.model,
           !remoteModel.isEmpty {
            if canChangeModel(for: localTaskID) {
                pendingRemoteModelByTask.removeValue(forKey: localTaskID)
                _ = applyRemoteModelSelectionIfValid(remoteModel, taskID: localTaskID)
            } else if let resolved = resolvedLocalModelSelection(from: remoteModel),
                      resolved.modelID != tasks[targetIndex].model
                        || (resolved.thinkingEffort != nil && resolved.thinkingEffort != tasks[targetIndex].thinkingEffort) {
                pendingRemoteModelByTask[localTaskID] = remoteModel
            }
        }

        // Sync avatar image if remote provides one and local doesn't match.
        // Never wipe a local Mac custom avatar just because a remote snapshot hasn't received it yet
        // (e.g., created on server via mirrorTurnStart before the avatar PNG uploaded).
        if let avatarDataUrl = remote.avatarDataUrl, !avatarDataUrl.isEmpty {
            syncedRemoteProfileAgentIDs.insert(lowerAgent)
            let currentDataUrl = profile.avatarFile.flatMap { encodeAvatarDataURL(filename: $0) }
            if currentDataUrl != avatarDataUrl {
                Task { @MainActor [weak self] in
                    guard let self, !self.isShuttingDown else { return }
                    guard let filename = try? await self.agentAvatarStore.saveImage(fromBase64: avatarDataUrl) else { return }
                    self.withRemoteSyncSuppression {
                        if !self.workspaceTabs.deletedRemoteAgentIDs.contains(lowerAgent),
                           var updated = self.workspaceTabs.agent(forKey: lowerChat), updated.id == stableUUID {
                            let old = updated.avatarFile
                            updated.avatarFile = filename
                            for key in activeKeys where self.workspaceTabs.agent(forKey: key)?.id == stableUUID {
                                self.workspaceTabs.setAgent(updated, forKey: key)
                            }
                            if let old, !self.workspaceTabs.agents.values.contains(where: { $0.avatarFile == old }) { self.agentAvatarStore.delete(filename: old) }
                            self.saveWorkspace()
                        }
                    }
                }
            }
        } else if !includeTurns, remote.avatarDataUrl == nil,
                  syncedRemoteProfileAgentIDs.contains(lowerAgent),
                  let oldAvatar = existingProfile?.avatarFile {
            var updated = profile
            updated.avatarFile = nil
            for key in activeKeys { workspaceTabs.setAgent(updated, forKey: key) }
            if !workspaceTabs.agents.values.contains(where: { $0.avatarFile == oldAvatar }) {
                agentAvatarStore.delete(filename: oldAvatar)
            }
        }

        if includeTurns, let turns = remote.activeChat?.turns, !turns.isEmpty {
            mergeRemoteTurns(turns, intoTaskAt: targetIndex, agentID: remote.id, chatID: chatID)
        }
        saveWorkspace()
    }

    private func mergeRemoteTurns(
        _ turns: [RemoteSyncedTurn],
        intoTaskAt index: Int,
        agentID: String,
        chatID: String,
        prependOlder: Bool = false
    ) {
        guard tasks.indices.contains(index) else { return }
        var addedRemoteNonMacTurn = false
        var prependedEntries: [TimelineEntry] = []
        for turn in turns {
            let userID = "remote-user-\(turn.request.lowercased())"
            let assistantID = "remote-assistant-\(turn.request.lowercased())"
            let errorID = "remote-error-\(turn.request.lowercased())"
            let timestamp = turn.updatedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? Date.now

            let hasRemoteImages = !(turn.images ?? []).isEmpty
            let cleanPrompt = hasRemoteImages ? stripSyntheticImageMarker(turn.prompt) : turn.prompt
            // Match either our deterministic remote entry ID OR a local Mac entry with the same UUID/prompt.
            let existingUserIdx = tasks[index].entries.firstIndex {
                $0.id.lowercased() == userID
                    || $0.id.lowercased() == turn.request.lowercased()
                    || ($0.kind == .user && !cleanPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && stripSyntheticImageMarker($0.body).trimmingCharacters(in: .whitespacesAndNewlines) == cleanPrompt.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if existingUserIdx == nil && (!cleanPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasRemoteImages) {
                let userTimestamp = turn.startedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? timestamp
                var userEntry = TimelineEntry(id: userID, kind: .user, title: "You", body: cleanPrompt, timestamp: userTimestamp)
                userEntry.activityGroupID = userID
                if prependOlder {
                    prependedEntries.append(userEntry)
                } else {
                    tasks[index].entries.append(userEntry)
                }
                if turn.source != "mac" { addedRemoteNonMacTurn = true }
            }
            if let remoteImages = turn.images, !remoteImages.isEmpty {
                let targetEntryID = existingUserIdx.map { tasks[index].entries[$0].id } ?? userID
                hydrateRemoteTurnImages(remoteImages, intoTaskID: tasks[index].id, userEntryID: targetEntryID)
            }

            if let items = turn.activity, !items.isEmpty {
                if prependOlder {
                    for item in items {
                        prependedEntries.append(makeRemoteActivityEntry(
                            item: item,
                            requestID: turn.request,
                            userID: userID,
                            timestamp: timestamp,
                            isStreaming: false
                        ))
                    }
                } else {
                    mergeRemoteActivityItems(
                        items,
                        intoTaskAt: index,
                        requestID: turn.request,
                        userID: userID,
                        timestamp: timestamp,
                        isStreaming: turn.state == "working"
                    )
                }
            }

            let replyBody = turn.state == "working" ? (turn.liveReply ?? turn.reply ?? "") : (turn.reply ?? "")
            if !replyBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let existingIdx = tasks[index].entries.firstIndex(where: { $0.id.lowercased() == assistantID }) {
                    tasks[index].entries[existingIdx].body = replyBody
                    tasks[index].entries[existingIdx].isStreaming = (turn.state == "working")
                    if turn.state != "working", let worked = turn.workedForSeconds {
                        tasks[index].entries[existingIdx].workedForSeconds = worked
                    }
                } else {
                    let alreadyMatchingBody = tasks[index].entries.contains {
                        $0.kind == .assistant && $0.body.trimmingCharacters(in: .whitespacesAndNewlines) == replyBody.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if !alreadyMatchingBody {
                        let assistantEntry = TimelineEntry(
                            id: assistantID,
                            kind: .assistant,
                            title: "Kolmogor",
                            body: replyBody,
                            timestamp: timestamp,
                            workedForSeconds: turn.state == "working" ? nil : turn.workedForSeconds,
                            isStreaming: turn.state == "working",
                            activityGroupID: userID
                        )
                        if prependOlder {
                            prependedEntries.append(assistantEntry)
                        } else {
                            tasks[index].entries.append(assistantEntry)
                        }
                        if turn.source != "mac" { addedRemoteNonMacTurn = true }
                    }
                }
            }

            let skipStaleMacServerError = turn.source == "mac" && tasks[index].runtimeThreadID != nil
            if let err = turn.error, !err.isEmpty,
               turn.state != "completed",
               !skipStaleMacServerError,
               !tasks[index].entries.contains(where: { $0.id.lowercased() == errorID }) {
                let errEntry = TimelineEntry(
                    id: errorID,
                    kind: .system,
                    title: turn.state == "paused" ? "Paused" : "Workspace",
                    body: err,
                    timestamp: timestamp,
                    activityGroupID: userID
                )
                if prependOlder {
                    prependedEntries.append(errEntry)
                } else {
                    tasks[index].entries.append(errEntry)
                }
            }
        }

        if !prependedEntries.isEmpty {
            tasks[index].entries.insert(contentsOf: prependedEntries, at: 0)
        }

        let taskID = tasks[index].id
        let preserveLocalLifecycle = activeTurnTaskIDs.contains(taskID)
            || continuingTaskIDs.contains(taskID)
            || tasks[index].restartInterruptedTurnID != nil
        if !prependOlder, let last = turns.last {
            if !preserveLocalLifecycle {
                switch last.state {
                case "working":
                    tasks[index].status = .running
                    let startedDate = last.startedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
                        ?? last.updatedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
                        ?? Date.now
                    remoteActiveTurnTimings[taskID] = RemoteActiveTurnTiming(
                        userEntryID: "remote-user-\(last.request.lowercased())",
                        startedAt: startedDate,
                        agentID: agentID,
                        chatID: chatID,
                        requestID: last.request,
                        source: last.source
                    )
                case "failed":
                    tasks[index].status = .failed
                    remoteActiveTurnTimings.removeValue(forKey: taskID)
                    interruptingTaskIDs.remove(taskID)
                case "completed":
                    tasks[index].status = .completed
                    remoteActiveTurnTimings.removeValue(forKey: taskID)
                    interruptingTaskIDs.remove(taskID)
                default:
                    tasks[index].status = .waiting
                    remoteActiveTurnTimings.removeValue(forKey: taskID)
                    interruptingTaskIDs.remove(taskID)
                }
            }
            if let ts = last.updatedAt {
                tasks[index].updatedAt = max(tasks[index].updatedAt, Date(timeIntervalSince1970: Double(ts) / 1000.0))
            }
            if !last.prompt.isEmpty {
                tasks[index].summary = last.prompt
            }
        }

        if addedRemoteNonMacTurn || (remoteSyncedTaskIDs.contains(tasks[index].id) && tasks[index].runtimeThreadID == nil && !tasks[index].entries.isEmpty) {
            remoteSyncNeedsContextHandoff.insert(tasks[index].id)
        }
        cacheConversation(for: tasks[index], agentID: agentID, chatID: chatID)
    }

    private func applyRemoteAgentDeleted(agentID: String, chatIds: [String]) {
        let lowerAgent = agentID.lowercased()
        var keys = Set(chatIds.map { $0.lowercased() })
        let owned = keys
        for (thread, origin) in runtimeHandoffOrigins where origin.agentID == lowerAgent || owned.contains(origin.chatID) {
            keys.insert(thread)
        }
        for (key, canonical) in remoteSyncCache.serverChatIDByLocalKey where owned.contains(canonical.lowercased()) {
            keys.insert(key.lowercased())
        }
        let matching = tasks.filter { $0.matchesAnyAgentID(in: keys) }
        for task in matching {
            keys.insert(task.id.lowercased())
            if let runtime = task.runtimeThreadID { keys.insert(runtime.lowercased()) }
        }
        let inserted = workspaceTabs.deletedRemoteAgentIDs.insert(lowerAgent).inserted
        guard inserted || !keys.isSubset(of: workspaceTabs.deletedAgentIDs) || !matching.isEmpty else { return }
        workspaceTabs.markAgentsDeleted(Array(keys))
        for window in workspaceWindows.all {
            let closed = Set(window.order.filter { $0.kind == .agent && keys.contains($0.id.lowercased()) })
            window.removeTransferred(closed)
            if let selected = window.selectedTaskID, keys.contains(selected.lowercased()) {
                window.selectedTaskID = window.order.first { $0.kind == .agent }?.id
            }
        }
        // A remote tombstone changes visibility. Keep runtime transcripts, drafts, and stored turns.
        tasks.removeAll { $0.matchesAnyAgentID(in: keys) }
        removeSavedChats(matching: keys)
        saveWorkspace()
    }

    private func applyRemoteAgentStartedFresh(agent: RemoteSyncedAgent, previousChatId: String?, activeChatId: String) {
        if let existingIndex = findLocalTask(agentID: agent.id, chatID: previousChatId, aliasID: nil) {
            let old = tasks[existingIndex]
            let lowerNew = activeChatId.lowercased()
            if old.id.lowercased() != lowerNew && old.runtimeThreadID?.lowercased() != lowerNew {
                let fresh = AgentTask(
                    id: activeChatId,
                    runtimeThreadID: nil,
                    title: "Untitled task",
                    summary: "",
                    status: .draft,
                    workspace: old.workspace,
                    model: old.model,
                    thinkingEffort: old.thinkingEffort
                )
                let owner = workspaceWindows.owner(of: .agent(old.id)) ?? workspaceTabs
                let wasSelected = owner.selectedTaskID == old.id
                tasks.insert(fresh, at: 0)
                remoteSyncedTaskIDs.insert(fresh.id)
                if !owner.order.contains(.agent(old.id)) {
                    owner.open(.agent(old.id))
                }
                owner.startConversation(after: old, newID: fresh.id)
                if wasSelected {
                    workspaceWindows.withWindow(owner) {
                        updateSelectedConversation(fresh.id, acknowledging: false)
                    }
                }
            }
        }
        applyRemoteAgentSnapshot(agent, includeTurns: false)
    }

    private func makeRemoteActivityEntry(
        item: RemoteSyncedActivityItem,
        requestID: String,
        userID: String,
        timestamp: Date,
        isStreaming: Bool
    ) -> TimelineEntry {
        let entryID = "remote-activity-\(requestID.lowercased())-\(item.id.lowercased())"
        if item.kind == "tool" {
            let status: ToolRunStatus
            switch item.status {
            case "running": status = .running
            case "failed": status = .failed
            case "pending": status = .needsApproval
            default: status = .succeeded
            }
            return TimelineEntry(
                id: entryID,
                kind: .tool,
                title: item.title.isEmpty ? "Tool" : item.title,
                body: item.body,
                timestamp: timestamp,
                toolEvent: ToolEvent(
                    name: "remoteActivity",
                    summary: item.title.isEmpty ? "Tool" : item.title,
                    status: status,
                    input: item.body,
                    output: nil
                ),
                isStreaming: false,
                activityGroupID: userID
            )
        }
        return TimelineEntry(
            id: entryID,
            kind: .reasoning,
            title: item.title.isEmpty ? "Thinking" : item.title,
            body: item.body,
            timestamp: timestamp,
            isStreaming: isStreaming,
            activityGroupID: userID
        )
    }

    private func mergeRemoteActivityItems(
        _ items: [RemoteSyncedActivityItem],
        intoTaskAt index: Int,
        requestID: String,
        userID: String,
        timestamp: Date,
        isStreaming: Bool
    ) {
        guard tasks.indices.contains(index), !items.isEmpty else { return }
        let assistantID = "remote-assistant-\(requestID.lowercased())"
        for item in items {
            let entry = makeRemoteActivityEntry(
                item: item,
                requestID: requestID,
                userID: userID,
                timestamp: timestamp,
                isStreaming: isStreaming
            )
            if let existing = tasks[index].entries.firstIndex(where: { $0.id.lowercased() == entry.id.lowercased() }) {
                tasks[index].entries[existing].title = entry.title
                tasks[index].entries[existing].body = entry.body
                tasks[index].entries[existing].toolEvent = entry.toolEvent
                tasks[index].entries[existing].isStreaming = entry.isStreaming
            } else if let assistantIdx = tasks[index].entries.firstIndex(where: { $0.id.lowercased() == assistantID }) {
                tasks[index].entries.insert(entry, at: assistantIdx)
            } else {
                tasks[index].entries.append(entry)
            }
        }
    }

    private func applyRemoteTurnStarted(
        agentID: String?,
        chatID: String,
        requestID: String,
        prompt: String,
        reply: String?,
        model: String?,
        source: String? = nil,
        startedAt: Int64? = nil,
        activity: [RemoteSyncedActivityItem]? = nil,
        images: [RemoteSyncedTurnImage]? = nil
    ) {
        let hasImages = !(images ?? []).isEmpty
        let cleanPrompt = hasImages ? stripSyntheticImageMarker(prompt) : prompt
        let summaryText = cleanPrompt.isEmpty && hasImages ? "Image" : cleanPrompt
        let index: Int
        let startedDate = startedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? Date.now
        if let existing = findLocalTask(agentID: agentID, chatID: chatID) {
            index = existing
        } else {
            let created = AgentTask(
                id: chatID,
                runtimeThreadID: nil,
                title: String(summaryText.prefix(80)),
                summary: summaryText,
                status: .running,
                updatedAt: .now,
                workspace: "No workspace selected",
                model: resolvedLocalModel(from: model),
                thinkingEffort: defaultThinkingEffort,
                entries: []
            )
            tasks.insert(created, at: 0)
            remoteSyncedTaskIDs.insert(created.id)
            if let agentID, let uuid = UUID(uuidString: agentID) {
                let profile = SavedWorkspace.Agent(id: uuid, name: created.title)
                workspaceTabs.setAgent(profile, for: created)
            }
            workspaceTabs.open(.agent(created.id), atEnd: false)
            index = 0
        }

        let userID = "remote-user-\(requestID.lowercased())"
        let existingUserIdx = tasks[index].entries.firstIndex {
            $0.id.lowercased() == userID || $0.id.lowercased() == requestID.lowercased()
        }
        if existingUserIdx == nil {
            var userEntry = TimelineEntry(id: userID, kind: .user, title: "You", body: cleanPrompt, timestamp: startedDate)
            userEntry.activityGroupID = userID
            tasks[index].entries.append(userEntry)
        }
        if let images, !images.isEmpty {
            let targetEntryID = existingUserIdx.map { tasks[index].entries[$0].id } ?? userID
            hydrateRemoteTurnImages(images, intoTaskID: tasks[index].id, userEntryID: targetEntryID)
        }
        if let activity, !activity.isEmpty {
            mergeRemoteActivityItems(
                activity,
                intoTaskAt: index,
                requestID: requestID,
                userID: userID,
                timestamp: startedDate,
                isStreaming: true
            )
        }
        if let reply, !reply.isEmpty {
            let assistantID = "remote-assistant-\(requestID.lowercased())"
            if !tasks[index].entries.contains(where: { $0.id.lowercased() == assistantID }) {
                tasks[index].entries.append(TimelineEntry(
                    id: assistantID,
                    kind: .assistant,
                    title: "Kolmogor",
                    body: reply,
                    timestamp: .now,
                    isStreaming: true,
                    activityGroupID: userID
                ))
            }
        }
        tasks[index].status = .running
        tasks[index].summary = prompt
        tasks[index].updatedAt = .now
        remoteActiveTurnTimings[tasks[index].id] = RemoteActiveTurnTiming(
            userEntryID: userID,
            startedAt: startedDate,
            agentID: agentID ?? remoteSyncCache.agentIDByChatID[chatID.lowercased()],
            chatID: chatID,
            requestID: requestID,
            source: source
        )
        if tasks[index].title == "Untitled task" || tasks[index].title == "New agent" {
            tasks[index].title = String(prompt.prefix(80))
        }
        remoteSyncNeedsContextHandoff.insert(tasks[index].id)
        if selectedTaskID == tasks[index].id {
            selectedEntryID = tasks[index].entries.last?.id
        }
        if let agentID {
            remoteSyncCache.agentIDByChatID[chatID.lowercased()] = agentID.lowercased()
            remoteSyncCache.serverChatIDByLocalKey[tasks[index].id.lowercased()] = chatID.lowercased()
            cacheConversation(for: tasks[index], agentID: agentID, chatID: chatID)
        }
    }

    private func applyRemoteTurnDelta(
        agentID: String?,
        chatID: String,
        requestID: String,
        delta: String,
        fullText: String,
        source: String? = nil,
        startedAt: Int64? = nil,
        activity: [RemoteSyncedActivityItem]? = nil
    ) {
        guard let index = findLocalTask(agentID: agentID, chatID: chatID) else { return }
        let taskID = tasks[index].id
        let assistantID = "remote-assistant-\(requestID.lowercased())"
        let userID = "remote-user-\(requestID.lowercased())"
        if remoteActiveTurnTimings[taskID] == nil {
            let startedDate = startedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? Date.now
            remoteActiveTurnTimings[taskID] = RemoteActiveTurnTiming(
                userEntryID: userID,
                startedAt: startedDate,
                agentID: agentID ?? remoteSyncCache.agentIDByChatID[chatID.lowercased()],
                chatID: chatID,
                requestID: requestID,
                source: source
            )
        }
        if let activity, !activity.isEmpty {
            mergeRemoteActivityItems(
                activity,
                intoTaskAt: index,
                requestID: requestID,
                userID: userID,
                timestamp: .now,
                isStreaming: true
            )
            // Insertion before the streaming assistant shifts indices; clear cached anchor cleanly.
            replyAnchor.removeValue(forKey: taskID)
        }

        if let anchor = replyAnchor[taskID],
           anchor.item == assistantID,
           taskStorage[index].entries.indices.contains(anchor.index),
           taskStorage[index].entries[anchor.index].id == assistantID,
           taskStorage[index].entries[anchor.index].isStreaming,
           !delta.isEmpty {
            let current = taskStorage[index].entries[anchor.index].body
            let nextDelta = !fullText.isEmpty && fullText.hasPrefix(current)
                ? String(fullText.dropFirst(current.count))
                : delta
            if !nextDelta.isEmpty {
                let offset = current.utf8.count
                taskStorage[index].entries[anchor.index].body.append(contentsOf: nextDelta)
                taskStorage[index].updatedAt = .now
                replyAppends.send(.init(task: taskID, item: assistantID, text: nextDelta, index: anchor.index, offset: offset))
                return
            }
        }

        let slot: Int
        if let entryIndex = tasks[index].entries.firstIndex(where: { $0.id.lowercased() == assistantID }) {
            let existingBody = tasks[index].entries[entryIndex].body
            tasks[index].entries[entryIndex].body = !fullText.isEmpty ? fullText : (existingBody + delta)
            tasks[index].entries[entryIndex].isStreaming = true
            slot = entryIndex
        } else {
            let initial = !fullText.isEmpty ? fullText : delta
            guard !initial.isEmpty else { return }
            slot = tasks[index].entries.count
            tasks[index].entries.append(TimelineEntry(
                id: assistantID,
                kind: .assistant,
                title: "Kolmogor",
                body: initial,
                timestamp: .now,
                isStreaming: true,
                activityGroupID: userID
            ))
        }
        tasks[index].status = .running
        tasks[index].updatedAt = .now
        if selectedTaskID == taskID { selectedEntryID = assistantID }
        if !taskStorage[index].entries[slot].body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            replyAnchor[taskID] = (assistantID, slot)
        }
    }

    private func applyRemoteTurnSettled(
        agentID: String?,
        chatID: String,
        requestID: String,
        prompt: String,
        reply: String?,
        error: String?,
        state: String,
        model: String?,
        startedAt: Int64? = nil,
        workedForSeconds: Double? = nil,
        activity: [RemoteSyncedActivityItem]? = nil,
        images: [RemoteSyncedTurnImage]? = nil
    ) {
        if findLocalTask(agentID: agentID, chatID: chatID) == nil {
            applyRemoteTurnStarted(agentID: agentID, chatID: chatID, requestID: requestID, prompt: prompt, reply: nil, model: model, startedAt: startedAt, activity: activity, images: images)
        }
        guard let index = findLocalTask(agentID: agentID, chatID: chatID) else { return }
        let taskID = tasks[index].id
        if activeTurnTaskIDs.contains(taskID),
           let active = activeMirroredTurns[taskID],
           active.requestID.lowercased() == requestID.lowercased(),
           state == "interrupted" {
            // Our local Mac turn is still running; ignore a server-side stale-mirror
            // retirement and immediately re-heartbeat so the server restores working state.
            pushMirrorHeartbeat(taskID: taskID, bypassSuppression: true)
            return
        }
        replyAnchor.removeValue(forKey: taskID)
        let remoteTiming = remoteActiveTurnTimings.removeValue(forKey: taskID)
        let userID = "remote-user-\(requestID.lowercased())"
        let assistantID = "remote-assistant-\(requestID.lowercased())"
        let errorID = "remote-error-\(requestID.lowercased())"
        let computedWorked: TimeInterval? = {
            if let workedForSeconds, workedForSeconds >= 0 { return workedForSeconds }
            if let startedAt {
                return max(0, Date.now.timeIntervalSince(Date(timeIntervalSince1970: Double(startedAt) / 1000.0)))
            }
            if let remoteTiming {
                return max(0, Date.now.timeIntervalSince(remoteTiming.startedAt))
            }
            return nil
        }()

        let hasImages = !(images ?? []).isEmpty
        let cleanPrompt = hasImages ? stripSyntheticImageMarker(prompt) : prompt
        let existingUserIdx = tasks[index].entries.firstIndex {
            $0.id.lowercased() == userID || $0.id.lowercased() == requestID.lowercased()
        }
        if existingUserIdx == nil,
           (!cleanPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasImages) {
            let userTs = startedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? Date.now
            var userEntry = TimelineEntry(id: userID, kind: .user, title: "You", body: cleanPrompt, timestamp: userTs)
            userEntry.activityGroupID = userID
            tasks[index].entries.append(userEntry)
        }
        if let images, !images.isEmpty {
            let targetEntryID = existingUserIdx.map { tasks[index].entries[$0].id } ?? userID
            hydrateRemoteTurnImages(images, intoTaskID: taskID, userEntryID: targetEntryID)
        }

        if let activity, !activity.isEmpty {
            mergeRemoteActivityItems(
                activity,
                intoTaskAt: index,
                requestID: requestID,
                userID: userID,
                timestamp: .now,
                isStreaming: false
            )
        } else {
            for idx in tasks[index].entries.indices where tasks[index].entries[idx].activityGroupID == userID && tasks[index].entries[idx].kind == .reasoning {
                tasks[index].entries[idx].isStreaming = false
            }
        }

        if let reply, !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let entryIdx = tasks[index].entries.firstIndex(where: { $0.id.lowercased() == assistantID }) {
                tasks[index].entries[entryIdx].body = reply
                tasks[index].entries[entryIdx].isStreaming = false
                if state == "completed", let computedWorked {
                    tasks[index].entries[entryIdx].workedForSeconds = computedWorked
                }
            } else {
                tasks[index].entries.append(TimelineEntry(
                    id: assistantID,
                    kind: .assistant,
                    title: "Kolmogor",
                    body: reply,
                    timestamp: .now,
                    workedForSeconds: state == "completed" ? computedWorked : nil,
                    isStreaming: false,
                    activityGroupID: userID
                ))
            }
        } else if let entryIdx = tasks[index].entries.firstIndex(where: { $0.id.lowercased() == assistantID }) {
            tasks[index].entries[entryIdx].isStreaming = false
        }

        if let error, !error.isEmpty,
           state != "completed",
           !tasks[index].entries.contains(where: { $0.id.lowercased() == errorID }) {
            tasks[index].entries.append(TimelineEntry(
                id: errorID,
                kind: .system,
                title: state == "paused" ? "Paused" : "Workspace",
                body: error,
                timestamp: .now,
                activityGroupID: userID
            ))
        }

        if !activeTurnTaskIDs.contains(taskID) && !continuingTaskIDs.contains(taskID) {
            interruptingTaskIDs.remove(taskID)
            switch state {
            case "completed": tasks[index].status = .completed
            case "failed": tasks[index].status = .failed
            default: tasks[index].status = .waiting
            }
            if queuedPrompts[taskID, default: []].isEmpty {
                applyPendingRemoteModelIfEligible(taskID: taskID)
            }
        }
        tasks[index].updatedAt = .now
        remoteSyncNeedsContextHandoff.insert(taskID)
        if selectedTaskID == taskID {
            selectedEntryID = tasks[index].entries.last?.id
        }
        if let agentID = agentID ?? remoteSyncCache.agentIDByChatID[chatID.lowercased()] {
            cacheConversation(for: tasks[index], agentID: agentID, chatID: chatID)
        }
    }

    func remotePauseTarget(for task: AgentTask) -> (agentID: String?, chatID: String, requestID: String)? {
        if let active = remoteActiveTurnTimings[task.id],
           let chatID = active.chatID,
           let requestID = active.requestID {
            let agentID = active.agentID ?? remoteSyncCache.agentIDByChatID[chatID.lowercased()]
            return (agentID: agentID, chatID: chatID, requestID: requestID)
        }
        guard let lastRemoteUser = task.entries.last(where: { $0.kind == .user && $0.id.lowercased().hasPrefix("remote-user-") }) else {
            return nil
        }
        let rawReq = String(lastRemoteUser.id.dropFirst("remote-user-".count)).lowercased()
        guard UUID(uuidString: rawReq) != nil else { return nil }
        let identity = resolveSyncIdentity(for: task)
        return (agentID: identity.agentID, chatID: identity.chatID, requestID: rawReq)
    }

    private func applyRemoteTurnPauseRequested(agentID: String?, chatID: String?, requestID: String) {
        let lowerReq = requestID.lowercased()
        let matchedTaskID: AgentTask.ID? = {
            if let hit = activeMirroredTurns.first(where: { $0.value.requestID.lowercased() == lowerReq })?.key {
                return hit
            }
            if let idx = findLocalTask(agentID: agentID, chatID: chatID) {
                return tasks[idx].id
            }
            return nil
        }()
        guard let taskID = matchedTaskID else { return }
        if activeTurnTaskIDs.contains(taskID) {
            if !interruptingTaskIDs.contains(taskID) {
                Task { @MainActor [weak self] in
                    _ = await self?.interrupt(taskID: taskID)
                }
            }
        } else if tasks.contains(where: { $0.id == taskID && $0.status == .running }) {
            interruptingTaskIDs.insert(taskID)
        }
    }

    func hydrateRemoteConversation(agentID: String, chatID: String) async {
        guard let transport = agentSyncTransport, !isShuttingDown else { return }
        guard let response = try? await transport.fetchConversation(agentID: agentID, chatID: chatID, before: nil) else { return }
        guard !Task.isCancelled, !isShuttingDown else { return }
        withRemoteSyncSuppression {
            applyRemoteAgentSnapshot(response.agent, includeTurns: false)
            if let idx = findLocalTask(agentID: agentID, chatID: chatID) {
                mergeRemoteTurns(response.chat.turns, intoTaskAt: idx, agentID: agentID, chatID: chatID)
            }
        }
        if let nextCursor = response.chat.next {
            await hydrateOlderRemoteTurns(agentID: agentID, chatID: chatID, initialBefore: nextCursor)
        } else {
            persistRemoteSyncCache()
        }
    }

    private func hydrateOlderRemoteTurns(agentID: String, chatID: String, initialBefore: Int) async {
        guard let transport = agentSyncTransport, !isShuttingDown else { return }
        var cursor: Int? = initialBefore
        var pagesFetched = 0
        while let before = cursor, pagesFetched < 10, !Task.isCancelled, !isShuttingDown {
            pagesFetched += 1
            guard let pageRes = try? await transport.fetchConversation(agentID: agentID, chatID: chatID, before: before) else {
                break
            }
            guard !Task.isCancelled, !isShuttingDown else { break }
            let olderTurns = pageRes.chat.turns
            if olderTurns.isEmpty { break }
            withRemoteSyncSuppression {
                if let idx = findLocalTask(agentID: agentID, chatID: chatID) {
                    mergeRemoteTurns(olderTurns, intoTaskAt: idx, agentID: agentID, chatID: chatID, prependOlder: true)
                }
            }
            if let nextCursor = pageRes.chat.next, nextCursor < before {
                cursor = nextCursor
            } else {
                cursor = nil
            }
        }
        persistRemoteSyncCache()
    }

    // MARK: - Outbound Mirroring (Mac -> Server -> Phone)

    func runtimeHandoffOrigin(for task: AgentTask) -> RuntimeHandoffOrigin? {
        task.handoffOrigin ?? task.runtimeThreadID.flatMap { runtimeHandoffOrigins[$0.lowercased()] }
            ?? runtimeHandoffOrigins[backendTaskID(for: task.id).lowercased()]
    }

    func resolveSyncIdentity(for task: AgentTask) -> (agentID: String, chatID: String, aliasID: String?) {
        if let origin = runtimeHandoffOrigin(for: task) {
            let alias = task.runtimeThreadID?.lowercased()
            for key in [task.id.lowercased(), alias].compactMap({ $0 }) {
                remoteSyncCache.serverChatIDByLocalKey[key] = origin.chatID
                remoteSyncCache.agentIDByChatID[key] = origin.agentID
            }
            return (origin.agentID, origin.chatID, alias == origin.chatID ? nil : alias)
        }
        let lowerTaskID = task.id.lowercased()
        let lowerThreadID = task.runtimeThreadID?.lowercased()

        let existingServerChat = lowerThreadID.flatMap { remoteSyncCache.serverChatIDByLocalKey[$0] }
            ?? remoteSyncCache.serverChatIDByLocalKey[lowerTaskID]
        let canonicalChatID: String
        if let existingServerChat {
            canonicalChatID = existingServerChat
        } else if let rt = task.runtimeThreadID, let uuid = UUID(uuidString: rt) {
            canonicalChatID = uuid.uuidString.lowercased()
        } else if let uuid = UUID(uuidString: task.id) {
            canonicalChatID = uuid.uuidString.lowercased()
        } else {
            canonicalChatID = UUID().uuidString.lowercased()
        }

        let agentID: String
        if let profile = workspaceTabs.agent(for: task) {
            agentID = profile.id.uuidString.lowercased()
        } else if let mapped = remoteSyncCache.agentIDByChatID[canonicalChatID] {
            agentID = mapped
        } else {
            let uuid = UUID(uuidString: canonicalChatID) ?? UUID()
            agentID = uuid.uuidString.lowercased()
            let fallbackName = (task.title == "Untitled task" || task.title.isEmpty) ? "New agent" : task.title
            let createdProfile = SavedWorkspace.Agent(id: uuid, name: fallbackName)
            workspaceTabs.setAgent(createdProfile, for: task)
        }

        remoteSyncCache.serverChatIDByLocalKey[lowerTaskID] = canonicalChatID
        if let lowerThreadID {
            remoteSyncCache.serverChatIDByLocalKey[lowerThreadID] = canonicalChatID
        }
        remoteSyncCache.agentIDByChatID[canonicalChatID] = agentID

        let alias: String? = (lowerThreadID != nil && lowerThreadID != canonicalChatID) ? lowerThreadID : nil
        return (agentID: agentID, chatID: canonicalChatID, aliasID: alias)
    }

    private func enqueueOutboundSync(key: String, operation: @escaping @MainActor () async -> Void) {
        let previous = remoteSyncOutboundTasks[key]
        remoteSyncOutboundTasks[key] = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled, !self.isShuttingDown else { return }
            await operation()
        }
    }

    func syncAgentProfileToServer(taskID: String, includeAvatar: Bool = true, bumpUpdatedAt: Bool = false) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown,
              let task = resolveAgentTask(id: taskID) else { return }
        let profile = workspaceTabs.agent(for: task)
        let identity = resolveSyncIdentity(for: task)
        let payload = makeAgentUpsertPayload(
            for: task,
            profile: profile,
            identity: identity,
            includeAvatar: includeAvatar,
            bumpUpdatedAt: bumpUpdatedAt
        )
        persistRemoteSyncCache()
        enqueueOutboundSync(key: "agent:\(identity.agentID)") { [weak self] in
            guard let self else { return }
            do {
                let res = try await transport.upsertAgent(agentID: identity.agentID, payload: payload)
                self.syncedRemoteProfileAgentIDs.insert(identity.agentID)
                if let seq = res.syncSeq, seq > self.remoteSyncCache.lastSyncSeq {
                    self.remoteSyncCache.lastSyncSeq = seq
                }
            } catch {
                Self.remoteSyncLog.debug("outbound agent upsert skipped")
            }
        }
    }

    func syncStartFreshToServer(oldTask: AgentTask, newTask: AgentTask) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown else { return }
        let profile = workspaceTabs.agent(for: newTask) ?? workspaceTabs.agent(for: oldTask)
        let agentID = (profile?.id ?? UUID(uuidString: oldTask.id) ?? UUID()).uuidString.lowercased()
        let newChatID = (UUID(uuidString: newTask.id) ?? UUID()).uuidString.lowercased()
        remoteSyncCache.serverChatIDByLocalKey[newTask.id.lowercased()] = newChatID
        remoteSyncCache.agentIDByChatID[newChatID] = agentID
        persistRemoteSyncCache()
        let title = profile?.name ?? newTask.title
        let model = remoteModelID(for: newTask.model, thinkingEffort: newTask.thinkingEffort)
        enqueueOutboundSync(key: "agent:\(agentID)") { [weak self] in
            guard let self else { return }
            do {
                let res = try await transport.startFresh(agentID: agentID, newChatID: newChatID, title: title, model: model)
                if let seq = res.syncSeq, seq > self.remoteSyncCache.lastSyncSeq {
                    self.remoteSyncCache.lastSyncSeq = seq
                }
            } catch {
                Self.remoteSyncLog.debug("outbound start-fresh skipped")
            }
        }
    }

    func syncDeleteAgentToServer(agentID: String) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown else { return }
        let lower = agentID.lowercased()
        enqueueOutboundSync(key: "agent:\(lower)") {
            _ = try? await transport.deleteAgent(agentID: lower)
        }
    }

    func syncChatRebindToServer(taskID: String, draftID: String, threadID: String) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown,
              let task = tasks.first(where: { $0.id == taskID }) else { return }
        let identity = resolveSyncIdentity(for: task)
        let lowerThread = threadID.lowercased()
        remoteSyncCache.serverChatIDByLocalKey[lowerThread] = identity.chatID
        persistRemoteSyncCache()
        guard lowerThread != identity.chatID else { return }
        enqueueOutboundSync(key: "agent:\(identity.agentID)") {
            _ = try? await transport.rebindChat(agentID: identity.agentID, chatID: identity.chatID, aliasID: lowerThread)
        }
    }

    func mirrorLocalTurnStarted(
        taskID: AgentTask.ID,
        requestID: String,
        prompt: String,
        model: String,
        startedAt explicitStartedAt: Date? = nil,
        images: [TimelineImage]? = nil
    ) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown,
              let task = tasks.first(where: { $0.id == taskID }) else { return }
        let profile = workspaceTabs.agent(for: task)
        let identity = resolveSyncIdentity(for: task)
        let normalizedRequest = UUID(uuidString: requestID)?.uuidString.lowercased()
            ?? deterministicUUID(from: "\(task.id.lowercased()):\(requestID.lowercased())")
        let startedAt = explicitStartedAt ?? currentLocalTurnStartedAt(for: taskID) ?? Date.now
        let startedAtMs = Int64(startedAt.timeIntervalSince1970 * 1000)
        let syncedModel = remoteModelID(for: model, thinkingEffort: task.thinkingEffort)
        activeMirroredTurns[taskID]?.pendingDeltaTask?.cancel()
        activeMirroredTurns[taskID]?.heartbeatTask?.cancel()
        let heartbeatInterval = remoteMirrorHeartbeatInterval
        let heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: heartbeatInterval)
                guard let self, !Task.isCancelled, !self.isShuttingDown,
                      let active = self.activeMirroredTurns[taskID],
                      active.requestID == normalizedRequest else { return }
                let lastActive = active.lastStreamPush ?? active.createdAt
                guard (ContinuousClock.now - lastActive) >= heartbeatInterval else { continue }
                self.pushMirrorHeartbeat(taskID: taskID)
            }
        }
        activeMirroredTurns[taskID] = ActiveMirroredTurn(
            agentID: identity.agentID,
            chatID: identity.chatID,
            requestID: normalizedRequest,
            prompt: prompt,
            model: syncedModel,
            startedAt: startedAt,
            createdAt: .now,
            heartbeatTask: heartbeatTask
        )
        persistRemoteSyncCache()
        if !syncedRemoteProfileAgentIDs.contains(identity.agentID) {
            syncAgentProfileToServer(taskID: taskID, includeAvatar: true)
        }

        let handoffOrigin = runtimeHandoffOrigin(for: task)
        let localImages = images ?? []
        let cleanPrompt = localImages.isEmpty
            ? cleanSyncedUserPrompt(prompt)
            : stripSyntheticImageMarker(cleanSyncedUserPrompt(prompt))
        let basePrompt = cleanPrompt.isEmpty && localImages.isEmpty ? prompt : cleanPrompt
        let titleCandidate = task.title == "Untitled task"
            ? String((basePrompt.isEmpty ? "Image" : basePrompt).prefix(80))
            : task.title
        let agentName = profile?.name
        let instructions = profile?.instructions
        let updatedAtMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        let store = chatImageStore

        enqueueOutboundSync(key: "turn:\(identity.chatID)") { [weak self] in
            var uploadedIDs: [String] = []
            var remoteIDByLocalID: [String: String] = [:]
            for img in localImages.prefix(4) {
                if let existingRemote = img.remoteID, UUID(uuidString: existingRemote) != nil {
                    uploadedIDs.append(existingRemote.lowercased())
                    continue
                }
                guard let prepared = store.prepareForRemoteUpload(img) else { continue }
                if let uploaded = try? await transport.uploadChatImage(
                    data: prepared.data,
                    mimeType: prepared.mimeType,
                    filename: prepared.filename,
                    width: prepared.width,
                    height: prepared.height
                ) {
                    let remoteLower = uploaded.id.lowercased()
                    uploadedIDs.append(remoteLower)
                    remoteIDByLocalID[img.id] = remoteLower
                }
            }
            if !remoteIDByLocalID.isEmpty, let self {
                await MainActor.run {
                    self.recordUploadedRemoteImageIDs(remoteIDByLocalID, taskID: taskID, entryID: requestID)
                }
            }
            let payload = RemoteMirrorTurnStartPayload(
                request: normalizedRequest,
                prompt: basePrompt,
                reply: nil,
                error: nil,
                state: "working",
                model: syncedModel,
                source: "mac",
                title: titleCandidate,
                agentName: agentName,
                instructions: instructions,
                updatedAt: updatedAtMs,
                clientId: transport.clientID,
                startedAt: startedAtMs,
                imageIds: uploadedIDs.isEmpty ? nil : uploadedIDs,
                handoffOrigin: handoffOrigin
            )
            _ = try? await transport.mirrorTurnStart(agentID: identity.agentID, chatID: identity.chatID, payload: payload)
        }
    }

    func syncTaskAndTurnsToServer(taskID: AgentTask.ID) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown,
              let task = resolveAgentTask(id: taskID),
              !task.matchesAnyAgentID(in: workspaceWindows.primary.deletedAgentIDs) else { return }
        let profile = workspaceTabs.agent(for: task)
        let identity = resolveSyncIdentity(for: task)
        let payload = makeAgentUpsertPayload(for: task, profile: profile, identity: identity, includeAvatar: true)
        let turns = extractBackfillTurns(from: task, excludingRequests: [], excludingPrompts: [])
        let title = task.title
        let agentName = sanitizedRemoteAgentName(profile?.name ?? (task.title == "Untitled task" ? "New agent" : task.title))
        let taskSnapshot = task
        persistRemoteSyncCache()
        enqueueOutboundSync(key: "agent:\(identity.agentID)") { [weak self] in
            guard let self else { return }
            if (try? await transport.upsertAgent(agentID: identity.agentID, payload: payload)) != nil {
                self.syncedRemoteProfileAgentIDs.insert(identity.agentID)
            }
            await self.uploadBackfillChunks(
                agentID: identity.agentID,
                chatID: identity.chatID,
                title: title,
                agentName: agentName,
                archived: false,
                turns: turns,
                transport: transport,
                sourceTask: taskSnapshot
            )
        }
    }

    func pushMirrorHeartbeat(taskID: AgentTask.ID, bypassSuppression: Bool = false) {
        guard (bypassSuppression || !isApplyingRemoteSync), let transport = agentSyncTransport, !isShuttingDown,
              var active = activeMirroredTurns[taskID] else { return }
        active.lastStreamPush = .now
        activeMirroredTurns[taskID] = active
        let payload = RemoteMirrorTurnUpdatePayload(
            delta: nil,
            reply: nil,
            error: nil,
            state: "working",
            model: active.model,
            clientId: transport.clientID,
            startedAt: Int64(active.startedAt.timeIntervalSince1970 * 1000)
        )
        enqueueOutboundSync(key: "turn:\(active.chatID)") {
            _ = try? await transport.mirrorTurnUpdate(
                agentID: active.agentID,
                chatID: active.chatID,
                requestID: active.requestID,
                payload: payload
            )
        }
    }

    @discardableResult
    func applyRemoteModelSelectionIfValid(_ remoteModel: String, taskID: AgentTask.ID) -> Bool {
        guard !remoteModel.isEmpty,
              let index = tasks.firstIndex(where: { $0.id == taskID }),
              let resolved = resolvedLocalModelSelection(from: remoteModel) else { return false }
        let nextEffort = resolved.thinkingEffort
            ?? (tasks[index].model == resolved.modelID ? tasks[index].thinkingEffort : nil)
        if tasks[index].model != resolved.modelID || tasks[index].thinkingEffort != nextEffort {
            if tasks[index].runtimeThreadID != nil, boundModelByTask[taskID] == nil {
                boundModelByTask[taskID] = tasks[index].model
            }
            tasks[index].model = resolved.modelID
            tasks[index].thinkingEffort = nextEffort
            rememberThreadSelection(tasks[index])
            contextUsageByTask.removeValue(forKey: taskID)
            compactionStateByTask.removeValue(forKey: taskID)
        }
        return true
    }

    func applyPendingRemoteModelIfEligible(taskID: AgentTask.ID) {
        guard canChangeModel(for: taskID),
              let pending = pendingRemoteModelByTask.removeValue(forKey: taskID) else { return }
        if applyRemoteModelSelectionIfValid(pending, taskID: taskID) {
            saveWorkspace()
        }
    }

    private func buildSyncedActivityItems(from entries: [TimelineEntry]) -> [RemoteSyncedActivityItem] {
        var qualifying: [TimelineEntry] = []
        qualifying.reserveCapacity(entries.count)
        for entry in entries where entry.kind == .reasoning || entry.kind == .tool {
            let trimmedBody = entry.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if entry.kind == .reasoning && (trimmedBody.isEmpty || trimmedBody == "Reasoning completed.") {
                continue
            }
            qualifying.append(entry)
        }
        let recent = qualifying.suffix(30)
        var out: [RemoteSyncedActivityItem] = []
        out.reserveCapacity(recent.count)
        for entry in recent {
            let trimmedBody = entry.body.trimmingCharacters(in: .whitespacesAndNewlines)
            let title: String
            let body: String
            let status: String?
            if entry.kind == .tool {
                let rawTitle = entry.toolEvent?.summary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                title = truncateUTF8(rawTitle.isEmpty ? entry.title : rawTitle, maxBytes: 220, suffix: "…")
                let rawBody = entry.toolEvent?.input.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmedBody
                body = truncateUTF8(rawBody, maxBytes: 1_800)
                switch entry.toolEvent?.status {
                case .running: status = "running"
                case .failed: status = "failed"
                case .needsApproval: status = "pending"
                case .succeeded: status = "succeeded"
                case .none: status = nil
                }
            } else {
                title = truncateUTF8(entry.title.isEmpty ? "Thinking" : entry.title, maxBytes: 220, suffix: "…")
                body = truncateUTF8(trimmedBody, maxBytes: 1_800)
                status = nil
            }
            out.append(RemoteSyncedActivityItem(
                id: String(entry.id.prefix(120)),
                kind: entry.kind == .tool ? "tool" : "reasoning",
                title: title,
                body: body,
                status: status
            ))
        }
        return out
    }

    private func currentTurnActivityItems(for task: AgentTask) -> [RemoteSyncedActivityItem] {
        if let groupID = activeActivityGroupID(for: task.id) {
            let grouped = task.entries.filter { $0.activityGroupID == groupID }
            if !grouped.isEmpty {
                return buildSyncedActivityItems(from: grouped)
            }
        }
        if let lastUserIdx = task.entries.lastIndex(where: { $0.kind == .user }),
           lastUserIdx + 1 < task.entries.count {
            return buildSyncedActivityItems(from: Array(task.entries[(lastUserIdx + 1)...]))
        }
        return []
    }

    func mirrorLocalTurnActivity(taskID: AgentTask.ID) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown,
              var active = activeMirroredTurns[taskID],
              let task = tasks.first(where: { $0.id == taskID }) else { return }
        let items = currentTurnActivityItems(for: task)
        guard !items.isEmpty else { return }
        let sig = items.map { "\($0.id)|\($0.status ?? "")|\($0.body.count)" }.joined(separator: ";")
        guard sig != active.lastActivitySignature else { return }
        active.lastActivitySignature = sig
        let startedAtMs = Int64(active.startedAt.timeIntervalSince1970 * 1000)
        let now = ContinuousClock.now
        let shouldPushNow = active.lastStreamPush.map { (now - $0) >= .milliseconds(250) } ?? true
        if shouldPushNow {
            active.lastStreamPush = now
            active.pendingDeltaTask?.cancel()
            active.pendingDeltaTask = nil
            activeMirroredTurns[taskID] = active
            let payload = RemoteMirrorTurnUpdatePayload(
                delta: nil,
                reply: active.latestReply.isEmpty ? nil : active.latestReply,
                error: nil,
                state: "working",
                model: active.model,
                clientId: transport.clientID,
                startedAt: startedAtMs,
                activity: items
            )
            enqueueOutboundSync(key: "turn:\(active.chatID)") {
                _ = try? await transport.mirrorTurnUpdate(
                    agentID: active.agentID,
                    chatID: active.chatID,
                    requestID: active.requestID,
                    payload: payload
                )
            }
        } else {
            active.pendingDeltaTask?.cancel()
            active.pendingDeltaTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(260))
                guard let self, !Task.isCancelled, !self.isShuttingDown,
                      var latest = self.activeMirroredTurns[taskID],
                      let latestTask = self.tasks.first(where: { $0.id == taskID }) else { return }
                let latestItems = self.currentTurnActivityItems(for: latestTask)
                latest.lastStreamPush = .now
                latest.pendingDeltaTask = nil
                self.activeMirroredTurns[taskID] = latest
                let payload = RemoteMirrorTurnUpdatePayload(
                    delta: nil,
                    reply: latest.latestReply.isEmpty ? nil : latest.latestReply,
                    error: nil,
                    state: "working",
                    model: latest.model,
                    clientId: transport.clientID,
                    startedAt: Int64(latest.startedAt.timeIntervalSince1970 * 1000),
                    activity: latestItems.isEmpty ? nil : latestItems
                )
                self.enqueueOutboundSync(key: "turn:\(latest.chatID)") {
                    _ = try? await transport.mirrorTurnUpdate(
                        agentID: latest.agentID,
                        chatID: latest.chatID,
                        requestID: latest.requestID,
                        payload: payload
                    )
                }
            }
            activeMirroredTurns[taskID] = active
        }
    }

    func mirrorLocalTurnDelta(taskID: AgentTask.ID, delta: String, fullText: String) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown,
              var active = activeMirroredTurns[taskID] else { return }
        active.latestReply = fullText
        let startedAtMs = Int64(active.startedAt.timeIntervalSince1970 * 1000)
        let now = ContinuousClock.now
        let shouldPushNow: Bool
        if let last = active.lastStreamPush {
            shouldPushNow = (now - last) >= .milliseconds(150)
        } else {
            shouldPushNow = true
        }
        if shouldPushNow {
            active.lastStreamPush = now
            active.pendingDeltaTask?.cancel()
            active.pendingDeltaTask = nil
            activeMirroredTurns[taskID] = active
            let payload = RemoteMirrorTurnUpdatePayload(
                delta: delta,
                reply: fullText,
                error: nil,
                state: "working",
                model: active.model,
                clientId: transport.clientID,
                startedAt: startedAtMs
            )
            enqueueOutboundSync(key: "turn:\(active.chatID)") {
                _ = try? await transport.mirrorTurnUpdate(
                    agentID: active.agentID,
                    chatID: active.chatID,
                    requestID: active.requestID,
                    payload: payload
                )
            }
        } else {
            active.pendingDeltaTask?.cancel()
            active.pendingDeltaTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, !Task.isCancelled, !self.isShuttingDown,
                      var latest = self.activeMirroredTurns[taskID] else { return }
                latest.lastStreamPush = .now
                latest.pendingDeltaTask = nil
                self.activeMirroredTurns[taskID] = latest
                let payload = RemoteMirrorTurnUpdatePayload(
                    delta: nil,
                    reply: latest.latestReply,
                    error: nil,
                    state: "working",
                    model: latest.model,
                    clientId: transport.clientID,
                    startedAt: Int64(latest.startedAt.timeIntervalSince1970 * 1000)
                )
                self.enqueueOutboundSync(key: "turn:\(latest.chatID)") {
                    _ = try? await transport.mirrorTurnUpdate(
                        agentID: latest.agentID,
                        chatID: latest.chatID,
                        requestID: latest.requestID,
                        payload: payload
                    )
                }
            }
            activeMirroredTurns[taskID] = active
        }
    }

    func observeLocalAssistantEntry(taskID: AgentTask.ID, body: String) {
        guard var active = activeMirroredTurns[taskID], !body.isEmpty else { return }
        active.latestReply = body
        activeMirroredTurns[taskID] = active
    }

    func mirrorLocalTurnFinished(taskID: AgentTask.ID, status: TaskStatus, explicitError: String? = nil, wasPaused: Bool = false) {
        guard !isApplyingRemoteSync, let transport = agentSyncTransport, !isShuttingDown,
              let active = activeMirroredTurns.removeValue(forKey: taskID) else { return }
        active.pendingDeltaTask?.cancel()
        active.heartbeatTask?.cancel()

        let task = tasks.first(where: { $0.id == taskID })
        let finalReply: String? = {
            if !active.latestReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return active.latestReply
            }
            if let lastAssistant = task?.entries.last(where: { $0.kind == .assistant && !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return lastAssistant.body
            }
            return nil
        }()
        let finalError: String? = explicitError ?? (status == .failed
            ? task?.entries.last(where: { $0.kind == .system })?.body ?? "The agent failed to complete this reply."
            : nil)
        let wireState: String
        switch status {
        case .completed: wireState = finalReply != nil ? "completed" : "interrupted"
        case .failed: wireState = "failed"
        default: wireState = "interrupted"
        }

        let lastAssistantEntry = task?.entries.last(where: { $0.kind == .assistant && !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let workedForSeconds: Double = lastAssistantEntry?.workedForSeconds ?? max(0, Date.now.timeIntervalSince(active.startedAt))
        let finalActivity = task.map { currentTurnActivityItems(for: $0) } ?? []
        let modelForUpdate = task.map { remoteModelID(for: $0.model, thinkingEffort: $0.thinkingEffort) } ?? active.model
        let startedAtMs = Int64(active.startedAt.timeIntervalSince1970 * 1000)
        let previewRoots = Self.localMarkdownImageRoots(workspace: task?.workspace, artifactDirectory: task?.artifactDirectory)
        let clientID = transport.clientID
        enqueueOutboundSync(key: "turn:\(active.chatID)") {
            let rewrittenReply: String?
            if let finalReply, !previewRoots.isEmpty {
                rewrittenReply = await Self.rewriteLocalReplyImagesForRemote(
                    reply: finalReply,
                    roots: previewRoots,
                    transport: transport
                )
            } else {
                rewrittenReply = finalReply
            }
            let payload = RemoteMirrorTurnUpdatePayload(
                delta: nil,
                reply: rewrittenReply,
                error: finalError,
                state: wireState,
                model: modelForUpdate,
                clientId: clientID,
                startedAt: startedAtMs,
                workedForSeconds: workedForSeconds,
                activity: finalActivity.isEmpty ? nil : finalActivity,
                pauseRequested: wasPaused ? true : nil
            )
            _ = try? await transport.mirrorTurnUpdate(
                agentID: active.agentID,
                chatID: active.chatID,
                requestID: active.requestID,
                payload: payload
            )
        }
    }

    // MARK: - Context Handoff When Continuing a Phone Conversation on Mac

    func needsRemoteSyncContextHandoff(for task: AgentTask) -> Bool {
        if remoteSyncNeedsContextHandoff.contains(task.id) { return true }
        return remoteSyncedTaskIDs.contains(task.id) && task.runtimeThreadID == nil && !task.entries.isEmpty
    }

    func prepareRemoteSyncContextHandoff(taskIndex index: Int, userText: String) -> (backendTaskID: String, displayPrompt: String, wirePrompt: String) {
        let task = tasks[index]
        let taskID = task.id
        let agentInstructions = workspaceTabs.agent(for: task)?.instructions ?? ""
        let targetLabel = modelDisplayLabel(for: task.model)
        let budget = ModelSwitchCompatibility.handoffByteBudget(for: task.model, apiProviders: apiProviders)

        let wirePrompt = ModelSwitchHandoff.buildWirePrompt(
            userPrompt: userText,
            priorEntries: task.entries,
            previousModelLabel: "Kolmogor Sync",
            targetModelLabel: targetLabel,
            agentInstructions: agentInstructions,
            byteBudget: budget
        )
        let nextBackendID: String
        if task.runtimeThreadID != nil {
            let fresh = UUID().uuidString.lowercased()
            backendTaskIDByTask[taskID] = fresh
            taskIDByBackendTaskID[fresh] = taskID
            tasks[index].runtimeThreadID = nil
            nextBackendID = fresh
        } else {
            nextBackendID = backendTaskID(for: taskID)
        }
        remoteSyncNeedsContextHandoff.remove(taskID)
        return (backendTaskID: nextBackendID, displayPrompt: userText, wirePrompt: wirePrompt)
    }

    // MARK: - Preserving Remote-Only Tasks Across Local Runtime Snapshots

    func remoteOnlyTasksPreserved(over localTasks: [AgentTask]) -> [AgentTask] {
        let deleted = workspaceWindows.primary.deletedAgentIDs
        let localIDs = Set(localTasks.flatMap { [$0.id.lowercased(), $0.runtimeThreadID?.lowercased()].compactMap { $0 } })
        return tasks.filter { task in
            guard remoteSyncedTaskIDs.contains(task.id) else { return false }
            guard !task.matchesAnyAgentID(in: deleted) else { return false }
            return !localIDs.contains(task.id.lowercased())
                && task.runtimeThreadID.map { !localIDs.contains($0.lowercased()) } != false
        }
    }

    // MARK: - Opening Archived Server Conversations on Mac

    func openRemoteArchivedConversation(taskID: String, conversationID: String) {
        guard let transport = agentSyncTransport, !isShuttingDown,
              let task = resolveAgentTask(id: taskID) else { return }
        let identity = resolveSyncIdentity(for: task)
        Task { @MainActor [weak self] in
            guard let self, !self.isShuttingDown else { return }
            do {
                let res = try await transport.fetchConversation(agentID: identity.agentID, chatID: conversationID, before: nil)
                guard !self.isShuttingDown else { return }
                self.withRemoteSyncSuppression {
                    let existingIdx = self.tasks.firstIndex { $0.id.lowercased() == conversationID.lowercased() }
                    let idx: Int
                    if let existingIdx {
                        idx = existingIdx
                    } else {
                        let archivedTask = AgentTask(
                            id: res.chat.id,
                            runtimeThreadID: nil,
                            title: res.chat.title,
                            summary: res.chat.turns.last?.prompt ?? res.chat.title,
                            status: .completed,
                            updatedAt: .now,
                            workspace: task.workspace,
                            model: self.resolvedLocalModel(from: res.chat.model),
                            thinkingEffort: self.defaultThinkingEffort,
                            entries: []
                        )
                        self.tasks.append(archivedTask)
                        self.remoteSyncedTaskIDs.insert(archivedTask.id)
                        idx = self.tasks.count - 1
                    }
                    self.mergeRemoteTurns(res.chat.turns, intoTaskAt: idx, agentID: identity.agentID, chatID: res.chat.id)
                    self.selectTask(self.tasks[idx].id)
                }
                if let nextCursor = res.chat.next {
                    await self.hydrateOlderRemoteTurns(agentID: identity.agentID, chatID: res.chat.id, initialBefore: nextCursor)
                }
            } catch {
                Self.remoteSyncLog.debug("archived remote conversation load failed")
            }
        }
    }

    // MARK: - Helpers

    private func makeAgentUpsertPayload(
        for task: AgentTask,
        profile: SavedWorkspace.Agent?,
        identity: (agentID: String, chatID: String, aliasID: String?),
        includeAvatar: Bool,
        bumpUpdatedAt: Bool = false
    ) -> RemoteAgentUpsertPayload {
        let avatarDataURL: String? = includeAvatar
            ? profile?.avatarFile.flatMap { encodeAvatarDataURL(filename: $0) }
            : nil
        let name = sanitizedRemoteAgentName(profile?.name ?? (task.title == "Untitled task" || task.title.isEmpty ? "New agent" : task.title))
        let historyItems = (profile?.history ?? []).map {
            RemoteAgentUpsertPayload.HistoryItem(id: $0.id.lowercased(), title: $0.title)
        }
        let updatedSeconds = bumpUpdatedAt
            ? max(task.updatedAt.timeIntervalSince1970, Date.now.timeIntervalSince1970)
            : task.updatedAt.timeIntervalSince1970
        return RemoteAgentUpsertPayload(
            name: name,
            instructions: profile?.instructions ?? "",
            avatarDataUrl: avatarDataURL,
            includeAvatarField: includeAvatar,
            activeChatId: identity.chatID,
            activeChatAlias: identity.aliasID,
            model: remoteModelID(for: task.model, thinkingEffort: task.thinkingEffort),
            title: task.title == "Untitled task" ? name : task.title,
            updatedAt: Int64(updatedSeconds * 1000),
            history: historyItems.isEmpty ? nil : historyItems,
            clientId: agentSyncTransport?.clientID,
            handoffOrigin: runtimeHandoffOrigin(for: task)
        )
    }

    private func sanitizedRemoteAgentName(_ raw: String) -> String {
        let singleLine = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !singleLine.isEmpty else { return "New agent" }
        if singleLine.utf8.count <= 240 { return singleLine }
        var prefix = ""
        var bytes = 0
        for ch in singleLine {
            let len = String(ch).utf8.count
            if bytes + len > 240 { break }
            prefix.append(ch)
            bytes += len
        }
        return prefix.isEmpty ? "New agent" : prefix
    }

    private func encodeAvatarDataURL(filename: String) -> String? {
        guard let data = agentAvatarStore.data(forFilename: filename), !data.isEmpty else { return nil }
        let encoded = "data:image/png;base64," + data.base64EncodedString()
        guard encoded.utf8.count <= 250_000 else { return nil }
        return encoded
    }

    private func uploadBackfillChunks(
        agentID: String,
        chatID: String,
        title: String,
        agentName: String,
        archived: Bool,
        turns: [RemoteBackfillTurnItem],
        transport: any RemoteAgentSyncTransport,
        sourceTask: AgentTask? = nil
    ) async {
        guard !turns.isEmpty else { return }
        let store = chatImageStore
        let localImagesByRequest: [String: [TimelineImage]] = {
            guard let sourceTask else { return [:] }
            var map: [String: [TimelineImage]] = [:]
            for entry in sourceTask.entries where entry.kind == .user {
                guard let imgs = entry.images, !imgs.isEmpty else { continue }
                let rawReq = entry.id.hasPrefix("remote-user-")
                    ? String(entry.id.dropFirst("remote-user-".count))
                    : entry.id
                let norm = UUID(uuidString: rawReq)?.uuidString.lowercased()
                    ?? deterministicUUID(from: "\(sourceTask.id.lowercased()):\(rawReq.lowercased())")
                map[norm] = imgs
            }
            return map
        }()
        let previewRoots = Self.localMarkdownImageRoots(
            workspace: sourceTask?.workspace,
            artifactDirectory: sourceTask?.artifactDirectory
        )
        var preparedTurns: [RemoteBackfillTurnItem] = []
        preparedTurns.reserveCapacity(turns.count)
        for var item in turns {
            guard !Task.isCancelled, !isShuttingDown else { return }
            if let imgs = localImagesByRequest[item.request.lowercased()], !imgs.isEmpty {
                var ids: [String] = []
                for img in imgs.prefix(4) {
                    if let existing = img.remoteID, UUID(uuidString: existing) != nil {
                        ids.append(existing.lowercased())
                    } else if let prepared = store.prepareForRemoteUpload(img),
                              let uploaded = try? await transport.uploadChatImage(
                                  data: prepared.data,
                                  mimeType: prepared.mimeType,
                                  filename: prepared.filename,
                                  width: prepared.width,
                                  height: prepared.height
                              ) {
                        ids.append(uploaded.id.lowercased())
                    }
                }
                if !ids.isEmpty {
                    item.imageIds = ids
                }
            }
            if let reply = item.reply, !previewRoots.isEmpty, reply.contains("![") {
                let rewritten = await Self.rewriteLocalReplyImagesForRemote(
                    reply: reply,
                    roots: previewRoots,
                    transport: transport
                )
                if rewritten != reply {
                    item = RemoteBackfillTurnItem(
                        request: item.request,
                        prompt: item.prompt,
                        reply: rewritten,
                        error: item.error,
                        state: item.state,
                        model: item.model,
                        updatedAt: item.updatedAt,
                        startedAt: item.startedAt,
                        workedForSeconds: item.workedForSeconds,
                        activity: item.activity,
                        imageIds: item.imageIds
                    )
                }
            }
            preparedTurns.append(item)
        }
        let chunkSize = 100
        var offset = 0
        while offset < preparedTurns.count, !Task.isCancelled, !isShuttingDown {
            let end = min(offset + chunkSize, preparedTurns.count)
            let chunk = Array(preparedTurns[offset..<end])
            let backfill = RemoteBackfillPayload(
                title: title,
                agentName: agentName,
                archived: archived,
                turns: chunk,
                clientId: transport.clientID,
                handoffOrigin: sourceTask.flatMap { runtimeHandoffOrigin(for: $0) }
            )
            _ = try? await transport.backfillTurns(
                agentID: agentID,
                chatID: chatID,
                payload: backfill
            )
            offset = end
        }
    }

    private func stripSyntheticImageMarker(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "[Image]" { return "" }
        if trimmed.hasSuffix("\n[Image]") {
            return String(trimmed.dropLast("\n[Image]".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw
    }

    private func recordUploadedRemoteImageIDs(_ map: [String: String], taskID: AgentTask.ID, entryID: String) {
        guard let tIdx = tasks.firstIndex(where: { $0.id == taskID }),
              let eIdx = tasks[tIdx].entries.firstIndex(where: { $0.id.lowercased() == entryID.lowercased() }),
              var imgs = tasks[tIdx].entries[eIdx].images else { return }
        var changed = false
        for i in imgs.indices {
            if let remoteID = map[imgs[i].id], imgs[i].remoteID != remoteID {
                imgs[i].remoteID = remoteID
                changed = true
            }
        }
        if changed {
            tasks[tIdx].entries[eIdx].images = imgs
        }
    }

    private func hydrateRemoteTurnImages(
        _ remoteImages: [RemoteSyncedTurnImage],
        intoTaskID taskID: AgentTask.ID,
        userEntryID: String
    ) {
        guard let transport = agentSyncTransport, !isShuttingDown, !remoteImages.isEmpty else { return }
        let store = chatImageStore
        let existingRemoteIDs: Set<String> = {
            guard let tIdx = tasks.firstIndex(where: { $0.id == taskID }),
                  let eIdx = tasks[tIdx].entries.firstIndex(where: { $0.id.lowercased() == userEntryID.lowercased() }) else {
                return []
            }
            return Set((tasks[tIdx].entries[eIdx].images ?? []).compactMap { $0.remoteID?.lowercased() })
        }()
        let missing = remoteImages.filter { !existingRemoteIDs.contains($0.id.lowercased()) }
        guard !missing.isEmpty else { return }

        Task { @MainActor [weak self] in
            var downloaded: [TimelineImage] = []
            for img in missing.prefix(4) {
                guard !Task.isCancelled else { return }
                guard let fetched = try? await transport.downloadChatImage(imageID: img.id) else { continue }
                if let saved = try? store.save(
                    data: fetched.data,
                    mimeType: fetched.mimeType,
                    remoteID: img.id,
                    originalName: img.filename
                ) {
                    downloaded.append(saved)
                }
            }
            guard !downloaded.isEmpty, let self, !self.isShuttingDown else { return }
            guard let tIdx = self.tasks.firstIndex(where: { $0.id == taskID }),
                  let eIdx = self.tasks[tIdx].entries.firstIndex(where: { $0.id.lowercased() == userEntryID.lowercased() }) else {
                return
            }
            var merged = self.tasks[tIdx].entries[eIdx].images ?? []
            for item in downloaded {
                if !merged.contains(where: { $0.remoteID?.lowercased() == item.remoteID?.lowercased() || $0.id == item.id }) {
                    merged.append(item)
                }
            }
            self.tasks[tIdx].entries[eIdx].images = merged
            let stripped = self.stripSyntheticImageMarker(self.tasks[tIdx].entries[eIdx].body)
            if stripped != self.tasks[tIdx].entries[eIdx].body {
                self.tasks[tIdx].entries[eIdx].body = stripped
            }
        }
    }

    static func localMarkdownImageRoots(workspace: String?, artifactDirectory: String?) -> [String] {
        var roots: [String] = []
        for raw in [workspace, artifactDirectory] {
            guard let raw, raw.hasPrefix("/"), raw != "/" else { continue }
            let clean = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            if !clean.isEmpty, !roots.contains(clean) {
                roots.append(clean)
            }
        }
        return roots
    }

    static func rewriteLocalReplyImagesForRemote(
        reply: String,
        roots: [String],
        transport: any RemoteAgentSyncTransport
    ) async -> String {
        guard !roots.isEmpty, reply.contains("![") else { return reply }
        guard let regex = try? NSRegularExpression(pattern: #"!\[([^\]]*)\]\((<?)([^)\r\n>]+)(>?)\)"#) else {
            return reply
        }
        let nsReply = reply as NSString
        let matches = regex.matches(in: reply, range: NSRange(location: 0, length: nsReply.length))
        guard !matches.isEmpty else { return reply }

        var replacements: [(NSRange, String)] = []
        var uploadedByPath: [String: String] = [:]
        var uploadsRemaining = 4

        for match in matches {
            let alt = nsReply.substring(with: match.range(at: 1))
            let rawHref = nsReply.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if rawHref.hasPrefix("/api/chats/images/") || rawHref.hasPrefix("http://") || rawHref.hasPrefix("https://") || rawHref.hasPrefix("data:") {
                continue
            }
            guard let resolvedURL = resolveSafeLocalImageURL(rawHref, roots: roots) else { continue }
            let canonicalKey = resolvedURL.path
            let remoteURL: String
            if let cached = uploadedByPath[canonicalKey] {
                remoteURL = cached
            } else {
                guard uploadsRemaining > 0 else { continue }
                guard let rawBytes = try? Data(contentsOf: resolvedURL),
                      let mime = ChatImageStore.detectMimeType(for: rawBytes),
                      let prepared = ChatImageStore.prepareDataForRemoteUpload(
                          data: rawBytes,
                          mimeType: mime,
                          filename: resolvedURL.lastPathComponent
                      ),
                      let uploaded = try? await transport.uploadChatImage(
                          data: prepared.data,
                          mimeType: prepared.mimeType,
                          filename: prepared.filename,
                          width: prepared.width,
                          height: prepared.height
                      ) else {
                    continue
                }
                uploadsRemaining -= 1
                remoteURL = "/api/chats/images/\(uploaded.id.lowercased())"
                uploadedByPath[canonicalKey] = remoteURL
            }
            replacements.append((match.range, "![\(alt)](\(remoteURL))"))
        }

        guard !replacements.isEmpty else { return reply }
        let mutable = NSMutableString(string: reply)
        for (range, replacement) in replacements.reversed() {
            mutable.replaceCharacters(in: range, with: replacement)
        }
        return mutable as String
    }

    private static func resolveSafeLocalImageURL(_ rawHref: String, roots: [String]) -> URL? {
        var path = rawHref
        if path.lowercased().hasPrefix("file:///") {
            guard let decoded = String(path.dropFirst(7)).removingPercentEncoding else { return nil }
            path = decoded
        } else if path.contains("://") || path.hasPrefix("//") {
            return nil
        } else if path.hasPrefix("/"), path.contains("%") {
            guard let decoded = path.removingPercentEncoding else { return nil }
            path = decoded
        }
        let lowerExt = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard ["png", "jpg", "jpeg", "webp", "gif"].contains(lowerExt) else { return nil }
        guard !path.contains(".."), !path.contains("\0") else { return nil }

        let candidates: [URL]
        if path.hasPrefix("/") {
            candidates = [URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL]
        } else {
            let rel = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
            candidates = roots.map { URL(fileURLWithPath: $0).appendingPathComponent(rel).resolvingSymlinksInPath().standardizedFileURL }
        }
        let canonicalRoots = roots.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path }
        for candidate in candidates {
            let p = candidate.path
            guard canonicalRoots.contains(where: { p.hasPrefix($0 + "/") }),
                  FileManager.default.isReadableFile(atPath: p) else {
                continue
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: p),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 0, size.intValue <= ChatInputImage.maximumBytes {
                return candidate
            }
        }
        return nil
    }

    private func cleanSyncedUserPrompt(_ raw: String) -> String {
        var text = ModelSwitchHandoff.stripHandoffPrefix(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        for marker in [
            AgentMemorySnapshot.header.trimmingCharacters(in: .whitespacesAndNewlines),
            "\nAPP_RUNTIME_INTERACTION_POLICY:",
            "APP_RUNTIME_INTERACTION_POLICY:",
        ] {
            if let range = text.range(of: marker) {
                text = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return text
    }

    private func truncateUTF8(_ text: String, maxBytes: Int, suffix: String = "\n…[truncated]") -> String {
        guard text.utf8.count > maxBytes else { return text }
        let budget = max(0, maxBytes - suffix.utf8.count)
        var out = ""
        var bytes = 0
        for ch in text {
            let len = String(ch).utf8.count
            if bytes + len > budget { break }
            out.append(ch)
            bytes += len
        }
        return out + suffix
    }

    private func extractBackfillTurns(
        from task: AgentTask,
        excludingRequests: Set<String>,
        excludingPrompts: Set<String> = []
    ) -> [RemoteBackfillTurnItem] {
        var result: [RemoteBackfillTurnItem] = []
        var currentPrompt: String?
        var currentRequestID: String?
        var currentHasImages = false
        var currentReplies: [String] = []
        var currentActivityEntries: [TimelineEntry] = []
        var currentError: String?
        var currentStartedAt: Date?
        var currentWorkedForSeconds: Double?
        var currentTimestamp: Date = task.updatedAt

        func flush() {
            guard let rawPrompt = currentPrompt, let reqID = currentRequestID else { return }
            let rawClean = cleanSyncedUserPrompt(rawPrompt)
            let prompt = currentHasImages ? stripSyntheticImageMarker(rawClean) : rawClean
            let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let replyText = currentReplies.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPrompt.isEmpty || !replyText.isEmpty || currentHasImages else { return }
            let uuidKey = deterministicUUID(from: "\(task.id.lowercased()):\(reqID.lowercased())")
            guard !excludingRequests.contains(uuidKey),
                  !excludingRequests.contains(reqID.lowercased()),
                  (!currentHasImages && !trimmedPrompt.isEmpty ? !excludingPrompts.contains(trimmedPrompt) : true) else { return }
            let boundedPrompt = truncateUTF8(prompt, maxBytes: 240_000)
            let boundedReply = replyText.isEmpty ? nil : truncateUTF8(replyText, maxBytes: 240_000)
            let boundedError = replyText.isEmpty ? currentError.map { truncateUTF8($0, maxBytes: 1_800) } : nil
            let state = boundedReply != nil ? "completed" : (boundedError != nil ? "failed" : "interrupted")
            let activityItems = buildSyncedActivityItems(from: currentActivityEntries)
            result.append(RemoteBackfillTurnItem(
                request: UUID(uuidString: reqID)?.uuidString.lowercased() ?? uuidKey,
                prompt: boundedPrompt,
                reply: boundedReply,
                error: boundedError,
                state: state,
                model: remoteModelID(for: task.model, thinkingEffort: task.thinkingEffort),
                updatedAt: Int64(currentTimestamp.timeIntervalSince1970 * 1000),
                startedAt: currentStartedAt.map { Int64($0.timeIntervalSince1970 * 1000) },
                workedForSeconds: currentWorkedForSeconds,
                activity: activityItems.isEmpty ? nil : activityItems
            ))
        }

        for entry in task.entries where !entry.isStreaming {
            switch entry.kind {
            case .user:
                flush()
                currentPrompt = entry.body
                currentRequestID = entry.id.hasPrefix("remote-user-")
                    ? String(entry.id.dropFirst("remote-user-".count))
                    : entry.id
                currentHasImages = entry.images?.isEmpty == false
                currentReplies = []
                currentActivityEntries = []
                currentError = nil
                currentStartedAt = entry.timestamp
                currentWorkedForSeconds = nil
                currentTimestamp = entry.timestamp
            case .assistant:
                if currentPrompt != nil && !entry.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    currentReplies.append(entry.body)
                    if let worked = entry.workedForSeconds {
                        currentWorkedForSeconds = worked
                    }
                    currentTimestamp = max(currentTimestamp, entry.timestamp)
                }
            case .system:
                if currentPrompt != nil && !entry.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    currentError = entry.body
                }
            case .reasoning, .tool:
                if currentPrompt != nil {
                    currentActivityEntries.append(entry)
                }
            }
        }
        flush()
        return Array(result.suffix(400))
    }

    private func deterministicUUID(from input: String) -> String {
        // Stable UUIDv4-formatted hash so repeated Mac backfills deduplicate cleanly on the server.
        var hash = [UInt8](repeating: 0, count: 16)
        let bytes = Array(input.utf8)
        for (i, b) in bytes.enumerated() {
            hash[i % 16] = hash[i % 16] &+ b &+ UInt8(truncatingIfNeeded: i &* 31)
            hash[(i + 7) % 16] ^= b &* 17
        }
        hash[6] = (hash[6] & 0x0F) | 0x40
        hash[8] = (hash[8] & 0x3F) | 0x80
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        let a = hex.prefix(8)
        let b = hex.dropFirst(8).prefix(4)
        let c = hex.dropFirst(12).prefix(4)
        let d = hex.dropFirst(16).prefix(4)
        let e = hex.dropFirst(20).prefix(12)
        return "\(a)-\(b)-\(c)-\(d)-\(e)"
    }

    func remoteModelID(for localModelID: String, thinkingEffort: String?) -> String {
        let trimmed = localModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.hasPrefix("cli/antigravity/model/") {
            let slug = String(trimmed.dropFirst("cli/antigravity/model/".count))
            guard !slug.isEmpty else { return trimmed }
            let lower = slug.lowercased()
            if lower.hasSuffix("-xhigh") || lower.hasSuffix("-high") || lower.hasSuffix("-medium") || lower.hasSuffix("-low") {
                return "gemini/\(slug)"
            }
            if let normalizedEffort = normalizedRemoteEffort(thinkingEffort) {
                return "gemini/\(slug)-\(normalizedEffort)"
            }
            return "gemini/\(slug)"
        }
        if trimmed.hasPrefix("cli/codex/model/") {
            let slug = String(trimmed.dropFirst("cli/codex/model/".count))
            return slug.isEmpty ? trimmed : slug
        }
        if trimmed.hasPrefix("cli/claude/model/") {
            let slug = String(trimmed.dropFirst("cli/claude/model/".count))
            guard !slug.isEmpty else { return trimmed }
            return slug.hasPrefix("claude/") ? slug : "claude/\(slug)"
        }
        return trimmed
    }

    private func normalizedRemoteEffort(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let compact = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch compact {
        case "xhigh", "extrahigh": return "xhigh"
        case "high": return "high"
        case "medium", "med": return "medium"
        case "low": return "low"
        default: return nil
        }
    }

    private func matchingLocalEffort(_ normalizedRemote: String?, for option: LocalModelOption) -> String? {
        guard let normalizedRemote, let supported = option.thinkingEfforts, !supported.isEmpty else { return nil }
        let candidates: [String]
        switch normalizedRemote {
        case "xhigh": candidates = ["xhigh", "extra_high", "extra-high", "extra high", "high"]
        case "high": candidates = ["high"]
        case "medium": candidates = ["medium", "med"]
        case "low": candidates = ["low"]
        default: candidates = [normalizedRemote]
        }
        for candidate in candidates {
            if let hit = supported.first(where: { $0.lowercased() == candidate }) {
                return hit
            }
        }
        return nil
    }

    func resolvedLocalModelSelection(from remoteModel: String?) -> (modelID: String, thinkingEffort: String?)? {
        resolvedLocalModelSelection(from: remoteModel, in: modelOptions)
    }

    func resolvedLocalModelSelection(
        from remoteModel: String?,
        in options: [LocalModelOption]
    ) -> (modelID: String, thinkingEffort: String?)? {
        guard let raw = remoteModel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let selectable = options.filter { $0.available != false && $0.selectable != false }
        if let exact = selectable.first(where: { $0.id == raw })
            ?? selectable.first(where: { $0.id.lowercased() == raw.lowercased() }) {
            return (exact.id, nil)
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("gemini/") || lower.hasPrefix("cli/antigravity/model/") {
            let prefixLen = lower.hasPrefix("gemini/") ? "gemini/".count : "cli/antigravity/model/".count
            let rawSlug = String(raw.dropFirst(prefixLen))
            let rawSlugLower = rawSlug.lowercased()
            var baseSlug = rawSlug
            var desiredEffort: String? = nil
            for suffix in ["-xhigh", "-extra_high", "-extra-high", "-high", "-medium", "-low"] {
                if rawSlugLower.hasSuffix(suffix) {
                    baseSlug = String(rawSlug.dropLast(suffix.count))
                    desiredEffort = normalizedRemoteEffort(String(suffix.dropFirst()))
                    break
                }
            }
            let candidates = ["cli/antigravity/model/\(rawSlug)", "cli/antigravity/model/\(baseSlug)"]
            for candidate in candidates {
                if let hit = selectable.first(where: { $0.id.lowercased() == candidate.lowercased() }) {
                    return (hit.id, matchingLocalEffort(desiredEffort, for: hit))
                }
            }
            return nil
        }
        if lower.hasPrefix("claude/") || lower.hasPrefix("cli/claude/model/") {
            let prefixLen = lower.hasPrefix("claude/") ? "claude/".count : "cli/claude/model/".count
            let rawSlug = String(raw.dropFirst(prefixLen))
            let rawSlugLower = rawSlug.lowercased()
            let strippedClaude = rawSlugLower.hasPrefix("claude-") ? String(rawSlug.dropFirst("claude-".count)) : rawSlug
            let claudeOptions = selectable.filter { $0.id.lowercased().hasPrefix("cli/claude/model/") }
            for candidate in ["cli/claude/model/\(rawSlug)", "cli/claude/model/\(strippedClaude)"] {
                if let hit = claudeOptions.first(where: { $0.id.lowercased() == candidate.lowercased() }) {
                    return (hit.id, nil)
                }
            }
            let family: String? = rawSlugLower.contains("opus") ? "opus"
                : rawSlugLower.contains("sonnet") ? "sonnet"
                : rawSlugLower.contains("haiku") ? "haiku"
                : nil
            if let family, let hit = claudeOptions.first(where: { $0.id.lowercased().contains(family) }) {
                return (hit.id, nil)
            }
            return nil
        }
        let codexCandidate = "cli/codex/model/\(raw)"
        if let hit = selectable.first(where: { $0.id.lowercased() == codexCandidate.lowercased() }) {
            return (hit.id, nil)
        }
        return nil
    }

    private func resolvedLocalModel(from remoteModel: String?) -> String {
        resolvedLocalModelSelection(from: remoteModel)?.modelID ?? defaultModel
    }

    private func cacheConversation(for task: AgentTask, agentID: String, chatID: String) {
        remoteSyncCache.conversations[chatID.lowercased()] = SyncedAgentLocalStore.CachedConversation(
            agentID: agentID.lowercased(),
            chatID: chatID.lowercased(),
            title: task.title,
            model: task.model,
            updatedAt: task.updatedAt.timeIntervalSince1970,
            needsLocalContextHandoff: remoteSyncNeedsContextHandoff.contains(task.id),
            entries: task.entries
        )
    }
}
