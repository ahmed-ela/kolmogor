import { useLayoutEffect, useMemo, useRef, useState } from 'octane';
import { Button } from '@octanejs/shadcn/Button';
import { AgentAvatar, agentAvatarURL } from './AgentAvatar';
import { Icon } from './Icon';
import { InlineAgentName } from './InlineAgentName';
import { useSidebarWindow } from './sidebarWindow';
import { TaskActivityIndicator } from './TaskActivityIndicator';
import { displayedConversationID } from './completionAcknowledgment';
import { sidebarAgentStatus } from './sidebarActivity';
import type { AppSnapshot, NativeAction, TaskSnapshot, WorkspaceBrowser, WorkspaceTab } from './types';

type Item = {
  ref: WorkspaceTab; title: string; searchText: string; open: boolean; pinned: boolean;
  updatedAt: number; task?: TaskSnapshot; browser?: WorkspaceBrowser;
};
type Action = (action: NativeAction) => void;
const keyOf = (ref: WorkspaceTab) => ref.kind + ':' + ref.id.toLowerCase();

export function sidebarIsCompact(snapshot: AppSnapshot): boolean {
  return Boolean(snapshot.isTaskSidebarCollapsed && !snapshot.isTaskSidebarPeeked);
}

export function workspaceItems(snapshot: AppSnapshot, search: string): Item[] {
  const needle = search.trim().toLocaleLowerCase();
  const available = new Map<string, Item>();
  for (const [id, title] of Object.entries(snapshot.restoringAgents ?? {})) {
    const ref: WorkspaceTab = { kind: 'agent', id };
    available.set(keyOf(ref), { ref, title, open: false, pinned: false, updatedAt: 0, searchText: title });
  }
  for (const task of snapshot.tasks) {
    const title = snapshot.agentNames?.[task.id] || (task.title === 'Untitled task' ? 'New agent' : task.title);
    const ref: WorkspaceTab = { kind: 'agent', id: task.id };
    available.set(keyOf(ref), { ref, task, title, open: false, pinned: false, updatedAt: task.updatedAt,
      searchText: [title, task.title, task.summary, task.workspace].join(' ') });
  }
  if (needle || !snapshot.mixesBrowserTabsInSidebar) {
    for (const chat of snapshot.savedChats ?? []) {
      const ref: WorkspaceTab = { kind: 'agent', id: chat.id };
      const title = snapshot.agentNames?.[chat.id.toLowerCase()] || chat.title;
      if (!available.has(keyOf(ref))) available.set(keyOf(ref), {
        ref, title, open: false, pinned: false, updatedAt: chat.updatedAt, searchText: [title, chat.title, chat.workspace].join(' '),
      });
    }
  }
  if (snapshot.mixesBrowserTabsInSidebar) {
    for (const browser of snapshot.workspaceBrowsers ?? []) {
      const ref: WorkspaceTab = { kind: 'browser', id: browser.id };
      available.set(keyOf(ref), { ref, browser, title: browser.title, open: false, pinned: false, updatedAt: 0,
        searchText: [browser.title, browser.host].join(' ') });
    }
  }
  const order = snapshot.workspaceOrder ?? snapshot.tasks.map(task => ({ kind: 'agent' as const, id: task.id }));
  const open: Item[] = [];
  for (const [index, ref] of order.entries()) {
    const key = keyOf(ref), item = available.get(key);
    if (item) {
      item.open = true;
      item.pinned = Boolean(snapshot.mixesBrowserTabsInSidebar) && index < (snapshot.workspacePinnedCount ?? 0);
      open.push(item);
      available.delete(key);
    }
  }
  if (!needle && snapshot.mixesBrowserTabsInSidebar) return open;
  const prior = new Set(snapshot.priorAgentConversationIDs);
  const closed = Array.from(available.values()).filter(item => {
    if (item.ref.kind !== 'agent') return false;
    if (needle) return true;
    if (prior.has(item.ref.id.toLowerCase())) return false;
    return !item.task || item.task.status !== 'Draft' || item.task.hasBoundThread || Boolean(snapshot.agentNames?.[item.ref.id]);
  });
  let items: Item[];
  if (!snapshot.mixesBrowserTabsInSidebar && snapshot.agentRailOrder) {
    const remaining = new Map([...open, ...closed].map(item => [item.ref.id.toLowerCase(), item]));
    items = [];
    for (const id of snapshot.agentRailOrder) {
      const key = id.toLowerCase(), item = remaining.get(key);
      if (item) { items.push(item); remaining.delete(key); }
    }
    items.push(...remaining.values());
  } else {
    items = open.concat(closed.sort((a, b) => b.updatedAt - a.updatedAt));
  }
  const rows = new Map<string, Item>();
  for (const item of items.filter(item => item.searchText.toLocaleLowerCase().includes(needle))) {
    const id = item.ref.id.toLowerCase();
    const canonical = item.ref.kind === 'agent' && snapshot.canonicalAgentChatIDs?.[id];
    const key = canonical ? 'agent:' + canonical.toLowerCase() : keyOf(item.ref);
    const previous = rows.get(key);
    if (!previous || item.ref.id === snapshot.selectedTaskID ||
        (item.open && !previous.open && previous.ref.id !== snapshot.selectedTaskID)) rows.set(key, item);
  }
  return [...rows.values()];
}

// Headings occupy one row so shortcuts, virtual scrolling and the compact rail share the same geometry.
function sidebarRows(items: Item[]): (Item | 'pinned' | 'tabs')[] {
  if (!items[0]?.pinned) return items;
  const firstRegular = items.findIndex(item => !item.pinned);
  if (firstRegular === -1) return ['pinned', ...items];
  return ['pinned', ...items.slice(0, firstRegular), 'tabs', ...items.slice(firstRegular)];
}

function SiteIcon({ tab }: { tab: WorkspaceBrowser }) {
  if (tab.isFaviconLoading) return <span aria-hidden="true" className="site-favicon-spinner" />;
  if (tab.favicon) return <img className="site-favicon" alt="" src={'data:image/png;base64,' + tab.favicon} />;
  const letter = tab.host?.replace(/^www\./i, '').slice(0, 1).toUpperCase();
  return letter ? <span aria-hidden="true" className="site-initial">{letter}</span> : <Icon name="browser" size={16} />;
}

export function WorkspaceSidebar({ snapshot, search, setSearch, nativeHost, post, onNewChat }: {
  snapshot: AppSnapshot; search: string; setSearch: (value: string) => void; nativeHost: boolean; post: Action; onNewChat?: () => void;
}) {
  const dragging = useRef<WorkspaceTab | null>(null);
  const [renaming, setRenaming] = useState<{id: string; name: string} | null>(null);
  const tabList = useRef<HTMLElement | null>(null);
  const collapsed = sidebarIsCompact(snapshot);
  const spaces = snapshot.workspaceSpaces ?? [];
  const spaceIndex = spaces.findIndex(space => space.id === snapshot.currentSpaceID);
  const currentSpace = spaces[spaceIndex];
  const gesture = useRef({ last: -Infinity, distance: 0, switched: false });
  const switchTo = (i: number) => {
    if (!currentSpace || !spaces[i] || i === spaceIndex) return;
    setSearch('');
    post({ action: 'selectSpace', from: currentSpace.id, id: spaces[i].id });
  };
  const viewedChat = displayedConversationID(snapshot);
  const items = useMemo(() => workspaceItems(snapshot, search), [snapshot, search]);
  const rows = useMemo(() => sidebarRows(items), [items]);
  const agents = !snapshot.mixesBrowserTabsInSidebar;
  const rail = snapshot.sidebarRail ?? (agents
    ? { width: 42, iconCenter: 21, expandedWidth: 160 * 34 / 26 + 8, tile: 34, spacing: 4, iconSize: 14 * 34 / 26, radius: 7 * 34 / 26 }
    : { width: 44, iconCenter: 22, expandedWidth: 230, tile: 27, spacing: 1, iconSize: 20, radius: 6 });
  const sidebarRowHeight = rail.tile + rail.spacing;
  const { start, end } = useSidebarWindow(tabList, rows.length, sidebarRowHeight);
  const selectedTab = snapshot.primaryBrowserID
    ? 'browser:' + snapshot.primaryBrowserID.toLowerCase()
    : 'agent:' + (snapshot.savedChatSelection?.id ?? snapshot.selectedTaskID ?? '').toLowerCase();
  useLayoutEffect(() => {
    if (tabList.current) tabList.current.scrollTop = 0;
  }, [search, snapshot.currentSpaceID]);
  useLayoutEffect(() => {
    const list = tabList.current;
    if (!list) return;
    const selected = list.querySelector('[aria-current="page"]');
    if (selected) {
      selected.scrollIntoView({ block: 'nearest', inline: 'nearest' });
    } else {
      // A shortcut can select a tab outside the mounted rows.
      const index = rows.findIndex(row => typeof row !== 'string' && keyOf(row.ref) === selectedTab);
      if (index >= 0) list.scrollTop = index * sidebarRowHeight;
    }
  }, [selectedTab]);
  const noun = snapshot.mixesBrowserTabsInSidebar ? 'tabs' : 'agents';
  const searchLabel = 'Search ' + noun;
  const select = (item: Item) => {
    if (item.ref.kind === 'agent') post({ action: 'selectTask', id: item.ref.id });
    else post({ action: 'selectWorkspaceTab', tab: item.ref });
  };
  const searchField = useRef<HTMLInputElement | null>(null);
  const nativeControls = nativeHost && snapshot.nativeSidebarControls;
  const currentPage = snapshot.workspaceBrowsers?.find(tab => tab.id === snapshot.primaryBrowserID);
  const toggleLabel = snapshot.isTaskSidebarCollapsed ? 'Expand chat sidebar' : 'Collapse chat sidebar';
  const sidebarToggle = <Button variant="ghost" size="icon-xs" id="task-sidebar-toggle"
    aria-label={toggleLabel} title={toggleLabel} aria-expanded={!snapshot.isTaskSidebarCollapsed}
    onClick={() => post({ action: 'setTaskSidebarCollapsed', collapsed: !snapshot.isTaskSidebarCollapsed })}>
    <Icon name={snapshot.isTaskSidebarCollapsed ? 'sidebarOpen' : 'sidebarClose'} size={16} /></Button>;
  return <aside className={snapshot.sidebarDropTarget ? "sidebar workspace-drop-target" : "sidebar"} aria-label="Workspace navigation"
    data-agent-list={agents || undefined}
    onWheel={event => {
      if (!nativeHost || spaces.length < 2 || event.ctrlKey || event.metaKey) return;
      const g = gesture.current, now = event.timeStamp;
      if (now - g.last > 190) { g.distance = 0; g.switched = false; }
      g.last = now;
      if (Math.abs(event.deltaX) < 1 || Math.abs(event.deltaX) <= Math.abs(event.deltaY) * 1.5) return;
      event.preventDefault();
      if (g.switched) return;
      const dx = event.deltaX * (event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? 100 : 1);
      if (dx * g.distance < 0) g.distance = 0;
      g.distance += dx;
      if (Math.abs(g.distance) >= 44) { g.switched = true; switchTo(spaceIndex + Math.sign(g.distance)); }
    }}
    style={{
      '--rail-width': rail.width + 'px', '--rail-center': rail.iconCenter + 'px',
      '--rail-expanded': rail.expandedWidth + 'px', '--rail-tile': rail.tile + 'px',
      '--rail-gap': rail.spacing + 'px', '--rail-radius': rail.radius + 'px',
      '--rail-icon': rail.iconSize + 'px',
      '--rail-light': snapshot.sidebarRailPaint?.light ?? '#fff', '--rail-dark': snapshot.sidebarRailPaint?.dark ?? '#1e1e1e',
      '--rail-light-divider': snapshot.sidebarRailPaint?.lightDivider ?? 'rgb(0 0 0 / 10%)',
      '--rail-dark-divider': snapshot.sidebarRailPaint?.darkDivider ?? 'rgb(255 255 255 / 10%)',
    }}
    onMouseEnter={() => { if (!nativeHost && snapshot.isTaskSidebarCollapsed) post({ action: 'setTaskSidebarPeeked', peeked: true }); }}
    onMouseLeave={() => { if (!nativeHost && snapshot.isTaskSidebarCollapsed) post({ action: 'setTaskSidebarPeeked', peeked: false }); }}>
    <div className="window-drag-strip" style={snapshot.titlebarHeight ? { height: snapshot.titlebarHeight + 'px' } : undefined}>
      {!snapshot.mixesBrowserTabsInSidebar && !nativeControls && sidebarToggle}
    </div>
    {snapshot.mixesBrowserTabsInSidebar && <div className="sidebar-controls-row">
      {sidebarToggle}
      {nativeHost && snapshot.browserAddressPlacement === 'titleBar' && !currentPage && !collapsed &&
        <Button variant="ghost" size="icon-xs" aria-label="Open Google in a new tab" title="Open Google in a new tab"
          onClick={() => post({ action: 'newWorkspaceBrowserTab' })}><Icon name="browser" size={15} /></Button>}
      {nativeHost && snapshot.browserAddressPlacement === 'sidebar' && currentPage && !collapsed && <div className="sidebar-browser-navigation" role="group" aria-label="Browser navigation">
        <Button variant="ghost" size="icon-xs" aria-label="Back" title="Back" disabled={!currentPage.canGoBack}
          onClick={() => post({ action: 'browserNavigation', id: currentPage.id, command: 'back' })}>
          <Icon name="back" size={16} /></Button>
        <Button variant="ghost" size="icon-xs" aria-label="Forward" title="Forward" disabled={!currentPage.canGoForward}
          onClick={() => post({ action: 'browserNavigation', id: currentPage.id, command: 'forward' })}>
          <Icon name="chevron" size={16} /></Button>
        <Button variant="ghost" size="icon-xs" aria-label={currentPage.isLoading ? 'Stop loading' : 'Reload'}
          title={currentPage.isLoading ? 'Stop loading' : 'Reload'} disabled={!currentPage.isLoading && !currentPage.canReload}
          onClick={() => post({ action: 'browserNavigation', id: currentPage.id, command: currentPage.isLoading ? 'stop' : 'reload' })}>
          <Icon name={currentPage.isLoading ? 'x' : 'reload'} size={15} /></Button>
      </div>}
    </div>}
    {nativeHost && snapshot.browserAddressPlacement === 'sidebar' && (snapshot.mixesBrowserTabsInSidebar || currentPage) && <button type="button" className="sidebar-address"
      aria-label={currentPage ? 'Website address' : 'Open Google in a new tab'}
      title={currentPage ? 'Edit website address (⌘L)' : 'Open Google in a new tab'}
      onClick={() => currentPage ? post({ action: 'openBrowserAddress', id: currentPage.id }) : post({ action: 'newWorkspaceBrowserTab' })}>
      <Icon name="browser" size={15} />
      {currentPage && !collapsed && <span>{currentPage.host || 'Search or enter URL'}</span>}
    </button>}
    <div className="sidebar-search-row">
      {collapsed && <Button variant="ghost" size="icon-xs" className="sidebar-search-icon" aria-label={searchLabel}
        onClick={() => document.dispatchEvent(new Event('kolmogor-focus-tab-search'))}><Icon name="search" size={agents ? rail.iconSize : 15} /></Button>}
      {!collapsed && <div className="task-search">
        <Icon name="search" size={agents ? rail.iconSize : 15} />
        <input ref={searchField} type="text" id="task-search" aria-label={searchLabel} placeholder={agents ? 'Search agents' : 'Search'}
          value={search} autoComplete="off" spellCheck={false}
          onKeyDown={event => { if (event.key === 'Escape') { event.preventDefault(); setSearch(''); } }}
          onInput={event => setSearch((event.currentTarget as HTMLInputElement).value)} />
        {search && <Button variant="ghost" size="icon-xs" className="clear-search" aria-label="Clear search" title="Clear search"
          onClick={() => { setSearch(''); searchField.current?.focus(); }}><Icon name="x" size={13} /></Button>}
      </div>}
    </div>
    {(snapshot.mixesBrowserTabsInSidebar || snapshot.pendingApprovalCount > 0) && <nav className="primary-nav" aria-label="Primary">
      {snapshot.mixesBrowserTabsInSidebar && <Button variant="ghost" className="nav-button new-task-button" aria-label="New tab" title="New tab"
        onClick={() => {
          setSearch('');
          post({ action: nativeHost ? 'openTabLauncher' : 'newWorkspaceBrowserTab' });
        }}>
        <Icon name="plus" size={16} />
        <span className={collapsed ? 'sr-only' : undefined}>New tab</span></Button>}
      {snapshot.pendingApprovalCount > 0 && <div className="nav-button approval-nav" role="status"><Icon name="info" size={17} />
        <span className={collapsed ? 'sr-only' : undefined}>Native approval</span><span className="count-pill">{snapshot.pendingApprovalCount}</span></div>}
    </nav>}
    <nav ref={tabList} style={{ '--sidebar-row-height': sidebarRowHeight + 'px' }} className={'task-list' + (collapsed ? ' agent-rail' : '')} aria-label={snapshot.mixesBrowserTabsInSidebar ? 'Tabs' : 'Agents'}>
      {start > 0 && <div aria-hidden="true" style={{ height: start * sidebarRowHeight + 'px' }} />}
      {rows.slice(start, end).map((item,index) => {
        if (typeof item === 'string') {
          const heading = item === 'pinned' ? 'Pinned' : 'Tabs';
          const dividerOnly = item === 'tabs' && snapshot.mixesBrowserTabsInSidebar;
          return <h2 key={item} className="sidebar-section-heading" data-section={item} title={dividerOnly ? undefined : heading}>
            {item === 'pinned' && <Icon name="pin" size={13} />}
            <span className={collapsed || dividerOnly ? 'sr-only' : undefined}>{heading}</span>
          </h2>;
        }
        const status = item.task && sidebarAgentStatus(item.task, item.task.id === viewedChat);
        const selected = keyOf(item.ref) === selectedTab;
        const label = status ? item.title + (status === 'working' ? ' — Working' : ' — Ready to read') : item.title;
        const pinLabel = item.pinned ? 'Unpin tab' : item.browser?.pinIsTemporary ? 'Pin tab for this session' : 'Pin tab';
        const editing = item.ref.kind === 'agent' && renaming?.id === item.ref.id;
        const beginRename = () => {
          if (item.ref.kind !== 'agent') return;
          if (snapshot.isTaskSidebarCollapsed) post({ action: 'setTaskSidebarCollapsed', collapsed: false });
          setRenaming({ id: item.ref.id, name: item.title });
        };
        const showTabButtons = !editing && item.open && !collapsed && Boolean(snapshot.mixesBrowserTabsInSidebar);
        const movable = item.open || (agents && nativeHost);
        const allowContextMenu = nativeHost && (item.open || (!snapshot.mixesBrowserTabsInSidebar && item.ref.kind === 'agent'));
        return <div key={keyOf(item.ref)} className="workspace-tab-row" data-pinned={item.pinned ? 'true' : undefined}
          data-drag-id={item.ref.id} data-drag-kind={item.ref.kind} draggable={movable && !editing}
          onContextMenu={event => {
            if (!allowContextMenu || editing) return;
            event.preventDefault();
            post({ action: 'showWorkspaceTabMenu', tab: item.ref });
          }}
          onDragStart={event => {
            if (!movable || editing) return;
            if (nativeHost) {
              event.preventDefault();
              post({ action: 'beginWorkspaceTabDrag', tab: item.ref });
            } else {
              dragging.current = item.ref;
              event.dataTransfer?.setData('text/plain', keyOf(item.ref));
            }
          }}
          onDragEnd={() => { dragging.current = null; }}
          onDragOver={event => { if (item.open && dragging.current) event.preventDefault(); }}
          onDrop={event => { event.preventDefault(); if (item.open && dragging.current) post({ action: 'moveWorkspaceTab', tab: dragging.current, target: item.ref }); dragging.current = null; }}>
          {editing && renaming ? <InlineAgentName id={item.ref.id} original={renaming.name} post={post} done={() => setRenaming(null)} />
          : <Button variant="ghost" className={'task-row' + (item.browser ? '' : ' task-row-chat') + (collapsed ? ' agent-rail-button' : '') + (selected ? ' selected' : '')}
            aria-label={label} title={label} data-agent-status={status}
            data-tab-kind={item.ref.kind} aria-current={selected ? 'page' : undefined}
            onClick={event => { if (event.detail < 2) select(item); }}
            onDoubleClick={beginRename}
            onKeyDown={event => {
              if (event.key === 'F2' && item.ref.kind === 'agent') {
                event.preventDefault();
                if (!selected) select(item);
                beginRename();
                return;
              }
              if (!item.open || !event.altKey || !['ArrowUp','ArrowDown'].includes(event.key)) return;
              event.preventDefault(); const neighbor = rows[start + index + (event.key === 'ArrowUp' ? -1 : 1)];
              if (typeof neighbor !== 'string' && neighbor?.open) post({ action: 'moveWorkspaceTab', tab: item.ref, target: neighbor.ref });
            }}>
            {item.browser ? <SiteIcon tab={item.browser} /> : <AgentAvatar src={agentAvatarURL(snapshot, item.ref.id)} size={rail.iconSize} fullSizeGlyph={agents} />}
            {!collapsed && <span className="task-row-title">{item.title}</span>}
            {item.task && <TaskActivityIndicator task={item.task} status={status} overAvatar={collapsed && !item.browser} />}
          </Button>}
          {showTabButtons && <Button variant="ghost" size="icon-xs" className="workspace-pin"
            aria-label={pinLabel + ': ' + item.title} title={pinLabel}
            onClick={() => post({ action: 'setWorkspaceTabPinned', tab: item.ref, pinned: !item.pinned })}>
            <Icon name={item.pinned ? 'unpin' : 'pin'} size={13} /></Button>}
          {showTabButtons && <Button variant="ghost" size="icon-xs" className="workspace-close" aria-label={'Close tab: ' + item.title}
            title="Close tab" onClick={() => post({ action: 'closeWorkspaceTab', tab: item.ref })}><Icon name="x" size={12} /></Button>}
        </div>;
      })}
      {end < rows.length && <div aria-hidden="true" style={{ height: (rows.length - end) * sidebarRowHeight + 'px' }} />}
      {!items.length && !collapsed && <div className="sidebar-empty">{search ? 'No matching ' + noun : 'No ' + noun}</div>}
    </nav>
    {agents && onNewChat && <button className="agent-rail-add" type="button" aria-label="New agent" title="New agent (⇧⌘N)"
      onClick={onNewChat}><Icon name="plus" size={rail.iconSize} />{!collapsed && <span>New agent</span>}</button>}
    {nativeHost && currentSpace && <div className="space-switcher" role="group" aria-label="Spaces">
      {!collapsed && spaces.length > 1 && <button type="button" title="Previous space (⌥⌘←)" aria-label="Previous space"
        disabled={spaceIndex === 0} onClick={() => switchTo(spaceIndex - 1)}><Icon name="back" size={14} /></button>}
      <button type="button" className="space-current" aria-haspopup="menu" aria-label={'Spaces: ' + currentSpace.name}
        title={currentSpace.name + ' · Manage spaces. Swipe left or right over the sidebar to switch.'} onClick={() => post({ action: 'showSpaces', from: currentSpace.id })}>
        <Icon name="spaces" size={16} />
        {!collapsed && <span>{spaces.length === 1 && currentSpace.name === 'Main' ? 'Spaces' : currentSpace.name}</span>}
      </button>
      {!collapsed && spaces.length > 1 && <button type="button" title="Next space (⌥⌘→)" aria-label="Next space"
        disabled={spaceIndex === spaces.length - 1} onClick={() => switchTo(spaceIndex + 1)}><Icon name="chevron" size={14} /></button>}
    </div>}
  </aside>;
}
