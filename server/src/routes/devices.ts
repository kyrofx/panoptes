import { Router } from 'express';
import type { Context } from '../context.js';
import { encode } from '../hub.js';
import { caller, forbidden, jsonBody, limitUser, notFound, param, parse } from '../http.js';
import { deviceRegistrationSchema, ID_RE } from '../validation.js';
import { iso } from './common.js';
import { announceKeysChanged, MAX_DEVICES_PER_USER } from './keys.js';

/** Removes a device with its key bundles and stored location. Returns true if keys were removed. */
export function deleteDevice(ctx: Context, userId: string, deviceId: string): boolean {
  return ctx.sql.tx(() => {
    ctx.sql.run('DELETE FROM devices WHERE user_id = ? AND device_id = ?', userId, deviceId);
    ctx.sql.run('DELETE FROM locations WHERE user_id = ? AND device_id = ?', userId, deviceId);
    const keys = ctx.sql.all<{ key_id: string }>(
      'SELECT key_id FROM key_bundles WHERE user_id = ? AND device_id = ?',
      userId,
      deviceId,
    );
    for (const key of keys) {
      ctx.sql.run('DELETE FROM key_bundles WHERE key_id = ?', key.key_id);
      ctx.sql.run('DELETE FROM grant_recipients WHERE key_id = ?', key.key_id);
    }
    return keys.length > 0;
  });
}

export function deviceRoutes(ctx: Context): Router {
  const router = Router();

  // PUT /devices/{deviceId}: register this device (name, push tokens, key ID) for the caller.
  router.put('/devices/:deviceId', limitUser(ctx, 'deviceWrite'), ...jsonBody('8kb'), (req, res) => {
    const me = caller(req);
    const deviceId = param(req, 'deviceId', ID_RE);
    const reg = parse(deviceRegistrationSchema, req.body, 'Invalid device registration.');
    if (reg.keyId) {
      const owner = ctx.relations.keyOwner(reg.keyId);
      if (owner !== undefined && owner !== me.sub) throw forbidden('That device key belongs to another account.');
    }
    const now = ctx.now();
    const apnsToken = reg.apnsToken ? reg.apnsToken.toLowerCase() : null;
    const pttToken = reg.pttToken ? reg.pttToken.toLowerCase() : null;

    const evicted = ctx.sql.tx(() => {
      let evictedId: string | null = null;
      const known = ctx.sql.get('SELECT 1 FROM devices WHERE user_id = ? AND device_id = ?', me.sub, deviceId);
      if (!known) {
        const count = ctx.sql.get<{ n: number }>('SELECT COUNT(*) AS n FROM devices WHERE user_id = ?', me.sub)!.n;
        if (count >= MAX_DEVICES_PER_USER) {
          evictedId =
            ctx.sql.get<{ device_id: string }>(
              'SELECT device_id FROM devices WHERE user_id = ? ORDER BY last_seen_at LIMIT 1',
              me.sub,
            )?.device_id ?? null;
        }
      }
      // A push token identifies one app install. If it was registered under another account
      // (sign-out, sign-in as someone else), that account must stop pushing to this phone.
      if (apnsToken) {
        ctx.sql.run(
          'UPDATE devices SET apns_token = NULL WHERE apns_token = ? AND NOT (user_id = ? AND device_id = ?)',
          apnsToken,
          me.sub,
          deviceId,
        );
      }
      if (pttToken) {
        ctx.sql.run(
          'UPDATE devices SET ptt_token = NULL WHERE ptt_token = ? AND NOT (user_id = ? AND device_id = ?)',
          pttToken,
          me.sub,
          deviceId,
        );
      }
      ctx.sql.run(
        `INSERT INTO devices (user_id, device_id, name, model, platform, app_version, apns_token, ptt_token,
           apns_env, key_id, created_at, last_seen_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT (user_id, device_id) DO UPDATE SET name = excluded.name, model = excluded.model,
           platform = excluded.platform, app_version = excluded.app_version, apns_token = excluded.apns_token,
           ptt_token = excluded.ptt_token, apns_env = excluded.apns_env, key_id = excluded.key_id,
           last_seen_at = excluded.last_seen_at`,
        me.sub,
        deviceId,
        reg.name,
        reg.model,
        reg.platform,
        reg.appVersion,
        apnsToken,
        pttToken,
        reg.apnsEnvironment,
        reg.keyId ?? null,
        now,
        now,
      );
      if (reg.keyId) ctx.sql.run('UPDATE key_bundles SET updated_at = ? WHERE key_id = ? AND user_id = ?', now, reg.keyId, me.sub);
      return evictedId;
    });
    if (evicted && deleteDevice(ctx, me.sub, evicted)) announceKeysChanged(ctx, me.sub, null);
    res.status(204).end();
  });

  // GET /devices: the caller's own devices with each one's latest sealed location.
  router.get('/devices', (req, res) => {
    const me = caller(req);
    const rows = ctx.sql.all<{ device_id: string; name: string; model: string; last_seen_at: number; sealed: string | null }>(
      `SELECT d.device_id, d.name, d.model, d.last_seen_at, l.sealed FROM devices d
       LEFT JOIN locations l ON l.user_id = d.user_id AND l.device_id = d.device_id
       WHERE d.user_id = ? ORDER BY d.created_at, d.device_id`,
      me.sub,
    );
    res.json(
      rows.map((row) => ({
        id: row.device_id,
        name: row.name,
        model: row.model,
        lastSeen: iso(row.last_seen_at),
        sealedLocation: row.sealed ? JSON.parse(row.sealed) : null,
      })),
    );
  });

  // POST /devices/{deviceId}/find: find_device to one of the caller's own devices.
  router.post('/devices/:deviceId/find', limitUser(ctx, 'findDevice'), (req, res) => {
    const me = caller(req);
    const deviceId = param(req, 'deviceId', ID_RE);
    const device = ctx.delivery.device(me.sub, deviceId);
    if (!device) throw notFound('Device not found.');
    if (device.key_id) ctx.hub.sendToKey(me.sub, device.key_id, encode('find_device', {}));
    ctx.delivery.silent([device], { type: 'find_device' }, 3600);
    res.status(204).end();
  });

  return router;
}
