import { randomUUID } from 'node:crypto';
import { validRecipient } from './imessage.mjs';
import { isContactsTool, validContactsAction } from './apple-contacts.mjs';

const names = new Map([
  ['connections', { required: [] }],
  ['terminal', { required: ['command'] }],
  ['dev_terminal', { required: ['command'] }],
  ['deploy_status', { required: [] }],
  ['macos_terminal', { required: ['command'] }],
  ['macos_status', { required: [] }],
  ['browser_tabs', { required: [] }],
  ['imessage_send', { required: ['recipient', 'text'] }],
  ['imessage_status', { required: [] }],
  ['browser_open', { required: ['url'] }],
  ['browser_navigate', { required: ['tab', 'url'] }],
  ['browser_read', { required: ['tab', 'url'], optional: ['query', 'view', 'offset'] }],
  ['browser_scroll', { required: ['tab', 'url', 'direction'], optional: ['amount'] }],
  ['browser_wait', { required: ['tab', 'url'], optional: ['text', 'timeout_ms'] }],
  ['browser_close', { required: ['tab'] }],
  ['browser_enter_identifier', { required: ['tab', 'url', 'ref'] }],
  ['browser_choose_account', { required: ['tab', 'url', 'ref'] }],
  ['browser_choose_method', { required: ['tab', 'url', 'ref'] }],
  ['browser_resume_sms', { required: ['tab', 'url', 'ref'] }],
  ['browser_resend_sms', { required: ['tab', 'url', 'ref'] }],
  ['browser_screenshot', { required: ['tab', 'url'] }],
  ['browser_click_at', { required: ['tab', 'url', 'ref', 'x', 'y'] }],
  ['browser_press_at', { required: ['tab', 'url', 'ref', 'x', 'y', 'key'] }],
  ['browser_click', { required: ['tab', 'url', 'ref', 'label'] }],
  ['browser_fill', { required: ['tab', 'url', 'ref', 'label', 'text'] }],
  ['browser_press', { required: ['tab', 'url', 'ref', 'label', 'key'] }],
]);

const intFields = new Set(['x', 'y', 'offset', 'amount', 'timeout_ms']);

function valid(action) {
  if (!action || !Object.hasOwn(action, 'tool')) return false;
  if (isContactsTool(action.tool)) return validContactsAction(action);
  const spec = names.get(action.tool);
  if (!spec) return false;
  const required = spec.required;
  const allowed = new Set(['tool', ...required, ...(spec.optional || [])]);
  const keys = Object.keys(action);
  if (!required.every(key => Object.hasOwn(action, key))) return false;
  if (!keys.every(key => allowed.has(key))) return false;
  if (action.tool === 'imessage_send' && (!validRecipient(action.recipient) ||
      typeof action.text !== 'string' || !action.text.trim())) return false;
  if (action.tool === 'browser_click_at' || action.tool === 'browser_press_at') {
    if (![action.x, action.y].every(n => Number.isInteger(n) && n >= 0 && n < 4096) ||
        !/^[a-f0-9]{64}$/.test(action.ref)) return false;
  }
  if (action.tool === 'browser_read') {
    if (Object.hasOwn(action, 'view') && !['overview', 'content', 'all', 'links'].includes(action.view)) return false;
    if (Object.hasOwn(action, 'offset') && (!Number.isInteger(action.offset) || action.offset < 0 || action.offset > 1_000_000)) return false;
  }
  if (action.tool === 'browser_scroll') {
    if (!['up', 'down', 'top', 'bottom'].includes(action.direction)) return false;
    if (Object.hasOwn(action, 'amount') && (!Number.isInteger(action.amount) || action.amount < 1 || action.amount > 20000)) return false;
  }
  if (action.tool === 'browser_wait') {
    if (Object.hasOwn(action, 'timeout_ms') && (!Number.isInteger(action.timeout_ms) || action.timeout_ms < 200 || action.timeout_ms > 30000)) return false;
  }
  if (action.tool === 'browser_press' || action.tool === 'browser_press_at') {
    if (!['Enter', 'Escape', 'Space', 'Tab', 'Backspace', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight'].includes(action.key)) return false;
  }
  return keys.filter(key => key !== 'tool' && !intFields.has(key)).every(key =>
    typeof action[key] === 'string' &&
    (key === 'label' || key === 'text' || key === 'query' || action[key].trim()) &&
    !/[\u0000-\u0008\u000b-\u001f\u007f\u202a-\u202e\u2066-\u2069]/u.test(action[key]) &&
    Buffer.byteLength(action[key]) <= (key === 'command' ? 65536 : 4096));
}

export class WorkspaceActions {
  constructor(db, dispatch, timeout = null) {
    this.db = db;
    this.dispatch = dispatch;
    this.timeout = timeout;
    this.pending = new Map();
    db.exec(`
      CREATE TABLE IF NOT EXISTS workspace_access (
        owner TEXT PRIMARY KEY, mode TEXT NOT NULL CHECK(mode IN ('restricted','full'))
      );
      CREATE TABLE IF NOT EXISTS workspace_actions (
        id TEXT PRIMARY KEY, owner TEXT NOT NULL, request TEXT NOT NULL, action TEXT NOT NULL,
        state TEXT NOT NULL, FOREIGN KEY(owner,request) REFERENCES workspace_turns(owner,request)
      );
      CREATE TABLE IF NOT EXISTS github_sms_resends (workspace TEXT PRIMARY KEY, requested_at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS actions_by_turn ON workspace_actions(owner,request);
      UPDATE workspace_actions SET state='expired' WHERE state='pending';
      UPDATE workspace_actions SET state='unconfirmed' WHERE state='running';
    `);
  }

  mode(owner) {
    return this.db.prepare('SELECT mode FROM workspace_access WHERE owner=?').get(owner)?.mode ?? 'restricted';
  }

  setMode(owner, mode) {
    if (!['restricted','full'].includes(mode)) return false;
    this.db.prepare('INSERT INTO workspace_access VALUES(?,?) ON CONFLICT(owner) DO UPDATE SET mode=excluded.mode').run(owner,mode);
    return true;
  }

  list(owner, chat, request) {
    return this.db.prepare(`SELECT a.id,a.action,a.state FROM workspace_actions a JOIN workspace_turns t
      ON t.owner=a.owner AND t.request=a.request WHERE a.owner=? AND t.chat=? AND a.request=? ORDER BY a.rowid`)
      .all(owner,chat,request).map(a => ({...a,action:JSON.parse(a.action)}));
  }

  decide(owner, chat, request, id, allow) {
    const item = this.pending.get(id);
    if (!item || item.owner !== owner || item.chat !== chat || item.request !== request) return false;
    this.pending.delete(id);
    item.resolve(allow);
    return true;
  }

  async perform(owner, chat, request, action, notify, profileWorkspace = owner, signal, browser = {}) {
    signal?.throwIfAborted();
    if (!valid(action)) {
      const toolLabel = typeof action?.tool === 'string' ? action.tool : 'workspace action';
      return { receipt: { ok: false, output: `Invalid arguments for ${toolLabel}. Check the tool schema and try again.` } };
    }
    const id = randomUUID();
    const restricted = this.mode(owner) === 'restricted';
    this.db.prepare('INSERT INTO workspace_actions(id,owner,request,action,state) VALUES(?,?,?,?,?)')
      .run(id,owner,request,JSON.stringify(action),restricted ? 'pending' : 'running');
    const update = state => this.db.prepare('UPDATE workspace_actions SET state=? WHERE id=?').run(state,id);
    if (restricted) {
      let timer;
      const cancel = () => {
        this.pending.get(id)?.resolve(null);
        this.pending.delete(id);
      };
      const decision = await new Promise(resolve => {
        this.pending.set(id, {owner,chat,request,resolve});
        signal?.addEventListener('abort',cancel,{once:true});
        if (Number.isFinite(this.timeout) && this.timeout > 0) {
          timer = setTimeout(() => { this.pending.delete(id); resolve(null); },this.timeout);
        }
        notify();
      });
      clearTimeout(timer);
      signal?.removeEventListener('abort',cancel);
      if (signal?.aborted) {
        update('cancelled');
        notify();
        return {stopped:'Approval cancelled.'};
      }
      if (decision !== true) {
        update(decision === false ? 'denied' : 'expired');
        notify();
        return {stopped: decision === false ? 'Action declined. It did not run.' : 'Approval expired. The action did not run.'};
      }
      update('running');
    }
    notify();
    try {
      if (['browser_click_at','browser_press_at'].includes(action.tool) &&
          (!Number.isFinite(browser.visualExpires) || Date.now()>browser.visualExpires)) {
        update('failed');
        return {receipt:{ok:false,output:'The screenshot expired before dispatch. Get a fresh screenshot.'}};
      }
      const ownerScoped = ['terminal','dev_terminal','deploy_status','macos_terminal','macos_status','imessage_send','imessage_status'].includes(action.tool) || isContactsTool(action.tool);
      const target = action.tool.startsWith('browser_') ? browser.workspace ?? profileWorkspace : ownerScoped ? owner : profileWorkspace;
      const canChoose = ['browser_open','browser_navigate','browser_read','browser_choose_account'].includes(action.tool) && browser.googleEmail;
      if (action.tool==='browser_resend_sms') {
        const now=Date.now();
        const reserved=browser.resendRequested && this.db.prepare(`INSERT INTO github_sms_resends VALUES(?,?)
          ON CONFLICT(workspace) DO UPDATE SET requested_at=excluded.requested_at WHERE requested_at<=?`).run(target,now,now-60_000).changes;
        if (!reserved) {
          update('failed');
          return {stopped:'A resend needs an explicit request and at least one minute between attempts. No new SMS was requested.'};
        }
      }
      const result = await this.dispatch(target,{...action,...(canChoose && {verifiedGoogleEmail:browser.googleEmail}),
        ...(['browser_open','browser_navigate','browser_read','browser_enter_identifier'].includes(action.tool) && browser.outlookEmail && {requestedOutlookEmail:browser.outlookEmail}),
        ...(action.tool==='browser_read' && browser.resendRequested && {offerSmsResend:true})}, signal);
      if (signal?.aborted) {
        update('cancelled');
        return {stopped:'Action cancelled.'};
      }
      if (!result || typeof result.ok !== 'boolean' || typeof result.output !== 'string') throw Error('Invalid action receipt');
      const signInRequired = ['browser_read','browser_open','browser_navigate'].includes(action.tool) && result.signInRequired === true;
      if (signInRequired && !action.tab && typeof result.tab === 'string' && /^[0-9a-f]{32}$/i.test(result.tab)) {
        this.db.prepare('UPDATE workspace_actions SET action=? WHERE id=?').run(JSON.stringify({ ...action, tab: result.tab }), id);
      }
      update(signInRequired ? 'sign_in_required' : result.ok ? 'completed' : 'failed');
      return {receipt: result};
    } catch (err) {
      console.error('Workspace action dispatch failed', action.tool, err?.name || 'Error', err?.message || '');
      if (signal?.aborted) {
        update('cancelled');
        return {stopped:'Action cancelled.'};
      }
      // Keep hard stop ONLY for unconfirmed external message sends so we never auto-retry a duplicate iMessage.
      if (action.tool === 'imessage_send') {
        update('unconfirmed');
        return {stopped:'Kolmogor could not confirm whether the iMessage was sent. Check Messages before trying again.'};
      }
      update('failed');
      const detail = typeof err?.message === 'string' && err.message.trim()
        ? err.message.trim().slice(0, 240)
        : 'Workspace service failed before returning a receipt.';
      return {receipt:{ok:false,output:`Action ${action.tool} failed: ${detail}`}};
    } finally {
      notify();
    }
  }
}

