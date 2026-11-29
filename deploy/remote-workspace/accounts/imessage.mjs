import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { EventEmitter, once } from 'node:events';

import { isContactsTool, validContactsAction, contactsResult } from './apple-contacts.mjs';

const digest = token => createHash('sha256').update(token).digest('hex');
const offline = {ok:false, output:'The workspace Mac is offline or has no Messages worker waiting. Nothing was sent.'};
const outcomes = new Map([
  ['accepted', {ok:true, output:'Messages on the workspace Mac accepted the iMessage. Delivery has not been verified.'}],
  ['signed_out', {ok:false, output:'Messages did not report one enabled iMessage account on the workspace Mac. Nothing was sent.'}],
  ['no_service', {ok:false, output:'Messages reported no iMessage service to the worker. Check iMessage in the guest. Nothing was sent.'}],
  ['ambiguous_account', {ok:false, output:'Messages reported multiple iMessage services without one identifiable connected account. Nothing was sent.'}],
  ['not_authorized', {ok:false, output:'Allow the Messages worker to control Messages in macOS Automation settings. Nothing was sent.'}],
  ['invalid_recipient', {ok:false, output:'Configure a valid iMessage recipient on the workspace Mac. Nothing was sent.'}],
]);

export function validRecipient(value) {
  return typeof value === 'string' && value.length <= 254 &&
    (value === 'self' || /^\+[1-9]\d{6,14}$/.test(value) || /^[A-Za-z0-9.!#$%&'*+_=-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(value));
}

// Pairing persists. A send is handed to exactly one waiting guest and is never queued for replay.
export class MessagesBridge {
  constructor(db, receiptTimeout = 45_000) {
    this.db = db;
    this.receiptTimeout = receiptTimeout;
    this.waiting = new Map();
    this.active = new Map();
    this.polls = new EventEmitter();
    this.lastPoll = new Map();
    db.exec('CREATE TABLE IF NOT EXISTS imessage_devices(owner TEXT PRIMARY KEY, token TEXT NOT NULL UNIQUE)');
  }

  enroll(owner) {
    const token = randomBytes(32).toString('base64url');
    this.db.prepare('INSERT INTO imessage_devices(owner,token) VALUES(?,?)').run(owner,digest(token));
    return token;
  }

  paired(owner) {
    return !!this.db.prepare('SELECT 1 FROM imessage_devices WHERE owner=?').get(owner);
  }

  supportsContacts(owner) {
    const last = this.lastPoll.get(owner);
    return !!last?.contacts && Date.now() - last.time < 60_000 &&
      this.db.prepare('SELECT token FROM imessage_devices WHERE owner=?').get(owner)?.token === last.hash;
  }

  status(owner) {
    const token = this.db.prepare('SELECT token FROM imessage_devices WHERE owner=?').get(owner)?.token;
    const ready = !!token && this.waiting.get(owner)?.hash === token;
    return {ok:true, output:ready ? 'The paired Mac’s Messages worker is connected and waiting for an iMessage.'
      : 'The paired Mac’s Messages worker has no open poll right now. Send readiness is unconfirmed.'};
  }

  async route(path, req, res, json) {
    const token = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(req.headers.authorization || '')?.[1];
    const hash = token && digest(token);
    const device = hash && this.db.prepare('SELECT owner FROM imessage_devices WHERE token=?').get(hash);
    if (!device || req.headers.origin || req.headers.cookie) return json(403,{});
    if (req.method !== 'POST') return json(405,{});
    const {owner} = device;
    if (path === '/api/devices/imessage/poll') {
      if (req.headers['transfer-encoding'] || Number(req.headers['content-length'] || 0) !== 0) return json(400,{});
      const pending = this.waiting.get(owner);
      if (pending?.hash === hash) return json(409,{});
      pending?.finish(null);
      const finish = job => {
        clearTimeout(timer);
        res.off('close',close);
        this.waiting.delete(owner);
        if (!res.destroyed) json(200,job);
      };
      const close = () => finish(null);
      const timer = setTimeout(close,15_000);
      const contacts = req.headers['x-kolmogor-contacts'] === '1';
      this.waiting.set(owner,{hash,finish,contacts});
      res.once('close',close);
      this.lastPoll.set(owner,{time:Date.now(),hash,contacts});
      this.polls.emit(owner);
      return;
    }
    if (path !== '/api/devices/imessage/receipt') return json(404,{});
    const chunks = [];
    let bytes = 0;
    for await (const chunk of req) {
      bytes += chunk.length;
      if (bytes > 12000) return json(413,{});
      chunks.push(chunk);
    }
    let receipt;
    try { receipt = JSON.parse(Buffer.concat(chunks)); } catch { return json(400,{}); }
    if (!receipt || typeof receipt.id !== 'string') return json(400,{});
    const job = this.active.get(receipt.id);
    if (!job || job.owner !== owner || job.hash !== hash) return json(409,{});
    if (isContactsTool(job.action.tool)) {
      const result = contactsResult(receipt,job.action);
      if (!result) return json(400,{});
      job.finish(result);
    } else {
      if (!outcomes.has(receipt.status) && receipt.status !== 'uncertain') return json(400,{});
      job.finish(outcomes.get(receipt.status));
    }
    return json(200,{accepted:true});
  }

  async send(owner, {recipient, text}) {
    if (!validRecipient(recipient) || typeof text !== 'string' || !text.trim() || Buffer.byteLength(text) > 4096)
      throw Error('Invalid iMessage');
    return this.dispatch(owner,{tool:'imessage_send',recipient,text});
  }

  async contacts(owner, action) {
    if (!validContactsAction(action)) throw Error('Invalid Contacts request');
    return this.dispatch(owner,action);
  }

  async dispatch(owner, action) {
    const contacts = isContactsTool(action.tool);
    // A healthy guest renews its long poll after each idle interval and receipt.
    if (!this.waiting.has(owner) && Date.now() - this.lastPoll.get(owner)?.time < 20_000) {
      try { await once(this.polls,owner,{signal:AbortSignal.timeout(2000)}); }
      catch (error) { if (error.name !== 'AbortError') throw error; }
    }
    const poll = this.waiting.get(owner);
    if (!poll || this.db.prepare('SELECT token FROM imessage_devices WHERE owner=?').get(owner)?.token !== poll.hash || (contacts && !poll.contacts))
      return contacts ? {ok:false,output:'A connected Contacts-capable Mac worker is required.'} : offline;
    const id = randomUUID();
    return new Promise((resolve,reject) => {
      const finish = result => {
        clearTimeout(timer);
        this.active.delete(id);
        if (result) resolve(result);
        else if (contacts) resolve({ok:false,output:'The Contacts lookup timed out on the paired Mac.'});
        else reject(Error('Unconfirmed Messages submission'));
      };
      const timer = setTimeout(() => finish(null),this.receiptTimeout);
      this.active.set(id,{owner,hash:poll.hash,action,finish});
      // Keep the original send wire format for already-installed guests.
      poll.finish(contacts ? {id,action} : {id,recipient:action.recipient,text:action.text});
    });
  }
}
