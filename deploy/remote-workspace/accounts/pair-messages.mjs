import { DatabaseSync } from 'node:sqlite';
import { workspaceFor } from './identity.mjs';
import { MessagesBridge } from './imessage.mjs';

const [mode,email] = process.argv.slice(2);
if (!['pair','unpair'].includes(mode) || !email || (mode === 'pair' && process.stdout.isTTY))
  throw Error('Use pair EMAIL with stdout redirected to a private file, or unpair EMAIL.');
const db = new DatabaseSync('/var/lib/kolmogor-accounts/accounts.sqlite');
const rows = db.prepare('SELECT subject FROM users WHERE lower(email)=lower(?)').all(email);
if (rows.length !== 1) throw Error('Expected exactly one existing workspace owner.');
const owner = workspaceFor(rows[0].subject);
const messages = new MessagesBridge(db);
if (mode === 'pair') process.stdout.write(messages.enroll(owner));
else db.prepare('DELETE FROM imessage_devices WHERE owner=?').run(owner);
db.close();
