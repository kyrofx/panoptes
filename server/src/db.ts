import fs from 'node:fs';
import path from 'node:path';
import Database from 'better-sqlite3';

export type DB = Database.Database;

// Schema migrations, applied in order and tracked with PRAGMA user_version.
// Append new entries; never edit one that has shipped.
//
// What is kept (docs/API.md): circles and memberships, invites, device registrations, public
// key bundles, grant sets (30 days), the latest sealed location per user and device (30 days),
// short-lived safety state (SOS, check-ins, trips, ETAs), the access log (30 days) and active
// share links. Pings, place events, requests, alerts and nearby tokens are relayed, not stored.
// Talk audio is buffered in memory for a minute.
const MIGRATIONS: string[] = [
  `
  CREATE TABLE circles (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    created_at INTEGER NOT NULL
  );

  CREATE TABLE circle_members (
    circle_id TEXT NOT NULL REFERENCES circles(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL,
    role TEXT NOT NULL CHECK (role IN ('owner', 'member')),
    is_sharing INTEGER NOT NULL DEFAULT 1,
    joined_at INTEGER NOT NULL,
    PRIMARY KEY (circle_id, user_id)
  );
  CREATE INDEX circle_members_user ON circle_members(user_id);

  CREATE TABLE invites (
    code TEXT PRIMARY KEY,
    circle_id TEXT NOT NULL REFERENCES circles(id) ON DELETE CASCADE,
    created_by TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
  );
  CREATE INDEX invites_circle ON invites(circle_id);
  CREATE INDEX invites_expiry ON invites(expires_at);

  CREATE TABLE devices (
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    name TEXT NOT NULL,
    model TEXT NOT NULL,
    platform TEXT NOT NULL,
    app_version TEXT NOT NULL,
    apns_token TEXT,
    ptt_token TEXT,
    apns_env TEXT NOT NULL,
    key_id TEXT,
    created_at INTEGER NOT NULL,
    last_seen_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, device_id)
  );
  CREATE INDEX devices_apns_token ON devices(apns_token);
  CREATE INDEX devices_ptt_token ON devices(ptt_token);
  CREATE INDEX devices_key ON devices(key_id);

  CREATE TABLE key_bundles (
    key_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    bundle TEXT NOT NULL,
    updated_at INTEGER NOT NULL
  );
  CREATE INDEX key_bundles_user ON key_bundles(user_id, device_id);

  CREATE TABLE grant_sets (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    from_user_id TEXT NOT NULL,
    from_key_id TEXT NOT NULL,
    epoch_id TEXT NOT NULL,
    body TEXT NOT NULL,
    expires_at INTEGER NOT NULL,
    UNIQUE (from_key_id, epoch_id)
  );
  CREATE INDEX grant_sets_expiry ON grant_sets(expires_at);

  CREATE TABLE grant_recipients (
    grant_id INTEGER NOT NULL REFERENCES grant_sets(id) ON DELETE CASCADE,
    key_id TEXT NOT NULL,
    PRIMARY KEY (key_id, grant_id)
  );
  CREATE INDEX grant_recipients_grant ON grant_recipients(grant_id);

  CREATE TABLE locations (
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    sealed TEXT NOT NULL,
    audience TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, device_id)
  );
  CREATE INDEX locations_updated ON locations(updated_at);

  CREATE TABLE safety_prefs (
    user_id TEXT PRIMARY KEY,
    contacts TEXT NOT NULL,
    low_battery INTEGER NOT NULL,
    connectivity INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  );

  CREATE TABLE etas (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    target TEXT NOT NULL,
    recipients TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
  );
  CREATE INDEX etas_expiry ON etas(expires_at);

  CREATE TABLE sos (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    contacts TEXT NOT NULL,
    started_at INTEGER NOT NULL,
    ended_at INTEGER,
    expires_at INTEGER NOT NULL
  );
  CREATE INDEX sos_user ON sos(user_id);

  CREATE TABLE checkins (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    deadline INTEGER NOT NULL,
    contacts TEXT NOT NULL,
    trip_id TEXT,
    status TEXT NOT NULL CHECK (status IN ('active', 'confirmed', 'missed', 'cancelled')),
    created_at INTEGER NOT NULL,
    resolved_at INTEGER
  );
  CREATE INDEX checkins_due ON checkins(status, deadline);

  CREATE TABLE trips (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    expected_arrival INTEGER NOT NULL,
    watchers TEXT NOT NULL,
    recipients TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('active', 'arrived', 'ended')),
    started_at INTEGER NOT NULL,
    late_alerted INTEGER NOT NULL DEFAULT 0,
    ended_at INTEGER
  );
  CREATE INDEX trips_user ON trips(user_id, status);

  CREATE TABLE activity (
    user_id TEXT PRIMARY KEY,
    last_report_at INTEGER NOT NULL,
    offline_alerted_at INTEGER
  );

  CREATE TABLE access_log (
    id TEXT PRIMARY KEY,
    owner_id TEXT NOT NULL,
    viewer_id TEXT,
    kind TEXT NOT NULL CHECK (kind IN ('viewed', 'link_opened', 'requested')),
    circle_id TEXT,
    ref_id TEXT,
    created_at INTEGER NOT NULL
  );
  CREATE INDEX access_log_owner ON access_log(owner_id, created_at);

  CREATE TABLE shares (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    code TEXT NOT NULL UNIQUE,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    nonce TEXT,
    ciphertext TEXT,
    location_at INTEGER
  );
  CREATE INDEX shares_user ON shares(user_id);
  CREATE INDEX shares_expiry ON shares(expires_at);
  `,
];

export function openDatabase(file: string): DB {
  if (file !== ':memory:') fs.mkdirSync(path.dirname(path.resolve(file)), { recursive: true });
  const db = new Database(file);
  db.pragma('journal_mode = WAL');
  db.pragma('synchronous = NORMAL');
  db.pragma('foreign_keys = ON');
  db.pragma('busy_timeout = 5000');
  // Deleted rows (expired locations, revoked links) are overwritten rather than left in free pages.
  db.pragma('secure_delete = ON');
  migrate(db);
  return db;
}

export function migrate(db: DB): void {
  const current = db.pragma('user_version', { simple: true }) as number;
  if (current > MIGRATIONS.length) {
    throw new Error(`Database schema version ${current} is newer than this server (${MIGRATIONS.length})`);
  }
  for (let version = current; version < MIGRATIONS.length; version++) {
    const apply = db.transaction(() => {
      db.exec(MIGRATIONS[version]!);
      db.pragma(`user_version = ${version + 1}`);
    });
    apply();
  }
}
