import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { after, before, describe, it } from 'node:test';
import { bundleTranscript, deriveKeyId } from '../src/keys.js';
import { b64, makeCircle, makeIdentity, startHarness, type Harness, type TestUser } from './helpers.js';

function grantSet(from: TestUser, targets: string[], epochId = b64(crypto.randomBytes(16))) {
  return {
    v: 1,
    epochId,
    fromUserId: from.sub,
    fromKeyId: from.keyId,
    createdAt: Date.now(),
    audience: targets,
    grants: targets.map((to) => ({ to, enc: b64(crypto.randomBytes(1120)), ciphertext: b64(crypto.randomBytes(48)) })),
    signature: { ed25519: b64(crypto.randomBytes(64)), mldsa65: b64(crypto.randomBytes(3309)) },
  };
}

describe('key directory', () => {
  let h: Harness;
  let alice: TestUser;
  let bob: TestUser;
  let carol: TestUser;

  before(async () => {
    h = await startHarness();
    alice = await (await h.user('alice')).setup();
    bob = await (await h.user('bob')).setup();
    carol = await (await h.user('carol')).setup();
    await makeCircle(alice, bob);
  });
  after(async () => {
    await h.close();
  });

  it('returns bundles exactly as published, to the owner and circle members only', async () => {
    const both = await bob.api('GET', '/keys?userIds=alice,bob');
    assert.equal(both.status, 200);
    assert.equal(both.body.length, 2);
    assert.deepEqual(
      both.body.find((bundle: { userId: string }) => bundle.userId === 'alice'),
      alice.device.bundle,
    );
    assert.deepEqual((await carol.api('GET', '/keys?userIds=alice,bob')).body, []);
    assert.deepEqual((await carol.api('GET', '/keys?userIds=carol')).body, [carol.device.bundle]);
    assert.equal((await bob.api('GET', '/keys')).status, 400);
    assert.equal((await bob.api('GET', `/keys?userIds=${encodeURIComponent('a b')}`)).status, 400);
  });

  it('refuses a bundle for another user, with a wrong key ID, or with a bad signature', async () => {
    const device = crypto.randomUUID();
    const forBob = makeIdentity('bob');
    assert.equal((await alice.api('PUT', `/devices/${device}/keys`, forBob.bundle)).status, 403);

    const mine = makeIdentity('alice');
    const wrongKeyId = { ...mine.bundle, keyId: b64(crypto.randomBytes(16)) };
    assert.equal((await alice.api('PUT', `/devices/${device}/keys`, wrongKeyId)).status, 400);

    const signature = mine.bundle.signature as { ed25519: string; mldsa65: string };
    const flipped = Buffer.from(signature.ed25519, 'base64');
    flipped[0]! ^= 0xff;
    const badSignature = { ...mine.bundle, signature: { ...signature, ed25519: b64(flipped) } };
    assert.equal((await alice.api('PUT', `/devices/${device}/keys`, badSignature)).status, 400);

    // A signature over a different createdAt doesn't verify either.
    const replayed = { ...mine.bundle, createdAt: (mine.bundle.createdAt as number) + 1 };
    assert.equal((await alice.api('PUT', `/devices/${device}/keys`, replayed)).status, 400);

    const wrongSize = { ...mine.bundle, kem: b64(crypto.randomBytes(1215)) };
    assert.equal((await alice.api('PUT', `/devices/${device}/keys`, wrongSize)).status, 400);
    const extraField = { ...mine.bundle, note: 'hi' };
    assert.equal((await alice.api('PUT', `/devices/${device}/keys`, extraField)).status, 400);
  });

  it('announces keys_changed to circle members when a device publishes new keys', async () => {
    const [a, c] = await Promise.all([alice.connect(), carol.connect()]);
    try {
      const fresh = makeIdentity('bob', bob.device.deviceId);
      assert.equal((await bob.api('PUT', `/devices/${bob.device.deviceId}/keys`, fresh.bundle)).status, 204);
      assert.deepEqual(await a.next('keys_changed'), { userId: 'bob' });
      await c.none('keys_changed');
      // The old key on that device is gone; the new one replaces it.
      const keys = await alice.api('GET', '/keys?userIds=bob');
      assert.deepEqual(keys.body, [fresh.bundle]);
      bob.device = fresh;
    } finally {
      a.close();
      c.close();
    }
  });

  it('delivers a grant set to the addressed device over the socket and from storage', async () => {
    const b = await bob.connect();
    try {
      const set = grantSet(alice, [bob.keyId, alice.keyId]);
      assert.equal((await alice.api('POST', '/keys/grants', set)).status, 204);
      assert.deepEqual(await b.next('key_grant'), set);

      const stored = await bob.api('GET', '/keys/grants');
      assert.deepEqual(stored.body, [set]);
      // Without a Panoptes-Key-Id there is no device to look up.
      const anonymous = await fetch(`${h.base}/v1/keys/grants`, { headers: { authorization: `Bearer ${bob.token}` } });
      assert.deepEqual(await anonymous.json(), []);
      // Carol was not addressed.
      assert.deepEqual((await carol.api('GET', '/keys/grants')).body, []);

      // The first set for an epoch wins; a different body for the same epoch re-delivers the original.
      const conflicting = grantSet(alice, [bob.keyId], set.epochId);
      assert.equal((await alice.api('POST', '/keys/grants', conflicting)).status, 204);
      assert.deepEqual(await b.next('key_grant'), set);
      assert.deepEqual((await bob.api('GET', '/keys/grants')).body, [set]);
    } finally {
      b.close();
    }
  });

  it('does not store or deliver grants to devices outside the sender’s circles', async () => {
    const c = await carol.connect();
    try {
      assert.equal((await alice.api('POST', '/keys/grants', grantSet(alice, [carol.keyId]))).status, 204);
      await c.none('key_grant');
      assert.deepEqual((await carol.api('GET', '/keys/grants')).body, []);
      // Many unrelated targets in one set are refused outright.
      const strangers = Array.from({ length: 20 }, () => b64(crypto.randomBytes(16)));
      assert.equal((await alice.api('POST', '/keys/grants', grantSet(alice, strangers))).status, 400);
    } finally {
      c.close();
    }
  });

  it('refuses a grant set from someone else’s key or with a mismatched audience', async () => {
    const forged = { ...grantSet(alice, [bob.keyId]), fromUserId: 'bob' };
    assert.equal((await alice.api('POST', '/keys/grants', forged)).status, 403);
    const stolenKey = { ...grantSet(alice, [bob.keyId]), fromKeyId: bob.keyId };
    assert.equal((await alice.api('POST', '/keys/grants', stolenKey)).status, 403);
    const mismatched = { ...grantSet(alice, [bob.keyId]), audience: [alice.keyId] };
    assert.equal((await alice.api('POST', '/keys/grants', mismatched)).status, 400);
  });

  it('relays key_request to a related sender device at most once a minute per device pair', async () => {
    const a = await alice.connect();
    try {
      const epochId = b64(crypto.randomBytes(16));
      assert.equal((await bob.api('POST', '/keys/grants/request', { fromKeyId: alice.keyId, epochId })).status, 204);
      assert.deepEqual(await a.next('key_request'), { requesterUserId: 'bob', requesterKeyId: bob.keyId, epochId });
      assert.equal((await bob.api('POST', '/keys/grants/request', { fromKeyId: alice.keyId, epochId })).status, 204);
      await a.none('key_request');
      // Unrelated users get the same 204 and nothing is relayed.
      assert.equal((await carol.api('POST', '/keys/grants/request', { fromKeyId: alice.keyId, epochId })).status, 204);
      await a.none('key_request');
    } finally {
      a.close();
    }
  });

  it('requires a published device key to request grants', async () => {
    const dave = await h.user('dave');
    const response = await dave.api('POST', '/keys/grants/request', { fromKeyId: alice.keyId, epochId: b64(crypto.randomBytes(16)) });
    assert.equal(response.status, 400);
  });
});

describe('transcript layout', () => {
  // An independent encoding of Transcript.swift: each field is a 4-byte big-endian length
  // followed by its bytes; integers are 8 big-endian bytes; the label comes first.
  const field = (bytes: Buffer) => {
    const length = Buffer.alloc(4);
    length.writeUInt32BE(bytes.length);
    return Buffer.concat([length, bytes]);
  };
  const u64 = (value: number) => {
    const bytes = Buffer.alloc(8);
    bytes.writeBigUInt64BE(BigInt(value));
    return field(bytes);
  };

  it('derives the key ID like the app', () => {
    const kem = Buffer.alloc(1216, 1);
    const mldsa = Buffer.alloc(1952, 2);
    const ed = Buffer.alloc(32, 3);
    const expected = crypto
      .createHash('sha256')
      .update(Buffer.concat([field(Buffer.from('panoptes.v1.keyid')), field(kem), field(mldsa), field(ed)]))
      .digest()
      .subarray(0, 16);
    assert.deepEqual(deriveKeyId(kem, mldsa, ed), expected);
  });

  it('builds the bundle transcript like the app', () => {
    const keyId = Buffer.alloc(16, 9);
    const kem = Buffer.alloc(1216, 1);
    const mldsa = Buffer.alloc(1952, 2);
    const ed = Buffer.alloc(32, 3);
    const createdAt = 1_780_000_000_123;
    const expected = Buffer.concat([
      field(Buffer.from('panoptes.v1.bundle')),
      u64(1),
      field(Buffer.from('user_1')),
      field(keyId),
      field(kem),
      field(mldsa),
      field(ed),
      u64(createdAt),
    ]);
    const actual = bundleTranscript({
      userId: 'user_1',
      keyId: b64(keyId),
      kem: b64(kem),
      mldsa65: b64(mldsa),
      ed25519: b64(ed),
      createdAt,
    });
    assert.deepEqual(actual, expected);
  });
});
