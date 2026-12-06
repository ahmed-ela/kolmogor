import { DatabaseSync } from 'node:sqlite';
import { workspaceFor } from './identity.mjs';
import { MacOSRunnerBridge } from './macos-runner.mjs';

const [mode, email, label] = process.argv.slice(2);
if (!['pair', 'unpair', 'status'].includes(mode) || !email || (mode === 'pair' && process.stdout.isTTY)) {
  throw Error('Use pair EMAIL [LABEL] with stdout redirected to a private file, unpair EMAIL, or status EMAIL.');
}
const dbPath = process.env.DB_PATH || '/var/lib/kolmogor-accounts/accounts.sqlite';
const db = new DatabaseSync(dbPath);
const rows = db.prepare('SELECT subject FROM users WHERE lower(email)=lower(?)').all(email);
if (rows.length !== 1) throw Error('Expected exactly one existing workspace owner.');
const owner = workspaceFor(rows[0].subject);
const runner = new MacOSRunnerBridge(db);
if (mode === 'pair') {
  process.stdout.write(runner.enroll(owner, label || 'macos-dev-vm'));
} else if (mode === 'unpair') {
  runner.unpair(owner);
} else {
  process.stdout.write(runner.status(owner).output + '\n');
}
db.close();
