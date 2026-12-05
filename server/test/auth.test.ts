import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { after, before, describe, it } from 'node:test';
import { generateKeyPair } from 'jose';
import { loadConfig, ConfigError } from '../src/config.js';
import { AUDIENCE, CLIENT_ID, FakeIssuer, startHarness, upgradeStatus, type Harness } from './helpers.js';

function b64url(value: unknown): string {
  return Buffer.from(JSON.stringify(value)).toString('base64url');
}

describe('access token verification', () => {
  let h: Harness;
  before(async () => {
    // Each request below comes from its own client IP (X-Forwarded-For from the loopback
    // "proxy"), so the many deliberate failures don't trip the per-IP auth-failure limit.
    h = await startHarness({ CLIENT_IP_HEADER: 'x-forwarded-for' });
  });
  after(async () => {
    await h.close();
  });

  let ipCounter = 1;
  const get = (token: string | null, extra: Record<string, string> = {}) =>
    fetch(`${h.base}/v1/circles`, {
      headers: {
        'x-forwarded-for': `198.51.100.${ipCounter++ % 250}`,
        ...(token === null ? {} : { authorization: `Bearer ${token}` }),
        ...extra,
      },
    });

  it('accepts a valid Aegis access token', async () => {
    const response = await get(await h.issuer.token('alice'));
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), []);
  });

  it('rejects a missing or malformed Authorization header', async () => {
    const missing = await get(null);
    assert.equal(missing.status, 401);
    assert.match(missing.headers.get('www-authenticate') ?? '', /invalid_token/);
    assert.equal((await get('not-a-jwt')).status, 401);
    const basic = await fetch(`${h.base}/v1/circles`, { headers: { authorization: 'Basic abc', 'x-forwarded-for': '203.0.113.9' } });
    assert.equal(basic.status, 401);
  });

  it('rejects a token for another audience, including Aegis’s own account API', async () => {
    assert.equal((await get(await h.issuer.token('alice', { aud: 'https://other.example' }))).status, 401);
    assert.equal((await get(await h.issuer.token('alice', { aud: h.issuer.url }))).status, 401);
  });

  it('accepts an audience array that contains Panoptes', async () => {
    assert.equal((await get(await h.issuer.token('alice', { aud: [h.issuer.url, AUDIENCE] }))).status, 200);
  });

  it('rejects a token from another issuer', async () => {
    assert.equal((await get(await h.issuer.token('alice', { iss: 'https://evil.example' }))).status, 401);
    assert.equal((await get(await h.issuer.token('alice', { iss: `${h.issuer.url}/` }))).status, 401);
  });

  it('rejects an expired token and one not valid yet (beyond the leeway)', async () => {
    const now = Math.floor(Date.now() / 1000);
    assert.equal((await get(await h.issuer.token('alice', { iat: now - 7200, exp: now - 120 }))).status, 401);
    assert.equal((await get(await h.issuer.token('alice', { nbf: now + 300 }))).status, 401);
    // Within the 30 s leeway is fine.
    assert.equal((await get(await h.issuer.token('alice', { iat: now - 3600, exp: now - 5 }))).status, 200);
  });

  it('rejects a token that lives longer than OIDC_MAX_TOKEN_AGE_SECONDS', async () => {
    const now = Math.floor(Date.now() / 1000);
    assert.equal((await get(await h.issuer.token('alice', { iat: now - 2 * 86400, exp: now + 3600 }))).status, 401);
  });

  it('rejects an unknown or missing client_id, and accepts azp as a fallback', async () => {
    assert.equal((await get(await h.issuer.token('alice', { clientId: 'some-other-app' }))).status, 401);
    assert.equal((await get(await h.issuer.token('alice', { clientId: null }))).status, 401);
    assert.equal((await get(await h.issuer.token('alice', { clientId: null, azp: CLIENT_ID }))).status, 200);
    assert.equal((await get(await h.issuer.token('alice', { clientId: 'other-allowed-client' }))).status, 200);
  });

  it('rejects a token whose typ is not at+jwt (e.g. an ID token)', async () => {
    assert.equal((await get(await h.issuer.token('alice', { typ: 'JWT' }))).status, 401);
  });

  it('rejects HS256 tokens, even keyed with the public key material', async () => {
    const secret = new TextEncoder().encode(JSON.stringify(h.issuer.mainKey.publicJwk));
    const token = await h.issuer.token('alice', { alg: 'HS256', signingKey: secret });
    assert.equal((await get(token)).status, 401);
  });

  it('rejects alg none', async () => {
    const now = Math.floor(Date.now() / 1000);
    const header = b64url({ alg: 'none', typ: 'at+jwt', kid: h.issuer.mainKey.kid });
    const payload = b64url({ iss: h.issuer.url, aud: AUDIENCE, sub: 'alice', client_id: CLIENT_ID, iat: now, exp: now + 600 });
    assert.equal((await get(`${header}.${payload}.`)).status, 401);
    assert.equal((await get(`${header}.${payload}.AAAA`)).status, 401);
  });

  it('rejects an algorithm outside the allowlist even when its key is in the JWKS', async () => {
    const ecKey = await FakeIssuer.makeKey('ES256', 'ec-extra');
    h.issuer.addKey(ecKey);
    const token = await h.issuer.token('alice', { key: ecKey });
    assert.equal((await get(token)).status, 401);
  });

  it('rejects a token with a forged signature', async () => {
    const token = await h.issuer.token('alice');
    const [header, payload] = token.split('.');
    const tampered = b64url({ ...JSON.parse(Buffer.from(payload!, 'base64url').toString()), sub: 'mallory' });
    assert.equal((await get(`${header}.${tampered}.${token.split('.')[2]}`)).status, 401);
  });

  it('rejects a token signed by an unknown key and rate-limits JWKS refetches', async () => {
    const before = h.issuer.jwksFetches;
    for (let i = 0; i < 5; i++) {
      const { privateKey } = await generateKeyPair('RS256');
      const token = await h.issuer.token('alice', { kid: `unknown-${i}`, signingKey: privateKey });
      assert.equal((await get(token)).status, 401);
    }
    // One refetch for the first unknown kid at most; the rest fall inside the cooldown.
    assert.ok(h.issuer.jwksFetches - before <= 1, `JWKS fetched ${h.issuer.jwksFetches - before} times`);
  });

  it('rejects a subject that is not an Aegis user ID', async () => {
    assert.equal((await get(await h.issuer.token('alice/../bob'))).status, 401);
  });

  it('rejects a Panoptes-Key-Id that belongs to another user, and a malformed one', async () => {
    const bob = await h.user('bob-key-owner');
    await bob.setup();
    const alice = await h.issuer.token('alice-key-thief');
    assert.equal((await get(alice, { 'panoptes-key-id': bob.keyId })).status, 403);
    assert.equal((await get(alice, { 'panoptes-key-id': 'short' })).status, 400);
    // An unpublished key ID is accepted (the app sends it before publishing).
    assert.equal((await get(alice, { 'panoptes-key-id': crypto.randomBytes(16).toString('base64') })).status, 200);
  });

  it('authenticates the WebSocket upgrade before any socket exists', async () => {
    const url = `${h.base.replace('http', 'ws')}/v1/realtime`;
    assert.equal(await upgradeStatus(url, {}), 401);
    assert.equal(await upgradeStatus(url, { authorization: 'Bearer nope.nope.nope' }), 401);
    const badAud = await h.issuer.token('alice', { aud: 'https://other.example' });
    assert.equal(await upgradeStatus(url, { authorization: `Bearer ${badAud}` }), 401);
    const good = await h.issuer.token('alice');
    assert.equal(await upgradeStatus(url, { authorization: `Bearer ${good}`, origin: 'https://evil.example' }), 403);
    assert.equal(await upgradeStatus(url, { authorization: `Bearer ${good}` }), 101);
    assert.equal(await upgradeStatus(`${h.base.replace('http', 'ws')}/v1/other`, { authorization: `Bearer ${good}` }), 404);
  });
});

describe('signing key rotation', () => {
  it('refetches the JWKS for a new kid once the cooldown has passed', async () => {
    const h = await startHarness({}, { jwksCooldownMs: 0 });
    try {
      const get = async (token: string) =>
        (await fetch(`${h.base}/v1/circles`, { headers: { authorization: `Bearer ${token}` } })).status;
      assert.equal(await get(await h.issuer.token('alice')), 200);
      const fetchesBefore = h.issuer.jwksFetches;
      const rotated = await FakeIssuer.makeKey('RS256', 'rsa-rotated');
      h.issuer.addKey(rotated);
      assert.equal(await get(await h.issuer.token('alice', { key: rotated })), 200);
      assert.equal(h.issuer.jwksFetches - fetchesBefore, 1);
      // The refreshed set is cached: the same kid again costs no fetch.
      assert.equal(await get(await h.issuer.token('alice', { key: rotated })), 200);
      assert.equal(h.issuer.jwksFetches - fetchesBefore, 1);
    } finally {
      await h.close();
    }
  });
});

describe('repeated authentication failures', () => {
  it('throttles invalid tokens from an IP without locking out valid ones', async () => {
    const h = await startHarness();
    try {
      let status = 0;
      let failures = 0;
      for (; failures < 40 && status !== 429; failures++) {
        status = (await fetch(`${h.base}/v1/circles`, { headers: { authorization: 'Bearer a.b.c' } })).status;
      }
      assert.equal(status, 429);
      assert.equal(failures, 31, '30 failures are answered with 401, then 429');
      const throttled = await fetch(`${h.base}/v1/circles`, { headers: { authorization: 'Bearer a.b.c' } });
      assert.equal(throttled.status, 429);
      assert.ok(Number(throttled.headers.get('retry-after')) >= 1);
      // A valid token from the same address (carrier NAT, a shared proxy) still works.
      const valid = await fetch(`${h.base}/v1/circles`, { headers: { authorization: `Bearer ${await h.issuer.token('alice')}` } });
      assert.equal(valid.status, 200);
      const url = `${h.base.replace('http', 'ws')}/v1/realtime`;
      assert.equal(await upgradeStatus(url, { authorization: 'Bearer a.b.c' }), 429);
      assert.equal(await upgradeStatus(url, { authorization: `Bearer ${await h.issuer.token('alice')}` }), 101);
    } finally {
      await h.close();
    }
  });
});

describe('configuration', () => {
  const base = { OIDC_CLIENT_IDS: 'app' };

  it('refuses to start without a client allowlist', () => {
    assert.throws(() => loadConfig({}), ConfigError);
    assert.throws(() => loadConfig({ OIDC_CLIENT_IDS: ' , ' }), ConfigError);
  });

  it('refuses a plain-HTTP issuer that is not loopback', () => {
    assert.throws(() => loadConfig({ ...base, OIDC_ISSUER: 'http://auth.kyro.dog' }), ConfigError);
    assert.doesNotThrow(() => loadConfig({ ...base, OIDC_ISSUER: 'http://127.0.0.1:9000' }));
  });

  it('refuses symmetric or none algorithms', () => {
    assert.throws(() => loadConfig({ ...base, OIDC_ALGORITHMS: 'RS256,HS256' }), ConfigError);
    assert.throws(() => loadConfig({ ...base, OIDC_ALGORITHMS: 'none' }), ConfigError);
  });

  it('caps the clock tolerance at 60 s', () => {
    assert.throws(() => loadConfig({ ...base, OIDC_CLOCK_TOLERANCE_SECONDS: '300' }), ConfigError);
  });

  it('defaults to the production deployment and leaves APNs off when unset', () => {
    const config = loadConfig(base);
    assert.equal(config.port, 8080);
    assert.equal(config.databasePath, '/data/panoptes.db');
    assert.equal(config.oidc.issuer, 'https://auth.kyro.dog');
    assert.equal(config.oidc.audience, 'https://panoptes.kyro.dog');
    assert.deepEqual(config.oidc.algorithms, ['RS256']);
    assert.equal(config.apns, null);
    assert.match(config.apnsDisabledReason ?? '', /not set/);
    assert.equal(config.proxy.clientIpHeader, 'none');
  });

  it('disables APNs (without failing) when only part of it is configured', () => {
    const config = loadConfig({ ...base, APNS_KEY_ID: 'ABCDEFGHIJ' });
    assert.equal(config.apns, null);
    assert.match(config.apnsDisabledReason ?? '', /partly/);
  });
});
