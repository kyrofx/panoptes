import { randomBytes } from 'node:crypto';

/** Opaque identifier: prefix + 128 random bits, base64url. */
export function newId(prefix: string): string {
  return `${prefix}_${randomBytes(16).toString('base64url')}`;
}

/** Uniform random string over `alphabet` (rejection sampling, no modulo bias). */
export function randomString(length: number, alphabet: string): string {
  if (alphabet.length < 2 || alphabet.length > 256) throw new Error('bad alphabet');
  const limit = 256 - (256 % alphabet.length);
  let out = '';
  while (out.length < length) {
    const bytes = randomBytes(length * 2);
    for (const byte of bytes) {
      if (byte >= limit) continue;
      out += alphabet[byte % alphabet.length];
      if (out.length === length) break;
    }
  }
  return out;
}

/** docs/API.md: 6 characters from this alphabet (no 0/O, 1/I). About 30 bits; see invite limits. */
export const INVITE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
export const INVITE_LENGTH = 6;

export function newInviteCode(): string {
  return randomString(INVITE_LENGTH, INVITE_ALPHABET);
}

/**
 * Temporary link code: 22 base62 characters (about 131 bits). It is the only thing protecting
 * the link's ciphertext and access log entry from enumeration; the viewer accepts [A-Za-z0-9]+.
 */
export const SHARE_CODE_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
export const SHARE_CODE_LENGTH = 22;

export function newShareCode(): string {
  return randomString(SHARE_CODE_LENGTH, SHARE_CODE_ALPHABET);
}
