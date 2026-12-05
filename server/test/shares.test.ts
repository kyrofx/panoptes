import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { after, before, describe, it } from 'node:test';
import { VIEWER_CSP } from '../src/routes/shares.js';
import { b64, freezeClock, PUBLIC_BASE, startHarness, VIEWER_DIR, type Harness, type TestUser } from './helpers.js';

const inMinutes = (minutes: number) => new Date(Date.now() + minutes * 60_000).toISOString();

describe('share links', () => {
  let h: Harness;
  let alice: TestUser;

  before(async () => {
    h = await startHarness();
    alice = await (await h.user('alice', 'Alice')).setup();
  });
  after(async () => {
    await h.close();
  });

  const codeOf = (url: string) => new URL(url).pathname.split('/').pop()!;

  it('creates a link with a long random code on the public origin', async () => {
    const share = await alice.api('POST', '/shares', { expiresAt: inMinutes(60) });
    assert.equal(share.status, 201);
    assert.match(share.body.url, new RegExp(`^${PUBLIC_BASE}/s/[A-Za-z0-9]{22}$`));
    assert.match(share.body.id, /^s_/);
    assert.ok(Date.parse(share.body.expiresAt) > Date.now());
    const listed = await alice.api('GET', '/shares');
    assert.deepEqual(listed.body, [share.body]);
  });

  it('refuses an expiry in the past or more than 7 days out', async () => {
    assert.equal((await alice.api('POST', '/shares', { expiresAt: inMinutes(-1) })).status, 400);
    assert.equal((await alice.api('POST', '/shares', { expiresAt: inMinutes(7 * 24 * 60 + 5) })).status, 400);
    assert.equal((await alice.api('POST', '/shares', { expiresAt: 'tomorrow' })).status, 400);
  });

  it('serves the viewer page from docs/ with the strict CSP and no referrer', async () => {
    const share = await alice.api('POST', '/shares', { expiresAt: inMinutes(60) });
    const response = await fetch(`${h.base}/s/${codeOf(share.body.url)}`);
    assert.equal(response.status, 200);
    assert.equal(response.headers.get('content-security-policy'), VIEWER_CSP);
    assert.equal(
      VIEWER_CSP,
      "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
    );
    assert.equal(response.headers.get('referrer-policy'), 'no-referrer');
    assert.equal(response.headers.get('x-frame-options'), 'DENY');
    assert.equal(response.headers.get('cache-control'), 'no-store');
    assert.match(response.headers.get('content-type') ?? '', /^text\/html/);
    assert.equal(await response.text(), fs.readFileSync(path.join(VIEWER_DIR, 'share-viewer.html'), 'utf8'));

    const js = await fetch(`${h.base}/share-viewer.js`);
    assert.match(js.headers.get('content-type') ?? '', /^text\/javascript/);
    assert.equal(await js.text(), fs.readFileSync(path.join(VIEWER_DIR, 'share-viewer.js'), 'utf8'));
    const css = await fetch(`${h.base}/share-viewer.css`);
    assert.match(css.headers.get('content-type') ?? '', /^text\/css/);
    assert.equal(js.headers.get('x-content-type-options'), 'nosniff');
  });

  it('answers 204 before the first upload, then the latest ciphertext, and logs the open', async () => {
    const share = await alice.api('POST', '/shares', { expiresAt: inMinutes(60) });
    const code = codeOf(share.body.url);
    const empty = await fetch(`${h.base}/s/${code}/location`);
    assert.equal(empty.status, 204);

    const upload = { nonce: b64(crypto.randomBytes(12)), ciphertext: b64(crypto.randomBytes(200)) };
    assert.equal((await alice.api('PUT', `/shares/${share.body.id}/location`, upload)).status, 204);
    const response = await fetch(`${h.base}/s/${code}/location`);
    assert.equal(response.status, 200);
    assert.equal(response.headers.get('cache-control'), 'no-store');
    assert.deepEqual(await response.json(), upload);

    const log = await alice.api('GET', '/access-log');
    const opened = log.body.filter((entry: { kind: string }) => entry.kind === 'link_opened');
    assert.equal(opened.length, 1, 'repeat opens within 10 minutes are logged once');
    assert.equal(opened[0].viewerName, 'Link viewer');
    assert.equal(opened[0].viewerId, undefined);
  });

  it('refuses oversized or malformed uploads', async () => {
    const share = await alice.api('POST', '/shares', { expiresAt: inMinutes(60) });
    const big = { nonce: b64(crypto.randomBytes(12)), ciphertext: b64(crypto.randomBytes(9000)) };
    assert.equal((await alice.api('PUT', `/shares/${share.body.id}/location`, big)).status, 400);
    const badNonce = { nonce: b64(crypto.randomBytes(8)), ciphertext: b64(crypto.randomBytes(32)) };
    assert.equal((await alice.api('PUT', `/shares/${share.body.id}/location`, badNonce)).status, 400);
  });

  it('stops serving a revoked link', async () => {
    const share = await alice.api('POST', '/shares', { expiresAt: inMinutes(60) });
    const code = codeOf(share.body.url);
    assert.equal((await alice.api('DELETE', `/shares/${share.body.id}`)).status, 204);
    assert.equal((await fetch(`${h.base}/s/${code}/location`)).status, 404);
    const upload = { nonce: b64(crypto.randomBytes(12)), ciphertext: b64(crypto.randomBytes(32)) };
    assert.equal((await alice.api('PUT', `/shares/${share.body.id}/location`, upload)).status, 404);
  });

  it('returns 404 for unknown or malformed codes', async () => {
    assert.equal((await fetch(`${h.base}/s/AAAAAAAAAAAAAAAAAAAAAA/location`)).status, 404);
    assert.equal((await fetch(`${h.base}/s/abc/location`)).status, 404);
    assert.equal((await fetch(`${h.base}/s/${'a'.repeat(80)}`)).status, 404);
    assert.equal((await fetch(`${h.base}/s/ab%2Fcd1234/location`)).status, 404);
  });

  it('serves robots.txt disallowing everything and no CORS headers anywhere', async () => {
    const robots = await fetch(`${h.base}/robots.txt`);
    assert.equal(await robots.text(), 'User-agent: *\nDisallow: /\n');
    const preflight = await fetch(`${h.base}/v1/circles`, {
      method: 'OPTIONS',
      headers: { origin: 'https://evil.example', 'access-control-request-method': 'GET' },
    });
    assert.equal(preflight.headers.get('access-control-allow-origin'), null);
    const health = await fetch(`${h.base}/healthz`);
    assert.deepEqual(await health.json(), { status: 'ok' });
    assert.equal(health.headers.get('access-control-allow-origin'), null);
    assert.match(health.headers.get('strict-transport-security') ?? '', /max-age=63072000/);
  });

  it('stops serving a link once it expires (runs last: freezes the clock)', async () => {
    const share = await alice.api('POST', '/shares', { expiresAt: inMinutes(5) });
    const code = codeOf(share.body.url);
    const upload = { nonce: b64(crypto.randomBytes(12)), ciphertext: b64(crypto.randomBytes(32)) };
    await alice.api('PUT', `/shares/${share.body.id}/location`, upload);
    assert.equal((await fetch(`${h.base}/s/${code}/location`)).status, 200);
    const advance = freezeClock(h);
    advance(6 * 60_000);
    assert.equal((await fetch(`${h.base}/s/${code}/location`)).status, 404);
    assert.ok(!(await alice.api('GET', '/shares')).body.some((entry: { id: string }) => entry.id === share.body.id));
  });
});
