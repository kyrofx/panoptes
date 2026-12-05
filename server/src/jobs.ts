import type { Context } from './context.js';
import { errorFields } from './log.js';
import { sendSafetyAlert } from './routes/common.js';
import { deleteDevice } from './routes/devices.js';
import { announceKeysChanged } from './routes/keys.js';
import { parseJsonArray } from './sql.js';

// Server-side safety deadlines and data expiry. Both run on timers and take `now` so tests
// can drive them.

/** docs/API.md keeps the latest location only; anything older can't be decrypted anyway (epochs are kept 30 days). */
export const LOCATION_RETENTION_MS = 30 * 24 * 3600_000;
export const ACCESS_LOG_RETENTION_MS = 30 * 24 * 3600_000;
export const DEVICE_RETENTION_MS = 90 * 24 * 3600_000;
/** How long after the expected arrival the server raises trip_late if the phone hasn't. */
export const TRIP_LATE_GRACE_MS = 15 * 60_000;
/** Resolved SOS, check-ins and trips are kept this long, then deleted. */
const RESOLVED_RETENTION_MS = 3600_000;
/** An active trip this far past its expected arrival is abandoned and deleted. */
const TRIP_ABANDON_MS = 24 * 3600_000;

/** Missed check-ins, server-side trip_late, and connectivity (offline) alerts. */
export function runDeadlines(ctx: Context, now = ctx.now()): void {
  // Check-ins past their deadline without a confirmation.
  const missed = ctx.sql.all<{ id: string; user_id: string; contacts: string }>(
    "SELECT id, user_id, contacts FROM checkins WHERE status = 'active' AND deadline <= ?",
    now,
  );
  for (const checkIn of missed) {
    const claimed = ctx.sql.run(
      "UPDATE checkins SET status = 'missed', resolved_at = ? WHERE id = ? AND status = 'active'",
      now,
      checkIn.id,
    );
    if (claimed.changes === 0) continue;
    sendSafetyAlert(ctx, {
      kind: 'check_in_missed',
      userId: checkIn.user_id,
      refId: checkIn.id,
      recipients: ctx.relations.resolveContacts(checkIn.user_id, parseJsonArray(checkIn.contacts)),
    });
  }

  // Trips past their expected arrival (plus grace) with no late alert yet: the phone may be dead.
  const late = ctx.sql.all<{ id: string; user_id: string; recipients: string }>(
    "SELECT id, user_id, recipients FROM trips WHERE status = 'active' AND late_alerted = 0 AND expected_arrival <= ?",
    now - TRIP_LATE_GRACE_MS,
  );
  for (const trip of late) {
    ctx.sql.run('UPDATE trips SET late_alerted = 1 WHERE id = ?', trip.id);
    const co = ctx.relations.coMembers(trip.user_id);
    sendSafetyAlert(ctx, {
      kind: 'trip_late',
      userId: trip.user_id,
      refId: trip.id,
      recipients: parseJsonArray(trip.recipients).filter((id) => co.has(id)),
    });
  }

  // Connectivity alerts. The server can't see speed or battery (they are sealed), so it only
  // watches users who opted in and have an active trip or SOS, i.e. are expected to keep
  // reporting: if their phone reported during it and then went quiet for the timeout, alert.
  const quiet = ctx.sql.all<{ user_id: string }>(
    `SELECT a.user_id FROM activity a JOIN safety_prefs p ON p.user_id = a.user_id
     WHERE p.connectivity = 1 AND a.offline_alerted_at IS NULL AND a.last_report_at <= ?
       AND (EXISTS (SELECT 1 FROM trips t WHERE t.user_id = a.user_id AND t.status = 'active'
                    AND a.last_report_at >= t.started_at)
         OR EXISTS (SELECT 1 FROM sos s WHERE s.user_id = a.user_id AND s.ended_at IS NULL AND s.expires_at > ?
                    AND a.last_report_at >= s.started_at))`,
    now - ctx.config.connectivityTimeoutMs,
    now,
  );
  for (const row of quiet) {
    ctx.sql.run('UPDATE activity SET offline_alerted_at = ? WHERE user_id = ?', now, row.user_id);
    const recipients = new Set(ctx.relations.safetyContacts(row.user_id));
    for (const id of ctx.relations.activeSosContacts(row.user_id)) recipients.add(id);
    const co = ctx.relations.coMembers(row.user_id);
    for (const trip of ctx.sql.all<{ recipients: string }>(
      "SELECT recipients FROM trips WHERE user_id = ? AND status = 'active'",
      row.user_id,
    )) {
      for (const id of parseJsonArray(trip.recipients)) if (co.has(id)) recipients.add(id);
    }
    sendSafetyAlert(ctx, { kind: 'offline', userId: row.user_id, recipients: [...recipients] });
  }
}

/** Deletes everything past its retention. */
export function runCleanup(ctx: Context, now = ctx.now()): void {
  const sql = ctx.sql;

  // ETAs: tell recipients the share ended before forgetting who they were.
  for (const eta of sql.all<{ id: string; recipients: string }>('SELECT id, recipients FROM etas WHERE expires_at <= ?', now)) {
    sql.run('DELETE FROM etas WHERE id = ?', eta.id);
    ctx.delivery.send(parseJsonArray(eta.recipients), 'eta_ended', { id: eta.id });
  }

  // Devices not seen for 90 days, with their keys (so nobody keeps encrypting to them).
  for (const device of sql.all<{ user_id: string; device_id: string }>(
    'SELECT user_id, device_id FROM devices WHERE last_seen_at <= ?',
    now - DEVICE_RETENTION_MS,
  )) {
    if (deleteDevice(ctx, device.user_id, device.device_id)) announceKeysChanged(ctx, device.user_id, null);
  }
  for (const bundle of sql.all<{ key_id: string; user_id: string }>(
    'SELECT key_id, user_id FROM key_bundles WHERE updated_at <= ?',
    now - DEVICE_RETENTION_MS,
  )) {
    sql.run('DELETE FROM key_bundles WHERE key_id = ?', bundle.key_id);
    sql.run('DELETE FROM grant_recipients WHERE key_id = ?', bundle.key_id);
    announceKeysChanged(ctx, bundle.user_id, null);
  }

  sql.tx(() => {
    sql.run('DELETE FROM invites WHERE expires_at <= ?', now);
    sql.run('DELETE FROM grant_sets WHERE expires_at <= ?', now);
    sql.run('DELETE FROM locations WHERE updated_at <= ?', now - LOCATION_RETENTION_MS);
    sql.run('DELETE FROM sos WHERE expires_at <= ? OR (ended_at IS NOT NULL AND ended_at <= ?)', now, now - RESOLVED_RETENTION_MS);
    sql.run(
      "DELETE FROM checkins WHERE (status <> 'active' AND resolved_at <= ?) OR deadline <= ?",
      now - RESOLVED_RETENTION_MS,
      now - TRIP_ABANDON_MS,
    );
    sql.run(
      "DELETE FROM trips WHERE (status <> 'active' AND ended_at <= ?) OR (status = 'active' AND expected_arrival <= ?)",
      now - RESOLVED_RETENTION_MS,
      now - TRIP_ABANDON_MS,
    );
    sql.run('DELETE FROM activity WHERE last_report_at <= ?', now - LOCATION_RETENTION_MS);
    sql.run('DELETE FROM access_log WHERE created_at <= ?', now - ACCESS_LOG_RETENTION_MS);
    sql.run('DELETE FROM shares WHERE expires_at <= ?', now);
  });

  ctx.talk.prune();
  ctx.limiter.sweep();
}

export function startJobs(ctx: Context): () => void {
  const safely = (name: string, job: () => void) => () => {
    try {
      job();
    } catch (error) {
      ctx.log.error(`${name} job failed`, errorFields(error));
    }
  };
  const deadlines = setInterval(safely('deadlines', () => runDeadlines(ctx)), 15_000);
  const cleanup = setInterval(safely('cleanup', () => runCleanup(ctx)), 60_000);
  const talk = setInterval(safely('talk', () => ctx.talk.prune()), 5_000);
  for (const timer of [deadlines, cleanup, talk]) timer.unref();
  safely('cleanup', () => runCleanup(ctx))();
  return () => {
    clearInterval(deadlines);
    clearInterval(cleanup);
    clearInterval(talk);
  };
}
