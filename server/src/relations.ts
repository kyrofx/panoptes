import { parseJsonArray, type Sql } from './sql.js';

// Who may receive what. Every delivery decision in the server goes through these queries, and
// they are evaluated at delivery time, so leaving a circle or pausing sharing takes effect on
// the next message without any per-connection subscription state.
//
// The relationship that matters is circle co-membership. Safety contacts, trip watchers,
// check-in and SOS contacts are only honoured while they still share a circle with the user;
// otherwise anyone could name an arbitrary user ID as a "contact" to push alerts at them or to
// read their key bundles.

export class Relations {
  constructor(
    private readonly sql: Sql,
    private readonly now: () => number,
  ) {}

  isMember(circleId: string, userId: string): boolean {
    return Boolean(this.sql.get('SELECT 1 FROM circle_members WHERE circle_id = ? AND user_id = ?', circleId, userId));
  }

  circleMembers(circleId: string): string[] {
    return this.sql
      .all<{ user_id: string }>('SELECT user_id FROM circle_members WHERE circle_id = ? ORDER BY joined_at', circleId)
      .map((row) => row.user_id);
  }

  /** Everyone who shares at least one circle with `userId` (not including them). */
  coMembers(userId: string): Set<string> {
    const rows = this.sql.all<{ user_id: string }>(
      `SELECT DISTINCT b.user_id FROM circle_members a
       JOIN circle_members b ON a.circle_id = b.circle_id
       WHERE a.user_id = ? AND b.user_id <> a.user_id`,
      userId,
    );
    return new Set(rows.map((row) => row.user_id));
  }

  sharesCircle(a: string, b: string): boolean {
    if (a === b) return true;
    return Boolean(
      this.sql.get(
        `SELECT 1 FROM circle_members x JOIN circle_members y ON x.circle_id = y.circle_id
         WHERE x.user_id = ? AND y.user_id = ? LIMIT 1`,
        a,
        b,
      ),
    );
  }

  /** Members of every circle in which `userId` is sharing its location (not including them). */
  sharingAudience(userId: string): Set<string> {
    const rows = this.sql.all<{ user_id: string }>(
      `SELECT DISTINCT b.user_id FROM circle_members a
       JOIN circle_members b ON a.circle_id = b.circle_id
       WHERE a.user_id = ? AND a.is_sharing = 1 AND b.user_id <> a.user_id`,
      userId,
    );
    return new Set(rows.map((row) => row.user_id));
  }

  /** True if `from` shares its location with `to` in at least one circle. */
  isSharingWith(from: string, to: string): boolean {
    return Boolean(
      this.sql.get(
        `SELECT 1 FROM circle_members a JOIN circle_members b ON a.circle_id = b.circle_id
         WHERE a.user_id = ? AND a.is_sharing = 1 AND b.user_id = ? LIMIT 1`,
        from,
        to,
      ),
    );
  }

  /** Contacts of the user's active SOS, still limited to people who share a circle with them. */
  activeSosContacts(userId: string): Set<string> {
    const rows = this.sql.all<{ contacts: string }>(
      'SELECT contacts FROM sos WHERE user_id = ? AND ended_at IS NULL AND expires_at > ?',
      userId,
      this.now(),
    );
    if (rows.length === 0) return new Set();
    const co = this.coMembers(userId);
    const result = new Set<string>();
    for (const row of rows) for (const id of parseJsonArray(row.contacts)) if (co.has(id)) result.add(id);
    return result;
  }

  /** Who may receive the user's location: circles they share with, plus SOS contacts during an SOS. */
  locationRecipients(userId: string): Set<string> {
    const result = this.sharingAudience(userId);
    for (const id of this.activeSosContacts(userId)) result.add(id);
    return result;
  }

  /**
   * Safety contacts named by the app, limited to people who share a circle with the user.
   * An empty list means everyone the user shares with (docs/API.md, SafetyPreferences).
   */
  resolveContacts(userId: string, listed: readonly string[]): string[] {
    if (listed.length === 0) return [...this.sharingAudience(userId)];
    const co = this.coMembers(userId);
    return [...new Set(listed)].filter((id) => id !== userId && co.has(id));
  }

  /** Contacts from PUT /safety, resolved as above. */
  safetyContacts(userId: string): string[] {
    const row = this.sql.get<{ contacts: string }>('SELECT contacts FROM safety_prefs WHERE user_id = ?', userId);
    return this.resolveContacts(userId, row ? parseJsonArray(row.contacts) : []);
  }

  safetyPrefs(userId: string): { lowBattery: boolean; connectivity: boolean } | null {
    const row = this.sql.get<{ low_battery: number; connectivity: number }>(
      'SELECT low_battery, connectivity FROM safety_prefs WHERE user_id = ?',
      userId,
    );
    return row ? { lowBattery: row.low_battery === 1, connectivity: row.connectivity === 1 } : null;
  }

  /** Owner of a published key, or undefined. */
  keyOwner(keyId: string): string | undefined {
    return this.sql.get<{ user_id: string }>('SELECT user_id FROM key_bundles WHERE key_id = ?', keyId)?.user_id;
  }
}
