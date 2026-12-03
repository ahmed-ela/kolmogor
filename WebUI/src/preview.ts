import type { AgentProfile, AppSnapshot, EntrySnapshot, NativeAction, ReviewScope, ReviewState, TaskSnapshot, WorkspaceTab } from './types';
import { reorderQueuedPrompts } from './promptQueue';
import { displayedConversationID, unreadCompletionID } from './completionAcknowledgment';

const previewWorkspace = '/Users/preview/Projects/localcodex-demo';
const modelChatGPT = 'browser/chatgpt/choice/preview-instant';
const modelGemini = 'browser/gemini/choice/preview-flash';
const modelClaude = 'browser/claude/choice/preview-sonnet';
const modelCerebras = 'api/cerebras/model/preview-gpt-oss';

function previewReview(taskID: string, scope: ReviewScope = 'lastTurn', reference = '', revision = 1): ReviewState {
  const header = '@@ -1,3 +1,4 @@';
  return {
    taskID, scope, reference, loading: false,
    snapshot: {
      id: `preview-review-${taskID}-${scope}-${reference}-${revision}`, revision: `preview-${revision}`,
      workspace: previewWorkspace, scope, ...(scope === 'branch' || scope === 'commit' ? { reference } : {}),
      canStage: scope === 'unstaged', canUnstage: scope === 'staged', canRevert: scope === 'unstaged',
      files: [
        { id: 'preview-source', path: 'src/greeting.ts', status: 'modified', additions: 2, deletions: 1,
          binary: false, truncated: false, hunks: [{ id: 'preview-source-hunk', header, oldStart: 1, newStart: 1 }],
          diff: `diff --git a/src/greeting.ts b/src/greeting.ts\n--- a/src/greeting.ts\n+++ b/src/greeting.ts\n${header}\n export function greeting(name: string) {\n-  return 'Hello';\n+  const label = name.trim() || 'friend';\n+  return \`Hello, \${label}\`;\n }\n` },
        { id: 'preview-readme', path: 'README.md', status: 'added', additions: 2, deletions: 0,
          binary: false, truncated: false, hunks: [{ id: 'preview-readme-hunk', header: '@@ -0,0 +1,2 @@', oldStart: 0, newStart: 1 }],
          diff: 'diff --git a/README.md b/README.md\nnew file mode 100644\n--- /dev/null\n+++ b/README.md\n@@ -0,0 +1,2 @@\n+# Greeting fixture\n+Synthetic preview data only.\n' },
        { id: 'preview-binary', path: 'assets/sample.png', status: 'modified', additions: 0, deletions: 0,
          binary: true, truncated: false, hunks: [], diff: 'Binary files a/assets/sample.png and b/assets/sample.png differ\n' },
      ],
    },
  };
}

export function makePreviewSnapshot(): AppSnapshot {
const now = Math.floor(Date.now() / 1000);

const longOutput = Array.from({ length: 48 }, (_, index) => {
  const number = String(index + 1).padStart(2, '0');
  return `${number}  Preview fixture row: inspect <panel-${number}> & preserve keyboard focus while long output scrolls.`;
}).join('\n');

const previewTasks: TaskSnapshot[] = [
  {
    id: 'preview-response-formatting', title: 'Response formatting checks',
    summary: 'Synthetic paragraphs, lists, code, tables, and inert HTML.',
    status: 'Completed', statusTone: 'green', updatedAt: now - 100,
    unreadCompletionID: 'preview-completion-formatting',
    workspace: previewWorkspace, model: modelCerebras, modelSelectable: true,
    queuedPrompts: [], queuePaused: false, canStartQueuedTurn: true, canSteer: false, isBusy: false, hasUnreadCompletion: true,
    entries: [{
      id: 'preview-formatted-answer', kind: 'assistant', title: 'Kolmogor', timestamp: now - 100,
      workedForSeconds: 65,
      body: [
        '', '', '## A readable response', '',
        'Paragraphs should flow naturally, with **clear emphasis** and `inline code`.', '',
        '3. Keep the original model output.', '4. Format only its presentation.',
        '   - Preserve nested lists.', '   - Keep code indentation intact.', '',
        '```swift', 'func greet() {', '    print("Hello, Mac")', '',
        '    // Long lines should scroll inside this block, never stretch the app.',
        `    let longValue = "${'0123456789'.repeat(24)}"`, '}', '```', '',
        '> A short note should have its own breathing room.', '',
        '| Surface | Behavior |', '| --- | --- |', '| Native UI | Approval remains required |',
        '| Markdown | Text and structural formatting only |', '',
        '[Example link](https://example.com/) remains keyboard accessible.', '',
        '<script>alert("This must stay visible as literal text")</script>', '',
        '![No image request](https://example.com/no-network-load.png)', '',
      ].join('\n'),
    }],
  },
  {
    id: 'preview-completed-4b',
    title: 'Polish the local dashboard',
    summary: 'Review the app shell and make the task list easier to scan.',
    status: 'Completed',
    statusTone: 'green',
    updatedAt: now - 130,
    workspace: previewWorkspace,
    model: modelCerebras,
    modelSelectable: true,
    queuedPrompts: [],
    queuePaused: false,
    canStartQueuedTurn: true, canSteer: false,
    isBusy: false, hasUnreadCompletion: false,
    branch: 'design/dashboard-pass',
    entries: [
      {
        id: 'preview-4b-user', kind: 'user', title: 'You',
        body: 'Review the local dashboard and suggest a clearer task layout.',
        timestamp: now - 500,
      },
      {
        id: 'preview-4b-reasoning', kind: 'reasoning', title: 'Looking through the interface',
        body: 'I will compare the navigation, task statuses, and the active conversation before suggesting changes.',
        timestamp: now - 460,
      },
      {
        id: 'preview-4b-tool', kind: 'tool', title: 'Inspect app shell',
        body: 'Read a synthetic interface snapshot for the preview.',
        timestamp: now - 420,
        tool: {
          name: 'preview.inspect',
          summary: 'Synthetic task-list and conversation observations',
          status: 'Succeeded', tone: 'green',
          input: '{"target":"local dashboard"}',
          output: 'Five example tasks; one selected conversation; inspector visible. Preview data only.',
          duration: 0.42,
        },
      },
      {
        id: 'preview-4b-assistant', kind: 'assistant', title: 'Kolmogor',
        body: '\n\nLocal AI runs directly on your Mac instead of relying on a remote server. It can keep your data on the device and work offline.\n\nA practical setup combines a language model with carefully approved computer actions.\n\n- **Privacy:** Keep prompts and model inference local.\n- **Responsiveness:** Use a model that fits your available memory.\n- **Control:** Review clicks and typing before they happen.\n\nThis is synthetic preview content; no model or computer tool ran.\n\n',
        timestamp: now - 130,
        workedForSeconds: 370,
      },
    ],
  },
  {
    id: 'preview-empty',
    title: 'New task',
    summary: 'A clean draft with no conversation yet.',
    status: 'Draft',
    statusTone: 'neutral',
    updatedAt: now - 240,
    workspace: previewWorkspace,
    model: modelClaude,
    modelSelectable: true,
    queuedPrompts: [],
    queuePaused: false,
    canStartQueuedTurn: true, canSteer: false,
    isBusy: false, hasUnreadCompletion: false,
    entries: [],
  },
  {
    id: 'preview-running',
    title: 'Inspect a native window',
    summary: 'Observe the Calculator window and report what is visible.',
    status: 'Running',
    statusTone: 'blue',
    updatedAt: now - 28,
    activeTurnStartedAt: now - 95,
    activeActivityGroupID: 'preview-running-user',
    workspace: previewWorkspace,
    model: modelClaude,
    modelSelectable: false,
    queuedPrompts: [
      { id: 'preview-queue-1', text: 'After that, list the visible Calculator controls.', status: 'queued' },
      { id: 'preview-queue-2', text: 'Then summarize the result in three concise bullets.', status: 'queued' },
    ],
    queuePaused: false,
    canStartQueuedTurn: false, canSteer: true,
    isBusy: true, hasUnreadCompletion: false,
    entries: [
      {
        id: 'preview-running-user', kind: 'user', title: 'You',
        body: 'Inspect Calculator, then tell me what is visible. Do not click.',
        timestamp: now - 95,
      },
      {
        id: 'preview-running-reasoning', kind: 'reasoning', title: 'Observing the window',
        body: 'Waiting for a read-only observation from the synthetic preview task.',
        timestamp: now - 50,
      },
      {
        id: 'preview-running-tool', kind: 'tool', title: 'Capture native window',
        body: 'A preview-only capture event is in progress.',
        timestamp: now - 28,
        tool: {
          name: 'preview.capture', summary: 'Synthetic window capture',
          status: 'Running', tone: 'blue', input: '{"bundle_id":"com.apple.calculator"}',
        },
      },
    ],
  },
  {
    id: 'preview-failure',
    title: 'Retry an unavailable model',
    summary: 'The selected local model was not ready for this example task.',
    status: 'Waiting',
    statusTone: 'orange',
    updatedAt: now - 850,
    workspace: previewWorkspace,
    model: modelChatGPT,
    modelSelectable: true,
    queuedPrompts: [{
      id: 'preview-queue-failed',
      text: 'Retry the workspace summary once the local model is available.',
      status: 'failed',
      error: 'The local model disconnected before this prompt could start.',
    }],
    queuePaused: true,
    canStartQueuedTurn: true, canSteer: false,
    isBusy: false, hasUnreadCompletion: false,
    entries: [
      {
        id: 'preview-failure-user', kind: 'user', title: 'You',
        body: 'Summarize the current workspace.',
        timestamp: now - 880,
      },
      {
        id: 'preview-failure-system', kind: 'system', title: 'Prompt was not delivered',
        body: 'Preview fixture: the local model was unavailable. No request was sent to LM Studio.',
        timestamp: now - 850,
      },
    ],
  },
  {
    id: 'preview-long-output',
    title: 'Review a long tool result',
    summary: 'Exercise transcript and inspector scrolling with a large output.',
    status: 'Completed',
    statusTone: 'green',
    updatedAt: now - 3_900,
    workspace: previewWorkspace,
    model: modelCerebras,
    modelSelectable: true,
    queuedPrompts: [],
    queuePaused: false,
    canStartQueuedTurn: true, canSteer: false,
    isBusy: false, hasUnreadCompletion: false,
    entries: [
      {
        id: 'preview-long-user', kind: 'user', title: 'You',
        body: 'Show a long, scrollable example output so I can review the layout.',
        timestamp: now - 4_200,
      },
      {
        id: 'preview-long-tool', kind: 'tool', title: 'Read example output',
        body: 'A long synthetic output for layout testing.',
        timestamp: now - 4_000,
        tool: {
          name: 'preview.long_output', summary: '48 synthetic rows',
          status: 'Succeeded', tone: 'green', input: '{"source":"preview fixture"}',
          output: longOutput, duration: 0.81,
        },
      },
      {
        id: 'preview-long-assistant', kind: 'assistant', title: 'Kolmogor',
        body: 'The output above is intentionally long and contains literal angle brackets. This preview did not read files or run tools.',
        timestamp: now - 3_900,
        workedForSeconds: 300,
      },
    ],
  },
];

const running = previewTasks.find((task) => task.id === 'preview-running')!;
previewTasks.push(
  { ...running, id: 'preview-running-seconds', title: 'Starting a short check', activeTurnStartedAt: now - 8,
    updatedAt: now - 8, entries: [], queuedPrompts: [] },
  { ...running, id: 'preview-running-hours', title: 'Long-running analysis', activeTurnStartedAt: now - 7_380,
    updatedAt: now - 10, entries: [], queuedPrompts: [] },
);

return {
  revision: 1,
  selectedTaskID: 'preview-running',
  selectedEntryID: 'preview-running-tool',
  tasks: previewTasks,
  workspaceOrder: previewTasks.map(task => ({ kind: 'agent', id: task.id })),
  workspaceBrowsers: [],
  promptReceipts: [],
  pendingApprovalCount: 0,
  connection: { state: 'disconnected', label: 'Preview only · no runtime connected', tone: 'neutral' },
  permissions: { accessibility: 'Not granted', screenRecording: 'Not granted' },
  appearance: 'system',
  browserAddressPlacement: 'titleBar',
  browserTabLayout: 'horizontal',
  browserRailBehavior: 'hover',
  accessMode: 'askEveryTime',
  defaultModel: modelChatGPT,
  providerSetups: ['ChatGPT', 'Gemini', 'Claude', 'Grok', 'Kimi', 'Qwen', 'DeepSeek'].map((name) => ({
    route: 'browser/' + name.toLowerCase(), name, connected: name === 'ChatGPT',
  })),
  modelOptions: [
    { id: modelChatGPT, label: 'ChatGPT / Instant · Built-in browser', detail: 'Preview ChatGPT model; no provider request is made.', highMemory: false },
    ...['Medium', 'High', 'Extra High', 'Pro'].map((name) => ({
      id: `browser/chatgpt/choice/preview-${name.toLowerCase().replaceAll(' ', '-')}`,
      label: `ChatGPT / ${name} · Built-in browser`, detail: 'Preview ChatGPT model; no provider request is made.', highMemory: false,
    })),
    { id: modelGemini, label: 'Gemini / 3.5 Flash-Lite · Built-in browser', detail: 'Preview Gemini model; no provider request is made.', highMemory: false },
    { id: modelClaude, label: 'Claude / Sonnet 5.5 · Built-in browser', detail: 'Preview Claude model; no provider request is made.', highMemory: false },
    { id: 'browser/claude/choice/preview-haiku', label: 'Claude / Haiku 5.5 · Built-in browser', detail: 'Preview Claude model; no provider request is made.', highMemory: false },
    { id: 'browser/claude/choice/preview-unavailable', label: 'Claude / Sonnet 4.6 · Built-in browser', detail: 'Unavailable preview choice.', highMemory: false, available: false },
    { id: 'browser/groq/choice/preview-120b', label: 'Groq / GPT-OSS 120B · Built-in browser',
      detail: 'Preview Groq model; no provider request is made.', highMemory: false, selectable: false },
    { id: modelCerebras, label: 'Cerebras / gpt-oss-120b',
      detail: 'Preview API model; no provider request is made.', highMemory: false, selectable: false },
    { id: 'api/alibaba/model/cXdlbjMuNy1mbGFzaA', label: 'Alibaba / Qwen3.7 Flash · API', detail: 'Preview API model; no provider request is made.', highMemory: false, selectable: false },
  ],
  showToolPayloads: false,
  isInspectorPresented: false,
  mixesBrowserTabsInSidebar: false,
  allowsBrowserSidePane: true,
  isBrowserPresented: false,
  isSettingsPresented: false,
  isReviewPresented: false,
  review: previewReview('preview-running'),
};
}

export const previewSnapshot: AppSnapshot | null = import.meta.env.DEV
  ? makePreviewSnapshot()
  : null;

/** Browser-only simulation. It never installs a WebKit handler or invokes a runtime. */
export function installPreviewBridge(receive: (snapshot: AppSnapshot) => void): () => void {
  if (!import.meta.env.DEV || !previewSnapshot || window.webkit?.messageHandlers?.localCodex) {
    return () => {};
  }

  let snapshot = previewSnapshot;
  let nextID = 0;
  const issueID = () => `preview-action-${++nextID}`;
  const profiles = new Map<string, AgentProfile>();
  const memoryOwners = new Map<string, string>();
  const memoryNotes = new Map<string, string[]>();
  let newAgentDraft: TaskSnapshot | undefined;
  const publish = (next: AppSnapshot) => {
    const composing = !next.primaryBrowserID && newAgentDraft?.id === next.selectedTaskID ? newAgentDraft : undefined;
    const task = composing ?? next.tasks.find(item => item.id === next.selectedTaskID);
    snapshot = {
      ...next, newAgentDraft: composing, revision: snapshot.revision + 1, selectedAgentProfile: task && profiles.get(task.id),
      selectedMemory: task && {agent: memoryNotes.get(memoryOwners.get(task.id) ?? task.id) ?? [], shared: memoryNotes.get('shared') ?? []},
      memoryNotice: task?.id === snapshot.selectedTaskID ? next.memoryNotice : undefined,
      canStartFresh: !!task && !next.primaryBrowserID && !task.isBusy && !task.queuedPrompts.length && task.status === 'Completed',
      agentNames: Object.fromEntries(Array.from(profiles, ([id, agent]) => [id, agent.name])),
    };
    receive(snapshot);
  };
  const taskByID = (id: string | undefined) => newAgentDraft && newAgentDraft.id === id ? newAgentDraft : snapshot.tasks.find(task => task.id === id);
  const selectedTask = () => taskByID(snapshot.selectedTaskID);
  const openTab = (tab: WorkspaceTab) => {
    const order = [...(snapshot.workspaceOrder ?? [])];
    if (!order.some(other => other.kind === tab.kind && other.id === tab.id)) {
      order.splice(snapshot.workspacePinnedCount ?? 0, 0, tab);
    }
    return order;
  };
  const isSelectableModel = (id: string, effort?: string) => snapshot.modelOptions.some((option) =>
    option.id === id && option.available !== false && option.selectable !== false && (!effort || option.thinkingEfforts?.includes(effort)),
  );
  const updateTask = (id: string, transform: (task: TaskSnapshot) => TaskSnapshot) => {
    if (newAgentDraft?.id === id) newAgentDraft = transform(newAgentDraft);
    publish({
      ...snapshot,
      tasks: snapshot.tasks.map((task) => task.id === id ? transform(task) : task),
    });
  };

  const onAction = (event: Event) => {
    if (!(event instanceof CustomEvent)) return;
    const action = event.detail as NativeAction | undefined;
    if (!action || typeof action.action !== 'string') return;

    switch (action.action) {
      case 'ready':
      case 'refreshPermissions':
      case 'requestAccessibilityPermission':
      case 'revealRunningApp':
      case 'requestScreenRecordingPermission':
        // A browser preview must never request macOS permissions.
        return;

      case 'newWorkspaceBrowserTab': {
        const id = issueID();
        publish({ ...snapshot, workspaceBrowsers: [...(snapshot.workspaceBrowsers ?? []), { id, title: 'New tab' }],
          workspaceOrder: openTab({kind: 'browser', id}), primaryBrowserID: id });
        return;
      }
      case 'closeWorkspaceTab': {
        const { id, kind } = action.tab, order = snapshot.workspaceOrder ?? [];
        const index = order.findIndex(tab => tab.kind === kind && tab.id === id);
        if (index < 0) return;
        const remaining = order.filter((_,i) => i !== index);
        const selected = kind === 'browser' ? snapshot.primaryBrowserID === id : !snapshot.primaryBrowserID && snapshot.selectedTaskID === id;
        const next = remaining[Math.min(index, remaining.length - 1)];
        const pins = snapshot.workspacePinnedCount ?? 0;
        publish({ ...snapshot, workspaceOrder: remaining, workspacePinnedCount: index < pins ? pins - 1 : pins,
          workspaceBrowsers: snapshot.workspaceBrowsers?.filter(tab => kind !== 'browser' || tab.id !== id),
          primaryBrowserID: selected ? (next?.kind === 'browser' ? next.id : undefined) : snapshot.primaryBrowserID,
          selectedTaskID: selected && next?.kind === 'agent' ? next.id : kind === 'agent' && snapshot.selectedTaskID === id
            ? remaining.find(tab => tab.kind === 'agent')?.id : snapshot.selectedTaskID });
        return;
      }
      case 'setWorkspaceTabPinned': {
        const order = [...(snapshot.workspaceOrder ?? [])], pins = snapshot.workspacePinnedCount ?? 0;
        const index = order.findIndex(tab => tab.kind === action.tab.kind && tab.id === action.tab.id);
        if (index < 0 || (index < pins) === action.pinned) return;
        const [tab] = order.splice(index, 1);
        order.splice(action.pinned ? pins : pins - 1, 0, tab);
        publish({...snapshot, workspaceOrder: order, workspacePinnedCount: pins + (action.pinned ? 1 : -1)});
        return;
      }
      case 'moveWorkspaceTab': {
        const order = [...(snapshot.workspaceOrder ?? [])];
        const from = order.findIndex(t => t.kind === action.tab.kind && t.id === action.tab.id);
        const to = order.findIndex(t => t.kind === action.target.kind && t.id === action.target.id);
        const pins = snapshot.workspacePinnedCount ?? 0;
        if (from < 0 || to < 0 || (from < pins) !== (to < pins)) return;
        order.splice(to,0,...order.splice(from,1)); publish({ ...snapshot, workspaceOrder: order });
        return;
      }
      case 'selectWorkspaceTab':
      case 'selectTask': {
        if (action.action === 'selectWorkspaceTab' && action.tab.kind === 'browser') {
          if (snapshot.workspaceBrowsers?.some(tab => tab.id === action.tab.id)) publish({ ...snapshot, primaryBrowserID: action.tab.id });
          return;
        }
        const id = action.action === 'selectTask' ? action.id : action.tab.id;
        const task = snapshot.tasks.find((candidate) => candidate.id === id);
        if (!task) return;
        publish({
          ...snapshot,
          selectedTaskID: task.id, primaryBrowserID: undefined,
          workspaceOrder: openTab({kind: 'agent', id: task.id}),
          tasks: snapshot.tasks.map((candidate) => candidate.id === task.id ? {
            ...candidate, hasUnreadCompletion: false, unreadCompletionID: undefined,
          } : candidate),
          selectedEntryID: task.entries.at(-1)?.id,
          review: previewReview(task.id, snapshot.review?.scope, snapshot.review?.reference, snapshot.revision + 1),
        });
        return;
      }

      case 'acknowledgeTaskCompletion': {
        if (displayedConversationID(snapshot) !== action.taskID) return;
        const task = selectedTask();
        if (!task || unreadCompletionID(task) !== action.completionID) return;
        updateTask(task.id, (candidate) => ({ ...candidate, hasUnreadCompletion: false, unreadCompletionID: undefined }));
        return;
      }

      case 'selectEntry': {
        if (!selectedTask()?.entries.some((entry) => entry.id === action.id)) return;
        publish({ ...snapshot, selectedEntryID: action.id });
        return;
      }

      case 'changeAgentMemory': {
        const task = selectedTask();
        if (!task || task.id !== action.taskID) return;
        const key = action.scope === 'shared' ? 'shared' : memoryOwners.get(task.id) ?? task.id;
        const current = memoryNotes.get(key) ?? [];
        const next = action.forget ? current.filter(note => note !== action.note) : [...new Set([...current, action.note])];
        const bytes = (s: string) => new TextEncoder().encode(s).length;
        const accepted = next.length <= 12 && next.every(s => !!s && !/[\r\n]/.test(s) && bytes(s) <= 512)
          && next.reduce((n, s) => n + bytes(s), 0) <= 2048;
        if (accepted) memoryNotes.set(key, next);
        publish({...snapshot, memoryNotice: accepted ? 'Preview memory updated.' : 'Memory not changed.',
          promptReceipts: [...(snapshot.promptReceipts ?? []).slice(-63), {id:action.requestID, taskID:task.id, accepted}]});
        return;
      }
      case 'renameAgent': {
        const old = profiles.get(action.taskID) ?? { instructions: '', history: [] };
        profiles.set(action.taskID, { ...old, name: action.name });
        publish(snapshot);
        return;
      }
      case 'saveAgentSettings': {
        const task = selectedTask();
        if (!task || task.id !== action.taskID || !action.name.trim()) return;
        profiles.set(task.id, {name: action.name, instructions: action.instructions, history: profiles.get(task.id)?.history ?? []});
        publish(snapshot);
        return;
      }
      case 'openAgentHistory': {
        const task = selectedTask();
        if (!task || task.id !== action.taskID || !profiles.get(task.id)?.history.some(row => row.id === action.conversationID)) return;
        const id = action.conversationID;
        publish({...snapshot, selectedTaskID: id, selectedEntryID: undefined,
          workspaceOrder: openTab({kind: 'agent', id})});
        return;
      }
      case 'startFresh':
      case 'createTask': {
        const previous = action.action === 'startFresh' ? selectedTask() : undefined;
        if (action.action === 'startFresh' && (!previous || previous.id !== action.taskID || !snapshot.canStartFresh)) return;
        const task: TaskSnapshot = {
          id: issueID(), title: 'Untitled task',
          summary: 'Draft task in the browser preview.', status: 'Draft', statusTone: 'neutral',
          updatedAt: Math.floor(Date.now() / 1000), workspace: previous?.workspace ?? previewWorkspace,
          model: previous?.model ?? snapshot.defaultModel, thinkingEffort: previous ? previous.thinkingEffort : snapshot.defaultThinkingEffort, modelSelectable: true, entries: [],
          queuedPrompts: [], queuePaused: false, canStartQueuedTurn: true, canSteer: false, isBusy: false, hasUnreadCompletion: false,
        };
        if (action.action === 'createTask') {
          newAgentDraft ??= task;
          publish({ ...snapshot, selectedTaskID: newAgentDraft.id, selectedEntryID: undefined, primaryBrowserID: undefined });
          return;
        }
        const order = snapshot.workspaceOrder ?? [];
        if (previous) {
          memoryOwners.set(task.id, memoryOwners.get(previous.id) ?? previous.id);
          const profile = profiles.get(previous.id) ?? {name: previous.title, instructions: '', history: []};
          profiles.delete(previous.id);
          profiles.set(task.id, {...profile, history: [{id: previous.id, title: previous.title}, ...profile.history]});
        }
        publish({ ...snapshot, tasks: [task, ...snapshot.tasks], selectedTaskID: task.id, selectedEntryID: undefined,
          primaryBrowserID: undefined, workspaceOrder: previous ? order.map(tab =>
            tab.kind === 'agent' && tab.id === previous.id ? {...tab, id: task.id} : tab) : openTab({kind: 'agent', id: task.id}) });
        return;
      }

      case 'chooseTaskWorkspace': {
        const task = taskByID(action.taskID);
        if (!task || task.status !== 'Draft' || task.entries.length || task.isBusy) return;
        updateTask(task.id, (candidate) => ({ ...candidate, workspace: previewWorkspace }));
        return;
      }

      case 'steerPrompt':
      case 'submitPrompt': {
        const task = taskByID(action.taskID);
        const prompt = action.prompt.trim();
        const accepted = Boolean(
          task
          && (action.action !== 'steerPrompt' || (task.canSteer && action.activityGroupID === task.activeActivityGroupID))
          && (task.modelSelectable || task.isBusy || task.queuePaused || task.queuedPrompts.length > 0)
          && prompt
          && new TextEncoder().encode(prompt).length <= 200_000,
        );
        const promptReceipts = [
          ...snapshot.promptReceipts,
          { id: action.requestID, taskID: action.taskID, accepted },
        ].slice(-64);
        if (!task || !accepted) {
          publish({ ...snapshot, promptReceipts });
          return;
        }
        if (newAgentDraft?.id === task.id) {
          newAgentDraft = undefined;
          snapshot = { ...snapshot, tasks: [task, ...snapshot.tasks], workspaceOrder: openTab({ kind: 'agent', id: task.id }) };
        }
        const timestamp = Math.floor(Date.now() / 1000);
        if (action.action === 'steerPrompt') {
          const entry: EntrySnapshot = { id: issueID(), kind: 'user', title: 'You · steered', body: prompt, timestamp, activityGroupID: action.activityGroupID };
          publish({ ...snapshot, promptReceipts, tasks: snapshot.tasks.map(candidate => candidate.id === task.id
            ? { ...candidate, updatedAt: timestamp, entries: [...candidate.entries, entry] } : candidate) });
          return;
        }
        if (task.isBusy || task.queuePaused || task.queuedPrompts.length > 0) {
          const queuedPrompt = { id: issueID(), text: prompt, status: 'queued' as const };
          publish({
            ...snapshot,
            promptReceipts,
            tasks: snapshot.tasks.map((candidate) => candidate.id === task.id ? {
              ...candidate,
              summary: prompt,
              updatedAt: timestamp,
              queuedPrompts: [...candidate.queuedPrompts, queuedPrompt],
            } : candidate),
          });
          return;
        }
        const userEntry: EntrySnapshot = {
          id: issueID(), kind: 'user', title: 'You', body: prompt, timestamp,
        };
        const assistantEntry: EntrySnapshot = {
          id: issueID(), kind: 'assistant', title: 'Preview response',
          body: 'Preview only — no model, external tool, browser, or native computer action ran. Your prompt was displayed locally to test the interface.',
          timestamp: timestamp + 1,
          workedForSeconds: 1,
        };
        publish({
          ...snapshot,
          promptReceipts,
          selectedEntryID: assistantEntry.id,
          tasks: snapshot.tasks.map((candidate) => candidate.id === task.id ? {
            ...candidate,
            title: candidate.entries.length === 0 ? prompt.slice(0, 64) : candidate.title,
            summary: prompt,
            status: 'Completed', statusTone: 'green', updatedAt: timestamp,
            hasUnreadCompletion: true, unreadCompletionID: assistantEntry.id,
            entries: [...candidate.entries, userEntry, assistantEntry],
          } : candidate),
        });
        return;
      }

      case 'beginQueueEdit': {
        const task = snapshot.tasks.find((candidate) => candidate.id === action.taskID);
        const queued = task?.queuedPrompts.find((item) => item.id === action.id);
        if (!task || !queued || queued.status === 'sending') return;
        updateTask(task.id, (candidate) => ({
          ...candidate,
          queuedPrompts: candidate.queuedPrompts.map((item) => item.id === action.id ? { ...item, status: 'editing' } : item),
        }));
        return;
      }

      case 'editQueuedPrompt': {
        const prompt = action.prompt.trim();
        if (!prompt || new TextEncoder().encode(prompt).length > 200_000) return;
        const task = snapshot.tasks.find((candidate) => candidate.id === action.taskID);
        if (!task?.queuedPrompts.some((item) => item.id === action.id && item.status === 'editing')) return;
        updateTask(task.id, (candidate) => ({
          ...candidate,
          queuedPrompts: candidate.queuedPrompts.map((item) => item.id === action.id ? {
            ...item, text: prompt,
            ...(item.error && item.deliveryUncertain !== false ? { status: 'failed' as const } : { status: 'queued' as const, error: undefined }),
          } : item),
        }));
        return;
      }

      case 'cancelQueueEdit': {
        const task = snapshot.tasks.find((candidate) => candidate.id === action.taskID);
        if (!task?.queuedPrompts.some((item) => item.id === action.id && item.status === 'editing')) return;
        updateTask(task.id, (candidate) => ({
          ...candidate,
          queuedPrompts: candidate.queuedPrompts.map((item) => item.id === action.id ? { ...item, status: 'queued' } : item),
        }));
        return;
      }

      case 'deleteQueuedPrompt': {
        const task = snapshot.tasks.find((candidate) => candidate.id === action.taskID);
        const queued = task?.queuedPrompts.find((item) => item.id === action.id);
        if (!task || !queued || queued.status === 'sending') return;
        updateTask(task.id, (candidate) => ({
          ...candidate,
          queuedPrompts: candidate.queuedPrompts.filter((item) => item.id !== action.id),
        }));
        return;
      }

      case 'moveQueuedPrompt': {
        const task = snapshot.tasks.find((candidate) => candidate.id === action.taskID);
        const queued = task?.queuedPrompts.find((item) => item.id === action.id);
        if (!task || !queued || queued.status === 'sending') return;
        updateTask(task.id, (candidate) => ({
          ...candidate,
          queuedPrompts: reorderQueuedPrompts(candidate.queuedPrompts, action.id, action.beforeID),
        }));
        return;
      }

      case 'sendQueuedPrompt':
      case 'steerQueuedPrompt': {
        const task = snapshot.tasks.find((candidate) => candidate.id === action.taskID);
        const queued = task?.queuedPrompts.find((item) => item.id === action.id);
        if (!task || !queued || queued.deliveryUncertain === true) return;
        const steer = task.canSteer && queued.status === 'queued';
        const start = action.action === 'sendQueuedPrompt' && task.canStartQueuedTurn &&
          (queued.status === 'queued' || (queued.status === 'failed' && queued.deliveryUncertain === false));
        if (!steer && !start) return;
        const timestamp = Math.floor(Date.now() / 1000);
        const entry: EntrySnapshot = {
          id: issueID(), kind: 'user', title: steer ? 'You · steered' : 'You', body: queued.text, timestamp,
        };
        publish({
          ...snapshot,
          selectedEntryID: snapshot.selectedTaskID === task.id ? entry.id : snapshot.selectedEntryID,
          tasks: snapshot.tasks.map((candidate) => candidate.id === task.id ? {
            ...candidate,
            summary: queued.text,
            updatedAt: timestamp,
            entries: [...candidate.entries, entry],
            queuedPrompts: candidate.queuedPrompts.filter((item) => item.id !== action.id),
          } : candidate),
        });
        return;
      }

      case 'resumeQueue': {
        const task = snapshot.tasks.find((candidate) => candidate.id === action.taskID);
        if (!task?.queuePaused) return;
        updateTask(task.id, (candidate) => ({
          ...candidate,
          queuePaused: false,
          queuedPrompts: candidate.queuedPrompts.map((item) => item.status === 'failed' ? {
            ...item, status: 'queued', error: undefined,
          } : item),
        }));
        return;
      }

      case 'interruptTask': {
        const task = snapshot.tasks.find((candidate) => candidate.id === action.taskID);
        if (!task || task.status !== 'Running') return;
        const timestamp = Math.floor(Date.now() / 1000);
        const entry: EntrySnapshot = {
          id: issueID(), kind: 'system', title: 'Preview task stopped',
          body: 'This was a browser-only simulation; no runtime turn was interrupted.', timestamp,
        };
        publish({
          ...snapshot,
          selectedEntryID: snapshot.selectedTaskID === task.id ? entry.id : snapshot.selectedEntryID,
          tasks: snapshot.tasks.map((candidate) => candidate.id === task.id ? {
            ...candidate, status: 'Waiting', statusTone: 'orange', modelSelectable: true,
            updatedAt: timestamp, entries: [...candidate.entries, entry],
            queuePaused: true, canStartQueuedTurn: true, canSteer: false, isBusy: false, hasUnreadCompletion: false,
          } : candidate),
        });
        return;
      }

      case 'toggleInspector':
        publish({ ...snapshot, isInspectorPresented: !snapshot.isInspectorPresented });
        return;
      case 'toggleReview': {
        const task = selectedTask();
        if (!task) return;
        publish({ ...snapshot, isReviewPresented: !snapshot.isReviewPresented,
          review: snapshot.review?.taskID === task.id ? snapshot.review : previewReview(task.id) });
        return;
      }
      case 'setReviewScope':
        publish({ ...snapshot, review: previewReview(action.taskID, action.scope, snapshot.review?.reference, snapshot.revision + 1) });
        return;
      case 'setReviewReference':
        publish({ ...snapshot, review: previewReview(action.taskID, snapshot.review?.scope, action.reference, snapshot.revision + 1) });
        return;
      case 'refreshReview':
        publish({ ...snapshot, review: previewReview(action.taskID, snapshot.review?.scope, snapshot.review?.reference, snapshot.revision + 1) });
        return;
      case 'reviewMutation':
      case 'openReviewFile':
        if (!snapshot.review || snapshot.review.snapshot?.id !== action.snapshotID) return;
        publish({ ...snapshot, review: { ...snapshot.review, error: 'Preview only. No files or Git index were changed, and no external editor was opened.' } });
        return;
      case 'setTaskSidebarPeeked':
        if (snapshot.isTaskSidebarCollapsed) publish({ ...snapshot, isTaskSidebarPeeked: action.peeked });
        return;
      case 'setTaskSidebarCollapsed':
        publish({ ...snapshot, isTaskSidebarCollapsed: action.collapsed, isTaskSidebarPeeked: false });
        return;
      case 'toggleBrowser':
        if (!snapshot.allowsBrowserSidePane) return;
        // The actual browser is a native sibling, not an iframe in this preview.
        publish({ ...snapshot, isBrowserPresented: !snapshot.isBrowserPresented });
        return;
      case 'showSettings':
        publish({ ...snapshot, isSettingsPresented: true });
        return;
      case 'dismissSettings':
        publish({ ...snapshot, isSettingsPresented: false });
        return;
      case 'setAppearance':
        publish({ ...snapshot, appearance: action.value });
        return;
      case 'setBrowserAddressPlacement':
      case 'setBrowserTabLayout':
      case 'setBrowserRailBehavior':
        if (action.action === 'setBrowserAddressPlacement') publish({ ...snapshot, browserAddressPlacement: action.value });
        else if (action.action === 'setBrowserTabLayout') publish({ ...snapshot, browserTabLayout: action.value });
        else publish({ ...snapshot, browserRailBehavior: action.value });
        return;
      case 'setDefaultModel':
        if (!isSelectableModel(action.modelID, action.thinkingEffort)) return;
        publish({ ...snapshot, defaultModel: action.modelID, defaultThinkingEffort: action.thinkingEffort });
        return;
      case 'prepareWebsiteModel':
        // Preview never opens a website or submits a prompt.
        return;
      case 'setTaskModel':
        if (!isSelectableModel(action.modelID, action.thinkingEffort)) return;
        if (!taskByID(action.taskID)?.modelSelectable) return;
        if (newAgentDraft?.id === action.taskID) newAgentDraft = { ...newAgentDraft, model: action.modelID, thinkingEffort: action.thinkingEffort };
        publish({
          ...snapshot, defaultModel: action.modelID, defaultThinkingEffort: action.thinkingEffort,
          tasks: snapshot.tasks.map((task) => task.id === action.taskID ? { ...task, model: action.modelID, thinkingEffort: action.thinkingEffort } : task),
        });
        return;
      case 'setShowToolPayloads':
        publish({ ...snapshot, showToolPayloads: action.value });
        return;
      case 'refreshWebsiteModels':
        // Preview has no signed-in browser. Never invent provider availability.
        publish({ ...snapshot, websiteModelsRefreshing: false, websiteModelsError: 'Website discovery is available in the desktop app.' });
        return;
      case 'connectModelProvider':
      case 'showAPIProviders':
        return; // Credentials are entered only in the desktop's native sheet.
    }
  };

  window.addEventListener('localcodex-preview-action', onAction);
  publish(snapshot);
  return () => window.removeEventListener('localcodex-preview-action', onAction);
}
