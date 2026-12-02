import { createHash, randomUUID } from 'node:crypto';
import { workspaceFor } from './identity.mjs';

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
      CREATE TABLE IF NOT EXISTS default_connection_profiles (
        owner TEXT PRIMARY KEY, profile TEXT NOT NULL,
        FOREIGN KEY(owner,profile) REFERENCES connection_profiles(owner,id)
      );
    `);
  }

  list(owner) {
    const profiles = this.db.prepare(`SELECT p.id,COALESCE(g.email,p.label) AS label
      FROM connection_profiles p LEFT JOIN profile_google_accounts g ON p.owner=g.owner AND p.id=g.profile
      WHERE p.owner=? ORDER BY p.rowid`).all(owner);
    const current = this.db.prepare('SELECT profile FROM default_connection_profiles WHERE owner=?').get(owner);
    return {profiles:[{id:primaryProfile,label:'Primary'}, ...profiles], selected:current?.profile ?? primaryProfile};
  }

  add(owner, value) {
    const label = typeof value === 'string' ? value.trim().normalize('NFC') : '';
    if (!label || [...label].length > 60 || /[\p{C}\p{Zl}\p{Zp}]/u.test(label))
      throw new ProfileError(400, 'Enter an account name of up to 60 characters.');
    const existing = this.list(owner).profiles;
    if (existing.some(p => p.label.toLowerCase() === label.toLowerCase()))
      throw new ProfileError(409, 'That account name is already in use.');
    if (existing.length >= 16) throw new ProfileError(409, 'This workspace has reached its account profile limit.');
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

  select(owner, id) {
    this.namespace(owner,id);
    if (id === primaryProfile) this.db.prepare('DELETE FROM default_connection_profiles WHERE owner=?').run(owner);
    else this.db.prepare('INSERT INTO default_connection_profiles VALUES(?,?) ON CONFLICT(owner) DO UPDATE SET profile=excluded.profile').run(owner,id);
    return this.list(owner);
  }
}
