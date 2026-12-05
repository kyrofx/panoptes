import { createHash, createPublicKey, verify } from 'node:crypto';
import type { DeviceKeyBundle } from './validation.js';

// Public-key checks the server can do without any secret: a bundle's keyId must be derived from
// its three public keys and its Ed25519 self-signature must verify. This stops anyone from
// publishing a bundle under a key ID they don't own (the client checks both signatures again).
// Byte layout mirrors Panoptes/Security/Transcript.swift and DeviceIdentity.swift.

const ED25519_SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');

export class Transcript {
  private parts: Buffer[] = [];

  constructor(label: string) {
    this.appendString(label);
  }

  appendBytes(data: Buffer): this {
    const length = Buffer.alloc(4);
    length.writeUInt32BE(data.length);
    this.parts.push(length, data);
    return this;
  }

  appendString(value: string): this {
    return this.appendBytes(Buffer.from(value, 'utf8'));
  }

  /** UInt64 (and Int64 by bit pattern) as 8 big-endian bytes, itself length-prefixed. */
  appendUInt64(value: number | bigint): this {
    const bytes = Buffer.alloc(8);
    bytes.writeBigUInt64BE(BigInt.asUintN(64, BigInt(value)));
    return this.appendBytes(bytes);
  }

  bytes(): Buffer {
    return Buffer.concat(this.parts);
  }
}

export function deriveKeyId(kem: Buffer, mldsa65: Buffer, ed25519: Buffer): Buffer {
  const transcript = new Transcript('panoptes.v1.keyid').appendBytes(kem).appendBytes(mldsa65).appendBytes(ed25519);
  return createHash('sha256').update(transcript.bytes()).digest().subarray(0, 16);
}

export function bundleTranscript(bundle: Omit<DeviceKeyBundle, 'signature' | 'v'>): Buffer {
  return new Transcript('panoptes.v1.bundle')
    .appendUInt64(1)
    .appendString(bundle.userId)
    .appendBytes(Buffer.from(bundle.keyId, 'base64'))
    .appendBytes(Buffer.from(bundle.kem, 'base64'))
    .appendBytes(Buffer.from(bundle.mldsa65, 'base64'))
    .appendBytes(Buffer.from(bundle.ed25519, 'base64'))
    .appendUInt64(bundle.createdAt)
    .bytes();
}

/** keyId derivation and the Ed25519 half of the self-signature. */
export function verifyBundle(bundle: DeviceKeyBundle): boolean {
  const kem = Buffer.from(bundle.kem, 'base64');
  const mldsa = Buffer.from(bundle.mldsa65, 'base64');
  const ed = Buffer.from(bundle.ed25519, 'base64');
  if (!deriveKeyId(kem, mldsa, ed).equals(Buffer.from(bundle.keyId, 'base64'))) return false;
  try {
    const publicKey = createPublicKey({ key: Buffer.concat([ED25519_SPKI_PREFIX, ed]), format: 'der', type: 'spki' });
    return verify(null, bundleTranscript(bundle), publicKey, Buffer.from(bundle.signature.ed25519, 'base64'));
  } catch {
    return false;
  }
}
