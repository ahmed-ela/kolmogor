import Foundation

@MainActor
extension AppState {
    struct PreparedCrossProviderHandoff {
        let backendTaskID: String
        let displayPrompt: String
        let wirePrompt: String
    }

    func backendTaskID(for taskID: AgentTask.ID) -> String {
        backendTaskIDByTask[taskID] ?? taskID
    }

    func logicalTaskID(forBackendTaskID backendID: String) -> AgentTask.ID {
        taskIDByBackendTaskID[backendID]
            ?? taskIDByBackendTaskID[backendID.lowercased()]
            ?? backendID
    }

    func loadModelSwitchRecords(history: [AgentTask] = []) {
        modelSwitchRecordsByKey.removeAll()
        let saved = modelSwitchTranscriptStore.loadAll().map { stored in
            var record = stored
            record.scopePriorEntries()
            return record
        }
        let committed = saved.filter { $0.pendingSourceThreadID == nil }
        let retired = Set(committed.flatMap(\.supersededThreadIDs).map { $0.lowercased() })
        for record in committed where !retired.contains(record.activeThreadID.lowercased()) {
            indexModelSwitchRecord(record)
        }
        // A crash before thread binding must leave the last committed chat visible.
        // If the target did persist, its native ID or first wire message identifies it.
        for record in saved where record.pendingSourceThreadID != nil {
            let matches = history.filter { task in
                guard let thread = task.runtimeThreadID, !retired.contains(thread.lowercased()),
                      !record.supersededThreadIDs.contains(where: { $0.lowercased() == thread.lowercased() }) else { return false }
                return thread == record.activeThreadID || task.entries.first(where: { $0.kind == .user })
                    .map { ModelSwitchHandoff.digest($0.body) == record.firstUserWireDigest } == true
            }
            guard matches.count == 1, let threadID = matches.first?.runtimeThreadID else { continue }
            rebindPersistedQueue(draftID: record.localID, threadID: threadID, from: record.pendingSourceThreadID)
            commitModelSwitchBinding(record, threadID: threadID)
        }
    }

    func modelSwitchSupersededIDs() -> Set<String> {
        var ids = Set<String>()
        for record in modelSwitchRecordsByKey.values {
            for superseded in record.supersededThreadIDs {
                ids.insert(superseded.lowercased())
            }
        }
        return ids
    }

    func modelSwitchRecord(forKeys keys: [String?]) -> ModelSwitchTranscriptStore.Record? {
        for raw in keys {
            guard let raw, !raw.isEmpty else { continue }
            if let match = modelSwitchRecordsByKey[raw.lowercased()] {
                return match
            }
        }
        return nil
    }

    func modelSwitchRecord(for task: AgentTask) -> ModelSwitchTranscriptStore.Record? {
        modelSwitchRecord(forKeys: [
            task.runtimeThreadID,
            backendTaskIDByTask[task.id],
            task.id,
        ])
    }

    private func indexModelSwitchRecord(_ record: ModelSwitchTranscriptStore.Record) {
        modelSwitchRecordsByKey[record.localID.lowercased()] = record
        modelSwitchRecordsByKey[record.activeThreadID.lowercased()] = record
    }

    private func unindexModelSwitchRecord(_ record: ModelSwitchTranscriptStore.Record) {
        if modelSwitchRecordsByKey[record.localID.lowercased()]?.localID == record.localID {
            modelSwitchRecordsByKey.removeValue(forKey: record.localID.lowercased())
        }
        if modelSwitchRecordsByKey[record.activeThreadID.lowercased()]?.localID == record.localID {
            modelSwitchRecordsByKey.removeValue(forKey: record.activeThreadID.lowercased())
        }
    }

    func rebindModelSwitchRecord(taskID: AgentTask.ID, threadID: String) {
        let backendID = backendTaskID(for: taskID)
        guard let record = modelSwitchRecord(forKeys: [threadID, backendID, taskID]),
              record.pendingSourceThreadID != nil || record.activeThreadID.lowercased() != threadID.lowercased() else { return }
        commitModelSwitchBinding(record, threadID: threadID)
    }

    private func commitModelSwitchBinding(_ pending: ModelSwitchTranscriptStore.Record, threadID: String) {
        var committed = pending
        committed.activeThreadID = threadID
        committed.pendingSourceThreadID = nil
        committed.previousRecordID = nil
        // Keep the on-disk preparation recoverable if its queue did not persist.
        do {
            guard !queuedPromptPersistenceFailed else { throw QueuedPromptStore.Failure.filesystem }
            try modelSwitchTranscriptStore.save(committed)
            if let previous = pending.previousRecordID {
                if let record = modelSwitchRecordsByKey[previous.lowercased()] { unindexModelSwitchRecord(record) }
                modelSwitchTranscriptStore.remove(localID: previous)
            }
        } catch {
            ModelSwitchTranscriptStore.log.error("Could not update model-switch record binding.")
        }
        unindexModelSwitchRecord(pending)
        indexModelSwitchRecord(committed)
    }

    func removeModelSwitchRecords(forKeys keys: [String]) -> [String] {
        var superseded: [String] = []
        var removedLocalIDs = Set<String>()
        for key in keys {
            let lower = key.lowercased()
            if let record = modelSwitchRecordsByKey[lower], removedLocalIDs.insert(record.localID).inserted {
                superseded.append(contentsOf: record.supersededThreadIDs)
                superseded.append(record.localID)
                superseded.append(record.activeThreadID)
                unindexModelSwitchRecord(record)
                modelSwitchTranscriptStore.remove(localID: record.localID)
            }
            if let backendID = backendTaskIDByTask.removeValue(forKey: key) {
                taskIDByBackendTaskID.removeValue(forKey: backendID)
                taskIDByBackendTaskID.removeValue(forKey: backendID.lowercased())
                superseded.append(backendID)
            }
            boundModelByTask.removeValue(forKey: key)
        }
        // Include any disk-only preparation left by an interrupted provider switch.
        let removed = Set((keys + superseded).map { $0.lowercased() })
        for record in modelSwitchTranscriptStore.loadAll() {
            let ids = [record.localID, record.activeThreadID] + record.supersededThreadIDs
            guard ids.contains(where: { removed.contains($0.lowercased()) }) else { continue }
            unindexModelSwitchRecord(record)
            modelSwitchTranscriptStore.remove(localID: record.localID)
            superseded.append(contentsOf: ids)
        }
        return superseded
    }

    func needsCrossProviderHandoff(for task: AgentTask) -> Bool {
        if task.runtimeThreadID == nil {
            // If an earlier cross-provider handoff failed before binding a backend
            // thread, rebuild the handoff so the retry or next provider still gets
            // the full conversation history.
            return modelSwitchRecord(for: task) != nil
        }
        let boundModel = boundModelByTask[task.id] ?? task.model
        return !ModelSwitchCompatibility.sharesBackendThread(
            from: boundModel,
            to: task.model,
            apiProviders: apiProviders
        )
    }

    func modelDisplayLabel(for modelID: String) -> String {
        if let option = modelOptions.first(where: { $0.id == modelID }) {
            return option.label.components(separatedBy: " · ").first ?? option.label
        }
        return modelID
    }

    /// Transitions an existing bound chat onto a fresh backend thread for a new
    /// provider/runtime/context profile while keeping `task.id` and its entire
    /// visible timeline intact.
    func prepareCrossProviderModelSwitch(
        taskIndex index: Int,
        userText: String,
        hasImage: Bool = false,
        firstUserImages: [TimelineImage]? = nil
    ) throws -> PreparedCrossProviderHandoff {
        let task = tasks[index]
        let taskID = task.id
        let previousModelID = boundModelByTask[taskID] ?? task.model
        let previousThreadID = task.runtimeThreadID
        let previousBackendID = backendTaskID(for: taskID)

        // Keep custom agent profile (name, instructions, avatar) attached to
        // `taskID` while `runtimeThreadID` resets for the new backend thread.
        if let previousThreadID, previousThreadID.lowercased() != taskID.lowercased(),
           let existingProfile = workspaceTabs.agent(forKey: previousThreadID) {
            workspaceTabs.setAgent(existingProfile, forKey: taskID)
        }

        let agentInstructions = workspaceTabs.agent(for: task)?.instructions ?? ""
        let previousLabel = modelDisplayLabel(for: previousModelID)
        let targetLabel = modelDisplayLabel(for: task.model)
        let budget = ModelSwitchCompatibility.handoffByteBudget(for: task.model, apiProviders: apiProviders)

        let wirePrompt = ModelSwitchHandoff.buildWirePrompt(
            userPrompt: userText,
            priorEntries: task.entries,
            previousModelLabel: previousLabel,
            targetModelLabel: targetLabel,
            agentInstructions: agentInstructions,
            byteBudget: budget
        )

        let switchBody = "Switched from \(previousLabel) to \(targetLabel). Earlier conversation context was carried over."
        var priorEntries = task.entries
        if previousModelID != task.model,
           tasks[index].entries.last(where: { $0.kind == .system && $0.title == ModelSwitchHandoff.switchSystemTitle })?.body != switchBody {
            let switchEntry = TimelineEntry(
                kind: .system,
                title: ModelSwitchHandoff.switchSystemTitle,
                body: switchBody
            )
            priorEntries.append(switchEntry)
        }

        let newBackendID = UUID().uuidString.lowercased()
        let existingRecord = modelSwitchRecord(for: task)
        var superseded = existingRecord?.supersededThreadIDs ?? []
        for candidate in [previousBackendID, previousThreadID, taskID] {
            if let candidate, !candidate.isEmpty,
               !superseded.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                superseded.append(candidate)
            }
        }
        let preservedTitle: String
        if let existingTitle = existingRecord?.title, !existingTitle.isEmpty, existingTitle != "Untitled task" {
            preservedTitle = existingTitle
        } else if !task.title.isEmpty, task.title != "Untitled task", !task.title.hasPrefix(ModelSwitchHandoff.startMarker) {
            preservedTitle = task.title
        } else {
            preservedTitle = String(userText.prefix(72))
        }

        var record = ModelSwitchTranscriptStore.Record(
            activeThreadID: newBackendID,
            localID: newBackendID,
            supersededThreadIDs: superseded,
            priorEntries: priorEntries,
            firstUserDisplayBody: (hasImage && firstUserImages?.isEmpty != false) ? userText + "\n[Image]" : userText,
            firstUserImages: firstUserImages?.isEmpty == false ? firstUserImages : nil,
            firstUserWireDigest: ModelSwitchHandoff.digest(wirePrompt),
            pendingSourceThreadID: existingRecord?.pendingSourceThreadID ?? previousThreadID ?? taskID,
            previousRecordID: existingRecord?.pendingSourceThreadID == nil ? existingRecord?.localID : existingRecord?.previousRecordID,
            workspace: task.workspace,
            title: preservedTitle
        )
        record.scopePriorEntries()
        try modelSwitchTranscriptStore.save(record)
        if let existingRecord {
            unindexModelSwitchRecord(existingRecord)
            if existingRecord.pendingSourceThreadID != nil {
                modelSwitchTranscriptStore.remove(localID: existingRecord.localID)
            }
        }
        indexModelSwitchRecord(record)
        if selectedTaskID == taskID, let selected = priorEntries.firstIndex(where: { $0.id == selectedEntryID }) {
            selectedEntryID = record.priorEntries[selected].id
        }
        tasks[index].entries = record.priorEntries

        backendTaskIDByTask[taskID] = newBackendID
        taskIDByBackendTaskID[newBackendID] = taskID
        tasks[index].runtimeThreadID = nil
        boundModelByTask[taskID] = task.model
        saveWorkspace()

        return PreparedCrossProviderHandoff(
            backendTaskID: newBackendID,
            displayPrompt: userText,
            wirePrompt: wirePrompt
        )
    }

    func stitchModelSwitchHistory(onto task: inout AgentTask) {
        // Always strip any raw handoff sentinel wrapper from reloaded user entries,
        // even if a record file was pruned or unavailable.
        for idx in task.entries.indices where task.entries[idx].kind == .user {
            if task.entries[idx].body.hasPrefix(ModelSwitchHandoff.startMarker) {
                task.entries[idx].body = ModelSwitchHandoff.stripHandoffPrefix(task.entries[idx].body)
            }
        }
        if task.summary.hasPrefix(ModelSwitchHandoff.startMarker) {
            task.summary = ModelSwitchHandoff.stripHandoffPrefix(task.summary)
        }
        guard let record = modelSwitchRecord(for: task) else {
            if task.title.hasPrefix(ModelSwitchHandoff.startMarker) {
                let stripped = ModelSwitchHandoff.stripHandoffPrefix(task.title)
                if !stripped.isEmpty { task.title = String(stripped.prefix(72)) }
            }
            return
        }

        if let firstUserIdx = task.entries.firstIndex(where: { $0.kind == .user }) {
            let body = task.entries[firstUserIdx].body
            if body.hasPrefix(ModelSwitchHandoff.startMarker)
                || ModelSwitchHandoff.digest(body) == record.firstUserWireDigest {
                task.entries[firstUserIdx].body = record.firstUserDisplayBody
                if let savedImages = record.firstUserImages, !savedImages.isEmpty,
                   task.entries[firstUserIdx].images?.isEmpty != false {
                    task.entries[firstUserIdx].images = savedImages
                }
            }
        }

        let existingIDs = Set(task.entries.map(\.id))
        let missingPrefix = record.priorEntries.filter { !existingIDs.contains($0.id) }
        if !missingPrefix.isEmpty {
            task.entries.insert(contentsOf: missingPrefix, at: 0)
        }

        if !record.title.isEmpty,
           (task.title.isEmpty || task.title == "Untitled task"
                || task.title.hasPrefix(ModelSwitchHandoff.startMarker)
                || task.title == String(record.firstUserDisplayBody.prefix(72))) {
            task.title = record.title
        }
        if task.summary.isEmpty || task.summary.hasPrefix(ModelSwitchHandoff.startMarker) {
            task.summary = record.firstUserDisplayBody
        }
    }
}
