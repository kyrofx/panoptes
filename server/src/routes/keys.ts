import { Router } from 'express';
import { z } from 'zod';
import type { Context } from '../context.js';
import { encode } from '../hub.js';
import { badRequest, caller, conflict, forbidden, jsonBody, limitUser, param, parse } from '../http.js';
import { verifyBundle } from '../keys.js';
import { deviceKeyBundleSchema, grantSetSchema, ID_RE, keyId, base64Bytes, USER_ID_RE } from '../validation.js';

export const MAX_DEVICES_PER_USER = 10;
export const GRANT_RETENTION_MS = 30 * 24 * 3600_000;
/** Grant sets kept per sender; older ones are dropped first. */
export const MAX_GRANT_SETS_PER_USER = 300;
/** Grants addressed to keys the sender has no relationship with (or unknown keys) tolerated per set. */
const MAX_UNRELATED_GRANTS = 16;
const MAX_KEY_QUERY_USERS = 100;

const grantRequestBody = z.strictObject({ fromKeyId: keyId, epochId: base64Bytes(16) });

/** keys_changed to everyone who shares a circle with `userId`, and to their own other devices. */
export function announceKeysChanged(ctx: Context, userId: string, exceptKeyId: string | null): void {
  const audience = ctx.relations.coMembers(userId);
  audience.add(userId);
  ctx.delivery.send(audience, 'keys_changed', { userId }, { exceptKeyId });
}

export function keyRoutes(ctx: Context): Router {
  const router = Router();

  // PUT /devices/{deviceId}/keys: publish (or replace) this device's public key bundle.
  router.put('/devices/:deviceId/keys', limitUser(ctx, 'keysPublish'), ...jsonBody('32kb'), (req, res) => {
    const me = caller(req);
    const deviceId = param(req, 'deviceId', ID_RE);
    const bundle = parse(deviceKeyBundleSchema, req.body, 'Invalid key bundle.');
    if (bundle.userId !== me.sub) throw forbidden('The key bundle names a different user.');
    if (!verifyBundle(bundle)) throw badRequest('The key bundle’s key ID or signature doesn’t verify.');
    const json = JSON.stringify(req.body);
    const now = ctx.now();

    const changed = ctx.sql.tx(() => {
      const existing = ctx.sql.get<{ user_id: string; device_id: string; bundle: string }>(
        'SELECT user_id, device_id, bundle FROM key_bundles WHERE key_id = ?',
        bundle.keyId,
      );
      if (existing && existing.user_id !== me.sub) throw conflict('That key ID is already registered.');
      if (existing && existing.device_id === deviceId && existing.bundle === json) {
        ctx.sql.run('UPDATE key_bundles SET updated_at = ? WHERE key_id = ?', now, bundle.keyId);
        return false;
      }
      const otherDevices = ctx.sql.get<{ n: number }>(
        'SELECT COUNT(DISTINCT device_id) AS n FROM key_bundles WHERE user_id = ? AND device_id <> ?',
        me.sub,
        deviceId,
      )!.n;
      if (!existing && otherDevices >= MAX_DEVICES_PER_USER) {
        throw conflict('This account has too many devices. Sign out on one you no longer use.');
      }
      const replaced = ctx.sql.all<{ key_id: string }>(
        'SELECT key_id FROM key_bundles WHERE user_id = ? AND device_id = ? AND key_id <> ?',
        me.sub,
        deviceId,
        bundle.keyId,
      );
      for (const row of replaced) {
        ctx.sql.run('DELETE FROM key_bundles WHERE key_id = ?', row.key_id);
        ctx.sql.run('DELETE FROM grant_recipients WHERE key_id = ?', row.key_id);
      }
      ctx.sql.run('DELETE FROM key_bundles WHERE key_id = ?', bundle.keyId);
      ctx.sql.run(
        'INSERT INTO key_bundles (key_id, user_id, device_id, bundle, updated_at) VALUES (?, ?, ?, ?, ?)',
        bundle.keyId,
        me.sub,
        deviceId,
        json,
        now,
      );
      ctx.sql.run('UPDATE devices SET key_id = ? WHERE user_id = ? AND device_id = ?', bundle.keyId, me.sub, deviceId);
      return true;
    });
    if (changed) announceKeysChanged(ctx, me.sub, bundle.keyId);
    res.status(204).end();
  });

  // GET /keys?userIds=a,b: bundles of the caller and of people who share a circle with them.
  router.get('/keys', limitUser(ctx, 'keysRead'), (req, res) => {
    const me = caller(req);
    const raw = req.query.userIds;
    if (typeof raw !== 'string') throw badRequest('Pass userIds as a comma-separated list.');
    const requested = [...new Set(raw.split(',').filter(Boolean))];
    if (requested.length > MAX_KEY_QUERY_USERS || requested.some((id) => !USER_ID_RE.test(id))) {
      throw badRequest('Invalid userIds.');
    }
    const related = ctx.relations.coMembers(me.sub);
    const allowed = requested.filter((id) => id === me.sub || related.has(id));
    const rows = ctx.sql.all<{ bundle: string }>(
      'SELECT bundle FROM key_bundles WHERE user_id IN (SELECT value FROM json_each(?)) ORDER BY user_id, updated_at',
      JSON.stringify(allowed),
    );
    res.json(rows.map((row) => JSON.parse(row.bundle)));
  });

  // POST /keys/grants: store a grant set and deliver it to every addressed device we may reach.
  router.post('/keys/grants', limitUser(ctx, 'grantPublish'), ...jsonBody('512kb'), (req, res) => {
    const me = caller(req);
    const set = parse(grantSetSchema, req.body, 'Invalid grant set.');
    if (set.fromUserId !== me.sub) throw forbidden('The grant set names a different sender.');
    if (ctx.relations.keyOwner(set.fromKeyId) !== me.sub) {
      throw forbidden('The grant set names a device key this account hasn’t published.');
    }
    const audienceSet = new Set(set.audience);
    const targets = new Set(set.grants.map((grant) => grant.to));
    if (audienceSet.size !== set.audience.length || targets.size !== set.grants.length || targets.size !== audienceSet.size) {
      throw badRequest('The grant set’s audience doesn’t match its grants.');
    }
    for (const target of targets) if (!audienceSet.has(target)) throw badRequest('The grant set’s audience doesn’t match its grants.');

    // Recipients: devices of the sender or of people who share a circle with the sender.
    const related = ctx.relations.coMembers(me.sub);
    const deliverTo: Array<{ keyId: string; owner: string }> = [];
    for (const target of targets) {
      const owner = ctx.relations.keyOwner(target);
      if (owner && (owner === me.sub || related.has(owner))) deliverTo.push({ keyId: target, owner });
    }
    if (targets.size - deliverTo.length > MAX_UNRELATED_GRANTS) {
      throw badRequest('The grant set addresses devices outside your circles.');
    }
    const now = ctx.now();
    const expiresAt = Math.min(set.createdAt, now) + GRANT_RETENTION_MS;
    if (deliverTo.length === 0 || expiresAt <= now) {
      res.status(204).end();
      return;
    }

    const body = ctx.sql.tx(() => {
      const existing = ctx.sql.get<{ id: number; body: string }>(
        'SELECT id, body FROM grant_sets WHERE from_key_id = ? AND epoch_id = ?',
        set.fromKeyId,
        set.epochId,
      );
      let grantId: number;
      let stored: string;
      if (existing) {
        // The first grant set for an epoch wins, as on the client; a re-publish re-delivers it.
        grantId = existing.id;
        stored = existing.body;
      } else {
        stored = JSON.stringify(req.body);
        grantId = Number(
          ctx.sql.run(
            'INSERT INTO grant_sets (from_user_id, from_key_id, epoch_id, body, expires_at) VALUES (?, ?, ?, ?, ?)',
            me.sub,
            set.fromKeyId,
            set.epochId,
            stored,
            expiresAt,
          ).lastInsertRowid,
        );
        ctx.sql.run(
          `DELETE FROM grant_sets WHERE from_user_id = ? AND id NOT IN (
             SELECT id FROM grant_sets WHERE from_user_id = ? ORDER BY id DESC LIMIT ?)`,
          me.sub,
          me.sub,
          MAX_GRANT_SETS_PER_USER,
        );
      }
      const storedTargets = new Set((JSON.parse(stored) as { audience: string[] }).audience);
      for (const target of deliverTo) {
        if (!storedTargets.has(target.keyId)) continue;
        ctx.sql.run('INSERT OR IGNORE INTO grant_recipients (grant_id, key_id) VALUES (?, ?)', grantId, target.keyId);
      }
      return stored;
    });

    const storedSet = JSON.parse(body) as { audience: string[] };
    const storedTargets = new Set(storedSet.audience);
    const message = encode('key_grant', storedSet);
    for (const target of deliverTo) {
      if (storedTargets.has(target.keyId)) ctx.hub.sendToKey(target.owner, target.keyId, message);
    }
    res.status(204).end();
  });

  // GET /keys/grants: grant sets addressed to the calling device.
  router.get('/keys/grants', limitUser(ctx, 'keysRead'), (req, res) => {
    const me = caller(req);
    if (!me.keyId || !me.keyPublished) {
      res.json([]);
      return;
    }
    const rows = ctx.sql.all<{ body: string }>(
      `SELECT g.body FROM grant_recipients r JOIN grant_sets g ON g.id = r.grant_id
       WHERE r.key_id = ? AND g.expires_at > ? ORDER BY g.id LIMIT 1000`,
      me.keyId,
      ctx.now(),
    );
    res.json(rows.map((row) => JSON.parse(row.body)));
  });

  // POST /keys/grants/request: ask a sender's device to re-send an epoch key.
  router.post('/keys/grants/request', limitUser(ctx, 'grantRequest'), ...jsonBody('2kb'), (req, res) => {
    const me = caller(req);
    const body = parse(grantRequestBody, req.body);
    if (!me.keyId || !me.keyPublished) throw badRequest('Publish this device’s keys first.');
    const owner = ctx.relations.keyOwner(body.fromKeyId);
    const allowed = owner !== undefined && (owner === me.sub || ctx.relations.sharesCircle(me.sub, owner));
    // At most one relayed request a minute per (requesting device, sender device); extras and
    // requests to unrelated devices are dropped without telling the caller.
    if (allowed && ctx.limiter.take('grantRequestPair', `${me.keyId}>${body.fromKeyId}`).ok) {
      ctx.hub.sendToKey(
        owner,
        body.fromKeyId,
        encode('key_request', { requesterUserId: me.sub, requesterKeyId: me.keyId, epochId: body.epochId }),
      );
    }
    res.status(204).end();
  });

  return router;
}
