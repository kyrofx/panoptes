import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import type { IncomingMessage } from 'node:http';
import { describe, it } from 'node:test';
import { ClientIpResolver } from '../src/ip.js';
import { LIMITS, RateLimiter } from '../src/ratelimit.js';
import { b64, makeCircle, startHarness } from './helpers.js';

const DEFAULT_TRUSTED = ['127.0.0.0/8', '::1/128', '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', 'fc00::/7'];

function request(remoteAddress: string, headers: Record<string, string | string[]> = {}): IncomingMessage {
  return { socket: { remoteAddress }, headers } as unknown as IncomingMessage;
}

describe('RateLimiter', () => {
  it('allows a burst, then refills at the configured rate', () => {
    let now = 0;
    const limiter = new RateLimiter(() => now);
    for (let i = 0; i < LIMITS.ping.capacity; i++) assert.ok(limiter.take('ping', 'u').ok);
    const denied = limiter.take('ping', 'u');
    assert.equal(denied.ok, false);
    assert.equal(denied.retryAfterSec, 6);
    assert.ok(limiter.take('ping', 'someone-else').ok, 'buckets are per key');
    now += 6_000;
    assert.ok(limiter.take('ping', 'u').ok);
    assert.equal(limiter.take('ping', 'u').ok, false);
  });

  it('peeks without consuming and sweeps buckets that have refilled', () => {
    let now = 0;
    const limiter = new RateLimiter(() => now);
    assert.ok(limiter.peek('sos', 'u'));
    for (let i = 0; i < LIMITS.sos.capacity; i++) limiter.take('sos', 'u');
    assert.equal(limiter.peek('sos', 'u'), false);
    assert.equal(limiter.size, 1);
    now += 10 * 60_000;
    limiter.sweep();
    assert.equal(limiter.size, 0);
  });
});

describe('ClientIpResolver', () => {
  it('uses the TCP peer when no header is configured, ignoring spoofed headers', () => {
    const resolver = new ClientIpResolver('none', DEFAULT_TRUSTED);
    assert.equal(resolver.resolve(request('127.0.0.1', { 'x-forwarded-for': '1.2.3.4', 'cf-connecting-ip': '1.2.3.4' })), '127.0.0.1');
    assert.equal(resolver.resolve(request('::ffff:203.0.113.7')), '203.0.113.7');
  });

  it('believes CF-Connecting-IP only from a trusted proxy', () => {
    const resolver = new ClientIpResolver('cf-connecting-ip', DEFAULT_TRUSTED);
    assert.equal(resolver.resolve(request('172.18.0.2', { 'cf-connecting-ip': '198.51.100.4' })), '198.51.100.4');
    assert.equal(resolver.resolve(request('203.0.113.9', { 'cf-connecting-ip': '198.51.100.4' })), '203.0.113.9');
    assert.equal(resolver.resolve(request('172.18.0.2', { 'cf-connecting-ip': 'not-an-ip' })), '172.18.0.2');
    assert.equal(resolver.resolve(request('172.18.0.2')), '172.18.0.2');
  });

  it('takes the right-most untrusted X-Forwarded-For hop', () => {
    const resolver = new ClientIpResolver('x-forwarded-for', DEFAULT_TRUSTED);
    // The client wrote 6.6.6.6 itself; 198.51.100.4 is what our proxy saw.
    assert.equal(resolver.resolve(request('10.0.0.5', { 'x-forwarded-for': '6.6.6.6, 198.51.100.4, 10.0.0.9' })), '198.51.100.4');
    assert.equal(resolver.resolve(request('10.0.0.5', { 'x-forwarded-for': 'garbage, 198.51.100.4' })), '198.51.100.4');
    assert.equal(resolver.resolve(request('10.0.0.5', { 'x-forwarded-for': '198.51.100.4, garbage' })), '10.0.0.5');
    assert.equal(resolver.resolve(request('203.0.113.9', { 'x-forwarded-for': '198.51.100.4' })), '203.0.113.9');
  });

  it('reports once when a proxy forwards client IPs that CLIENT_IP_HEADER=none ignores', () => {
    let reports = 0;
    const resolver = new ClientIpResolver('none', DEFAULT_TRUSTED, () => reports++);
    resolver.resolve(request('172.18.0.2'));
    resolver.resolve(request('203.0.113.9', { 'x-forwarded-for': '198.51.100.4' })); // not our proxy
    assert.equal(reports, 0);
    resolver.resolve(request('172.18.0.2', { 'x-forwarded-for': '198.51.100.4' }));
    resolver.resolve(request('172.18.0.2', { 'cf-connecting-ip': '198.51.100.4' }));
    assert.equal(reports, 1);

    let configured = 0;
    new ClientIpResolver('cf-connecting-ip', DEFAULT_TRUSTED, () => configured++).resolve(
      request('172.18.0.2', { 'cf-connecting-ip': '198.51.100.4' }),
    );
    assert.equal(configured, 0);
  });

  it('rejects a malformed TRUSTED_PROXIES entry', () => {
    assert.throws(() => new ClientIpResolver('none', ['10.0.0.0/33']));
    assert.throws(() => new ClientIpResolver('none', ['example.com']));
  });
});

describe('rate limits on the API', () => {
  it('throttles invite-code guessing per user and per IP', async () => {
    const h = await startHarness();
    try {
      const owner = await h.user('owner');
      const circleId = await makeCircle(owner);
      const invite = await owner.api('POST', `/circles/${circleId}/invites`);

      const guesser = await h.user('guesser');
      const statuses: number[] = [];
      for (let i = 0; i < 12; i++) statuses.push((await guesser.api('POST', `/invites/ABCDE${i % 10}/accept`)).status);
      assert.deepEqual(statuses.slice(0, 10), Array(10).fill(404));
      assert.equal(statuses[10], 429);
      const limited = await guesser.api('POST', `/invites/${invite.body.code}/accept`);
      assert.equal(limited.status, 429, 'even the right code is refused while throttled');
      assert.ok(Number(limited.headers.get('retry-after')) > 0);

      // Fresh accounts from the same IP share the per-IP failure budget (30).
      for (let user = 0; user < 2; user++) {
        const helper = await h.user(`helper${user}`);
        for (let i = 0; i < 10; i++) await helper.api('POST', `/invites/QQQQQ${i}/accept`);
      }
      const late = await h.user('late');
      assert.equal((await late.api('POST', `/invites/${invite.body.code}/accept`)).status, 429);
    } finally {
      await h.close();
    }
  });

  it('throttles the public viewer per IP', async () => {
    const h = await startHarness();
    try {
      const statuses = new Set<number>();
      for (let i = 0; i < LIMITS.ipShareViewer.capacity + 5; i++) {
        statuses.add((await fetch(`${h.base}/s/AAAAAAAAAAAAAAAAAAAAAA/location`)).status);
      }
      assert.ok(statuses.has(404));
      assert.ok(statuses.has(429));
    } finally {
      await h.close();
    }
  });

  it('throttles per-user actions and enforces body limits', async () => {
    const h = await startHarness();
    try {
      const alice = await (await h.user('alice')).setup();
      const bob = await (await h.user('bob')).setup();
      await makeCircle(alice, bob);
      let status = 0;
      for (let i = 0; i < LIMITS.ping.capacity + 1; i++) {
        status = (await alice.api('POST', '/pings', { to: { userId: 'bob' }, audience: ['bob'], sealed: alice.sealed('ping') })).status;
      }
      assert.equal(status, 429);

      const tooBig = await alice.api('POST', '/circles', { name: 'x'.repeat(10_000) });
      assert.equal(tooBig.status, 413);
      const notJson = await fetch(`${h.base}/v1/circles`, {
        method: 'POST',
        headers: { ...alice.headers(), 'content-type': 'text/plain' },
        body: 'name=x',
      });
      assert.equal(notJson.status, 415);
      const malformed = await fetch(`${h.base}/v1/circles`, {
        method: 'POST',
        headers: { ...alice.headers(), 'content-type': 'application/json' },
        body: '{"name":',
      });
      assert.equal(malformed.status, 400);
      assert.deepEqual(await malformed.json(), { error: 'Malformed JSON.' });

      const huge = { deviceId: alice.device.deviceId, audience: ['bob'], sealed: alice.sealed('location', { ciphertext: b64(crypto.randomBytes(60_000)) }) };
      assert.equal((await alice.api('POST', '/locations', huge)).status, 413);
    } finally {
      await h.close();
    }
  });
});
