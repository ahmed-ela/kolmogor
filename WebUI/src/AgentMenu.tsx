import { useEffect, useRef, useState } from 'octane';
import { Button } from '@octanejs/shadcn/Button';
import { DropdownMenu, DropdownMenuTrigger, DropdownMenuContent, DropdownMenuItem, DropdownMenuSeparator } from '@octanejs/shadcn/DropdownMenu';
import { AgentAvatar } from './AgentAvatar';
import { Icon } from './Icon';
import type { AgentProfile, NativeAction } from './types';
import type { AgentMemories, MemoryScope } from './agentMemory';

export function AgentMenu({ taskID, name, profile, avatarURL, canStartFresh, canDelete, memories, memoryNotice, post }: {
  taskID: string; name: string; profile?: AgentProfile; avatarURL?: string; canStartFresh: boolean; canDelete?: boolean; post: (action: NativeAction) => void;
  memories?: AgentMemories; memoryNotice?: string;
}) {
  const [panel, setPanel] = useState<'settings' | 'history' | 'memory' | null>(null);
  const [note, setNote] = useState('');
  const [scope, setScope] = useState<MemoryScope>('agent');
  const sentNote = useRef<{ scope: MemoryScope; note: string } | null>(null);
  useEffect(() => {
    const sent = sentNote.current;
    if (sent && memories?.[sent.scope].includes(sent.note)) {
      if (scope === sent.scope && note.trim() === sent.note) setNote('');
      sentNote.current = null;
    }
  }, [memories, note, scope]);
  const [label, setLabel] = useState('');
  const [instructions, setInstructions] = useState('');
  const dirtyLabel = useRef(false);
  const dirtyInstructions = useRef(false);
  const dialog = useRef<HTMLDialogElement | null>(null);
  useEffect(() => { if (panel && !dialog.current?.open) dialog.current?.showModal(); }, [panel]);
  useEffect(() => {
    if (panel !== 'settings') return;
    if (!dirtyLabel.current) setLabel(profile?.name ?? (name === 'Untitled task' ? '' : name));
    if (!dirtyInstructions.current) setInstructions(profile?.instructions ?? '');
  }, [panel, profile?.name, profile?.instructions, name]);
  function settings() {
    dirtyLabel.current = false;
    dirtyInstructions.current = false;
    setLabel(profile?.name ?? (name === 'Untitled task' ? '' : name));
    setInstructions(profile?.instructions ?? '');
    setPanel('settings');
  }
  return <>
    <DropdownMenu>
      <DropdownMenuTrigger asChild><Button variant="ghost" size="icon-xs" className="toolbar-icon-button" aria-label="Agent menu" title="Agent menu"><Icon name="more" size={18} /></Button></DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="queue-menu-content">
        <DropdownMenuItem disabled={!canStartFresh} onSelect={() => post({action:'startFresh', taskID})}>Start fresh</DropdownMenuItem>
        <DropdownMenuItem disabled={!profile?.history.length} onSelect={() => setPanel('history')}>History</DropdownMenuItem>
        <DropdownMenuItem onSelect={settings}>Agent settings</DropdownMenuItem>
        <DropdownMenuItem onSelect={() => setPanel('memory')}>Memory</DropdownMenuItem>
        {canDelete && <>
          <DropdownMenuSeparator />
          <DropdownMenuItem variant="destructive" onSelect={() => post({action:'deleteAgent', taskID})}>Delete agent</DropdownMenuItem>
        </>}
      </DropdownMenuContent>
    </DropdownMenu>
    {panel && <dialog className="agent-settings" ref={dialog} aria-label={panel === 'memory' ? 'Memory' : panel === 'settings' ? 'Agent settings' : 'Conversation history'} onClose={() => setPanel(null)}>
      {panel === 'memory' ? <form onSubmit={event => {
        event.preventDefault();
        if (!note.trim() || new TextEncoder().encode(note.trim()).length > 512) return;
        sentNote.current = {scope, note: note.trim()};
        post({action: 'changeAgentMemory', taskID, requestID: crypto.randomUUID(), scope, note: note.trim(), forget: false});
      }}>
        <h3>Memory</h3>
        <p>Only notes you save are remembered. They go to the selected model on future turns. Don’t save passwords or secrets.</p>
        {(['agent', 'shared'] as const).map(key => <section key={key}>
          <strong>{key === 'agent' ? 'This agent' : 'All agents on this Mac'}</strong>
          {memories?.[key].length ? <ul>{memories[key].map(item => <li key={item}>
            <span>{item}</span>{' '}<Button size="xs" type="button" variant="ghost" onClick={() =>
              post({action:'changeAgentMemory', taskID, requestID:crypto.randomUUID(), scope:key, note:item, forget:true})}>Forget</Button>
          </li>)}</ul> : <p>No saved notes.</p>}
        </section>)}
        <label>Save for<select value={scope} onChange={event => setScope(event.currentTarget.value === 'shared' ? 'shared' : 'agent')}>
          <option value="agent">This agent</option><option value="shared">All agents on this Mac</option>
        </select></label>
        <label>New note<input value={note} maxLength={512} onInput={event => setNote(event.currentTarget.value)} /></label>
        <p>You can also type “Remember that …” in chat. Forget stops future recall; it does not erase earlier chats.</p>
        {memoryNotice && <span role="status">{memoryNotice}</span>}
        <footer><Button type="button" variant="ghost" onClick={() => dialog.current?.close()}>Close</Button>
          <Button type="submit" disabled={!note.trim() || new TextEncoder().encode(note.trim()).length > 512}>Save note</Button></footer>
      </form> : panel === 'settings' ? <form onSubmit={event => {
        event.preventDefault();
        if (!label.trim() || new TextEncoder().encode(label.trim()).length > 256 || new TextEncoder().encode(instructions.trim()).length > 4096) return;
        post({action:'saveAgentSettings', taskID, name:label.trim(), instructions:instructions.trim()});
        dialog.current?.close();
      }}>
        <div className="agent-avatar-settings">
          <AgentAvatar src={avatarURL} size={44} />
          <div className="agent-avatar-actions">
            <Button type="button" variant="outline" size="sm" onClick={() => post({action:'pickAgentAvatar', taskID})}>Change image…</Button>
            {avatarURL && <Button type="button" variant="ghost" size="sm" onClick={() => post({action:'deleteAgentAvatar', taskID})}>Remove</Button>}
          </div>
        </div>
        <label>Agent name<input required maxLength={64} value={label} onInput={event => { dirtyLabel.current = true; setLabel(event.currentTarget.value); }} /></label>
        <label>Instructions for new conversations<textarea rows={4} maxLength={1024} value={instructions} onInput={event => { dirtyInstructions.current = true; setInstructions(event.currentTarget.value); }} /></label>
        <footer><Button type="button" variant="ghost" onClick={() => dialog.current?.close()}>Cancel</Button><Button type="submit" disabled={!label.trim()}>Save</Button></footer>
      </form> : <>
        <h3>Conversation history</h3>
        <div className="agent-history-list">{profile?.history.map(chat => <Button variant="ghost" key={chat.id} onClick={() => {
          dialog.current?.close(); post({action:'openAgentHistory',taskID,conversationID:chat.id});
        }}>{chat.title}</Button>)}</div>
        <footer><Button variant="ghost" onClick={() => dialog.current?.close()}>Close</Button></footer>
      </>}
    </dialog>}
  </>;
}
