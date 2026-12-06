import { randomUUID } from 'node:crypto';
import { validRecipient } from './imessage.mjs';
import { isContactsTool, validContactsAction } from './apple-contacts.mjs';

const names = new Map([
  ['connections', []], ['terminal', ['command']], ['dev_terminal', ['command']], ['deploy_status', []],
  ['macos_terminal', ['command']], ['macos_status', []], ['browser_tabs', []],
  ['imessage_send', ['recipient','text']], ['imessage_status', []],
  ['browser_open', ['url']], ['browser_read', ['tab','url']],
  ['browser_enter_identifier', ['tab','url','ref']],
  ['browser_choose_account', ['tab','url','ref']], ['browser_choose_method', ['tab','url','ref']],
  ['browser_resume_sms', ['tab','url','ref']], ['browser_resend_sms', ['tab','url','ref']],
  ['browser_screenshot', ['tab','url']],
  ['browser_click_at', ['tab','url','ref','x','y']],
  ['browser_press_at', ['tab','url','ref','x','y','key']],
  ['browser_click', ['tab', 'url', 'ref', 'label']],
  ['browser_fill', ['tab', 'url', 'ref', 'label', 'text']],
  ['browser_press', ['tab', 'url', 'ref', 'label', 'key']],
]);

function valid(action) {
  if (!action || !Object.hasOwn(action, 'tool')) return false;
  if (isContactsTool(action.tool)) return validContactsAction(action);
  if (!names.has(action.tool)) return false;
  const fields = names.get(action.tool);
  if (Object.keys(action).length !== fields.length + 1) return false;
  if (action.tool === 'imessage_send' && (!validRecipient(action.recipient) ||
      typeof action.text !== 'string' || !action.text.trim())) return false;
  if (action.tool === 'browser_click_at' || action.tool === 'browser_press_at') {
    if (![action.x,action.y].every(n=>Number.isInteger(n) && n>=0 && n<4096) ||
        !/^[a-f0-9]{64}$/.test(action.ref)) return false;
  }
  return fields.filter(key => key!=='x' && key!=='y').every(key => Object.hasOwn(action, key) && typeof action[key] === 'string' &&
    (key === 'label' || key === 'text' || action[key].trim()) &&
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
    if (!valid(action)) throw Error('Invalid workspace action');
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
      const canChoose = ['browser_read','browser_choose_account'].includes(action.tool) && browser.googleEmail;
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
        ...(['browser_read','browser_enter_identifier'].includes(action.tool) && browser.outlookEmail && {requestedOutlookEmail:browser.outlookEmail}),
        ...(action.tool==='browser_read' && browser.resendRequested && {offerSmsResend:true})}, signal);
      if (signal?.aborted) {
        update('cancelled');
        return {stopped:'Action cancelled.'};
      }
      if (!result || typeof result.ok !== 'boolean' || typeof result.output !== 'string') throw Error('Invalid action receipt');
      const signInRequired = action.tool === 'browser_read' && result.signInRequired === true;
      update(signInRequired ? 'sign_in_required' : result.ok ? 'completed' : 'failed');
      return {receipt: result};
    } catch {
      update(signal?.aborted ? 'cancelled' : 'unconfirmed');
      return {stopped: signal?.aborted ? 'Action cancelled.' : 'Kolmogor could not confirm the outcome of this action. Check the workspace before trying again.'};
    } finally {
      notify();
    }
  }
}

