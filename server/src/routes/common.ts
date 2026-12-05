import type { Caller, Context } from '../context.js';
import { SAFETY_BANNERS, URGENT_SAFETY, type SafetyKind } from '../delivery.js';
import { badRequest, forbidden, notFound, parse } from '../http.js';
import { newId } from '../ids.js';
import { sealedSchema, type Recipient, type SealedKind } from '../validation.js';

export function iso(ms: number): string {
  return new Date(ms).toISOString();
}

/**
 * Validates a Sealed envelope and checks it comes from the caller: `fromUserId` is the token's
 * subject and `fromKeyId` is one of the caller's published keys. Returns the envelope exactly
 * as received (same fields, same order, same values) for storage and forwarding.
 */
export function sealedFrom(ctx: Context, me: Caller, raw: unknown, kind: SealedKind): Record<string, unknown> {
  const sealed = parse(sealedSchema, raw, 'Invalid sealed message.');
  if (sealed.kind !== kind) throw badRequest(`Expected a sealed ${kind}.`);
  if (sealed.fromUserId !== me.sub) throw forbidden('The sealed message names a different sender.');
  if (ctx.relations.keyOwner(sealed.fromKeyId) !== me.sub) {
    throw forbidden('The sealed message names a device key this account hasn’t published.');
  }
  return raw as Record<string, unknown>;
}

/** Optional sealed details (safety endpoints send none when no contact has keys). */
export function optionalSealed(ctx: Context, me: Caller, raw: unknown, kind: SealedKind): Record<string, unknown> | null {
  if (raw === undefined || raw === null) return null;
  return sealedFrom(ctx, me, raw, kind);
}

/** `audience` ∩ `allowed`, without the sender. */
export function intersect(audience: readonly string[], allowed: Set<string> | readonly string[], sender: string): string[] {
  const allow = allowed instanceof Set ? allowed : new Set(allowed);
  return [...new Set(audience)].filter((id) => id !== sender && allow.has(id));
}

/**
 * Users a message to `to` may reach: the named user if they share a circle with the caller,
 * or the other members of a circle the caller belongs to.
 */
export function allowedFor(ctx: Context, me: Caller, to: Recipient): Set<string> {
  if (to.userId) {
    if (to.userId === me.sub) throw badRequest('You can’t send that to yourself.');
    if (!ctx.relations.sharesCircle(me.sub, to.userId)) throw notFound('That person isn’t in any of your circles.');
    return new Set([to.userId]);
  }
  if (to.circleId && ctx.relations.isMember(to.circleId, me.sub)) {
    return new Set(ctx.relations.circleMembers(to.circleId).filter((id) => id !== me.sub));
  }
  throw notFound('Circle not found.');
}

export interface SafetyAlertInput {
  kind: SafetyKind;
  /** The user the alert is about. */
  userId: string;
  refId?: string | null;
  recipients: readonly string[];
  /** Sealed details; only recipients in `sealedAudience` receive them. */
  sealed?: Record<string, unknown> | null;
  sealedAudience?: readonly string[];
}

/**
 * safety_alert to each recipient over the socket, plus a time-sensitive visible push. Everyone
 * allowed gets the alert; only those the sender could encrypt for get `sealed` (SECURITY.md 4.5:
 * "the server can say an SOS started").
 */
export function sendSafetyAlert(ctx: Context, input: SafetyAlertInput): string {
  const id = newId('a');
  const base: Record<string, unknown> = {
    id,
    kind: input.kind,
    userId: input.userId,
    ...(input.refId ? { refId: input.refId } : {}),
    timestamp: iso(ctx.now()),
  };
  const withDetails = new Set(input.sealed ? (input.sealedAudience ?? []) : []);
  const recipients = [...new Set(input.recipients)].filter((id) => id !== input.userId);
  const detailed = recipients.filter((id) => withDetails.has(id));
  const plain = recipients.filter((id) => !withDetails.has(id));
  if (detailed.length > 0) ctx.delivery.send(detailed, 'safety_alert', { ...base, sealed: input.sealed });
  if (plain.length > 0) ctx.delivery.send(plain, 'safety_alert', base);
  ctx.delivery.alert(recipients, {
    aboutUserId: input.userId,
    banner: SAFETY_BANNERS[input.kind],
    category: 'SAFETY_ALERT',
    timeSensitive: true,
    always: URGENT_SAFETY.has(input.kind),
    ttlSec: 24 * 3600,
  });
  return id;
}

export interface AccessInput {
  ownerId: string;
  viewerId: string | null;
  kind: 'viewed' | 'link_opened' | 'requested';
  circleId?: string | null;
  refId?: string | null;
  /** Skip if the same entry was written within this window. */
  dedupeMs?: number;
  now: number;
}

export function recordAccess(ctx: Context, input: AccessInput): void {
  const circleId = input.circleId ?? null;
  const refId = input.refId ?? null;
  if (input.dedupeMs) {
    const recent = ctx.sql.get(
      `SELECT 1 FROM access_log WHERE owner_id = ? AND viewer_id IS ? AND kind = ? AND circle_id IS ?
       AND ref_id IS ? AND created_at > ? LIMIT 1`,
      input.ownerId,
      input.viewerId,
      input.kind,
      circleId,
      refId,
      input.now - input.dedupeMs,
    );
    if (recent) return;
  }
  ctx.sql.run(
    'INSERT INTO access_log (id, owner_id, viewer_id, kind, circle_id, ref_id, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
    newId('l'),
    input.ownerId,
    input.viewerId,
    input.kind,
    circleId,
    refId,
    input.now,
  );
}
