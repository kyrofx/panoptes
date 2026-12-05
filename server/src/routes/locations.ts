import { Router } from 'express';
import { z } from 'zod';
import type { Caller, Context } from '../context.js';
import { caller, jsonBody, limitUser, parse } from '../http.js';
import { audience, opaqueId } from '../validation.js';
import { intersect, sealedFrom } from './common.js';

/** Location rows kept per user (one per device). The oldest is replaced beyond this. */
export const MAX_LOCATION_DEVICES = 10;

const locationBody = z.object({
  deviceId: opaqueId,
  audience,
  sealed: z.unknown(),
});
const strictLocationBody = locationBody.strict();

const eventBody = z.strictObject({ audience, sealed: z.unknown() });

/**
 * Stores the caller's latest sealed location for one device and fans it out to every audience
 * member who may see it: members of circles where the caller is sharing, plus SOS contacts
 * while an SOS is active (even if sharing is paused). Used by POST /locations and the socket.
 */
export function reportLocation(ctx: Context, me: Caller, raw: unknown): void {
  const body = parse(strictLocationBody, raw);
  const sealed = sealedFrom(ctx, me, body.sealed, 'location');
  const recipients = intersect(body.audience, ctx.relations.locationRecipients(me.sub), me.sub);
  const now = ctx.now();
  const sealedJson = JSON.stringify(sealed);
  ctx.sql.tx(() => {
    const known = ctx.sql.get('SELECT 1 FROM locations WHERE user_id = ? AND device_id = ?', me.sub, body.deviceId);
    if (!known) {
      const count = ctx.sql.get<{ n: number }>('SELECT COUNT(*) AS n FROM locations WHERE user_id = ?', me.sub)!.n;
      if (count >= MAX_LOCATION_DEVICES) {
        ctx.sql.run(
          `DELETE FROM locations WHERE user_id = ? AND device_id = (
             SELECT device_id FROM locations WHERE user_id = ? ORDER BY updated_at LIMIT 1)`,
          me.sub,
          me.sub,
        );
      }
    }
    ctx.sql.run(
      `INSERT INTO locations (user_id, device_id, sealed, audience, updated_at) VALUES (?, ?, ?, ?, ?)
       ON CONFLICT (user_id, device_id) DO UPDATE SET sealed = excluded.sealed, audience = excluded.audience,
         updated_at = excluded.updated_at`,
      me.sub,
      body.deviceId,
      sealedJson,
      JSON.stringify(recipients),
      now,
    );
    ctx.sql.run('UPDATE devices SET last_seen_at = ? WHERE user_id = ? AND device_id = ?', now, me.sub, body.deviceId);
    ctx.sql.run(
      `INSERT INTO activity (user_id, last_report_at, offline_alerted_at) VALUES (?, ?, NULL)
       ON CONFLICT (user_id) DO UPDATE SET last_report_at = excluded.last_report_at, offline_alerted_at = NULL`,
      me.sub,
      now,
    );
  });
  ctx.delivery.send(recipients, 'location', { userId: me.sub, sealed }, { droppable: true });
}

export function locationRoutes(ctx: Context): Router {
  const router = Router();

  router.post('/locations', limitUser(ctx, 'locationWrite'), ...jsonBody('64kb'), (req, res) => {
    reportLocation(ctx, caller(req), req.body);
    res.status(204).end();
  });

  router.post('/events', limitUser(ctx, 'eventWrite'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const body = parse(eventBody, req.body);
    const sealed = sealedFrom(ctx, me, body.sealed, 'place_event');
    const recipients = intersect(body.audience, ctx.relations.locationRecipients(me.sub), me.sub);
    ctx.delivery.send(recipients, 'place_event', { userId: me.sub, sealed });
    res.status(204).end();
  });

  return router;
}
