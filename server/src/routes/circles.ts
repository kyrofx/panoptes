import { Router } from 'express';
import { z } from 'zod';
import type { Context } from '../context.js';
import {
  badRequest,
  caller,
  conflict,
  forbidden,
  jsonBody,
  limitUser,
  notFound,
  param,
  parse,
  takeOrThrow,
  tooMany,
  HttpError,
} from '../http.js';
import { INVITE_ALPHABET, INVITE_LENGTH, newId, newInviteCode } from '../ids.js';
import { errorFields } from '../log.js';
import { MEMBER_FALLBACK_NAME } from '../profiles.js';
import { parseJsonArray } from '../sql.js';
import { circleName, ID_RE, USER_ID_RE } from '../validation.js';
import { iso, recordAccess } from './common.js';

export const MAX_CIRCLES_PER_USER = 25;
export const MAX_MEMBERS_PER_CIRCLE = 50;
export const MAX_ACTIVE_INVITES_PER_CIRCLE = 20;
export const INVITE_TTL_MS = 7 * 24 * 3600_000;
const VIEW_DEDUPE_MS = 15 * 60_000;
const INVITE_CODE_RE = new RegExp(`^[${INVITE_ALPHABET}]{${INVITE_LENGTH}}$`);

interface CircleRow {
  id: string;
  name: string;
  owner_id: string;
}
interface MemberRow {
  user_id: string;
  role: 'owner' | 'member';
  is_sharing: number;
}

interface MemberView {
  id: string;
  name: string;
  avatarURL: string | null;
  role: 'owner' | 'member';
  isSharing: boolean;
}

function membership(ctx: Context, circleId: string, userId: string): MemberRow | undefined {
  return ctx.sql.get<MemberRow>(
    'SELECT user_id, role, is_sharing FROM circle_members WHERE circle_id = ? AND user_id = ?',
    circleId,
    userId,
  );
}

/** The caller's membership, or 404 (non-members can't tell a circle exists). */
function requireMember(ctx: Context, circleId: string, userId: string): MemberRow {
  const row = membership(ctx, circleId, userId);
  if (!row) throw notFound('Circle not found.');
  return row;
}

async function memberViews(ctx: Context, circleId: string): Promise<{ circle: CircleRow; rows: MemberRow[]; members: MemberView[] } | null> {
  const circle = ctx.sql.get<CircleRow>('SELECT id, name, owner_id FROM circles WHERE id = ?', circleId);
  if (!circle) return null;
  const rows = ctx.sql.all<MemberRow>(
    'SELECT user_id, role, is_sharing FROM circle_members WHERE circle_id = ? ORDER BY joined_at, user_id',
    circleId,
  );
  const profiles = await ctx.profiles.getMany(rows.map((row) => row.user_id));
  const members = rows.map((row) => {
    const profile = profiles.get(row.user_id);
    return {
      id: row.user_id,
      name: profile?.name ?? MEMBER_FALLBACK_NAME,
      avatarURL: profile?.avatarURL ?? null,
      role: row.role,
      isSharing: row.is_sharing === 1,
    };
  });
  return { circle, rows, members };
}

/** SharingCircle as one member sees it (`isSharing` is the viewer's own state). */
export async function circleView(ctx: Context, circleId: string, viewerId: string) {
  const views = await memberViews(ctx, circleId);
  if (!views) return null;
  const mine = views.rows.find((row) => row.user_id === viewerId);
  return {
    id: views.circle.id,
    name: views.circle.name,
    ownerId: views.circle.owner_id,
    members: views.members,
    isSharing: mine ? mine.is_sharing === 1 : false,
  };
}

/** circle_updated to every member, each with their own isSharing. */
export function broadcastCircle(ctx: Context, circleId: string): void {
  void (async () => {
    const views = await memberViews(ctx, circleId);
    if (!views) return;
    for (const row of views.rows) {
      ctx.delivery.send([row.user_id], 'circle_updated', {
        id: views.circle.id,
        name: views.circle.name,
        ownerId: views.circle.owner_id,
        members: views.members,
        isSharing: row.is_sharing === 1,
      });
    }
  })().catch((error) => ctx.log.warn('circle broadcast failed', errorFields(error)));
}

function circleCount(ctx: Context, userId: string): number {
  return ctx.sql.get<{ n: number }>('SELECT COUNT(*) AS n FROM circle_members WHERE user_id = ?', userId)!.n;
}

const nameBody = z.strictObject({ name: circleName });
const sharingBody = z.strictObject({ enabled: z.boolean() });

export function circleRoutes(ctx: Context): Router {
  const router = Router();

  router.get('/circles', async (req, res) => {
    const me = caller(req);
    const ids = ctx.sql
      .all<{ id: string }>(
        `SELECT c.id FROM circles c JOIN circle_members m ON m.circle_id = c.id
         WHERE m.user_id = ? ORDER BY c.created_at, c.id`,
        me.sub,
      )
      .map((row) => row.id);
    const views = await Promise.all(ids.map((id) => circleView(ctx, id, me.sub)));
    res.json(views.filter(Boolean));
  });

  router.post('/circles', limitUser(ctx, 'circleCreate'), ...jsonBody('4kb'), async (req, res) => {
    const me = caller(req);
    const { name } = parse(nameBody, req.body, 'Give the circle a name of up to 64 characters.');
    const id = newId('c');
    const now = ctx.now();
    ctx.sql.tx(() => {
      if (circleCount(ctx, me.sub) >= MAX_CIRCLES_PER_USER) throw conflict('You’re in the maximum number of circles.');
      ctx.sql.run('INSERT INTO circles (id, name, owner_id, created_at) VALUES (?, ?, ?, ?)', id, name, me.sub, now);
      ctx.sql.run(
        "INSERT INTO circle_members (circle_id, user_id, role, is_sharing, joined_at) VALUES (?, ?, 'owner', 1, ?)",
        id,
        me.sub,
        now,
      );
    });
    broadcastCircle(ctx, id);
    res.status(201).json(await circleView(ctx, id, me.sub));
  });

  router.patch('/circles/:id', limitUser(ctx, 'circleWrite'), ...jsonBody('4kb'), async (req, res) => {
    const me = caller(req);
    const circleId = param(req, 'id', ID_RE);
    const member = requireMember(ctx, circleId, me.sub);
    if (member.role !== 'owner') throw forbidden('Only the circle’s owner can rename it.');
    const { name } = parse(nameBody, req.body, 'Give the circle a name of up to 64 characters.');
    ctx.sql.run('UPDATE circles SET name = ? WHERE id = ?', name, circleId);
    broadcastCircle(ctx, circleId);
    res.json(await circleView(ctx, circleId, me.sub));
  });

  router.post('/circles/:id/leave', limitUser(ctx, 'circleWrite'), (req, res) => {
    const me = caller(req);
    const circleId = param(req, 'id', ID_RE);
    const member = requireMember(ctx, circleId, me.sub);
    if (member.role === 'owner') {
      // docs/API.md: if the owner leaves, the circle is deleted.
      const everyone = ctx.relations.circleMembers(circleId);
      ctx.sql.run('DELETE FROM circles WHERE id = ?', circleId);
      ctx.delivery.send(everyone, 'circle_removed', { id: circleId });
    } else {
      ctx.sql.run('DELETE FROM circle_members WHERE circle_id = ? AND user_id = ?', circleId, me.sub);
      ctx.delivery.send([me.sub], 'circle_removed', { id: circleId });
      broadcastCircle(ctx, circleId);
    }
    res.status(204).end();
  });

  router.post('/circles/:id/invites', limitUser(ctx, 'inviteCreate'), (req, res) => {
    const me = caller(req);
    const circleId = param(req, 'id', ID_RE);
    requireMember(ctx, circleId, me.sub);
    const now = ctx.now();
    const expiresAt = now + INVITE_TTL_MS;
    const code = ctx.sql.tx(() => {
      const active = ctx.sql.get<{ n: number }>(
        'SELECT COUNT(*) AS n FROM invites WHERE circle_id = ? AND expires_at > ?',
        circleId,
        now,
      )!.n;
      if (active >= MAX_ACTIVE_INVITES_PER_CIRCLE) throw conflict('This circle has too many open invites. Try again later.');
      for (let attempt = 0; attempt < 8; attempt++) {
        const candidate = newInviteCode();
        const taken = ctx.sql.get('SELECT 1 FROM invites WHERE code = ?', candidate);
        if (taken) continue;
        ctx.sql.run(
          'INSERT INTO invites (code, circle_id, created_by, created_at, expires_at) VALUES (?, ?, ?, ?, ?)',
          candidate,
          circleId,
          me.sub,
          now,
          expiresAt,
        );
        return candidate;
      }
      throw new HttpError(503, 'Couldn’t create an invite. Try again.');
    });
    res.status(201).json({ code, url: `${ctx.config.inviteUrlBase}${code}`, circleId, expiresAt: iso(expiresAt) });
  });

  router.post('/invites/:code/accept', async (req, res) => {
    const me = caller(req);
    const ip = req.clientIp ?? 'unknown';
    // Codes are short (docs/API.md), so guessing is throttled hard: a few accepts a minute and
    // a small budget of failures per user and per IP.
    if (!ctx.limiter.peek('inviteFailures', me.sub) || !ctx.limiter.peek('ipInviteFailures', ip)) throw tooMany(600);
    takeOrThrow(ctx, 'inviteAccept', me.sub);
    const code = String(req.params.code ?? '').toUpperCase();
    const now = ctx.now();
    const invite = INVITE_CODE_RE.test(code)
      ? ctx.sql.get<{ circle_id: string }>('SELECT circle_id FROM invites WHERE code = ? AND expires_at > ?', code, now)
      : undefined;
    if (!invite) {
      ctx.limiter.take('inviteFailures', me.sub);
      ctx.limiter.take('ipInviteFailures', ip);
      throw notFound('That invite code isn’t valid or has expired.');
    }
    const joined = ctx.sql.tx(() => {
      if (membership(ctx, invite.circle_id, me.sub)) return false;
      const members = ctx.sql.get<{ n: number }>(
        'SELECT COUNT(*) AS n FROM circle_members WHERE circle_id = ?',
        invite.circle_id,
      )!.n;
      if (members >= MAX_MEMBERS_PER_CIRCLE) throw conflict('This circle is full.');
      if (circleCount(ctx, me.sub) >= MAX_CIRCLES_PER_USER) throw conflict('You’re in the maximum number of circles.');
      ctx.sql.run(
        "INSERT INTO circle_members (circle_id, user_id, role, is_sharing, joined_at) VALUES (?, ?, 'member', 1, ?)",
        invite.circle_id,
        me.sub,
        now,
      );
      return true;
    });
    if (joined) broadcastCircle(ctx, invite.circle_id);
    res.json(await circleView(ctx, invite.circle_id, me.sub));
  });

  router.delete('/circles/:id/members/:userId', limitUser(ctx, 'circleWrite'), (req, res) => {
    const me = caller(req);
    const circleId = param(req, 'id', ID_RE);
    const target = param(req, 'userId', USER_ID_RE);
    const member = requireMember(ctx, circleId, me.sub);
    if (member.role !== 'owner') throw forbidden('Only the circle’s owner can remove people.');
    if (target === me.sub) throw badRequest('Leave the circle instead of removing yourself.');
    const result = ctx.sql.run('DELETE FROM circle_members WHERE circle_id = ? AND user_id = ?', circleId, target);
    if (result.changes === 0) throw notFound('That person isn’t in this circle.');
    ctx.delivery.send([target], 'circle_removed', { id: circleId });
    broadcastCircle(ctx, circleId);
    res.status(204).end();
  });

  router.put('/circles/:id/sharing', limitUser(ctx, 'circleWrite'), ...jsonBody('1kb'), (req, res) => {
    const me = caller(req);
    const circleId = param(req, 'id', ID_RE);
    requireMember(ctx, circleId, me.sub);
    const { enabled } = parse(sharingBody, req.body);
    ctx.sql.run(
      'UPDATE circle_members SET is_sharing = ? WHERE circle_id = ? AND user_id = ?',
      enabled ? 1 : 0,
      circleId,
      me.sub,
    );
    broadcastCircle(ctx, circleId);
    res.status(204).end();
  });

  router.get('/circles/:id/locations', (req, res) => {
    const me = caller(req);
    const circleId = param(req, 'id', ID_RE);
    requireMember(ctx, circleId, me.sub);
    const members = ctx.sql.all<MemberRow>(
      'SELECT user_id, role, is_sharing FROM circle_members WHERE circle_id = ?',
      circleId,
    );
    const now = ctx.now();
    const result: Array<{ userId: string; sealed: unknown }> = [];
    for (const member of members) {
      const self = member.user_id === me.sub;
      // Paused members are left out, except that an SOS forwards to its contacts regardless.
      if (!self && member.is_sharing !== 1 && !ctx.relations.activeSosContacts(member.user_id).has(me.sub)) continue;
      const rows = ctx.sql.all<{ sealed: string; audience: string }>(
        'SELECT sealed, audience FROM locations WHERE user_id = ? ORDER BY updated_at DESC',
        member.user_id,
      );
      // Only a location that was addressed to the caller (docs/API.md: deliver only to `audience`).
      const row = rows.find((candidate) => self || parseJsonArray(candidate.audience).includes(me.sub));
      if (!row) continue;
      result.push({ userId: member.user_id, sealed: JSON.parse(row.sealed) });
      if (!self) {
        recordAccess(ctx, { ownerId: member.user_id, viewerId: me.sub, kind: 'viewed', circleId, dedupeMs: VIEW_DEDUPE_MS, now });
      }
    }
    res.json(result);
  });

  return router;
}
