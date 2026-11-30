import { createPublicKey, randomBytes, verify } from 'node:crypto';

const provider = 'https://login.microsoftonline.com';
const prefix = Buffer.from('Kolmogor workspace Chrome saved login v1\0');
const ttl = 90_000;
const hex = /^[A-F0-9]{32}$/;

export class SavedLoginApprovals {
  constructor(db, now = Date.now) {
    this.db = db;
    this.now = now;
    this.pending = new Map();
    // Enrollment is an operator action over a paired-device channel. HTTP callers
    // cannot enroll or replace the key used to authorize a sign-in.
    db.exec('CREATE TABLE IF NOT EXISTS workspace_login_phones (owner TEXT PRIMARY KEY, public_key TEXT NOT NULL)');
  }
  enrolled(owner) {
    return this.db.prepare('SELECT public_key FROM workspace_login_phones WHERE owner=?').get(owner)?.public_key;
  }
  async issue({owner, session, route, binding, inspect}) {
    const pin = this.enrolled(owner);
    if (!pin) return;
    const ticket = randomBytes(32).toString('hex');
    const observation = await inspect(ticket);
    if (!observation?.ready || !hex.test(observation.document) || !hex.test(binding.tab) ||
        typeof observation.account !== 'string' || observation.account.length>254) return;
    const now = this.now(), expires = now+ttl;
    for (const [key,p] of this.pending) {
      if (p.expires<=now || (p.owner===owner && p.binding.workspace===binding.workspace && p.binding.tab===binding.tab)) this.pending.delete(key);
    }
    if (this.pending.size>=512) return;
    const payload = Buffer.from(JSON.stringify({purpose:'approve-chrome-saved-login-v1',origin:provider,account:observation.account,
      workspace:binding.workspace,tab:binding.tab,document:observation.document,ticket,expires}));
    this.pending.set(ticket,{payload,expires,deadline:performance.now()+ttl,owner,session,route,binding,pin,observation});
    return {ticket, payload:payload.toString('base64')};
  }
  take({ticket, signature, owner, session, route, binding}) {
    if (typeof ticket!=='string' || !/^[a-f0-9]{64}$/.test(ticket)) return;
    const p=this.pending.get(ticket);
    if (!p || p.owner!==owner || p.session!==session || p.route!==route) return;
    this.pending.delete(ticket);
    if (p.expires<=this.now() || p.deadline<=performance.now() || p.pin!==this.enrolled(owner) ||
        ['profile','workspace','tab','url'].some(k=>p.binding[k]!==binding[k]) ||
        typeof signature!=='string' || signature.length>112) return;
    try {
      const point=Buffer.from(p.pin,'base64'),sig=Buffer.from(signature,'base64');
      if (point.length!==65 || point[0]!==4 || sig.toString('base64')!==signature) return;
      const key=createPublicKey({format:'jwk',key:{kty:'EC',crv:'P-256',x:point.subarray(1,33).toString('base64url'),y:point.subarray(33).toString('base64url')}});
      if (verify('sha256',Buffer.concat([prefix,p.payload]),key,sig))
        return {ticket,document:p.observation.document,account:p.observation.account};
    } catch { /* Malformed keys and signatures do not authorize browser input. */ }
  }
}
