import { Router } from 'express';
import { z } from 'zod';
import type { Context } from '../context.js';
import type { SafetyKind } from '../delivery.js';
import { badRequest, caller, jsonBody, limitUser, notFound, param, parse } from '../http.js';
import { newId } from '../ids.js';
import { ACCESS_LOG_RETENTION_MS } from '../jobs.js';
import { MEMBER_FALLBACK_NAME } from '../profiles.js';
import { parseJsonArray } from '../sql.js';
import { audience, ID_RE, isoDate, opaqueId, userList } from '../validation.js';
import { intersect, iso, optionalSealed, sendSafetyAlert } from './common.js';

export const SOS_TTL_MS = 24 * 3600_000;
export const MAX_CHECKIN_MS = 48 * 3600_000;
export const MAX_TRIP_MS = 7 * 24 * 3600_000;

const contacts = userList.max(100);

const safetyBody = z.strictObject({
  contacts,
  lowBatteryAlerts: z.boolean(),
  connectivityAlerts: z.boolean(),
});
const sosBody = z.strictObject({ contacts, audience, sealed: z.unknown().optional() });
const checkInBody = z.strictObject({ deadline: isoDate, contacts, tripId: opaqueId.nullish() });
const tripBody = z.strictObject({ expectedArrival: isoDate, watchers: contacts, audience, sealed: z.unknown().optional() });
const tripPatchBody = z.strictObject({ expectedArrival: isoDate });
const tripEventBody = z.strictObject({
  kind: z.enum(['deviation', 'stationary', 'late', 'arrived', 'ended']),
  audience,
  sealed: z.unknown().optional(),
});
const alertBody = z.strictObject({ kind: z.enum(['low_battery', 'crash']), audience, sealed: z.unknown().optional() });

const TRIP_EVENT_ALERTS: Record<z.infer<typeof tripEventBody>['kind'], SafetyKind> = {
  deviation: 'trip_deviation',
  stationary: 'trip_stationary',
  late: 'trip_late',
  arrived: 'trip_arrived',
  ended: 'trip_ended',
};

/** Stored recipients still sharing a circle with the user. */
function stillRelated(ctx: Context, userId: string, stored: string): string[] {
  const co = ctx.relations.coMembers(userId);
  return parseJsonArray(stored).filter((id) => co.has(id));
}

export function safetyRoutes(ctx: Context): Router {
  const router = Router();

  router.put('/safety', limitUser(ctx, 'safetyWrite'), ...jsonBody('16kb'), (req, res) => {
    const me = caller(req);
    const body = parse(safetyBody, req.body);
    ctx.sql.run(
      `INSERT INTO safety_prefs (user_id, contacts, low_battery, connectivity, updated_at) VALUES (?, ?, ?, ?, ?)
       ON CONFLICT (user_id) DO UPDATE SET contacts = excluded.contacts, low_battery = excluded.low_battery,
         connectivity = excluded.connectivity, updated_at = excluded.updated_at`,
      me.sub,
      JSON.stringify([...new Set(body.contacts)]),
      body.lowBatteryAlerts ? 1 : 0,
      body.connectivityAlerts ? 1 : 0,
      ctx.now(),
    );
    res.status(204).end();
  });

  // POST /sos: the alert always goes out; details only to contacts the phone could encrypt for.
  router.post('/sos', limitUser(ctx, 'sos'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const body = parse(sosBody, req.body);
    const sealed = optionalSealed(ctx, me, body.sealed, 'sos');
    const recipients = ctx.relations.resolveContacts(me.sub, body.contacts);
    const now = ctx.now();
    const id = newId('sos');
    ctx.sql.tx(() => {
      ctx.sql.run('UPDATE sos SET ended_at = ? WHERE user_id = ? AND ended_at IS NULL', now, me.sub);
      ctx.sql.run(
        'INSERT INTO sos (id, user_id, contacts, started_at, ended_at, expires_at) VALUES (?, ?, ?, ?, NULL, ?)',
        id,
        me.sub,
        JSON.stringify(recipients),
        now,
        now + SOS_TTL_MS,
      );
    });
    sendSafetyAlert(ctx, {
      kind: 'sos',
      userId: me.sub,
      refId: id,
      recipients,
      sealed,
      sealedAudience: intersect(body.audience, recipients, me.sub),
    });
    res.status(201).json({ id });
  });

  router.post('/sos/:id/end', limitUser(ctx, 'safetyWrite'), (req, res) => {
    const me = caller(req);
    const id = param(req, 'id', ID_RE);
    const row = ctx.sql.get<{ contacts: string; ended_at: number | null }>(
      'SELECT contacts, ended_at FROM sos WHERE id = ? AND user_id = ?',
      id,
      me.sub,
    );
    if (!row) throw notFound('SOS not found.');
    if (row.ended_at === null) {
      ctx.sql.run('UPDATE sos SET ended_at = ? WHERE id = ?', ctx.now(), id);
      sendSafetyAlert(ctx, { kind: 'sos_ended', userId: me.sub, refId: id, recipients: stillRelated(ctx, me.sub, row.contacts) });
    }
    res.status(204).end();
  });

  // POST /checkins: the deadline is plaintext so the server can raise check_in_missed (jobs.ts).
  router.post('/checkins', limitUser(ctx, 'safetyWrite'), ...jsonBody('16kb'), (req, res) => {
    const me = caller(req);
    const body = parse(checkInBody, req.body);
    const now = ctx.now();
    if (body.deadline <= now || body.deadline > now + MAX_CHECKIN_MS) {
      throw badRequest('Pick a check-in time within the next 48 hours.');
    }
    const tripId =
      body.tripId && ctx.sql.get('SELECT 1 FROM trips WHERE id = ? AND user_id = ?', body.tripId, me.sub) ? body.tripId : null;
    const id = newId('k');
    const listed = [...new Set(body.contacts)];
    ctx.sql.tx(() => {
      ctx.sql.run(
        "UPDATE checkins SET status = 'cancelled', resolved_at = ? WHERE user_id = ? AND status = 'active'",
        now,
        me.sub,
      );
      ctx.sql.run(
        `INSERT INTO checkins (id, user_id, deadline, contacts, trip_id, status, created_at, resolved_at)
         VALUES (?, ?, ?, ?, ?, 'active', ?, NULL)`,
        id,
        me.sub,
        body.deadline,
        JSON.stringify(listed),
        tripId,
        now,
      );
    });
    res.status(201).json({ id, deadline: iso(body.deadline), contacts: body.contacts, status: 'active' });
  });

  router.post('/checkins/:id/confirm', limitUser(ctx, 'safetyWrite'), (req, res) => {
    const me = caller(req);
    const id = param(req, 'id', ID_RE);
    const result = ctx.sql.run(
      "UPDATE checkins SET status = 'confirmed', resolved_at = ? WHERE id = ? AND user_id = ? AND status IN ('active', 'missed')",
      ctx.now(),
      id,
      me.sub,
    );
    if (result.changes === 0 && !ctx.sql.get('SELECT 1 FROM checkins WHERE id = ? AND user_id = ?', id, me.sub)) {
      throw notFound('Check-in not found.');
    }
    res.status(204).end();
  });

  // POST /trips: expectedArrival stays plaintext so the server can raise trip_late.
  router.post('/trips', limitUser(ctx, 'safetyWrite'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const body = parse(tripBody, req.body);
    const sealed = optionalSealed(ctx, me, body.sealed, 'trip');
    const now = ctx.now();
    if (body.expectedArrival < now - 3600_000 || body.expectedArrival > now + MAX_TRIP_MS) {
      throw badRequest('The expected arrival must be within the next 7 days.');
    }
    const recipients = ctx.relations.resolveContacts(me.sub, body.watchers);
    const id = newId('t');
    ctx.sql.tx(() => {
      ctx.sql.run(
        "UPDATE trips SET status = 'ended', ended_at = ? WHERE user_id = ? AND status = 'active'",
        now,
        me.sub,
      );
      ctx.sql.run(
        `INSERT INTO trips (id, user_id, expected_arrival, watchers, recipients, status, started_at, late_alerted, ended_at)
         VALUES (?, ?, ?, ?, ?, 'active', ?, 0, NULL)`,
        id,
        me.sub,
        body.expectedArrival,
        JSON.stringify(body.watchers),
        JSON.stringify(recipients),
        now,
      );
    });
    const wireTrip = {
      id,
      userId: me.sub,
      expectedArrival: iso(body.expectedArrival),
      watchers: body.watchers,
      status: 'active',
      startedAt: iso(now),
      ...(sealed ? { sealed } : {}),
    };
    const detailed = intersect(body.audience, recipients, me.sub);
    sendSafetyAlert(ctx, { kind: 'trip_started', userId: me.sub, refId: id, recipients, sealed, sealedAudience: detailed });
    // WireTrip requires `sealed`, so only watchers who can read it get the trip itself.
    if (sealed) ctx.delivery.send(detailed, 'trip', wireTrip);
    res.status(201).json(wireTrip);
  });

  router.patch('/trips/:id', limitUser(ctx, 'safetyWrite'), ...jsonBody('2kb'), (req, res) => {
    const me = caller(req);
    const id = param(req, 'id', ID_RE);
    const body = parse(tripPatchBody, req.body);
    const now = ctx.now();
    if (body.expectedArrival < now - 3600_000 || body.expectedArrival > now + MAX_TRIP_MS) {
      throw badRequest('The expected arrival must be within the next 7 days.');
    }
    const result = ctx.sql.run(
      "UPDATE trips SET expected_arrival = ?, late_alerted = 0 WHERE id = ? AND user_id = ? AND status = 'active'",
      body.expectedArrival,
      id,
      me.sub,
    );
    if (result.changes === 0) throw notFound('That trip has ended.');
    res.status(204).end();
  });

  router.post('/trips/:id/events', limitUser(ctx, 'safetyWrite'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const id = param(req, 'id', ID_RE);
    const body = parse(tripEventBody, req.body);
    const sealed = optionalSealed(ctx, me, body.sealed, 'trip_event');
    const trip = ctx.sql.get<{ recipients: string }>(
      "SELECT recipients FROM trips WHERE id = ? AND user_id = ? AND status = 'active'",
      id,
      me.sub,
    );
    if (!trip) throw notFound('That trip has ended.');
    const now = ctx.now();
    if (body.kind === 'late') ctx.sql.run('UPDATE trips SET late_alerted = 1 WHERE id = ?', id);
    if (body.kind === 'arrived' || body.kind === 'ended') {
      ctx.sql.run('UPDATE trips SET status = ?, ended_at = ? WHERE id = ?', body.kind, now, id);
    }
    const recipients = stillRelated(ctx, me.sub, trip.recipients);
    sendSafetyAlert(ctx, {
      kind: TRIP_EVENT_ALERTS[body.kind],
      userId: me.sub,
      refId: id,
      recipients,
      sealed,
      sealedAudience: intersect(body.audience, recipients, me.sub),
    });
    res.status(204).end();
  });

  // POST /alerts: low battery / crash, detected on the phone, to the caller's safety contacts.
  router.post('/alerts', limitUser(ctx, 'alert'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const body = parse(alertBody, req.body);
    const sealed = optionalSealed(ctx, me, body.sealed, 'alert');
    if (body.kind === 'low_battery' && ctx.relations.safetyPrefs(me.sub)?.lowBattery === false) {
      res.status(204).end();
      return;
    }
    const recipients = ctx.relations.safetyContacts(me.sub);
    sendSafetyAlert(ctx, {
      kind: body.kind,
      userId: me.sub,
      recipients,
      sealed,
      sealedAudience: intersect(body.audience, recipients, me.sub),
    });
    res.status(204).end();
  });

  // GET /access-log: newest first, last 30 days. Names come from Aegis.
  router.get('/access-log', async (req, res) => {
    const me = caller(req);
    const rows = ctx.sql.all<{
      id: string;
      viewer_id: string | null;
      kind: 'viewed' | 'link_opened' | 'requested';
      circle_id: string | null;
      created_at: number;
    }>(
      `SELECT id, viewer_id, kind, circle_id, created_at FROM access_log
       WHERE owner_id = ? AND created_at > ? ORDER BY created_at DESC LIMIT 200`,
      me.sub,
      ctx.now() - ACCESS_LOG_RETENTION_MS,
    );
    const profiles = await ctx.profiles.getMany(rows.flatMap((row) => (row.viewer_id ? [row.viewer_id] : [])));
    res.json(
      rows.map((row) => ({
        id: row.id,
        ...(row.viewer_id ? { viewerId: row.viewer_id } : {}),
        viewerName:
          row.kind === 'link_opened'
            ? 'Link viewer'
            : ((row.viewer_id ? profiles.get(row.viewer_id)?.name : null) ?? MEMBER_FALLBACK_NAME),
        kind: row.kind,
        ...(row.circle_id ? { circleId: row.circle_id } : {}),
        timestamp: iso(row.created_at),
      })),
    );
  });

  return router;
}
