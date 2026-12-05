import { Router } from 'express';
import { z } from 'zod';
import type { Context } from '../context.js';
import { badRequest, caller, conflict, jsonBody, limitUser, notFound, param, parse } from '../http.js';
import { newId } from '../ids.js';
import { parseJsonArray } from '../sql.js';
import { audience, ID_RE, recipientSchema, SESSION_ID_RE, userId, type Recipient } from '../validation.js';
import { allowedFor, intersect, iso, recordAccess, sealedFrom } from './common.js';

export const ETA_TTL_MS = 12 * 3600_000;
const MAX_ACTIVE_ETAS = 20;

const recipientBody = z.strictObject({ to: recipientSchema, audience, sealed: z.unknown() });
const audienceBody = z.strictObject({ audience, sealed: z.unknown() });
const requestBody = z.strictObject({ kind: z.enum(['location', 'eta']), userId });
const nearbyBody = z.strictObject({ toUserId: userId, audience, sealed: z.unknown() });

export function commsRoutes(ctx: Context): Router {
  const router = Router();

  // POST /pings: relay only, never stored.
  router.post('/pings', limitUser(ctx, 'ping'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const body = parse(recipientBody, req.body);
    const sealed = sealedFrom(ctx, me, body.sealed, 'ping');
    const recipients = intersect(body.audience, allowedFor(ctx, me, body.to), me.sub);
    const id = newId('p');
    ctx.delivery.send(recipients, 'ping', { id, fromUserId: me.sub, timestamp: iso(ctx.now()), sealed });
    ctx.delivery.alert(recipients, {
      aboutUserId: me.sub,
      banner: (name) => `${name} sent you a ping`,
      category: 'PING',
      extra: { pingId: id },
    });
    res.status(204).end();
  });

  // POST /requests: "where are you?" / "when will you get here?" (no content).
  router.post('/requests', limitUser(ctx, 'userRequest'), ...jsonBody('2kb'), (req, res) => {
    const me = caller(req);
    const body = parse(requestBody, req.body);
    allowedFor(ctx, me, { userId: body.userId });
    const now = ctx.now();
    const id = newId('r');
    ctx.delivery.send([body.userId], 'request', { id, kind: body.kind, fromUserId: me.sub, timestamp: iso(now) });
    recordAccess(ctx, { ownerId: body.userId, viewerId: me.sub, kind: 'requested', now });
    if (body.kind === 'location') {
      ctx.delivery.silent(ctx.delivery.devicesOf(body.userId), { type: 'location_request', userId: me.sub }, 300);
      ctx.delivery.alert([body.userId], {
        aboutUserId: me.sub,
        banner: (name) => `${name} asked where you are`,
        category: 'LOCATION_REQUEST',
      });
    } else {
      ctx.delivery.alert([body.userId], {
        aboutUserId: me.sub,
        banner: (name) => `${name} asked when you’ll arrive`,
        category: 'ETA_REQUEST',
      });
    }
    res.status(204).end();
  });

  // POST /etas: start sharing an ETA. Only routing state is kept (who received it), for
  // PATCH re-delivery and eta_ended.
  router.post('/etas', limitUser(ctx, 'eta'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const body = parse(recipientBody, req.body);
    const sealed = sealedFrom(ctx, me, body.sealed, 'eta');
    const target: Recipient = body.to.userId ? { userId: body.to.userId } : { circleId: body.to.circleId! };
    const recipients = intersect(body.audience, allowedFor(ctx, me, target), me.sub);
    const now = ctx.now();
    const id = newId('e');
    ctx.sql.tx(() => {
      const active = ctx.sql.get<{ n: number }>(
        'SELECT COUNT(*) AS n FROM etas WHERE user_id = ? AND expires_at > ?',
        me.sub,
        now,
      )!.n;
      if (active >= MAX_ACTIVE_ETAS) throw conflict('You’re sharing too many ETAs. End one first.');
      ctx.sql.run(
        'INSERT INTO etas (id, user_id, target, recipients, updated_at, expires_at) VALUES (?, ?, ?, ?, ?, ?)',
        id,
        me.sub,
        JSON.stringify(target),
        JSON.stringify(recipients),
        now,
        now + ETA_TTL_MS,
      );
    });
    ctx.delivery.send(recipients, 'eta', { id, userId: me.sub, updatedAt: iso(now), sealed });
    ctx.delivery.alert(recipients, {
      aboutUserId: me.sub,
      banner: (name) => `${name} shared an ETA with you`,
      category: 'ETA',
    });
    res.status(201).json({ id, updatedAt: iso(now) });
  });

  router.patch('/etas/:id', limitUser(ctx, 'eta'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const id = param(req, 'id', ID_RE);
    const now = ctx.now();
    const row = ctx.sql.get<{ target: string; recipients: string }>(
      'SELECT target, recipients FROM etas WHERE id = ? AND user_id = ? AND expires_at > ?',
      id,
      me.sub,
      now,
    );
    if (!row) throw notFound('That ETA has already ended.');
    const body = parse(audienceBody, req.body);
    const sealed = sealedFrom(ctx, me, body.sealed, 'eta');
    let allowed: Set<string>;
    try {
      allowed = allowedFor(ctx, me, JSON.parse(row.target) as Recipient);
    } catch {
      allowed = new Set();
    }
    const recipients = intersect(body.audience, allowed, me.sub);
    const everyone = [...new Set([...parseJsonArray(row.recipients), ...recipients])];
    ctx.sql.run(
      'UPDATE etas SET recipients = ?, updated_at = ?, expires_at = ? WHERE id = ?',
      JSON.stringify(everyone),
      now,
      now + ETA_TTL_MS,
      id,
    );
    ctx.delivery.send(recipients, 'eta', { id, userId: me.sub, updatedAt: iso(now), sealed });
    res.status(204).end();
  });

  router.delete('/etas/:id', limitUser(ctx, 'eta'), (req, res) => {
    const me = caller(req);
    const id = param(req, 'id', ID_RE);
    const row = ctx.sql.get<{ recipients: string }>('SELECT recipients FROM etas WHERE id = ? AND user_id = ?', id, me.sub);
    if (!row) throw notFound('That ETA has already ended.');
    ctx.sql.run('DELETE FROM etas WHERE id = ?', id);
    ctx.delivery.send(parseJsonArray(row.recipients), 'eta_ended', { id });
    res.status(204).end();
  });

  // POST /nearby/tokens: only between two people who share their location with each other.
  router.post('/nearby/tokens', limitUser(ctx, 'nearby'), ...jsonBody('64kb'), (req, res) => {
    const me = caller(req);
    const body = parse(nearbyBody, req.body);
    if (body.toUserId === me.sub) throw badRequest('You can’t send that to yourself.');
    allowedFor(ctx, me, { userId: body.toUserId });
    const sealed = sealedFrom(ctx, me, body.sealed, 'nearby_token');
    const mutual = ctx.relations.isSharingWith(me.sub, body.toUserId) && ctx.relations.isSharingWith(body.toUserId, me.sub);
    if (mutual && body.audience.includes(body.toUserId)) {
      ctx.delivery.send([body.toUserId], 'nearby_token', { fromUserId: me.sub, sealed });
    }
    res.status(204).end();
  });

  // GET /talk/{sessionId}/audio: buffered frames for the speaker or a recipient. Anyone else,
  // and any unknown or expired session, gets the same empty answer (docs/API.md: start null).
  router.get('/talk/:sessionId/audio', limitUser(ctx, 'talkRead'), (req, res) => {
    const me = caller(req);
    const sessionId = param(req, 'sessionId', SESSION_ID_RE);
    res.json(ctx.talk.read(me.sub, sessionId) ?? { start: null, frames: [] });
  });

  return router;
}
