import { createHash, randomUUID } from 'node:crypto';
import { workspaceFor } from './identity.mjs';

export const chatProviders = ['codex','gemini','claude'];
export const modelProvider = model => model?.startsWith('gemini/') ? 'gemini' : model?.startsWith('claude/') ? 'claude' : 'codex';
export const primaryProfile = 'primary';

export class ProfileError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

// A profile selects provider credentials and a Chrome profile. The workspace owner
// still owns every chat, access decision, and terminal file.
export class ConnectionProfiles {
  constructor(db) {
    this.db = db;
    db.exec(`
      CREATE TABLE IF NOT EXISTS connection_profiles (
        owner TEXT NOT NULL, id TEXT NOT NULL, label TEXT NOT NULL COLLATE NOCASE,
        PRIMARY KEY(owner,id), UNIQUE(owner,label)
      );
      CREATE TABLE IF NOT EXISTS profile_google_accounts (
        owner TEXT NOT NULL, subject TEXT NOT NULL, profile TEXT NOT NULL, email TEXT NOT NULL,
        PRIMARY KEY(owner,subject), UNIQUE(owner,profile),
        FOREIGN KEY(owner,profile) REFERENCES connection_profiles(owner,id)
      );
      CREATE TABLE IF NOT EXISTS provider_accounts (
        owner TEXT NOT NULL, provider TEXT NOT NULL, profile TEXT NOT NULL, email TEXT NOT NULL COLLATE NOCASE,
        PRIMARY KEY(owner,provider,email), UNIQUE(owner,profile),
        FOREIGN KEY(owner,profile) REFERENCES connection_profiles(owner,id)
      );
      CREATE TABLE IF NOT EXISTS primary_provider_identities (
        owner TEXT NOT NULL, provider TEXT NOT NULL, email TEXT NOT NULL, PRIMARY KEY(owner,provider)
      );
      CREATE TABLE IF NOT EXISTS provider_defaults (
        owner TEXT NOT NULL, provider TEXT NOT NULL, profile TEXT NOT NULL, PRIMARY KEY(owner,provider)
      );
      CREATE TABLE IF NOT EXISTS default_connection_profiles (
        owner TEXT PRIMARY KEY, profile TEXT NOT NULL,
        FOREIGN KEY(owner,profile) REFERENCES connection_profiles(owner,id)
      );
    `);
  }

  list(owner, provider) {
    if (provider !== undefined && !chatProviders.includes(provider)) throw new ProfileError(400,'Unknown chat provider.');
    const profiles = this.db.prepare(`SELECT p.id,COALESCE(a.email,g.email,p.label) AS label
      FROM connection_profiles p LEFT JOIN profile_google_accounts g ON p.owner=g.owner AND p.id=g.profile
      LEFT JOIN provider_accounts a ON p.owner=a.owner AND p.id=a.profile
      WHERE p.owner=? AND (a.provider=? OR (a.provider IS NULL AND (g.profile IS NULL OR ? IS NULL OR ?='gemini')))
      ORDER BY p.rowid`).all(owner,provider ?? null,provider ?? null,provider ?? null);
    const current = this.db.prepare('SELECT profile FROM default_connection_profiles WHERE owner=?').get(owner);
    const saved = provider && this.db.prepare('SELECT profile FROM provider_defaults WHERE owner=? AND provider=?').get(owner,provider);
    const selected = saved?.profile ?? current?.profile;
    const email = provider ? this.primaryEmail(owner,provider) : undefined;
    return {profiles:[{id:primaryProfile,label:'Primary',...(email && {email})}, ...profiles], selected:profiles.some(p=>p.id===selected) ? selected : primaryProfile};
  }

  primaryEmail(owner, provider) {
    return this.db.prepare('SELECT email FROM primary_provider_identities WHERE owner=? AND provider=?').get(owner,provider)?.email?.trim().toLowerCase();
  }

  observePrimary(owner, provider, email) {
    const normalized = typeof email === 'string' ? email.trim().toLowerCase() : '';
    if (normalized && normalized.length <= 254 && /^[^@\s]+@[^@\s]+$/.test(normalized))
      this.db.prepare('INSERT INTO primary_provider_identities VALUES(?,?,?) ON CONFLICT(owner,provider) DO UPDATE SET email=excluded.email WHERE email<>excluded.email')
        .run(owner,provider,normalized);
  }

  clearPrimary(owner, provider) {
    this.db.prepare('DELETE FROM primary_provider_identities WHERE owner=? AND provider=?').run(owner,provider);
  }

  binding(owner, profile) {
    const row = this.db.prepare('SELECT provider,email FROM provider_accounts WHERE owner=? AND profile=?').get(owner,profile);
    return row ? { provider: row.provider, email: row.email.trim().toLowerCase() } : undefined;
  }

  supportsProvider(owner, profile, provider) {
    if (!chatProviders.includes(provider)) return false;
    if (profile === primaryProfile) return true;
    const bound = this.binding(owner, profile);
    if (bound) return bound.provider === provider;
    const google = this.db.prepare('SELECT 1 FROM profile_google_accounts WHERE owner=? AND profile=?').get(owner, profile);
    if (google) return provider === 'gemini';
    return Boolean(this.db.prepare('SELECT 1 FROM connection_profiles WHERE owner=? AND id=?').get(owner, profile));
  }

  profileForProvider(owner, profile, provider) {
    if (!chatProviders.includes(provider)) throw new ProfileError(400,'Unknown chat provider.');
    if (profile && this.supportsProvider(owner, profile, provider)) return profile;
    return this.list(owner, provider).selected;
  }

  forProvider(owner, profile, provider) {
    const namespace = this.namespace(owner,profile);
    const bound = this.binding(owner,profile);
    if (bound && bound.provider !== provider) throw new ProfileError(409,'Choose an account for this provider.');
    return namespace;
  }

  addProvider(owner, provider, address) {
    if (!['codex','claude'].includes(provider)) throw new ProfileError(400,'Choose OpenAI or Claude.');
    const email = typeof address === 'string' ? address.trim().toLowerCase() : '';
    if (email.length > 254 || !/^[^@\s\p{C}]+@[^@\s\p{C}]+\.[^@\s\p{C}]+$/u.test(email))
      throw new ProfileError(400,'Enter the email you use with this provider.');
    this.db.exec('BEGIN IMMEDIATE');
    try {
      let row = this.db.prepare('SELECT profile AS id FROM provider_accounts WHERE owner=? AND provider=? AND email=?').get(owner,provider,email);
      if (!row) {
        if (this.db.prepare('SELECT count(*) AS n FROM connection_profiles WHERE owner=?').get(owner).n >= 15)
          throw new ProfileError(409,'This workspace has reached its account limit.');
        const id = randomUUID();
        this.db.prepare('INSERT INTO connection_profiles VALUES(?,?,?)').run(owner,id,id);
        this.db.prepare('INSERT INTO provider_accounts VALUES(?,?,?,?)').run(owner,provider,id,email);
        row = {id};
      }
      this.db.exec('COMMIT');
      return {...row,label:email,provider};
    } catch (error) { this.db.exec('ROLLBACK'); throw error; }
  }

  add(owner, value) {
    const label = typeof value === 'string' ? value.trim().normalize('NFC') : '';
    if (!label || [...label].length > 60 || /[\p{C}\p{Zl}\p{Zp}]/u.test(label))
      throw new ProfileError(400, 'Enter an account name of up to 60 characters.');
    const existing = this.list(owner).profiles;
    if (existing.some(p => p.label.toLowerCase() === label.toLowerCase()))
      throw new ProfileError(409, 'That account name is already in use.');
    if (this.db.prepare('SELECT count(*) AS n FROM connection_profiles WHERE owner=?').get(owner).n >= 15) throw new ProfileError(409, 'This workspace has reached its account profile limit.');
    const id = randomUUID();
    this.db.prepare('INSERT INTO connection_profiles(owner,id,label) VALUES(?,?,?)').run(owner,id,label);
    return {id,label};
  }

  connectGoogle(owner, {subject,email}) {
    if (workspaceFor(subject) === owner) return primaryProfile;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      let row = this.db.prepare('SELECT profile FROM profile_google_accounts WHERE owner=? AND subject=?').get(owner,subject);
      if (!row) {
        const id = randomUUID();
        if (this.db.prepare('SELECT count(*) AS n FROM connection_profiles WHERE owner=?').get(owner).n >= 15)
          throw new ProfileError(409, 'This workspace has reached its account profile limit.');
        this.db.prepare('INSERT INTO connection_profiles(owner,id,label) VALUES(?,?,?)').run(owner,id,id);
        this.db.prepare('INSERT INTO profile_google_accounts VALUES(?,?,?,?)').run(owner,subject,id,email);
        row = {profile:id};
      } else {
        this.db.prepare('UPDATE profile_google_accounts SET email=? WHERE owner=? AND subject=?').run(email,owner,subject);
      }
      this.db.exec('COMMIT');
      return row.profile;
    } catch (error) { this.db.exec('ROLLBACK'); throw error; }
  }

  namespace(owner, id) {
    if (id === primaryProfile) return owner;
    if (typeof id !== 'string' || !this.db.prepare('SELECT 1 FROM connection_profiles WHERE owner=? AND id=?').get(owner,id))
      throw new ProfileError(404, 'Account profile not found.');
    return 'kolmogor-ws-u-' + createHash('sha256').update('kolmogor/provider-profile\0' + owner + '\0' + id).digest('hex').slice(0,40);
  }

  select(owner, id, provider) {
    if (provider !== undefined) {
      if (!this.list(owner,provider).profiles.some(account=>account.id===id))
        throw new ProfileError(404,'Account is unavailable for this provider.');
      this.db.prepare('INSERT INTO provider_defaults VALUES(?,?,?) ON CONFLICT(owner,provider) DO UPDATE SET profile=excluded.profile')
        .run(owner,provider,id);
      return this.list(owner,provider);
    }
    if (this.binding(owner,id)) throw new ProfileError(409,'Choose a default for this provider.');
    this.namespace(owner,id);
    if (id === primaryProfile) this.db.prepare('DELETE FROM default_connection_profiles WHERE owner=?').run(owner);
    else this.db.prepare('INSERT INTO default_connection_profiles VALUES(?,?) ON CONFLICT(owner) DO UPDATE SET profile=excluded.profile').run(owner,id);
    return this.list(owner);
  }
}
