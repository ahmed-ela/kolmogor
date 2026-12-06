import { memo, useCallback, useEffect, useMemo, useRef, useState } from 'octane';
import { Button } from '@octanejs/shadcn/Button';
import { Textarea } from '@octanejs/shadcn/Textarea';
import { NativeSelect, NativeSelectOption } from '@octanejs/shadcn/NativeSelect';
import { Switch } from '@octanejs/shadcn/Switch';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@octanejs/shadcn/DropdownMenu';
import { Icon } from './Icon';
import { agentAvatarURL } from './AgentAvatar';
import { AgentMenu } from './AgentMenu';
import { ThreadTitle } from './InlineAgentName';
import { memoryCommand } from './agentMemory';
import { type DraftImage, useConversationDrafts } from './conversationDrafts';
import { WorkspaceSidebar, sidebarIsCompact } from './WorkspaceSidebar';
import { copyText } from './clipboard';
import { ReviewPanel } from './ReviewPanel';
import { ChatFind } from './ChatFind';
import { ModelLabel, ModelSelector } from './ModelSelector';
import { CodexCLIUsage, SelectedCLIUsage, codexModelBuckets, isCodexCLIModel } from './CodexCLIUsage';
import { WebsiteSessionCleanupControl } from './WebsiteSessionCleanupControl';
import { fileChangeSummary } from './reviewDiff';
import { buildImagePreviewRoots, ResponseMarkdown } from './ResponseMarkdown';
import { liveReply } from './liveReply';
import { LiveReplySurface } from './LiveReplySurface';
import { updateWithResponseSelection } from './responseSelection';
import { ActivityDisclosure, activityLabel } from './ActivityDisclosure';
import { activityDisclosureOpen, activityTimeline, systemMessageText, type ActivityGroup, type ConversationEntry } from './activityTimeline';
import { formatWorkedFor } from './duration';
import { displayedConversationID, observeDisplayedCompletion } from './completionAcknowledgment';
import { previewSnapshot, installPreviewBridge } from './preview';
import {
  type LiveDictationAnchor,
  applyLiveDictationPartial,
  beginLiveDictation,
  cancelLiveDictation,
  commitLiveDictation,
  detachLiveDictationIfEdited,
  dictationMeterHeights,
  dispatchDictationLevel,
  dispatchDictationStream,
  formatDictationElapsed,
  subscribeDictationLevel,
  subscribeDictationStream,
} from './voiceDictation';
import {
  composerKeyAction,
  composerPrimaryAction,
  dropQueuedPrompt,
  queueDragScroll,
  isValidPrompt,
  moveQueuedPrompt,
  shouldSubmitPromptKey,
} from './promptQueue';
import type {
  AppSnapshot,
  EntryImageSnapshot,
  EntrySnapshot,
  NativeAction,
  QueuedPromptSnapshot,
  TaskSnapshot,
  Tone,
  WebSnapshotPatch,
} from './types';

// Keep both project-folder entry points available for a future UI revision.
const showProjectFolderPicker = false;

// Modern WebKit lays out the field from its live value at its *current*
// width. Older WebKit uses an inert text mirror in the same layout instead.
const intrinsicComposer = typeof CSS !== 'undefined' && CSS.supports('field-sizing', 'content');

function post(action: NativeAction) {
  const bridge = window.webkit?.messageHandlers?.localCodex;
  if (bridge) bridge.postMessage(action);
  else if (import.meta.env.DEV) window.dispatchEvent(new CustomEvent('localcodex-preview-action', { detail: action }));
}

function toneClass(tone: Tone) {
  return `tone-${tone}`;
}

function relativeTime(timestamp: number) {
  const seconds = Math.max(0, Math.round(Date.now() / 1000 - timestamp));
  if (seconds < 15) return 'now';
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours}h`;
  const days = Math.floor(hours / 24);
  return days < 7
    ? `${days}d`
    : new Date(timestamp * 1000).toLocaleDateString(undefined, {
        month: 'short',
        day: 'numeric',
      });
}

function clockTime(timestamp: number) {
  return new Date(timestamp * 1000).toLocaleTimeString(undefined, {
    hour: 'numeric',
    minute: '2-digit',
  });
}

const toolNames: Record<string, string> = {
  commandExecution: 'Command',
  fileChange: 'File edits', apply_patch: 'Edit files',
  computer_v2_status: 'Check permissions', computer_v2_apps: 'Find applications',
  computer_v2_open: 'Open application', computer_v2_snapshot: 'Inspect interface',
  computer_v2_capture: 'Capture window', computer_v2_ground_click: 'Locate and click',
  computer_v2_ax: 'Interact with interface', computer_v2_set_text: 'Enter text',
  computer_v2_click: 'Click target', computer_v2_pointer: 'Move pointer',
  computer_v2_keypress: 'Press keys', computer_v2_type: 'Type text',
  agent_list: 'List agents', agent_create: 'Create agent',
  agent_select: 'Switch agent', agent_start_fresh: 'Start fresh conversation',
  agent_rename: 'Rename agent', agent_delete: 'Delete agent',
  agent_set_avatar: 'Update agent avatar', agent_delete_avatar: 'Remove agent avatar',
  browser_tab_list: 'List browser tabs', browser_tab_create: 'Open browser tab',
  browser_tab_select: 'Switch browser tab', browser_tab_close: 'Close browser tab',
  browser_tab_navigate: 'Navigate browser tab', browser_tab_pin: 'Pin browser tab',
  browser_tab_reopen: 'Reopen closed tab', browser_tab_reorder: 'Reorder browser tab',
  browser_pane: 'Toggle browser pane',
  browser_tabs: 'Inspect browser tabs', browser_open: 'Open background tab',
  browser_bind: 'Bind browser tab', browser_navigate: 'Navigate page',
  browser_read: 'Read webpage', browser_continue: 'Continue reading webpage',
  browser_click: 'Click webpage control', browser_fill: 'Fill webpage field',
  browser_wait: 'Wait for webpage', browser_close: 'Release browser tab',
};

function TaskToolbar({ task, snapshot, allowFresh, rowHeight }: { snapshot: AppSnapshot; allowFresh: boolean; task?: TaskSnapshot; rowHeight?: number }) {
  const avatar = task ? agentAvatarURL(snapshot, task.id) : undefined;
  return (
    <header className="task-toolbar" style={rowHeight ? { height: `${rowHeight}px` } : undefined}>
      <div className="toolbar-title-block">
        {task ? <ThreadTitle key={task.id} id={task.id} name={snapshot.agentNames?.[task.id] || (task.title === 'Untitled task' ? 'New agent' : task.title)} post={post} />
          : snapshot.savedChatSelection?.restoringTitle && <strong>{snapshot.savedChatSelection.restoringTitle}</strong>}
      </div>
      <div className="toolbar-actions">
        {showProjectFolderPicker && task?.status === 'Draft' && task.entries.length === 0 && !task.isBusy ? <Button variant="ghost" size="sm" onClick={() => post({ action: 'chooseTaskWorkspace', taskID: task.id })}>Choose folder</Button> : null}
        {/* Temporarily hide the Changes and inspector buttons.
        {task ? <Button variant="ghost" size="sm" className={`review-toolbar-button ${snapshot.isReviewPresented ? 'active' : ''}`}
          aria-label="Toggle changes" aria-pressed={Boolean(snapshot.isReviewPresented)} onClick={() => post({ action: 'toggleReview' })}>
          <Icon name="edit" size={15} /> Changes
        </Button> : null}
        <Button variant="ghost" size="icon"
          className={`icon-button ${snapshot.isInspectorPresented ? 'active' : ''}`}
          aria-label="Toggle inspector"
          aria-pressed={snapshot.isInspectorPresented}
          title="Toggle inspector"
          onClick={() => post({ action: 'toggleInspector' })}
        >
          <Icon name="info" size={18} />
        </Button>
        */}
        {task && <AgentMenu key={task.id} taskID={task.id} name={task.title} profile={snapshot.selectedAgentProfile}
          memories={snapshot.selectedMemory} memoryNotice={snapshot.memoryNotice}
          avatarURL={avatar} canStartFresh={Boolean(snapshot.canStartFresh && allowFresh)}
          canDelete={!snapshot.mixesBrowserTabsInSidebar} post={post} />}
      </div>
    </header>
  );
}

function ToolDetails({ entry, showPayload }: { entry: EntrySnapshot; showPayload: boolean }) {
  const tool = entry.tool;
  if (!tool) return null;

  return (
    <details className="tool-card" open={tool.status === 'Needs approval'}>
      <summary>
        <span className={`tool-icon ${toneClass(tool.tone)}`}><Icon name={tool.status === 'Succeeded' ? 'check' : tool.status === 'Failed' ? 'info' : 'computer'} size={15} /></span>
        <span className="tool-labels"><span className="tool-title">{toolNames[tool.name] ?? tool.name}</span><span className="tool-summary">{tool.summary}</span></span>
        {tool.duration != null ? <span className="tool-duration">{tool.duration < 1 ? `${Math.round(tool.duration * 1000)} ms` : `${tool.duration.toFixed(1)} s`}</span> : null}
        <span className={`tool-status ${toneClass(tool.tone)}`}>{tool.status}</span>
        <Icon name="chevron" size={14} />
      </summary>
      <div className="tool-expanded-summary"><span>{tool.name}</span><p>{tool.summary}</p></div>
      {entry.fileChanges?.length ? <div className="inline-file-changes">
        {entry.fileChanges.map((change, index) => {
          const summary = fileChangeSummary(change);
          return <div className="inline-file-change" key={`${change.path}:${index}`}>
            <span className="mono" title={change.path}>{change.movePath ? `${change.path} → ${change.movePath}` : change.path}</span>
            <span>{summary.label}</span>
            {summary.partial ? <span>Partial diff</span> : <><span className="diff-additions">+{summary.additions}</span><span className="diff-deletions">−{summary.deletions}</span></>}
          </div>;
        })}
        <Button variant="outline" size="sm" onClick={() => post({ action: 'toggleReview' })}>Review changes</Button>
      </div> : null}
      {showPayload || tool.name === 'commandExecution' ? (
        <div className="tool-payload">
          <div><span>Input</span><pre>{tool.input}</pre></div>
          {tool.output ? <div><span>Output</span><pre>{tool.output}</pre></div> : null}
        </div>
      ) : null}
    </details>
  );
}

function MessageActions({ timestamp, label, copy }: { timestamp: number; label: string; copy: () => Promise<void> }) {
  const [feedback, setFeedback] = useState<'' | 'Copied' | 'Copy failed'>('');
  useEffect(() => {
    if (!feedback) return;
    const timer = window.setTimeout(() => setFeedback(''), 2200);
    return () => window.clearTimeout(timer);
  }, [feedback]);

  async function copyMessage(event: MouseEvent) {
    event.stopPropagation();
    try {
      await copy();
      setFeedback('Copied');
    } catch {
      setFeedback('Copy failed');
    }
  }

  return <div className="message-actions">
    <time className="message-time" dateTime={new Date(timestamp * 1000).toISOString()}>{clockTime(timestamp)}</time>
    <Button type="button" variant="ghost" size="icon-xs" className="message-copy"
      aria-label={label} title={label} onClick={copyMessage}>
      <Icon name={feedback === 'Copied' ? 'check' : 'copy'} size={14} />
    </Button>
    <span className={feedback === 'Copy failed' ? 'message-time' : 'sr-only'} role="status">{feedback}</span>
  </div>;
}

function selectEntryFromKeyboard(event: KeyboardEvent, id: string) {
  if (event.target !== event.currentTarget || (event.key !== 'Enter' && event.key !== ' ')) return;
  event.preventDefault();
  post({ action: 'selectEntry', id });
}

function openChatImagePreview(url: string, alt?: string) {
  if (!url) return;
  window.dispatchEvent(new CustomEvent('kolmogor-open-image', { detail: { url, alt: alt || 'Image preview' } }));
}

function ChatImageLightbox() {
  const [preview, setPreview] = useState<{ url: string; alt: string } | null>(null);
  useEffect(() => {
    const onOpen = (event: Event) => {
      const detail = (event as CustomEvent<{ url?: string; alt?: string }>).detail;
      if (detail?.url) setPreview({ url: detail.url, alt: detail.alt || 'Image preview' });
    };
    const onDocClick = (event: MouseEvent) => {
      const target = event.target as HTMLElement | null;
      if (target && target.tagName === 'IMG' && target.classList.contains('chat-image-preview')) {
        const img = target as HTMLImageElement;
        if (img.src) {
          event.stopPropagation();
          setPreview({ url: img.src, alt: img.alt || 'Image preview' });
        }
      }
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') setPreview(null);
    };
    window.addEventListener('kolmogor-open-image', onOpen);
    document.addEventListener('click', onDocClick);
    window.addEventListener('keydown', onKeyDown);
    return () => {
      window.removeEventListener('kolmogor-open-image', onOpen);
      document.removeEventListener('click', onDocClick);
      window.removeEventListener('keydown', onKeyDown);
    };
  }, []);

  if (!preview) return null;
  return (
    <div
      className="chat-image-lightbox"
      role="dialog"
      aria-modal="true"
      aria-label={preview.alt}
      onClick={event => { if (event.target === event.currentTarget) setPreview(null); }}
    >
      <div className="chat-image-lightbox-card">
        <div className="chat-image-lightbox-bar">
          <span className="chat-image-lightbox-title">{preview.alt}</span>
          <Button variant="ghost" size="icon-sm" aria-label="Close image preview" onClick={() => setPreview(null)}>
            <Icon name="x" size={16} />
          </Button>
        </div>
        <img className="chat-image-lightbox-img" src={preview.url} alt={preview.alt} />
      </div>
    </div>
  );
}

function cleanUserDisplayBody(raw: string, hasImages: boolean): string {
  if (!hasImages) return raw;
  const trimmed = raw.trim();
  if (trimmed === '[Image]') return '';
  if (trimmed.endsWith('\n[Image]')) return trimmed.slice(0, -'\n[Image]'.length).trimEnd();
  return raw;
}

function UserMessage({ entry, images, selected }: { entry: EntrySnapshot; images: EntryImageSnapshot[]; selected: boolean }) {
  const displayBody = cleanUserDisplayBody(entry.body, images.length > 0);
  const ariaBody = displayBody || (images.length === 1 ? 'Attached image' : `${images.length} attached images`);
  return (
    <article className={`message-row user-message ${selected ? 'selected' : ''}`}
      tabIndex={0} aria-label={`You: ${ariaBody}`}
      onClick={() => post({ action: 'selectEntry', id: entry.id })}
      onKeyDown={event => selectEntryFromKeyboard(event, entry.id)}>
      {images.length > 0 ? (
        <div className={`user-images-grid ${images.length === 1 ? 'single' : 'multi'}`}>
          {images.map(img => (
            <button
              key={img.id}
              type="button"
              className="user-image-thumb-btn"
              aria-label={`Preview ${img.filename || 'attached image'}`}
              onClick={event => {
                event.stopPropagation();
                openChatImagePreview(img.url, img.filename || 'Attached image');
              }}
            >
              <img className="user-image-thumb" src={img.url} alt={img.filename || 'Attached image'} loading="lazy" decoding="async" />
            </button>
          ))}
        </div>
      ) : null}
      {displayBody ? <p className="user-bubble">{displayBody}</p> : null}
      {displayBody ? <MessageActions timestamp={entry.timestamp} label="Copy message" copy={() => copyText(displayBody)} /> : null}
    </article>
  );
}

type MessageRowProps = Pick<ConversationEntry, 'id' | 'kind' | 'body' | 'title' | 'timestamp' | 'workedForSeconds' | 'isStreaming'> & {
  taskID: string;
  workspace?: string;
  artifactDirectory?: string;
  imagesJSON?: string;
  selected: boolean;
  hideAnswerDuration?: boolean;
};

// Native snapshots decode into fresh objects even when only one answer grew.
// Pass only rendered values so typing or a delta cannot invalidate settled rows.
const TimelineEntry = memo(MessageRow);
const ActivityMarkdown = memo(ResponseMarkdown);

function MessageRow({ selected, taskID, workspace, artifactDirectory, imagesJSON, hideAnswerDuration = false, ...entry }: MessageRowProps) {
  const response = useRef<HTMLDivElement | null>(null);
  const imageContext = useMemo(() => {
    if (typeof location === 'undefined' || location.protocol !== 'localcodex-app:') return undefined;
    return { task: taskID, entry: entry.id, roots: buildImagePreviewRoots(workspace, artifactDirectory) };
  }, [taskID, entry.id, workspace, artifactDirectory]);
  const userImages = useMemo<EntryImageSnapshot[]>(() => {
    if (!imagesJSON) return [];
    try { return JSON.parse(imagesJSON) as EntryImageSnapshot[]; } catch { return []; }
  }, [imagesJSON]);
  if (entry.kind === 'assistant' && !entry.body.trim()) return null;
  if (entry.kind === 'user') return <UserMessage entry={entry} images={userImages} selected={selected} />;

  if (entry.kind === 'system') {
    return (
      <article
        className={`message-row system-message ${selected ? 'selected' : ''}`}
        onClick={() => post({ action: 'selectEntry', id: entry.id })}
      >
        <Icon name="info" size={16} />
        <div><strong>{entry.title}</strong><p>{systemMessageText(entry)}</p></div>
      </article>
    );
  }

  return (
    <article
      className={`message-row assistant-message ${selected ? 'selected' : ''}`}
      data-entry-id={entry.id}
      onClick={() => post({ action: 'selectEntry', id: entry.id })}
      tabIndex={0}
      onKeyDown={event => selectEntryFromKeyboard(event, entry.id)}
      aria-label="Assistant response"
    >
      {!hideAnswerDuration && entry.workedForSeconds != null && Number.isFinite(entry.workedForSeconds) && entry.workedForSeconds >= 0
        ? <div className="assistant-metadata">Worked for {formatWorkedFor(entry.workedForSeconds)}</div> : null}
      {entry.isStreaming
        ? <LiveReplySurface task={taskID} item={entry.id} body={entry.body} workspace={workspace} artifactDirectory={artifactDirectory} contentRef={response} />
        : <ResponseMarkdown text={entry.body} contentRef={response} imageContext={imageContext} />}
      <MessageActions timestamp={entry.timestamp} label="Copy response" copy={async () => {
        if (!response.current) throw new Error('Response is unavailable');
        await copyText(liveReply.body(taskID, entry.id) ?? entry.body, response.current.innerHTML);
      }} />
    </article>
  );
}

interface QueueEditDraft {
  id: string;
  text: string;
}

function queueStatusLabel(item: QueuedPromptSnapshot) {
  if (item.status === 'sending') return 'Sending';
  if (item.status === 'editing') return 'Editing';
  if (item.status === 'failed') return 'Needs attention';
  return 'Queued';
}

function PromptQueue({ task }: { task: TaskSnapshot }) {
  const [expanded, setExpanded] = useState(() => task.queuedPrompts.some(item => item.status === 'editing'));
  const listID = 'queued-messages-' + task.id;
  const [localEdit, setTaskEdit] = useState<QueueEditDraft | undefined>(undefined);
  const [draggedID, setDraggedID] = useState<string | null>(null);
  const drag = useRef<{ id: string; scroll: ReturnType<typeof queueDragScroll> } | null>(null);
  const nativeEditingItem = task.queuedPrompts.find((item) => item.status === 'editing');
  const editDraft = localEdit ?? (nativeEditingItem ? { id: nativeEditingItem.id, text: nativeEditingItem.text } : undefined);

  const endDrag = () => {
    drag.current?.scroll.stop();
    drag.current = null;
    setDraggedID(null);
  };
  const dragAllowed = expanded && editDraft?.id !== draggedID &&
    task.queuedPrompts.some(item => item.id === draggedID && item.status !== 'sending');
  useEffect(() => {
    if (!draggedID) return;
    if (!dragAllowed) { endDrag(); return; }
    const scroll = drag.current?.scroll;
    const visibility = () => { if (document.hidden) endDrag(); };
    window.addEventListener('blur', endDrag);
    document.addEventListener('visibilitychange', visibility);
    return () => {
      scroll?.stop();
      window.removeEventListener('blur', endDrag);
      document.removeEventListener('visibilitychange', visibility);
    };
  }, [draggedID, dragAllowed]);

  const beginEdit = (item: QueuedPromptSnapshot) => {
    if (item.status === 'sending' || (editDraft && editDraft.id !== item.id)) return;
    setTaskEdit({ id: item.id, text: item.text });
    post({ action: 'beginQueueEdit', taskID: task.id, id: item.id });
  };

  const cancelEdit = (id: string) => {
    post({ action: 'cancelQueueEdit', taskID: task.id, id });
    setTaskEdit(undefined);
  };

  const saveEdit = (id: string) => {
    const prompt = editDraft?.id === id ? editDraft.text.trim() : '';
    if (!isValidPrompt(prompt)) return;
    post({ action: 'editQueuedPrompt', taskID: task.id, id, prompt });
    setTaskEdit(undefined);
  };

  const move = (id: string, direction: -1 | 1) => {
    const result = moveQueuedPrompt(task.queuedPrompts, id, direction);
    if (result) post({ action: 'moveQueuedPrompt', taskID: task.id, id, beforeID: result.beforeID });
  };

  const drop = (event: DragEvent) => {
    const id = drag.current?.id;
    if (!id) return;
    event.preventDefault();
    event.stopPropagation();
    endDrag();
    const moving = task.queuedPrompts.find((item) => item.id === id);
    if (!expanded || !moving || moving.status === 'sending' || editDraft?.id === id) return;
    // Scrolling can put a different row under an unmoved pointer. Hit-test at
    // release rather than committing to the last dragover or event target.
    const row = document.elementFromPoint(event.clientX, event.clientY)?.closest<HTMLElement>('[data-queue-id]');
    if (!row || row.parentElement !== event.currentTarget || !row.dataset.queueId) return;
    const bounds = row.getBoundingClientRect();
    const result = dropQueuedPrompt(task.queuedPrompts, id, row.dataset.queueId, event.clientY >= bounds.top + bounds.height / 2);
    if (result && !task.queuedPrompts.some(item => item.id === result.beforeID && item.status === 'sending')) {
      post({ action: 'moveQueuedPrompt', taskID: task.id, id, beforeID: result.beforeID });
    }
  };

  const hasFailure = task.queuedPrompts.some((item) => item.status === 'failed');
  const hasUncertainFailure = task.queuedPrompts.some((item) => item.status === 'failed' && item.deliveryUncertain !== false);

  return (
    <section
      className={`prompt-queue ${task.queuePaused ? 'is-paused' : ''}`}
      aria-label="Queued messages"
    >
      <div className="queue-header">
        <div><strong>Up next</strong><span>{task.queuedPrompts.length}</span>{!expanded && editDraft && <span>Editing</span>}</div>
        {task.queueRecovery === 'review' && task.queueReviewToken && !task.isBusy ? (
          <Button variant="outline" size="sm" className="queue-review-button" onClick={() => {
            if (task.queueReviewToken) post({ action: 'leaveInterruptedQueuePaused', taskID: task.id, token: task.queueReviewToken });
          }}>Keep current request stopped</Button>
        ) : task.queuePaused && !task.queueRecovery && !task.interruptedTurnID && !task.isBusy ? (
          <Button variant="outline" size="sm" className="queue-resume-button" onClick={() => post({ action: 'resumeQueue', taskID: task.id })}>
            <Icon name="resume" size={13} /> Start queued messages
          </Button>
        ) : null}
        <button type="button" className="queue-disclosure" aria-controls={listID} aria-expanded={expanded}
          aria-label={expanded ? 'Collapse queue' : 'Expand queue'} title={expanded ? 'Collapse queue' : 'Expand queue'}
          onClick={() => setExpanded(!expanded)}>
          <Icon name="chevron" size={15} />
        </button>
      </div>
      {task.queuePaused || hasFailure || task.queueRecovery ? (
        <div className="queue-warning" role="status">
          <Icon name="info" size={14} />
          <span>{task.queueRecovery === 'checking' ? 'Checking the current request. Your follow-ups are held.'
            : task.queueRecovery === 'continuing' ? (task.queuePaused ? 'Continuing the current request. The queue will stay paused.' : 'Continuing the current request. Follow-ups wait until it finishes.')
            : task.queueRecovery === 'review' ? 'Review the previous request before starting another. Your follow-ups are still held.'
            : hasUncertainFailure
            ? 'Delivery is uncertain and may already have happened. Review this message before resuming or resending.'
            : hasFailure
              ? 'The message was not sent. After fixing the error, send one message or resume the queue.'
              : task.interruptedTurnID ? 'Your follow-ups are still queued. Sending a queued message starts a different request.'
                : task.isBusy ? 'The current request is still running. The queue is paused.'
                : 'The queue is paused. Starting it sends the next queued message.'}</span>
        </div>
      ) : null}
      <div id={listID} className="queue-list" hidden={!expanded}
        onDragOver={event => {
          if (!expanded || !drag.current) return;
          event.preventDefault();
          if (event.dataTransfer) event.dataTransfer.dropEffect = 'move';
          drag.current.scroll.update(event.clientX, event.clientY);
        }}
        onDragLeave={event => {
          const list = event.currentTarget as HTMLElement;
          if (event.relatedTarget instanceof Node && list.contains(event.relatedTarget)) return;
          // WebKit may omit relatedTarget when a scrolling row moves out from
          // under the pointer. A child transition isn't a departure from the list.
          if (!event.relatedTarget && event.target !== list) {
            const r = list.getBoundingClientRect();
            if (event.clientX >= r.left && event.clientX < r.right && event.clientY >= r.top && event.clientY < r.bottom) return;
          }
          drag.current?.scroll.stop();
        }}
        onDrop={drop}>
        {expanded && task.queuedPrompts.map((item, index) => {
          const locked = item.status === 'sending';
          const canRetry = item.status === 'failed' && item.deliveryUncertain === false;
          const sameModel = !item.imageAttachment || item.imageAttachment.modelID === task.model;
          const canSteerRow = item.status === 'queued' && task.canSteer && sameModel &&
            (!item.imageAttachment || task.supportsImageSteering === true);
          const canSend = item.deliveryUncertain !== true &&
            ((sameModel && task.canStartQueuedTurn) || canSteerRow);
          const editing = !locked && editDraft?.id === item.id;
          const canMoveUp = !locked && !editing && index > 0 && task.queuedPrompts[index - 1]?.status !== 'sending';
          const canMoveDown = !locked && !editing && index < task.queuedPrompts.length - 1;
          return (
            <div
              key={item.id}
              data-queue-id={item.id}
              className={`queue-item queue-item-${item.status} ${draggedID === item.id ? 'is-dragging' : ''}`}
              draggable={!locked && !editing}
              onDragStart={(event) => {
                const row = event.currentTarget as HTMLElement;
                if (locked || editing || !expanded || event.target !== row || !row.parentElement) return;
                drag.current?.scroll.stop();
                drag.current = { id: item.id, scroll: queueDragScroll(row.parentElement, row) };
                setDraggedID(item.id);
                if (event.dataTransfer) {
                  event.dataTransfer.effectAllowed = 'move';
                  event.dataTransfer.setData('text/plain', item.id);
                }
              }}
              onDragEnd={endDrag}
            >
              <span className="queue-drag-handle" aria-hidden="true"><Icon name="drag" size={14} /></span>
              {editing ? (
                <div className="queue-edit">
                  <Textarea
                    value={editDraft.text}
                    rows={2}
                    maxLength={200000}
                    aria-label="Edit queued message"
                    onInput={(event) => {
                      const text = (event.currentTarget as HTMLTextAreaElement).value;
                      setTaskEdit({ id: item.id, text });
                      post({ action: 'setQueueEditDraft', taskID: task.id, id: item.id, text });
                    }}
                    onKeyDown={(event) => {
                      if (event.key === 'Escape' && !event.isComposing && !event.repeat) {
                        event.preventDefault();
                        cancelEdit(item.id);
                        return;
                      }
                      if (shouldSubmitPromptKey(event)) {
                        event.preventDefault();
                        saveEdit(item.id);
                      }
                    }}
                  />
                  <div className="queue-edit-actions">
                    <Button variant="ghost" size="sm" onClick={() => cancelEdit(item.id)}>Cancel</Button>
                    <Button size="sm" disabled={!isValidPrompt(editDraft.text)} onClick={() => saveEdit(item.id)}>Save</Button>
                  </div>
                </div>
              ) : (
                <div className="queue-item-copy">
                  <span className="queue-item-text">{item.imageAttachment && <strong>Image · </strong>}{item.text}</span>
                  <span className={`queue-item-status ${item.status === 'failed' ? 'tone-red' : item.status === 'sending' ? 'tone-blue' : ''}`}>
                    {queueStatusLabel(item)}
                  </span>
                  {item.error ? <span className="queue-item-error">{item.error}</span> : null}
                </div>
              )}
              {!editing ? (
                <div className="queue-item-actions">
                  {(item.status === 'queued' || canRetry) && (
                    <Button
                      variant="ghost"
                      size="xs"
                      disabled={!canSend}
                      aria-label={`Send queued message ${index + 1} now`}
                      title={canSend ? (canSteerRow ? 'Send into the current turn' : 'Start a new turn with this message') : !sameModel ? 'This attachment belongs to a different model' : item.imageAttachment && task.isBusy ? 'This turn cannot take an image right now' : 'The agent cannot take a message right now'}
                      onClick={() => post({ action: 'sendQueuedPrompt', taskID: task.id, id: item.id })}
                    >
                      <Icon name="send" size={14} /> Send
                    </Button>
                  )}
                  <DropdownMenu>
                    <DropdownMenuTrigger asChild>
                      <Button
                        variant="ghost"
                        size="icon-xs"
                        className="queue-menu-trigger"
                        disabled={locked}
                        aria-label={`Actions for queued message ${index + 1}`}
                      >
                        <Icon name="more" size={15} />
                      </Button>
                    </DropdownMenuTrigger>
                    <DropdownMenuContent align="end" className="queue-menu-content">
                      {canSteerRow ? (
                        <>
                          <DropdownMenuItem onSelect={() => post({ action: 'steerQueuedPrompt', taskID: task.id, id: item.id })}>
                            <Icon name="steer" size={14} /> Steer into current turn
                          </DropdownMenuItem>
                          <DropdownMenuSeparator />
                        </>
                      ) : null}
                      <DropdownMenuItem disabled={!canMoveUp} onSelect={() => move(item.id, -1)}>
                        <Icon name="send" size={14} /> Move up
                      </DropdownMenuItem>
                      <DropdownMenuItem disabled={!canMoveDown} onSelect={() => move(item.id, 1)}>
                        <Icon name="down" size={14} /> Move down
                      </DropdownMenuItem>
                      <DropdownMenuSeparator />
                      <DropdownMenuItem disabled={Boolean(editDraft && editDraft.id !== item.id)} onSelect={() => beginEdit(item)}>
                        <Icon name="edit" size={14} /> Edit
                      </DropdownMenuItem>
                      <DropdownMenuItem variant="destructive" onSelect={() => post({ action: 'deleteQueuedPrompt', taskID: task.id, id: item.id })}>
                        <Icon name="delete" size={14} /> Delete
                      </DropdownMenuItem>
                    </DropdownMenuContent>
                  </DropdownMenu>
                </div>
              ) : null}
            </div>
          );
        })}
      </div>
    </section>
  );
}

function availableForNewPrompt(model: string, snapshot: AppSnapshot): boolean {
  if (snapshot.selectedModelAvailableForNewPrompt !== undefined) return snapshot.selectedModelAvailableForNewPrompt;
  if (!(model.startsWith('browser/') || model.startsWith('cli/')) || !snapshot.providerSetups?.length) return true;
  return snapshot.modelOptions.some(option => option.id === model && option.available !== false && option.selectable !== false);
}

function VoiceDictationMeter() {
  const [level, setLevel] = useState(0);
  const [tick, setTick] = useState(0);
  useEffect(() => subscribeDictationLevel((next) => {
    setLevel(next);
    setTick((current) => (current + 1) % 1000);
  }), []);
  const heights = dictationMeterHeights(level, tick);
  return (
    <span className="composer-dictation-meter" aria-hidden="true">
      {heights.map((height, index) => (
        <span key={index} style={{ height: `${height}px` }} />
      ))}
    </span>
  );
}

function VoiceDictationElapsed({ startedAt }: { startedAt?: number }) {
  const [now, setNow] = useState(() => Date.now() / 1000);
  useEffect(() => {
    setNow(Date.now() / 1000);
    const id = window.setInterval(() => setNow(Date.now() / 1000), 500);
    return () => window.clearInterval(id);
  }, [startedAt]);
  const elapsed = startedAt ? Math.max(0, now - startedAt) : 0;
  return <span className="composer-dictation-time">{formatDictationElapsed(elapsed)}</span>;
}

function VoiceDictationControls({
  taskID,
  dictation,
  disabled,
}: {
  taskID: string;
  dictation?: AppSnapshot['dictation'];
  disabled: boolean;
}) {
  const phase = dictation?.phase ?? 'idle';
  useEffect(() => {
    if (phase !== 'recording') return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !event.defaultPrevented) {
        event.preventDefault();
        post({ action: 'cancelVoiceDictation' });
      }
    };
    document.addEventListener('keydown', onKeyDown);
    return () => document.removeEventListener('keydown', onKeyDown);
  }, [phase]);

  if (phase === 'recording') {
    return (
      <div className="composer-dictation-pill is-recording" role="status" aria-live="polite">
        <button
          type="button"
          className="composer-dictation-cancel"
          aria-label="Cancel dictation"
          title="Cancel dictation · Esc"
          onClick={() => post({ action: 'cancelVoiceDictation' })}
        >
          <Icon name="x" size={13} />
        </button>
        <span className="composer-dictation-dot" aria-hidden="true" />
        <VoiceDictationMeter />
        <VoiceDictationElapsed startedAt={dictation?.startedAt} />
        <button
          type="button"
          className="composer-dictation-stop"
          aria-label="Finish dictation"
          title="Finish dictation · ⌘⇧D"
          onClick={() => post({ action: 'stopVoiceDictation' })}
        >
          <Icon name="stop" size={11} />
        </button>
      </div>
    );
  }

  if (phase === 'transcribing') {
    return (
      <div className="composer-dictation-pill is-transcribing" role="status" aria-live="polite">
        <span className="composer-dictation-spinner" aria-hidden="true" />
        <span className="composer-dictation-label">Transcribing…</span>
        <button
          type="button"
          className="composer-dictation-cancel"
          aria-label="Cancel transcription"
          title="Cancel transcription"
          onClick={() => post({ action: 'cancelVoiceDictation' })}
        >
          <Icon name="x" size={13} />
        </button>
      </div>
    );
  }

  return (
    <Button
      variant="ghost"
      size="icon"
      className="composer-dictation-trigger"
      disabled={disabled}
      aria-label="Voice dictation"
      title="Voice dictation (English) · ⌘⇧D"
      onClick={() => post({ action: 'toggleVoiceDictation', taskID })}
    >
      <Icon name="mic" size={16} />
    </Button>
  );
}

function Composer({
  task,
  snapshot,
  value,
  setValue,
  pending,
  imageDraft,
  removeImage,
  submissionError,
  onSubmit,
}: {
  task: TaskSnapshot;
  snapshot: AppSnapshot;
  value: string;
  setValue: (value: string) => void;
  pending: boolean;
  imageDraft?: DraftImage;
  removeImage: () => void;
  submissionError?: string;
  onSubmit: (mode: 'submit' | 'steer') => void;
}) {
  const websitePrepareDemand = useRef<{ taskID: string; model: string; at: number | null }>({ taskID: task.id, model: task.model, at: null });
  if (websitePrepareDemand.current.taskID !== task.id || websitePrepareDemand.current.model !== task.model) {
    websitePrepareDemand.current = { taskID: task.id, model: task.model, at: null };
  }
  const prepareWebsiteModel = () => {
    if (task.model !== 'browser/chatgpt' && !task.model.startsWith('browser/chatgpt/choice/')) return;
    const now = performance.now();
    const previous = websitePrepareDemand.current;
    if (previous.at !== null && now < previous.at + 5000) return;
    previous.at = now;
    post({ action: 'prepareWebsiteModel', taskID: task.id });
  };
  const queueActive = task.queuedPrompts.length > 0;
  const willQueue = task.isBusy || queueActive || task.queuePaused;
  const selectedModel = snapshot.modelOptions.find((option) => option.id === task.model);
  const savingMemory = !imageDraft && !!memoryCommand(value);
  const canSubmit = !pending && (imageDraft ? !!imageDraft.url && (!value.trim() || isValidPrompt(value)) : isValidPrompt(value))
    && (savingMemory || willQueue || task.modelSelectable && availableForNewPrompt(task.model, snapshot));
  const primaryAction = savingMemory ? 'send'
    : composerPrimaryAction(task.status === 'Running', imageDraft ? 'Image' : value, willQueue);
  const stopsTask = primaryAction === 'stop';

  const isDictatingHere = snapshot.dictation?.phase === 'recording' && snapshot.dictation?.taskID === task.id;
  const submit = () => {
    if (!canSubmit) return;
    onSubmit('submit');
  };

  return (
    <div className="composer-zone">
      <WebsiteSessionCleanupControl task={task} blocked={snapshot.pendingApprovalCount > 0} post={post} />
      {task.manualRestartTurnID && <Button variant="outline" size="sm" onClick={() => {
        if (task.manualRestartTurnID) post({ action: 'continueInterruptedRequest', taskID: task.id, turnID: task.manualRestartTurnID });
      }}><Icon name="resume" size={13} /> Continue current request</Button>}
      {task.queuedPrompts.length > 0 && <PromptQueue key={task.id} task={task} />}
      <div className={isDictatingHere ? 'composer-shell is-dictating' : 'composer-shell'}>
        {imageDraft && <div className="composer-image">
          {imageDraft.url && <img src={imageDraft.url} alt="Attached image" />}
          <span>{imageDraft.error ?? (!imageDraft.url ? 'Reading image…' : willQueue ? 'Image attached · Enter to queue on this Mac' : 'Image attached')}</span>
          <button type="button" aria-label="Remove image" disabled={pending} onClick={removeImage}>×</button>
        </div>}
        <div className={intrinsicComposer ? 'composer-input' : 'composer-input composer-input-mirrored'}>
          {!intrinsicComposer && <span aria-hidden="true" className="composer-sizer">{value}{'\u200b'}</span>}
          <Textarea
            id="task-prompt"
            value={value}
            rows={1}
            placeholder={imageDraft && willQueue ? 'Add an optional caption · Enter to queue' : task.canSteer && task.activeActivityGroupID ? 'Enter to queue · ⌘Enter to steer this turn' : task.isBusy ? 'Type your next message to queue it…' : 'Ask a question, paste an image, or drop it in chat…'}
            aria-label="Task prompt"
            maxLength={200000}
            onFocus={prepareWebsiteModel}
            onInput={(event) => {
              setValue((event.currentTarget as HTMLTextAreaElement).value);
              prepareWebsiteModel();
              if (snapshot.dictation?.error) post({ action: 'clearVoiceDictationError' });
            }}
            onKeyDown={(event) => {
              const action = composerKeyAction(event, willQueue);
              if (action) {
                event.preventDefault();
                if (canSubmit) onSubmit(action);
              }
            }}
          />
        </div>
        <div className="composer-controls">
          <div className="composer-left">
            <ModelSelector
              key={task.id}
              className="model-picker"
              label="Task model"
              boundToRuntime={task.hasBoundThread}
              model={task.model} thinkingEffort={task.thinkingEffort}
              options={snapshot.modelOptions}
              setups={snapshot.providerSetups}
              canConnect={snapshot.canRefreshWebsiteModels === true}
              canDiscoverCLI={snapshot.canDiscoverCLIModels === true}
              onConnect={(route) => post({ action: 'connectModelProvider', route })}
              onCLISetup={(route, operation) => post({ action: 'manageCLISetup', route, operation })}
              onRefresh={post}
              disabled={!task.modelSelectable}
              onSelect={(modelID, thinkingEffort) => post({ action: 'setTaskModel', taskID: task.id, modelID, ...(thinkingEffort ? { thinkingEffort } : {}) })}
            />
            {isCodexCLIModel(task.model) ? (
              <CodexCLIUsage key={task.model} buckets={codexModelBuckets(task.model, snapshot.codexCLIUsage)}
                refreshing={snapshot.codexCLIUsageRefreshing === true}
                blocked={snapshot.pendingApprovalCount > 0}
                setup={snapshot.providerSetups.find((setup) => setup.route === 'cli/codex')}
                canManageAccount={snapshot.canRefreshWebsiteModels === true}
                onAccountAction={(operation) => post({ action: 'manageCLISetup', route: 'cli/codex', operation })}
                onRefresh={() => post({ action: 'refreshCodexCLIUsage', taskID: task.id })} />
            ) : <SelectedCLIUsage model={task.model} selection={{taskID: task.id}} busy={task.isBusy} blocked={snapshot.pendingApprovalCount > 0} />}
            {/* Model refresh controls are temporarily hidden; retain the component for later restoration.
            <WebsiteModelsRefresh model={task.model} canRefresh={snapshot.canRefreshWebsiteModels === true} refreshing={snapshot.websiteModelsRefreshing}
              onRefresh={post} />
            */}
          </div>
          <div className="composer-right">
            <VoiceDictationControls
              taskID={task.id}
              dictation={snapshot.dictation}
              disabled={pending || snapshot.pendingApprovalCount > 0}
            />
            <Button variant={stopsTask ? 'outline' : 'default'} size="icon" className="composer-action"
              disabled={!stopsTask && !canSubmit}
              aria-label={savingMemory ? 'Save memory' : stopsTask ? 'Stop task' : primaryAction === 'queue' ? 'Queue prompt' : 'Send prompt'}
              title={savingMemory ? 'Save preference without sending a chat message' : stopsTask ? 'Stop task' : primaryAction === 'queue' ? 'Queue message · Enter' : 'Send message · Enter'}
              onClick={stopsTask ? () => post({ action: 'interruptTask', taskID: task.id }) : submit}>
              <Icon name={stopsTask ? 'pause' : 'send'} size={stopsTask ? 18 : 19} />
            </Button>
          </div>
        </div>
      </div>
      {pending || submissionError ? (
        <span
          className={`composer-submit-status ${submissionError ? 'tone-red' : ''}`}
          role="status"
          aria-live="polite"
        >
          {submissionError ?? 'Submitting…'}
        </span>
      ) : snapshot.dictation?.error ? (
        <span className="composer-submit-status tone-red composer-dictation-error" role="status" aria-live="polite">
          <span>{snapshot.dictation.error}</span>
          {snapshot.dictation.needsMicrophoneSettings && (
            <button type="button" className="composer-inline-action" onClick={() => post({ action: 'openMicrophoneSettings' })}>
              Open Microphone Settings
            </button>
          )}
          {snapshot.dictation.needsAccountSignIn && (
            <button type="button" className="composer-inline-action" onClick={() => post({ action: 'openWorkspaceAccountForDictation' })}>
              Sign in with Google
            </button>
          )}
        </span>
      ) : null}
      {selectedModel?.highMemory && <span className="composer-memory-warning">35B needs a separate download and may exceed available memory on this Mac.</span>}
      {!pending && !submissionError && !value && snapshot.memoryNotice && <span className="composer-submit-status" role="status">{snapshot.memoryNotice}</span>}
    </div>
  );
}

function ActivityClock({ group }: { group: ActivityGroup }) {
  const [now, setNow] = useState(() => Date.now() / 1000);
  useEffect(() => {
    if (!group.isRunning) return;
    setNow(Date.now() / 1000);
    const interval = window.setInterval(() => setNow(Date.now() / 1000), 1000);
    return () => window.clearInterval(interval);
  }, [group.isRunning, group.startedAt]);
  return <span className="reasoning-label">{activityLabel(group, now)}</span>;
}

// Draft edits must not reconcile a chat's entire history. Native snapshots,
// unlike drafts, do replace entry objects while a new reply is streaming.
type OpenActivity = (key: string, value: boolean) => void;
const HistoryActivity = memo(function HistoryActivity({ rowKey, taskID, workspace, artifactDirectory, id, timestamp, isRunning, hasFinalAnswer,
  startedAt, workedForSeconds, entries, manualOpen, onOpen, selectedID, showPayloads }: {
  rowKey: string; taskID: string; workspace?: string; artifactDirectory?: string; id: string; timestamp: number; isRunning: boolean; hasFinalAnswer: boolean;
  startedAt?: number; workedForSeconds?: number; entries?: EntrySnapshot[]; manualOpen?: boolean;
  onOpen: OpenActivity; selectedID?: string; showPayloads: boolean;
}) {
  const roots = useMemo(() => buildImagePreviewRoots(workspace, artifactDirectory), [workspace, artifactDirectory]);
  const group = { id, timestamp, isRunning, hasFinalAnswer, startedAt, workedForSeconds, entries: entries ?? [] };
  return <ActivityDisclosure group={group} time={clockTime(timestamp)} label={<ActivityClock group={group} />}
    manualOpen={manualOpen} onOpenChange={open => onOpen(rowKey, open)}>
    {entries?.map((entry) => <div key={entry.id}
      className={`activity-step activity-${entry.kind} ${selectedID === entry.id ? 'selected' : ''}`}
      onClick={() => post({ action: 'selectEntry', id: entry.id })}>
      {entry.kind === 'tool'
        ? <ToolDetails entry={entry} showPayload={showPayloads} />
        : entry.kind === 'system' ? <div className="system-message"><div><strong>{entry.title}</strong><p>{entry.body}</p></div></div>
        : <ActivityMarkdown text={entry.body} imageContext={entry.kind === 'assistant' && typeof location !== 'undefined' && location.protocol === 'localcodex-app:' ? { task: taskID, entry: entry.id, roots } : undefined} />}
    </div>)}
  </ActivityDisclosure>;
});

const TranscriptRows = memo(function TranscriptRows({ rows, taskID, workspace, artifactDirectory, selectedID, showPayloads, overrides, onOpen }: {
  rows: ReturnType<typeof activityTimeline>; taskID: string; workspace?: string; artifactDirectory?: string; selectedID?: string; showPayloads: boolean;
  overrides: Record<string, boolean>; onOpen: OpenActivity;
}) {
  return <>{rows.map(row => {
    if (row.kind === 'entry') return <TimelineEntry key={row.entry.id} taskID={taskID} workspace={workspace} artifactDirectory={artifactDirectory} id={row.entry.id} kind={row.entry.kind}
      title={row.entry.title} body={row.entry.body} timestamp={row.entry.timestamp} workedForSeconds={row.entry.workedForSeconds}
      isStreaming={row.entry.isStreaming}
      imagesJSON={row.entry.images?.length ? JSON.stringify(row.entry.images) : undefined}
      selected={selectedID === row.entry.id} hideAnswerDuration={row.hideAnswerMetadata} />;
    const g = row.group, key = taskID + ':' + g.id;
    const open = activityDisclosureOpen(g.isRunning, g.hasFinalAnswer, overrides[key]);
    return <HistoryActivity key={'activity:' + key} rowKey={key} taskID={taskID} workspace={workspace} artifactDirectory={artifactDirectory} id={g.id} timestamp={g.timestamp}
      isRunning={g.isRunning} hasFinalAnswer={g.hasFinalAnswer} startedAt={g.startedAt} workedForSeconds={g.workedForSeconds}
      manualOpen={overrides[key]} onOpen={onOpen} entries={open ? g.entries : undefined}
      selectedID={open ? selectedID : undefined} showPayloads={open && showPayloads} />;
  })}</>;
});

function Conversation({
  snapshot,
  task,
  draftState,
  onDraftManualEdit,
  onSubmitWhileDictating,
}: {
  snapshot: AppSnapshot;
  task: TaskSnapshot;
  draftState: ReturnType<typeof useConversationDrafts>;
  onDraftManualEdit: (taskID: string, value: string) => void;
  onSubmitWhileDictating: (taskID: string) => void;
}) {
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const contentRef = useRef<HTMLDivElement | null>(null);
  const followingOutput = useRef(true);
  const { drafts, setDrafts, pendingSubmissions, setPendingSubmissions, submissionErrors, setSubmissionErrors } = draftState;
  const { images, setImages } = draftState;
  const imageDraft = images[task.id];
  const chatRef = useRef<HTMLDivElement | null>(null);
  const removeImage = () => setImages(current => {
    const next = { ...current }; delete next[task.id]; return next;
  });
  useEffect(() => {
    const space = chatRef.current?.closest<HTMLElement>('main.workspace');
    if (!space || snapshot.isSettingsPresented || snapshot.isReviewPresented || snapshot.primaryBrowserID ||
        snapshot.isBrowserExpanded || snapshot.pendingApprovalCount) return;
    const fail = (message: string) => setSubmissionErrors(current => ({ ...current, [task.id]: message }));
    const attach = (file: File | string | null, id: string = crypto.randomUUID()) => {
      if (pendingSubmissions[task.id]) return;
      if (!images[task.id] && Object.keys(images).length >= 4) { fail('Remove an image from another draft first.'); return; }
      if (file && typeof file !== 'string' && (!['image/png','image/jpeg'].includes(file.type) || file.size > 8 * 1024 * 1024)) {
        fail('Choose a PNG or JPEG image up to 8 MB.'); return;
      }
      setImages(current => ({ ...current, [task.id]: { id, url: typeof file === 'string' ? file : undefined } }));
      setSubmissionErrors(current => { const next = { ...current }; delete next[task.id]; return next; });
      if (!file || typeof file === 'string') return;
      const reader = new FileReader();
      reader.onload = () => setImages(current => current[task.id]?.id === id
        ? { ...current, [task.id]: { id, url: String(reader.result) } } : current);
      reader.onerror = () => {
        setImages(current => { if (current[task.id]?.id !== id) return current; const next = { ...current }; delete next[task.id]; return next; });
        fail('Could not read that image.');
      };
      reader.readAsDataURL(file);
    };
    const takeFiles = (event: Event, files?: FileList) => {
      const list = Array.from(files ?? []);
      if (!list.some(f => f.type.startsWith('image/'))) return;
      event.preventDefault(); event.stopPropagation();
      if (list.length !== 1) { fail('Attach one image at a time.'); return; }
      attach(list[0]);
    };
    const paste = (e: ClipboardEvent) => {
      if (space.contains(e.target as Node) || e.target === document.body) takeFiles(e, e.clipboardData?.files);
    };
    const over = (e: DragEvent) => {
      if (e.dataTransfer?.types.includes('Files')) { e.preventDefault(); e.dataTransfer.dropEffect = 'copy'; }
    };
    const drop = (e: DragEvent) => takeFiles(e, e.dataTransfer?.files);
    const nativePaste = (e: Event) => {
      const detail = (e as CustomEvent).detail;
      if (detail?.taskID !== task.id) return;
      if (detail.reading && detail.id) attach(null, detail.id);
      else if (!detail.id && typeof detail.url === 'string' && detail.url) attach(detail.url);
    };
    document.addEventListener('paste', paste, true);
    space.addEventListener('dragover', over, true);
    space.addEventListener('drop', drop, true);
    window.addEventListener('chat-image-paste', nativePaste);
    return () => {
      document.removeEventListener('paste', paste, true);
      space.removeEventListener('dragover', over, true);
      space.removeEventListener('drop', drop, true);
      window.removeEventListener('chat-image-paste', nativePaste);
    };
  }, [task.id, images, pendingSubmissions, snapshot.isSettingsPresented, snapshot.isReviewPresented,
      snapshot.primaryBrowserID, snapshot.isBrowserExpanded, snapshot.pendingApprovalCount]);
  const [activityOpenOverrides, setActivityOpenOverrides] = useState<Record<string, boolean>>({});
  const onActivityOpen = useCallback<OpenActivity>((key, open) => {
    setActivityOpenOverrides(current => ({ ...current, [key]: open }));
  }, []);

  useEffect(() => {
    const scroll = scrollRef.current;
    const content = contentRef.current;
    if (!scroll || !content) return;
    const workspace = scroll.closest<HTMLElement>('.workspace');
    followingOutput.current = true;
    const follow = () => {
      const gutter = (scroll.offsetWidth - scroll.clientWidth) + 'px';
      if (workspace && workspace.style.getPropertyValue('--conversation-scrollbar') !== gutter) {
        workspace.style.setProperty('--conversation-scrollbar', gutter);
      }
      if (followingOutput.current) scroll.scrollTop = scroll.scrollHeight;
    };
    // A streaming reply grows without adding another entry. Observe its
    // rendered size, but leave the reader alone when they scroll up.
    const observer = new ResizeObserver(follow);
    observer.observe(content);
    observer.observe(scroll);
    follow();
    return () => {
      observer.disconnect();
      workspace?.style.removeProperty('--conversation-scrollbar');
    };
  }, [task.id]);
  const setDraft = (value: string) => {
    onDraftManualEdit(task.id, value);
    post({ action: 'setComposerDraft', taskID: task.id, text: value });
    setDrafts((current) => ({ ...current, [task.id]: value }));
    setSubmissionErrors((current) => {
      if (!(task.id in current)) return current;
      const next = { ...current };
      delete next[task.id];
      return next;
    });
  };

  const submitDraft = (mode: 'submit' | 'steer') => {
    if (pendingSubmissions[task.id]) return;
    const draft = drafts[task.id] ?? '';
    const prompt = draft.trim() || (imageDraft ? 'Please inspect the attached image.' : '');
    const memory = imageDraft ? null : memoryCommand(prompt);
    const canSubmit = !!memory || task.modelSelectable && availableForNewPrompt(task.model, snapshot) || task.isBusy || task.queuePaused || task.queuedPrompts.length > 0;
    if (!canSubmit || !isValidPrompt(prompt)) return;

    onSubmitWhileDictating(task.id);
    const requestID = crypto.randomUUID();
    let action: NativeAction;
    if (memory) {
      action = { action: 'changeAgentMemory', taskID: task.id, requestID, ...memory, forget: false, draft };
    } else if (imageDraft) {
      if (!imageDraft.url) return;
      if (mode === 'steer') {
        setSubmissionErrors(current => ({ ...current, [task.id]: 'Press Enter to queue the image. If this turn supports it, choose Send from the queue to send it now.' }));
        return;
      }
      action = { action: 'submitImagePrompt', taskID: task.id, modelID: task.model, requestID, prompt, image: imageDraft.url };
    } else if (mode === 'steer') {
      if (!task.canSteer || !task.activeActivityGroupID) {
        setSubmissionErrors(current => ({ ...current, [task.id]: 'This turn cannot take a message right now. Press Enter to queue it instead.' }));
        return;
      }
      action = { action: 'steerPrompt', requestID, taskID: task.id, prompt, activityGroupID: task.activeActivityGroupID };
    } else {
      action = { action: 'submitPrompt', requestID, taskID: task.id, prompt };
    }
    followingOutput.current = true;
    setPendingSubmissions((current) => ({ ...current, [task.id]: { requestID, draft, steering: mode === 'steer', imageID: imageDraft?.id } }));
    setSubmissionErrors((current) => {
      if (!(task.id in current)) return current;
      const next = { ...current };
      delete next[task.id];
      return next;
    });
    post(action);
  };
  const handledLaunch = useRef<string>();
  useEffect(() => {
    const launch = snapshot.launcherChat;
    if (!launch || launch.taskID !== task.id || handledLaunch.current === launch.id ||
        snapshot.pendingApprovalCount || snapshot.isSettingsPresented || snapshot.primaryBrowserID || snapshot.isBrowserExpanded) return;
    handledLaunch.current = launch.id;
    if (launch.unsentDraft) {
      setDraft(launch.unsentDraft);
      const reason = isValidPrompt(launch.unsentDraft) ? 'Choose an available model to send this draft.' : 'Shorten this draft before sending.';
      setSubmissionErrors(current => ({ ...current, [task.id]: reason }));
    }
    document.getElementById('task-prompt')?.focus();
    post({ action: 'launcherChatReady', taskID: task.id, requestID: launch.id });
  }, [snapshot.launcherChat?.id, snapshot.launcherChat?.taskID, task.id, snapshot.pendingApprovalCount, snapshot.isSettingsPresented, snapshot.primaryBrowserID, snapshot.isBrowserExpanded]);
  const rows = useMemo(() => activityTimeline(task), [task]);
  return (
    <div ref={chatRef} className={`conversation-column ${rows.length === 0 && !snapshot.isReviewPresented ? 'is-empty' : ''} ${snapshot.isReviewPresented ? 'is-reviewing' : ''}`}>
      <div className="review-host" hidden={!snapshot.isReviewPresented}><ReviewPanel taskID={task.id} review={snapshot.review} busy={task.isBusy} post={post} onFeedback={(text) => {
        setDraft((drafts[task.id] ?? '').trim() ? `${drafts[task.id]}\n\n${text}` : text);
        post({ action: 'toggleReview' });
        requestAnimationFrame(() => document.getElementById('task-prompt')?.focus());
      }} /></div>
      {!snapshot.isReviewPresented && !snapshot.isSettingsPresented && !snapshot.primaryBrowserID && !snapshot.isBrowserExpanded && !snapshot.pendingApprovalCount
        && snapshot.conversationFind?.taskID === task.id
        && <ChatFind key={task.id} requestID={snapshot.conversationFind.id} content={contentRef}
             onClose={requestID => post({ action: 'closeConversationFind', taskID: task.id, requestID })} />}
      <div className="conversation-scroll" id="conversation-scroll" ref={scrollRef}
        hidden={Boolean(snapshot.isReviewPresented)}
        onScroll={(event) => {
          const scroll = event.currentTarget as HTMLDivElement;
          followingOutput.current = scroll.scrollHeight - scroll.scrollTop - scroll.clientHeight <= 48;
        }}>
        <div className="conversation-content" ref={contentRef}>
          {rows.length === 0 ? (
            <div className="empty-conversation">
              <h1>Kolmogor will take care of it.</h1>
              <p>Ask a question or give your Mac a task.</p>
              {showProjectFolderPicker && task.status === 'Draft' && task.entries.length === 0 && !task.isBusy ? <Button variant="outline" size="sm" className="choose-workspace-button" onClick={() => post({ action: 'chooseTaskWorkspace', taskID: task.id })}>Choose a project folder</Button> : null}
            </div>
          ) : (
            <TranscriptRows rows={rows} taskID={task.id} workspace={task.workspace} artifactDirectory={task.artifactDirectory} selectedID={snapshot.selectedEntryID}
              showPayloads={snapshot.showToolPayloads} overrides={activityOpenOverrides} onOpen={onActivityOpen} />
          )}
        </div>
      </div>
      <Composer
        task={task}
        snapshot={snapshot}
        value={drafts[task.id] ?? ''}
        setValue={setDraft}
        imageDraft={imageDraft}
        removeImage={removeImage}
        pending={Boolean(pendingSubmissions[task.id])}
        submissionError={submissionErrors[task.id]}
        onSubmit={submitDraft}
      />
    </div>
  );
}

function Inspector({ snapshot, task }: { snapshot: AppSnapshot; task: TaskSnapshot }) {
  const entry = task.entries.find((candidate) => candidate.id === snapshot.selectedEntryID);
  return (
    <aside className="inspector" aria-label="Task inspector">
      <div className="inspector-header">
        <div><span>Details</span><strong>{entry?.tool ? toolNames[entry.tool.name] ?? entry.title : entry?.title ?? 'Task overview'}</strong></div>
        <Button variant="ghost" size="icon" className="icon-button" aria-label="Close inspector" onClick={() => post({ action: 'toggleInspector' })}>
          <Icon name="x" size={16} />
        </Button>
      </div>
      <div className="inspector-scroll">
        <section className="inspector-section">
          <h2>Task</h2>
          <dl>
            <div><dt>Status</dt><dd className={toneClass(task.statusTone)}>{task.status}</dd></div>
            <div><dt>Model</dt><dd title={task.model}><ModelLabel model={task.model} option={snapshot.modelOptions.find((option) => option.id === task.model)} /></dd></div>
            <div><dt>Workspace</dt><dd className="mono">{task.workspace}</dd></div>
            {task.branch ? <div><dt>Branch</dt><dd className="mono">{task.branch}</dd></div> : null}
            <div><dt>Events</dt><dd>{task.entries.length}</dd></div>
            <div><dt>Updated</dt><dd>{relativeTime(task.updatedAt) === 'now' ? 'Just now' : `${relativeTime(task.updatedAt)} ago`}</dd></div>
          </dl>
        </section>
        <section className="inspector-section">
          <h2>{entry ? 'Selected event' : 'Selection'}</h2>
          {entry ? (
            <>
              <dl>
                <div><dt>Type</dt><dd>{entry.kind}</dd></div>
                <div><dt>Time</dt><dd>{clockTime(entry.timestamp)}</dd></div>
                {entry.tool ? <div><dt>Tool</dt><dd className="mono">{entry.tool.name}</dd></div> : null}
              </dl>
              {entry.kind === 'assistant' && entry.isStreaming
                ? <LiveReplySurface plain task={task.id} item={entry.id} body={entry.body} />
                : <div className="inspector-event-copy">{entry.body}</div>}
              {entry.tool && snapshot.showToolPayloads ? (
                <div className="inspector-payload"><span>Input</span><pre>{entry.tool.input}</pre></div>
              ) : null}
            </>
          ) : (
            <div className="inspector-empty"><Icon name="inspect" size={23} /><p>Select a transcript event to inspect it.</p></div>
          )}
        </section>
      </div>
    </aside>
  );
}

function DefaultModelSelector({ snapshot }: { snapshot: AppSnapshot }) {
  const codexSetup = snapshot.providerSetups.find((setup) => setup.route === 'cli/codex');
  return <div className="composer-left"><ModelSelector label="Default model for new tasks" model={snapshot.defaultModel} thinkingEffort={snapshot.defaultThinkingEffort}
    options={snapshot.modelOptions} setups={snapshot.providerSetups} canConnect={snapshot.canRefreshWebsiteModels === true}
    canDiscoverCLI={snapshot.canDiscoverCLIModels === true}
    onConnect={(route) => post({ action: 'connectModelProvider', route })}
    onCLISetup={(route, operation) => post({ action: 'manageCLISetup', route, operation })}
    onRefresh={post}
    onSelect={(modelID, thinkingEffort) => post({ action: 'setDefaultModel', modelID, ...(thinkingEffort ? { thinkingEffort } : {}) })} />
    <SelectedCLIUsage model={snapshot.defaultModel} selection={{}} blocked={snapshot.pendingApprovalCount > 0}
      setup={codexSetup} canManageAccount={snapshot.canRefreshWebsiteModels === true}
      onAccountAction={(operation) => post({ action: 'manageCLISetup', route: 'cli/codex', operation })} /></div>;
}

function SettingsModal({ snapshot, nativeHost }: { snapshot: AppSnapshot; nativeHost: boolean }) {
  const dialog = useRef<HTMLElement | null>(null);
  const canRestoreFocus = useRef(true);
  canRestoreFocus.current = snapshot.pendingApprovalCount === 0;
  const isOpen = snapshot.isSettingsPresented && snapshot.pendingApprovalCount === 0;
  useEffect(() => {
    if (!isOpen) return;
    const previous = document.activeElement as HTMLElement | null;
    const frame = requestAnimationFrame(() => dialog.current?.querySelector<HTMLButtonElement>('button')?.focus());
    const handleKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented) return;
      if (event.key === 'Escape') { event.preventDefault(); post({ action: 'dismissSettings' }); }
      if (event.key !== 'Tab') return;
      const controls = Array.from(dialog.current?.querySelectorAll<HTMLElement>('button:not(:disabled), select:not(:disabled), input:not(:disabled), summary, [tabindex="0"]') ?? []);
      const first = controls[0]; const last = controls[controls.length - 1];
      if (!dialog.current?.contains(document.activeElement)) { event.preventDefault(); first?.focus(); }
      else if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last?.focus(); }
      else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first?.focus(); }
    };
    document.addEventListener('keydown', handleKey);
    return () => {
      cancelAnimationFrame(frame);
      document.removeEventListener('keydown', handleKey);
      // Native approval owns focus; Settings teardown must not steal it back.
      if (canRestoreFocus.current) previous?.focus();
    };
  }, [isOpen]);
  if (!isOpen) return null;
  const accessibilityGranted = snapshot.permissions.accessibility === 'Granted';
  const screenRecordingGranted = snapshot.permissions.screenRecording === 'Granted';
  const defaultModel = snapshot.modelOptions.find((option) => option.id === snapshot.defaultModel);
  const accessModeLabel = snapshot.accessMode === 'fullAccess' ? 'Full access' : 'Ask every time';
  return (
    <div className="modal-backdrop" role="presentation" onMouseDown={() => post({ action: 'dismissSettings' })}>
      <section ref={dialog} className="settings-modal" role="dialog" aria-modal="true" aria-labelledby="settings-title" onMouseDown={(event) => event.stopPropagation()}>
        <header>
          <h1 id="settings-title">Settings</h1>
          <Button variant="ghost" size="icon" className="icon-button" aria-label="Close settings" onClick={() => post({ action: 'dismissSettings' })}><Icon name="x" /></Button>
        </header>
        <div className="settings-content">
          {nativeHost && (() => {
            const account = snapshot.workspaceAccount ?? { status: 'signedOut' as const };
            const isSignedIn = account.status === 'signedIn';
            const isSigningIn = account.status === 'signingIn';
            return <section>
              <h2>Account</h2>
              <div className="setting-row">
                <span>
                  <strong>Kolmogor account</strong>
                  <small>
                    {isSignedIn
                      ? `Signed in with Google${account.email ? ` as ${account.email}` : ''}.`
                      : isSigningIn
                        ? 'Complete Google sign-in in your browser…'
                        : 'Sign in with Google for hosted Parakeet voice dictation and your remote workspace.'}
                  </small>
                </span>
                <span className="setting-actions">
                  {isSignedIn ? <>
                    <Button variant="outline" onClick={() => post({ action: 'openWorkspaceAccount' })}>Manage workspace</Button>
                    <Button variant="outline" onClick={() => post({ action: 'signOutWorkspaceAccount' })}>Sign out</Button>
                  </> : isSigningIn ? <>
                    <Button variant="outline" disabled>Signing in…</Button>
                    <Button variant="ghost" onClick={() => post({ action: 'cancelWorkspaceSignIn' })}>Cancel</Button>
                  </> : (
                    <Button onClick={() => post({ action: 'signInWithGoogle' })}>Sign in with Google</Button>
                  )}
                </span>
              </div>
              {account.error && <p className="model-note tone-red" role="status">{account.error}</p>}
              <div className="setting-row">
                <span>
                  <strong>Voice dictation</strong>
                  <small>
                    {isSignedIn
                      ? 'English · Live streaming (Nemotron 0.6B) + Parakeet fallback · Toggle with ⌘⇧D'
                      : 'English · On-device fallback · Sign in with Google for live server streaming · ⌘⇧D'}
                  </small>
                </span>
                <span className={`setting-state ${isSignedIn ? 'tone-green' : 'tone-neutral'}`}>
                  <span />{isSignedIn ? 'Live server' : 'On-device'}
                </span>
              </div>
            </section>;
          })()}
          <section>
            <h2>Appearance</h2>
            <label className="setting-row">
              <span><strong>Color scheme</strong></span>
              <NativeSelect
                aria-label="Color scheme"
                value={snapshot.appearance}
                onChange={(event: Event) => post({ action: 'setAppearance', value: (event.currentTarget as HTMLSelectElement).value as AppSnapshot['appearance'] })}
              >
                <NativeSelectOption value="system">System</NativeSelectOption>
                <NativeSelectOption value="light">Light</NativeSelectOption>
                <NativeSelectOption value="dark">Dark</NativeSelectOption>
              </NativeSelect>
            </label>
          </section>
          {nativeHost && <section>
            <h2>Browser</h2>
            <label className="setting-row">
              <span><strong>Browser pane tabs</strong></span>
              <NativeSelect aria-label="Browser pane tabs" value={snapshot.browserTabLayout}
                onChange={(event: Event) => post({ action: 'setBrowserTabLayout', value: (event.currentTarget as HTMLSelectElement).value as AppSnapshot['browserTabLayout'] })}>
                <NativeSelectOption value="horizontal">Horizontal</NativeSelectOption>
                <NativeSelectOption value="vertical">Vertical</NativeSelectOption>
              </NativeSelect>
            </label>
            {snapshot.browserTabLayout === 'vertical' && <label className="setting-row">
              <span><strong>Vertical tab bar</strong></span>
              <NativeSelect aria-label="Vertical tab bar" value={snapshot.browserRailBehavior}
                onChange={(event: Event) => post({ action: 'setBrowserRailBehavior', value: (event.currentTarget as HTMLSelectElement).value as AppSnapshot['browserRailBehavior'] })}>
                <NativeSelectOption value="hover">Expand on hover</NativeSelectOption>
                <NativeSelectOption value="pinned">Keep expanded</NativeSelectOption>
              </NativeSelect>
            </label>}
            <label className="setting-row">
              <span><strong>Address bar location</strong></span>
              <NativeSelect aria-label="Address bar location" value={snapshot.browserAddressPlacement}
                onChange={(event: Event) => post({ action: 'setBrowserAddressPlacement',
                  value: (event.currentTarget as HTMLSelectElement).value as AppSnapshot['browserAddressPlacement'] })}>
                <NativeSelectOption value="titleBar">Title bar (traffic-light row)</NativeSelectOption>
                <NativeSelectOption value="sidebar">Left sidebar</NativeSelectOption>
              </NativeSelect>
            </label>
            <div className="setting-row">
              <span><strong>Import browser data</strong><small>Choose a Chrome profile to bring in history, bookmarks, and saved passwords. Find imported pages in the address bar. Use View → Fill Saved Login on a sign-in page.</small></span>
              <Button variant="outline" disabled={snapshot.importingChromeProfile}
                onClick={() => post({ action: 'importChromeProfile' })}>Import from Chrome…</Button>
            </div>
            {snapshot.chromeProfileImportStatus && <p className="model-note" role="status">{snapshot.chromeProfileImportStatus}</p>}
          </section>}
          <section>
            <h2>Models and runtime</h2>
            <label className="setting-row">
              <span><strong>Default model</strong><small>Used for new tasks. You can choose another in the composer.</small></span>
              <DefaultModelSelector snapshot={snapshot} />
            </label>
            <p className={defaultModel?.highMemory ? 'model-note high-memory' : 'model-note'}>{defaultModel?.detail}</p>
            <div className="setting-row"><span><strong>Website models</strong><small>Choices come from the model menus on your signed-in provider websites.</small></span>
              {/* Model refresh controls are temporarily hidden; retain the component for later restoration.
              <WebsiteModelsRefresh canRefresh={snapshot.canRefreshWebsiteModels === true} refreshing={snapshot.websiteModelsRefreshing} onRefresh={post} />
              */}
            </div>
            {snapshot.websiteModelsError && <p className="model-note" role="status">{snapshot.websiteModelsError}</p>}
            <div className="setting-row"><span><strong>API providers</strong><small>Connect an API provider and load its available models.</small></span>
              <Button variant="outline" onClick={() => post({ action: 'showAPIProviders' })}>Manage providers</Button>
            </div>
            <div className="setting-row"><span><strong>Connection</strong><small>{snapshot.connection.label}</small></span><span className={`setting-state ${toneClass(snapshot.connection.tone)}`}><span />{snapshot.connection.state}</span></div>
          </section>
          <section>
            <h2>Agent interface</h2>
            <label className="setting-row">
              <span><strong>Show tool input and output</strong><small>Expand tool payloads in the transcript and inspector.</small></span>
              <Switch
                aria-label="Show tool input and output"
                checked={snapshot.showToolPayloads}
                onCheckedChange={(checked: boolean) => post({ action: 'setShowToolPayloads', value: checked })}
              />
            </label>
            <div className="setting-row">
              <span><strong>Access mode</strong></span>
              <Button variant="outline" disabled={!nativeHost} aria-haspopup="dialog"
                aria-label={`Change access mode: ${accessModeLabel}`}
                onClick={() => post({ action: 'showAccessModeSettings' })}>
                {accessModeLabel}
              </Button>
            </div>
          </section>
          <section>
            <h2>Computer use</h2>
            <p className="permission-note">New tasks use the latest computer tools. Older tasks may keep an earlier tool version; start a new task to use updated capabilities. Your existing task history is kept.</p>
            <div className="setting-row permission-row">
              <span><strong>Accessibility</strong><small>Required for semantic UI inspection and actions.</small></span>
              <span className="permission-controls">
                <span className={accessibilityGranted ? 'permission-status granted' : 'permission-status'}>{snapshot.permissions.accessibility}</span>
                <Button variant="outline"
                  className="secondary-button permission-request-button"
                  disabled={accessibilityGranted}
                  onClick={() => post({ action: 'requestAccessibilityPermission' })}
                >
                  {accessibilityGranted ? 'Granted' : 'Request access'}
                </Button>
              </span>
            </div>
            {!accessibilityGranted && <div className="setting-row permission-row">
              <span><strong>Already enabled?</strong><small>In macOS Accessibility settings, remove the old entry, then add the copy selected in Finder.</small></span>
              <Button variant="outline" disabled={!nativeHost}
                onClick={() => post({ action: 'revealRunningApp' })}>Show in Finder</Button>
            </div>}
            <div className="setting-row permission-row">
              <span><strong>Screen Recording</strong><small>Required for screenshots.</small></span>
              <span className="permission-controls">
                <span className={screenRecordingGranted ? 'permission-status granted' : 'permission-status'}>{snapshot.permissions.screenRecording}</span>
                <Button variant="outline"
                  className="secondary-button permission-request-button"
                  disabled={screenRecordingGranted}
                  onClick={() => post({ action: 'requestScreenRecordingPermission' })}
                >
                  {screenRecordingGranted ? 'Granted' : 'Request access'}
                </Button>
              </span>
            </div>
            <details className="permission-help"><summary>About computer access <Icon name="chevron" size={13} /></summary><p className="permission-note">macOS permissions are separate from the app's access mode. Full access allows terminal/file commands outside the workspace and network access without engine approval prompts, and automatically approves Kolmogor action requests. Ask every time keeps the workspace sandbox and asks before protected actions. Read-only inspection stays prompt-free. Both modes keep tool validation and macOS permission checks. New submissions use this choice; running turns keep their execution permissions. Your choice is remembered across launches.</p></details>
            <Button variant="outline" className="refresh-button" onClick={() => post({ action: 'refreshPermissions' })}>Refresh permission status</Button>
          </section>
        </div>
        <footer><Button onClick={() => post({ action: 'dismissSettings' })}>Done</Button></footer>
      </section>
    </div>
  );
}

function LoadingView() {
  return (
    <main className="loading-view">
      <span className="loading-mark"><Icon name="sparkles" size={22} /></span>
      <strong>Starting Kolmogor</strong>
      <span>Connecting the native runtime…</span>
    </main>
  );
}

function BridgeUnavailableView() {
  return (
    <main className="loading-view" role="alert">
      <span className="loading-mark"><Icon name="info" size={22} /></span>
      <strong>Native bridge unavailable</strong>
      <span>Open this interface from the Kolmogor macOS application.</span>
    </main>
  );
}

export function App() {
  const nativeHost = Boolean(window.webkit?.messageHandlers?.localCodex);
  const [snapshot, setSnapshot] = useState<AppSnapshot | null>(nativeHost ? null : previewSnapshot);
  const [search, setSearch] = useState('');
  useEffect(() => { setSearch(''); }, [snapshot?.currentSpaceID]);
  const draftState = useConversationDrafts(snapshot?.promptReceipts, snapshot?.draftHandoff,
    id => post({ action: 'acknowledgeDraftHandoff', id }));
  const focusSearchOnExpand = useRef(false);
  const currentSnapshot = useRef(snapshot);
  currentSnapshot.current = snapshot;
  const currentDrafts = useRef(draftState.drafts);
  currentDrafts.current = draftState.drafts;
  const appliedDictationID = useRef<string | null>(null);
  const liveDictationAnchor = useRef<LiveDictationAnchor | null>(null);
  const selectedTask = snapshot?.newAgentDraft ?? snapshot?.tasks.find((candidate) => candidate.id === snapshot.selectedTaskID);
  const selectedTaskIDRef = useRef<string | undefined>(undefined);
  selectedTaskIDRef.current = selectedTask?.id;

  const onDraftManualEdit = useCallback((taskID: string, value: string) => {
    liveDictationAnchor.current = detachLiveDictationIfEdited(liveDictationAnchor.current, taskID, value);
  }, []);

  const onSubmitWhileDictating = useCallback((taskID: string) => {
    if (liveDictationAnchor.current?.taskID === taskID) {
      liveDictationAnchor.current = null;
    }
    if (currentSnapshot.current?.dictation?.phase === 'recording' && currentSnapshot.current.dictation.taskID === taskID) {
      post({ action: 'cancelVoiceDictation' });
    }
  }, []);

  useEffect(() => {
    return subscribeDictationStream((event) => {
      const isDisplayedTask = event.taskID === selectedTaskIDRef.current;
      const activeField = isDisplayedTask
        ? (document.getElementById('task-prompt') as HTMLTextAreaElement | null)
        : null;

      if (event.kind === 'start') {
        const existing = currentDrafts.current[event.taskID] ?? '';
        liveDictationAnchor.current = beginLiveDictation(
          event.sessionID,
          event.taskID,
          existing,
          activeField ? activeField.selectionStart : null,
          activeField ? activeField.selectionEnd : null,
        );
        return;
      }

      if (event.kind === 'cancel') {
        if (liveDictationAnchor.current?.sessionID !== event.sessionID) return;
        const restored = cancelLiveDictation(liveDictationAnchor.current);
        liveDictationAnchor.current = null;
        if (!restored) return;
        currentDrafts.current = { ...currentDrafts.current, [event.taskID]: restored.value };
        draftState.setDrafts((current) => ({ ...current, [event.taskID]: restored.value }));
        post({ action: 'setComposerDraft', taskID: event.taskID, text: restored.value });
        if (isDisplayedTask) {
          requestAnimationFrame(() => {
            const el = document.getElementById('task-prompt') as HTMLTextAreaElement | null;
            if (!el) return;
            el.setSelectionRange(restored.caret, restored.caret);
          });
        }
        return;
      }

      if (event.kind === 'partial') {
        let anchor = liveDictationAnchor.current;
        if (!anchor || anchor.sessionID !== event.sessionID) {
          const existing = currentDrafts.current[event.taskID] ?? '';
          anchor = beginLiveDictation(
            event.sessionID,
            event.taskID,
            existing,
            activeField ? activeField.selectionStart : null,
            activeField ? activeField.selectionEnd : null,
          );
          liveDictationAnchor.current = anchor;
        }
        const applied = applyLiveDictationPartial(anchor, event.text ?? '');
        if (!applied) return;
        liveDictationAnchor.current = applied.anchor;
        currentDrafts.current = { ...currentDrafts.current, [event.taskID]: applied.result.value };
        draftState.setDrafts((current) => ({ ...current, [event.taskID]: applied.result.value }));
        post({ action: 'setComposerDraft', taskID: event.taskID, text: applied.result.value });
        if (isDisplayedTask) {
          requestAnimationFrame(() => {
            const el = document.getElementById('task-prompt') as HTMLTextAreaElement | null;
            if (!el) return;
            const active = document.activeElement;
            if (!active || active === document.body || active === el) {
              el.setSelectionRange(applied.result.caret, applied.result.caret);
            }
            el.scrollTop = el.scrollHeight;
          });
        }
      }
    });
  }, []);

  useEffect(() => {
    const delivery = snapshot?.dictation?.delivery;
    if (!delivery || appliedDictationID.current === delivery.id) return;
    appliedDictationID.current = delivery.id;
    const isDisplayedTask = delivery.taskID === selectedTask?.id;
    const activeField = isDisplayedTask
      ? (document.getElementById('task-prompt') as HTMLTextAreaElement | null)
      : null;
    const existing = currentDrafts.current[delivery.taskID] ?? '';
    const inserted = commitLiveDictation(
      liveDictationAnchor.current,
      existing,
      activeField ? activeField.selectionStart : null,
      activeField ? activeField.selectionEnd : null,
      delivery.sessionID,
      delivery.text,
    );
    if (
      liveDictationAnchor.current &&
      (liveDictationAnchor.current.sessionID === delivery.sessionID ||
        liveDictationAnchor.current.taskID === delivery.taskID)
    ) {
      liveDictationAnchor.current = null;
    }
    currentDrafts.current = { ...currentDrafts.current, [delivery.taskID]: inserted.value };
    draftState.setDrafts((current) => ({ ...current, [delivery.taskID]: inserted.value }));
    post({ action: 'setComposerDraft', taskID: delivery.taskID, text: inserted.value });
    post({ action: 'acknowledgeDictationDelivery', id: delivery.id });
    if (isDisplayedTask) {
      requestAnimationFrame(() => {
        const el = document.getElementById('task-prompt') as HTMLTextAreaElement | null;
        if (!el) return;
        el.focus();
        el.setSelectionRange(inserted.caret, inserted.caret);
        el.scrollTop = el.scrollHeight;
      });
    }
  }, [snapshot?.dictation?.delivery?.id, selectedTask?.id]);

  useEffect(() => observeDisplayedCompletion(() => currentSnapshot.current, {
    visible: () => document.visibilityState === 'visible',
    focused: () => document.hasFocus(),
    afterRender: (callback) => {
      const frame = window.requestAnimationFrame(callback);
      return () => window.cancelAnimationFrame(frame);
    },
    onReturn: (callback) => {
      window.addEventListener('focus', callback);
      document.addEventListener('visibilitychange', callback);
      return () => {
        window.removeEventListener('focus', callback);
        document.removeEventListener('visibilitychange', callback);
      };
    },
  }, post), [displayedConversationID(snapshot), selectedTask?.unreadCompletionID,
    selectedTask?.hasUnreadCompletion, selectedTask?.status, selectedTask?.isBusy]);

  useEffect(() => {
    let revision = -1;
    let latestApplied: AppSnapshot | null = null;
    const receive = (next: AppSnapshot) => {
      if (next.revision < revision) return;
      revision = next.revision;
      latestApplied = next;
      updateWithResponseSelection(currentSnapshot.current, next, () => {
        liveReply.baseline(next);
        setSnapshot(current => !current || next.revision >= current.revision ? next : current);
      });
    };
    const patchState = (patch: WebSnapshotPatch): boolean => {
      const prev = latestApplied ?? currentSnapshot.current;
      if (!prev || prev.revision !== patch.baseRevision) return false;
      const prevTask = prev.tasks[patch.taskIndex];
      if (!prevTask || prevTask.id !== patch.taskID) return false;
      if (prevTask.entries.length < patch.prefixCount) return false;
      const mergedEntries =
        patch.prefixCount === prevTask.entries.length && patch.tailEntries.length === 0
          ? prevTask.entries
          : prevTask.entries.slice(0, patch.prefixCount).concat(patch.tailEntries);
      const nextTask = { ...patch.taskWithoutEntries, entries: mergedEntries };
      const nextTasks = prev.tasks.slice();
      nextTasks[patch.taskIndex] = nextTask;
      const next: AppSnapshot = {
        ...prev,
        revision: patch.revision,
        selectedEntryID: patch.selectedEntryID ?? undefined,
        nativeSidebarControls: patch.nativeSidebarControls,
        tasks: nextTasks,
      };
      receive(next);
      return true;
    };
    if (import.meta.env.DEV && !nativeHost) return installPreviewBridge(receive);
    window.__localCodexReceiveState = receive;
    window.__localCodexPatchState = patchState;
    window.__localCodexAppendReply = liveReply.append.bind(liveReply);
    window.__localCodexDictationLevel = dispatchDictationLevel;
    window.__localCodexDictationStream = dispatchDictationStream;
    post({ action: 'ready' });
    return () => {
      delete window.__localCodexReceiveState;
      delete window.__localCodexPatchState;
      delete window.__localCodexAppendReply;
      delete window.__localCodexDictationLevel;
      delete window.__localCodexDictationStream;
    };
  }, []);

  useEffect(() => {
    if (!snapshot?.isTaskSidebarCollapsed && focusSearchOnExpand.current) {
      focusSearchOnExpand.current = false;
      document.getElementById('task-search')?.focus();
    }
  }, [snapshot?.isTaskSidebarCollapsed]);

  function focusSearch() {
    const current = currentSnapshot.current;
    if (!current || current.isSettingsPresented || current.pendingApprovalCount) return;
    const field = document.getElementById('task-search');
    if (field && !current.isTaskSidebarCollapsed) { field.focus(); return; }
    focusSearchOnExpand.current = true;
    if (current.isTaskSidebarCollapsed) post({ action: 'setTaskSidebarCollapsed', collapsed: false });
  }

  function createChat() {
    setSearch('');
    post({ action: 'createTask' });
  }

  useEffect(() => {
    const clearSearch = () => setSearch('');
    document.addEventListener('kolmogor-clear-chat-search', clearSearch);
    return () => document.removeEventListener('kolmogor-clear-chat-search', clearSearch);
  }, []);

  useEffect(() => {
    const handleKey = (event: KeyboardEvent) => {
      if (!event.metaKey || snapshot?.isSettingsPresented) return;
      if (event.key.toLowerCase() === 'k' && !snapshot?.pendingApprovalCount) {
        event.preventDefault();
        focusSearch();
      }
      if (!nativeHost && event.key.toLowerCase() === 'n' && event.shiftKey) { event.preventDefault(); createChat(); }
      if (!nativeHost && event.key === ',') { event.preventDefault(); post({ action: 'showSettings' }); }
    };
    document.addEventListener('keydown', handleKey);
    document.addEventListener('kolmogor-focus-tab-search', focusSearch);
    return () => {
      document.removeEventListener('keydown', handleKey);
      document.removeEventListener('kolmogor-focus-tab-search', focusSearch);
    };
  }, [snapshot?.isSettingsPresented, snapshot?.isTaskSidebarCollapsed, snapshot?.pendingApprovalCount]);

  useEffect(() => {
    const appearance = snapshot?.appearance ?? 'system';
    document.documentElement.dataset.appearance = appearance;
    const system = window.matchMedia('(prefers-color-scheme: dark)');
    const syncTheme = () => document.documentElement.classList.toggle('dark', appearance === 'dark' || (appearance === 'system' && system.matches));
    syncTheme();
    system.addEventListener('change', syncTheme);
    return () => system.removeEventListener('change', syncTheme);
  }, [snapshot?.appearance]);

  if (!snapshot) return nativeHost ? <LoadingView /> : <BridgeUnavailableView />;

  const task = selectedTask;
  const namedSpace = (snapshot.workspaceSpaces?.length ?? 0) > 1
    ? snapshot.workspaceSpaces?.find(space => space.id === snapshot.currentSpaceID) : undefined;
  return (
    <div className="app-shell" data-native-host={nativeHost ? 'true' : undefined} data-native-sidebar-controls={snapshot.nativeSidebarControls || undefined}
      style={nativeHost && !snapshot.allowsBrowserSidePane ? {
        '--window-controls-width': (snapshot.trafficLightClearance ?? 0) + 'px',
      } : undefined}
      data-browser-primary={(snapshot.primaryBrowserID || snapshot.isBrowserExpanded) && !snapshot.isSettingsPresented ? (nativeHost ? "native" : "preview") : undefined}
      data-sidebar-peeked={snapshot.isTaskSidebarCollapsed && snapshot.isTaskSidebarPeeked || undefined}
      data-sidebar-collapsed={sidebarIsCompact(snapshot) ? 'true' : undefined}
      data-allows-side-pane={snapshot.allowsBrowserSidePane || undefined}
      data-browser-pane={nativeHost && snapshot.isBrowserPresented && !snapshot.isSettingsPresented ? 'open' : undefined}>
      <div className="app-panels" inert={snapshot.isSettingsPresented || snapshot.pendingApprovalCount > 0}>
      <WorkspaceSidebar post={post} snapshot={snapshot} search={search} setSearch={setSearch} nativeHost={nativeHost} onNewChat={!snapshot.mixesBrowserTabsInSidebar ? createChat : undefined} />
      {!nativeHost && snapshot.primaryBrowserID && <main className="preview-browser-content">
        <Icon name="browser" /><strong>{snapshot.workspaceBrowsers?.find(tab => tab.id === snapshot.primaryBrowserID)?.title}</strong>
        <span>Pages open in the desktop browser.</span></main>}
      <main className="workspace">
        {snapshot.allowsBrowserSidePane && !nativeHost && <Button variant="ghost" size="icon" className="preview-browser-toggle"
          aria-label="Toggle browser" aria-pressed={snapshot.isBrowserPresented}
          title={snapshot.isBrowserPresented ? 'Hide browser' : 'Show browser'}
          onClick={() => post({ action: 'toggleBrowser' })}>
          <Icon name="browser" size={18} />
        </Button>}
        <TaskToolbar task={task} snapshot={snapshot} allowFresh={Boolean(task && !draftState.drafts[task.id] && !draftState.images[task.id] && !draftState.pendingSubmissions[task.id])} rowHeight={snapshot.titlebarHeight} />
        {snapshot.savedChatSelection ? (
          <div className="no-task-view" role={snapshot.savedChatSelection.error ? 'alert' : 'status'}>
            {snapshot.savedChatSelection.error ? <>
              <p>Couldn’t open this chat. {snapshot.savedChatSelection.error}</p>
              <Button onClick={() => post({ action: 'selectTask', id: snapshot.savedChatSelection!.id })}>Retry</Button>
            </> : <p>Loading chat…</p>}
          </div>
        ) : task ? (
          <Conversation
            snapshot={snapshot}
            task={task}
            draftState={draftState}
            onDraftManualEdit={onDraftManualEdit}
            onSubmitWhileDictating={onSubmitWhileDictating}
          />
        ) : namedSpace ? (
          <section className="no-task-view space-welcome" aria-label="Space overview">
            <Icon name="spaces" size={24} /><h2>{namedSpace.name}</h2>
            <p>Start an agent or open a browser tab here.</p>
            <div><Button onClick={createChat}>New agent</Button>
              <Button variant="outline" onClick={() => post({ action: 'newWorkspaceBrowserTab' })}>New browser tab</Button></div>
            <small>To bring existing work here, right-click an agent or tab and choose Move to Space.</small>
          </section>
        ) : (
          <div className="no-task-view">
            <p>Choose a model for your next task.</p>
            <DefaultModelSelector snapshot={snapshot} />
          </div>
        )}
      </main>
      {task && snapshot.isInspectorPresented && !snapshot.isReviewPresented ? <Inspector snapshot={snapshot} task={task} /> : null}
      </div>
      <SettingsModal snapshot={snapshot} nativeHost={nativeHost} />
      <ChatImageLightbox />
    </div>
  );
}
