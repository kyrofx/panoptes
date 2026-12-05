import { z } from 'zod';

// Input schemas. Every object is strict (unknown keys are rejected), every string and array is
// bounded, and binary fields are checked for their exact decoded size. Shapes follow the Swift
// client (Panoptes/Network/*.swift, Panoptes/Security/E2EEModels.swift).

/** Aegis user IDs are nanoid strings; the client percent-encodes anything outside this set. */
export const USER_ID_RE = /^[A-Za-z0-9_.-]{1,128}$/;
export const userId = z.string().regex(USER_ID_RE);

/** Server-issued IDs (circles, ETAs, trips, ...) and client device IDs (UUIDs). */
export const ID_RE = /^[A-Za-z0-9_-]{1,64}$/;
export const opaqueId = z.string().regex(ID_RE);

/** Talk session IDs are chosen by the client. */
export const SESSION_ID_RE = /^[A-Za-z0-9_-]{8,64}$/;
export const sessionId = z.string().regex(SESSION_ID_RE);

const BASE64_RE = /^[A-Za-z0-9+/]*={0,2}$/;

export function decodedLength(value: string): number {
  const padding = value.endsWith('==') ? 2 : value.endsWith('=') ? 1 : 0;
  return (value.length / 4) * 3 - padding;
}

export function isBase64(value: string): boolean {
  return value.length % 4 === 0 && BASE64_RE.test(value);
}

/** Standard base64 (with padding, as Swift's JSONEncoder writes it) of min..max bytes. */
export function base64Bytes(min: number, max = min) {
  const maxChars = Math.ceil(max / 3) * 4;
  return z
    .string()
    .max(maxChars)
    .refine((value) => {
      if (!isBase64(value)) return false;
      const length = decodedLength(value);
      return length >= min && length <= max;
    }, `must be base64 of ${min === max ? min : `${min}-${max}`} bytes`);
}

export const keyId = base64Bytes(16);

export const SEALED_KINDS = [
  'location',
  'place_event',
  'ping',
  'eta',
  'sos',
  'trip',
  'trip_event',
  'alert',
  'nearby_token',
  'talk_start',
] as const;
export type SealedKind = (typeof SEALED_KINDS)[number];

/** Largest sealed payload accepted (decoded ciphertext bytes). An SOS with emergency info is the biggest. */
export const MAX_SEALED_CIPHERTEXT = 32 * 1024;

const safeInt = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);

export const sealedSchema = z.strictObject({
  v: z.literal(1),
  kind: z.enum(SEALED_KINDS),
  fromUserId: userId,
  fromKeyId: keyId,
  epochId: base64Bytes(16),
  seq: safeInt,
  sentAt: safeInt,
  nonce: base64Bytes(12),
  ciphertext: base64Bytes(16, MAX_SEALED_CIPHERTEXT),
  signature: base64Bytes(64),
});
export type Sealed = z.infer<typeof sealedSchema>;

const hybridSignature = z.strictObject({
  ed25519: base64Bytes(64),
  mldsa65: base64Bytes(3309),
});

export const deviceKeyBundleSchema = z.strictObject({
  v: z.literal(1),
  userId,
  keyId,
  kem: base64Bytes(1216),
  mldsa65: base64Bytes(1952),
  ed25519: base64Bytes(32),
  createdAt: safeInt,
  signature: hybridSignature,
});
export type DeviceKeyBundle = z.infer<typeof deviceKeyBundleSchema>;

/** Most devices one grant set may address (every device of every recipient). */
export const MAX_GRANTS = 256;

export const grantSetSchema = z.strictObject({
  v: z.literal(1),
  epochId: base64Bytes(16),
  fromUserId: userId,
  fromKeyId: keyId,
  createdAt: safeInt,
  audience: z.array(keyId).min(1).max(MAX_GRANTS),
  grants: z
    .array(
      z.strictObject({
        to: keyId,
        enc: base64Bytes(1120),
        ciphertext: base64Bytes(48),
      }),
    )
    .min(1)
    .max(MAX_GRANTS),
  signature: hybridSignature,
});
export type GrantSet = z.infer<typeof grantSetSchema>;

/** Users named as recipients of one message. */
export const MAX_AUDIENCE = 500;
export const audience = z.array(userId).max(MAX_AUDIENCE);
export const userList = z.array(userId).max(MAX_AUDIENCE);

const ISO_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$/;

/** ISO 8601 date-time ("2026-12-04T19:11:42.123Z" or with an offset), as epoch milliseconds. */
export const isoDate = z
  .string()
  .max(40)
  .refine((value) => ISO_RE.test(value) && Number.isFinite(Date.parse(value)), 'must be an ISO 8601 date')
  .transform((value) => Date.parse(value));

export const recipientSchema = z
  .strictObject({
    userId: userId.nullish(),
    circleId: opaqueId.nullish(),
  })
  .refine((value) => Boolean(value.userId) !== Boolean(value.circleId), 'exactly one of userId and circleId');
export type Recipient = { userId?: string | null; circleId?: string | null };

export const circleName = z
  .string()
  .transform((value) => value.trim())
  .pipe(
    z
      .string()
      .min(1)
      .max(64)
      .refine((value) => !/[\u0000-\u001f\u007f]/.test(value), 'no control characters'),
  );

// Device registration (PUT /devices/{deviceId}).
const shortText = (max: number) =>
  z
    .string()
    .max(max)
    .refine((value) => !/[\u0000-\u001f\u007f]/.test(value), 'no control characters');

const pushToken = z.string().regex(/^[0-9a-fA-F]{32,200}$/);

export const deviceRegistrationSchema = z.strictObject({
  name: shortText(100),
  model: shortText(64),
  platform: z.string().regex(/^[a-z]{1,16}$/),
  appVersion: shortText(32),
  apnsToken: pushToken.nullish(),
  pttToken: pushToken.nullish(),
  apnsEnvironment: z.enum(['development', 'production']),
  keyId: keyId.nullish(),
});

export const travelMode = z.enum(['walking', 'driving', 'cycling', 'transit']);
