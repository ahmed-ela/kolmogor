import { createHash, randomBytes } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { OAuth2Client } from 'google-auth-library';

export const opaque = () => randomBytes(32).toString('base64url');
export const digest = (value) => createHash('sha256').update(value).digest('base64url');
const minute = 60_000;
// A click marker can authorize account linking only alongside its original HttpOnly session.
export const linkMarker = token => token && digest('kolmogor/google-link/v1' + String.fromCharCode(0) + token);

export function verifiedIdentity({sub,email,email_verified,nonce}, login) {
  if (typeof email !== 'string' || !email || email_verified !== true || nonce !== login.nonce)
    throw Error('Google identity could not be verified');
  workspaceFor(sub);
  return {subject:sub,email};
}
const validChallenge = (value) => typeof value === 'string' && /^[A-Za-z0-9_-]{43}$/.test(value);

export function workspaceFor(subject) {
  if (typeof subject !== 'string' || !subject || subject.length > 255)
    throw Error('Invalid Google subject');
  return (
    'kolmogor-ws-u-' +
    createHash('sha256')
      .update('https://accounts.google.com\0' + subject)
      .digest('hex')
      .slice(0, 40)
  );
}

export class Accounts {
  constructor(path, now = Date.now) {
    this.now = now;
    this.db = new DatabaseSync(path);
    this.db.exec(`PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;
      CREATE TABLE IF NOT EXISTS users(subject TEXT PRIMARY KEY, email TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS logins(state TEXT PRIMARY KEY, browser TEXT NOT NULL,
        verifier TEXT NOT NULL, nonce TEXT NOT NULL, appChallenge TEXT NOT NULL, expires INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS grants(ticket TEXT PRIMARY KEY, subject TEXT NOT NULL REFERENCES users,
        challenge TEXT NOT NULL, expires INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS sessions(token TEXT PRIMARY KEY, subject TEXT NOT NULL REFERENCES users,
        expires INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS workspace_signins(
        alternate TEXT PRIMARY KEY REFERENCES users(subject),
        primary_subject TEXT NOT NULL REFERENCES users(subject), CHECK(alternate != primary_subject));
      CREATE TABLE IF NOT EXISTS signin_reviews(
        proof TEXT PRIMARY KEY, session_hash TEXT NOT NULL REFERENCES sessions(token) ON DELETE CASCADE,
        alternate TEXT NOT NULL, email TEXT NOT NULL, expires INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS google_link_logins(state TEXT PRIMARY KEY REFERENCES logins(state) ON DELETE CASCADE,
        sessionHash TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS identity_proofs(ticket TEXT PRIMARY KEY, challenge TEXT NOT NULL,
        subject TEXT NOT NULL, email TEXT NOT NULL, expires INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS session_expiry ON sessions(expires);`);

  }
  cleanup() {
    for (const table of ['logins', 'grants', 'sessions', 'identity_proofs', 'signin_reviews'])
      this.db.prepare('DELETE FROM ' + table + ' WHERE expires<=?').run(this.now());
  }
  begin(challenge = '', linkSession = null) {
    if (challenge !== '' && !validChallenge(challenge)) throw Error('Invalid app challenge');
    this.cleanup();
    if (this.db.prepare('SELECT count(*) AS n FROM logins').get().n >= 512)
      throw Error('Too many sign-ins in progress');
    const state = opaque(),
      browser = opaque(),
      verifier = opaque(),
      nonce = opaque();
    const stateHash = digest(state);
    this.db.exec('BEGIN IMMEDIATE');
    try {
      this.db.prepare('INSERT INTO logins VALUES(?,?,?,?,?,?)')
        .run(stateHash,digest(browser),verifier,nonce,challenge,this.now()+10*minute);
      if (linkSession) this.db.prepare('INSERT INTO google_link_logins VALUES(?,?)').run(stateHash,linkSession);
      this.db.exec('COMMIT');
    } catch (error) { this.db.exec('ROLLBACK'); throw error; }
    return { state, browser, verifier, nonce };
  }
  claim(state, browser) {
    if (!validChallenge(state) || !validChallenge(browser)) return undefined;
    const stateHash = digest(state);
    const link = this.db.prepare('SELECT sessionHash FROM google_link_logins WHERE state=?').get(stateHash);
    const row = this.db.prepare('DELETE FROM logins WHERE state=? AND browser=? AND expires>? RETURNING *')
      .get(stateHash,digest(browser),this.now());
    return row && {...row,linkSession:link?.sessionHash};
  }
  identify(claims, login) {
    const identity = verifiedIdentity(claims,login);
    if (!login.appChallenge) return {session:this.startSession(identity)};
    const ticket = opaque();
    this.db.prepare('INSERT INTO identity_proofs VALUES(?,?,?,?,?)')
      .run(digest(ticket),login.appChallenge,identity.subject,identity.email,this.now()+minute);
    return {ticket};
  }
  takeProof(ticket, verifier) {
    if (!validChallenge(ticket) || !validChallenge(verifier)) return undefined;
    const args = [digest(ticket),digest(verifier),this.now()];
    const proof = this.db.prepare('DELETE FROM identity_proofs WHERE ticket=? AND challenge=? AND expires>? RETURNING subject,email').get(...args);
    if (proof) return proof;
    // A native callback can straddle a rolling server update.
    const prior = this.db.prepare('DELETE FROM grants WHERE ticket=? AND challenge=? AND expires>? RETURNING subject').get(...args);
    return prior && this.db.prepare('SELECT subject,email FROM users WHERE subject=?').get(prior.subject);
  }
  startSession({subject,email}) {
    this.db.prepare('INSERT INTO users VALUES(?,?) ON CONFLICT(subject) DO UPDATE SET email=excluded.email').run(subject,email);
    return this.session(subject);
  }
  session(subject) {
    const token = opaque();
    this.db
      .prepare('INSERT INTO sessions VALUES(?,?,?)')
      .run(digest(token), subject, this.now() + 7 * 24 * 60 * minute);
    return token;
  }
  user(token) {
    if (!validChallenge(token)) return undefined;
    return this.db
      .prepare('SELECT users.* FROM sessions JOIN users USING(subject) WHERE token=? AND expires>?')
      .get(digest(token), this.now());
  }
  logout(token) {
    if (validChallenge(token)) this.db.prepare('DELETE FROM sessions WHERE token=?').run(digest(token));
  }
  primaryFor(subject) {
    return this.db.prepare('SELECT users.* FROM workspace_signins JOIN users ON users.subject=primary_subject WHERE alternate=?').get(subject);
  }
  alternates(subject) {
    return this.db.prepare('SELECT users.* FROM workspace_signins JOIN users ON users.subject=alternate WHERE primary_subject=? ORDER BY email').all(subject);
  }
  reviewSignIn(token, identity) {
    const proof = opaque();
    this.db.prepare('INSERT INTO signin_reviews VALUES(?,?,?,?,?)')
      .run(digest(proof), digest(token), identity.subject, identity.email, this.now() + 5*minute);
    return proof;
  }
  confirmSignIn(token, proof) {
    if (!validChallenge(proof)) return false;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const owner = this.user(token);
      const row = this.db.prepare('DELETE FROM signin_reviews WHERE proof=? AND session_hash=? AND expires>? RETURNING alternate,email')
        .get(digest(proof),digest(token),this.now());
      const ok = !!(owner && row && owner.subject !== row.alternate && !this.primaryFor(owner.subject)
        && !this.primaryFor(row.alternate) && !this.alternates(row.alternate).length);
      if (ok) {
        this.db.prepare('INSERT INTO users VALUES(?,?) ON CONFLICT(subject) DO UPDATE SET email=excluded.email').run(row.alternate,row.email);
        this.db.prepare('INSERT INTO workspace_signins VALUES(?,?)').run(row.alternate,owner.subject);
        // Never grant a pre-link session access to a different workspace.
        this.expireSignIn(row.alternate);
      }
      this.db.exec('COMMIT');
      return ok;
    } catch (e) { this.db.exec('ROLLBACK'); throw e; }
  }
  unlinkSignIn(owner, alternate) {
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const removed = this.db.prepare('DELETE FROM workspace_signins WHERE primary_subject=? AND alternate=?').run(owner,alternate).changes;
      if (removed) this.expireSignIn(alternate);
      this.db.exec('COMMIT');
      return !!removed;
    } catch (e) { this.db.exec('ROLLBACK'); throw e; }
  }
  expireSignIn(subject) {
    for (const table of ['sessions','identity_proofs','grants'])
      this.db.prepare('DELETE FROM '+table+' WHERE subject=?').run(subject);
  }
}

export function googleProvider({ clientId, clientSecret, origin }) {
  if (!clientId || !clientSecret) throw Error('Google client credentials are required');
  const client = new OAuth2Client({ clientId, clientSecret, redirectUri: origin + '/oauth/callback' });
  return {
    url(tx) {
      return client.generateAuthUrl({
        scope: ['openid', 'email'],
        state: tx.state,
        nonce: tx.nonce,
        code_challenge: digest(tx.verifier),
        code_challenge_method: 'S256',
        prompt: 'select_account',
      });
    },
    async verify(code, tx) {
      const { tokens } = await client.getToken({ code, codeVerifier: tx.verifier });
      const result = await client.verifyIdToken({ idToken: tokens.id_token, audience: clientId });
      return result.getPayload();
    },
  };
}
