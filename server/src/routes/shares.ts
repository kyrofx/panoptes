import fs from 'node:fs';
import path from 'node:path';
import { Router, type Response } from 'express';
import { z } from 'zod';
import type { Context } from '../context.js';
import { badRequest, caller, conflict, HttpError, jsonBody, limitIp, limitUser, notFound, param, parse, takeOrThrow } from '../http.js';
import { newId, newShareCode } from '../ids.js';
import { base64Bytes, ID_RE, isoDate } from '../validation.js';
import { iso, recordAccess } from './common.js';

export const MAX_SHARE_MS = 7 * 24 * 3600_000;
const MAX_ACTIVE_SHARES = 20;
const MAX_SHARE_CIPHERTEXT = 8 * 1024;
const LINK_OPEN_DEDUPE_MS = 10 * 60_000;
/** Codes are generated as 22 base62 characters; the viewer accepts [A-Za-z0-9]+. */
const SHARE_CODE_RE = /^[A-Za-z0-9]{6,64}$/;

/** docs/API.md: the viewer page's policy. Anything that runs on it can read the link key. */
export const VIEWER_CSP =
  "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

const createBody = z.strictObject({ expiresAt: isoDate });
const locationBody = z.strictObject({ nonce: base64Bytes(12), ciphertext: base64Bytes(16, MAX_SHARE_CIPHERTEXT) });

interface ShareRow {
  id: string;
  code: string;
  created_at: number;
  expires_at: number;
}

function toWire(ctx: Context, row: ShareRow) {
  return { id: row.id, url: `${ctx.config.publicBaseUrl}/s/${row.code}`, createdAt: iso(row.created_at), expiresAt: iso(row.expires_at) };
}

/** Authenticated share management (mounted under /v1). */
export function shareRoutes(ctx: Context): Router {
  const router = Router();

  router.post('/shares', limitUser(ctx, 'share'), ...jsonBody('2kb'), (req, res) => {
    const me = caller(req);
    const { expiresAt } = parse(createBody, req.body);
    const now = ctx.now();
    if (expiresAt <= now || expiresAt > now + MAX_SHARE_MS) throw badRequest('A link can last up to 7 days.');
    const row = ctx.sql.tx(() => {
      const active = ctx.sql.get<{ n: number }>(
        'SELECT COUNT(*) AS n FROM shares WHERE user_id = ? AND expires_at > ?',
        me.sub,
        now,
      )!.n;
      if (active >= MAX_ACTIVE_SHARES) throw conflict('You have too many active links. Turn one off first.');
      const id = newId('s');
      for (let attempt = 0; attempt < 5; attempt++) {
        const code = newShareCode();
        if (ctx.sql.get('SELECT 1 FROM shares WHERE code = ?', code)) continue;
        ctx.sql.run(
          'INSERT INTO shares (id, user_id, code, created_at, expires_at) VALUES (?, ?, ?, ?, ?)',
          id,
          me.sub,
          code,
          now,
          expiresAt,
        );
        return { id, code, created_at: now, expires_at: expiresAt };
      }
      throw new HttpError(503, 'Couldn’t create a link. Try again.');
    });
    res.status(201).json(toWire(ctx, row));
  });

  router.put('/shares/:id/location', limitUser(ctx, 'shareLocation'), ...jsonBody('16kb'), (req, res) => {
    const me = caller(req);
    const id = param(req, 'id', ID_RE);
    const body = parse(locationBody, req.body);
    const result = ctx.sql.run(
      'UPDATE shares SET nonce = ?, ciphertext = ?, location_at = ? WHERE id = ? AND user_id = ? AND expires_at > ?',
      body.nonce,
      body.ciphertext,
      ctx.now(),
      id,
      me.sub,
      ctx.now(),
    );
    if (result.changes === 0) throw notFound('That link has expired or was turned off.');
    res.status(204).end();
  });

  router.get('/shares', (req, res) => {
    const me = caller(req);
    const rows = ctx.sql.all<ShareRow>(
      'SELECT id, code, created_at, expires_at FROM shares WHERE user_id = ? AND expires_at > ? ORDER BY created_at DESC',
      me.sub,
      ctx.now(),
    );
    res.json(rows.map((row) => toWire(ctx, row)));
  });

  router.delete('/shares/:id', limitUser(ctx, 'share'), (req, res) => {
    const me = caller(req);
    const id = param(req, 'id', ID_RE);
    ctx.sql.run('DELETE FROM shares WHERE id = ? AND user_id = ?', id, me.sub);
    res.status(204).end();
  });

  return router;
}

interface ViewerAssets {
  html: Buffer;
  js: Buffer;
  css: Buffer;
}

export function loadViewer(dir: string): ViewerAssets {
  return {
    html: fs.readFileSync(path.join(dir, 'share-viewer.html')),
    js: fs.readFileSync(path.join(dir, 'share-viewer.js')),
    css: fs.readFileSync(path.join(dir, 'share-viewer.css')),
  };
}

function sendAsset(res: Response, body: Buffer, type: string, cache: string): void {
  res.setHeader('Content-Type', type);
  res.setHeader('Cache-Control', cache);
  res.status(200).end(body);
}

/** Public, unauthenticated: the viewer page and the encrypted latest location of a link. */
export function viewerRoutes(ctx: Context, assets: ViewerAssets): Router {
  const router = Router();

  router.get('/share-viewer.js', limitIp(ctx, 'ipShareViewer'), (_req, res) => {
    sendAsset(res, assets.js, 'text/javascript; charset=utf-8', 'public, max-age=300');
  });

  router.get('/share-viewer.css', limitIp(ctx, 'ipShareViewer'), (_req, res) => {
    sendAsset(res, assets.css, 'text/css; charset=utf-8', 'public, max-age=300');
  });

  router.get('/s/:code', limitIp(ctx, 'ipShareViewer'), (req, res) => {
    param(req, 'code', SHARE_CODE_RE);
    res.setHeader('Content-Security-Policy', VIEWER_CSP);
    res.setHeader('X-Robots-Tag', 'noindex, nofollow');
    sendAsset(res, assets.html, 'text/html; charset=utf-8', 'no-store');
  });

  router.get('/s/:code/location', limitIp(ctx, 'ipShareViewer'), (req, res) => {
    const code = param(req, 'code', SHARE_CODE_RE);
    takeOrThrow(ctx, 'shareCodeReads', code);
    const now = ctx.now();
    const row = ctx.sql.get<{ id: string; user_id: string; nonce: string | null; ciphertext: string | null }>(
      'SELECT id, user_id, nonce, ciphertext FROM shares WHERE code = ? AND expires_at > ?',
      code,
      now,
    );
    if (!row) throw notFound('This link has expired or was turned off.');
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('X-Robots-Tag', 'noindex, nofollow');
    recordAccess(ctx, { ownerId: row.user_id, viewerId: null, kind: 'link_opened', refId: row.id, dedupeMs: LINK_OPEN_DEDUPE_MS, now });
    if (!row.nonce || !row.ciphertext) {
      // Nothing uploaded yet; the viewer keeps polling.
      res.status(204).end();
      return;
    }
    res.json({ nonce: row.nonce, ciphertext: row.ciphertext });
  });

  router.get('/robots.txt', (_req, res) => {
    sendAsset(res, Buffer.from('User-agent: *\nDisallow: /\n'), 'text/plain; charset=utf-8', 'public, max-age=86400');
  });

  return router;
}
