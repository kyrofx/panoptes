import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { afterEach, describe, it } from 'node:test';
import { runCleanup, runDeadlines } from '../src/jobs.js';
import { b64, freezeClock, makeCircle, startHarness, type Harness, type TestUser } from './helpers.js';

const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;

interface World {
  h: Harness;
  alice: TestUser;
  bob: TestUser;
  circleId: string;
  advance: (ms: number) => void;
  /** Server time as an ISO string, `minutes` from now. */
  at: (minutes: number) => string;
}

let current: Harness | null = null;

async function world(): Promise<World> {
  const h = await startHarness();
  current = h;
  const advance = freezeClock(h);
  const alice = await (await h.user('alice', 'Alice')).setup({ apnsToken: crypto.randomBytes(32).toString('hex') });
  const bob = await (await h.user('bob', 'Bob')).setup({ apnsToken: crypto.randomBytes(32).toString('hex') });
  const circleId = await makeCircle(alice, bob);
  return { h, alice, bob, circleId, advance, at: (minutes) => new Date(h.clock.now + minutes * MINUTE).toISOString() };
}

const count = (h: Harness, table: string) => h.server.ctx.sql.get<{ n: number }>(`SELECT COUNT(*) AS n FROM ${table}`)!.n;

afterEach(async () => {
  await current?.close();
  current = null;
});

describe('safety deadlines', () => {
  it('raises check_in_missed once, with a push that names only the person', async () => {
    const { h, alice, bob, advance, at } = await world();
    const b = await bob.connect();
    try {
      const checkIn = await alice.api('POST', '/checkins', { deadline: at(10), contacts: ['bob'] });
      assert.equal(checkIn.status, 201);
      runDeadlines(h.server.ctx);
      await b.none('safety_alert', 50);

      advance(11 * MINUTE);
      h.push.sent = [];
      runDeadlines(h.server.ctx);
      const alert = await b.next('safety_alert');
      assert.equal(alert.kind, 'check_in_missed');
      assert.equal(alert.userId, 'alice');
      assert.equal(alert.refId, checkIn.body.id);
      assert.equal(alert.sealed, undefined);

      // Urgent: pushed even though bob's app has a live socket.
      const push = await h.push.waitFor((p) => p.type === 'alert');
      assert.deepEqual(push.payload, {
        aps: {
          alert: { body: 'Alice missed a check-in' },
          sound: 'default',
          category: 'SAFETY_ALERT',
          'interruption-level': 'time-sensitive',
        },
        userId: 'alice',
      });

      runDeadlines(h.server.ctx);
      await b.none('safety_alert', 50);
      // Confirming late still works and stops nothing else.
      assert.equal((await alice.api('POST', `/checkins/${checkIn.body.id}/confirm`)).status, 204);
    } finally {
      b.close();
    }
  });

  it('does not raise a confirmed check-in', async () => {
    const { h, alice, bob, advance, at } = await world();
    const b = await bob.connect();
    try {
      const checkIn = await alice.api('POST', '/checkins', { deadline: at(10), contacts: ['bob'] });
      await alice.api('POST', `/checkins/${checkIn.body.id}/confirm`);
      advance(11 * MINUTE);
      runDeadlines(h.server.ctx);
      await b.none('safety_alert', 50);
    } finally {
      b.close();
    }
  });

  it('raises trip_late on the server when the phone has gone quiet', async () => {
    const { h, alice, bob, advance, at } = await world();
    const b = await bob.connect();
    try {
      const trip = await alice.api('POST', '/trips', { expectedArrival: at(20), watchers: ['bob'], audience: ['bob'], sealed: alice.sealed('trip') });
      assert.equal(trip.status, 201);
      assert.equal((await b.next('safety_alert')).kind, 'trip_started');
      assert.equal((await b.next('trip')).id, trip.body.id);

      advance(30 * MINUTE); // past arrival, inside the 15-minute grace
      runDeadlines(h.server.ctx);
      await b.none('safety_alert', 50);

      advance(10 * MINUTE);
      runDeadlines(h.server.ctx);
      const late = await b.next('safety_alert');
      assert.equal(late.kind, 'trip_late');
      assert.equal(late.refId, trip.body.id);
      runDeadlines(h.server.ctx);
      await b.none('safety_alert', 50);
    } finally {
      b.close();
    }
  });

  it('raises an offline alert for an opted-in user on a trip whose phone stops reporting', async () => {
    const { h, alice, bob, advance, at } = await world();
    const b = await bob.connect();
    try {
      await alice.api('PUT', '/safety', { contacts: ['bob'], lowBatteryAlerts: true, connectivityAlerts: true });
      await alice.api('POST', '/trips', { expectedArrival: at(180), watchers: ['bob'], audience: [] });
      await b.next('safety_alert');
      const report = () =>
        alice.api('POST', '/locations', { deviceId: alice.device.deviceId, audience: ['bob'], sealed: alice.sealed('location') });
      assert.equal((await report()).status, 204);

      advance(29 * MINUTE);
      runDeadlines(h.server.ctx);
      await b.none('safety_alert', 50);

      advance(2 * MINUTE);
      runDeadlines(h.server.ctx);
      const offline = await b.next('safety_alert');
      assert.equal(offline.kind, 'offline');
      runDeadlines(h.server.ctx);
      await b.none('safety_alert', 50);

      // A new report re-arms it.
      await report();
      advance(31 * MINUTE);
      runDeadlines(h.server.ctx);
      assert.equal((await b.next('safety_alert')).kind, 'offline');
    } finally {
      b.close();
    }
  });

  it('does not raise offline alerts for someone who simply stopped moving', async () => {
    const { h, alice, bob, advance } = await world();
    const b = await bob.connect();
    try {
      await alice.api('PUT', '/safety', { contacts: ['bob'], lowBatteryAlerts: true, connectivityAlerts: true });
      await alice.api('POST', '/locations', { deviceId: alice.device.deviceId, audience: ['bob'], sealed: alice.sealed('location') });
      await b.next('location');
      advance(6 * 60 * MINUTE);
      runDeadlines(h.server.ctx);
      await b.none('safety_alert', 50);
    } finally {
      b.close();
    }
  });
});

describe('expiry cleanup', () => {
  it('ends expired ETAs and tells the recipients', async () => {
    const { h, alice, bob, advance } = await world();
    const b = await bob.connect();
    try {
      const eta = await alice.api('POST', '/etas', { to: { userId: 'bob' }, audience: ['bob'], sealed: alice.sealed('eta') });
      assert.equal(eta.status, 201);
      await b.next('eta');
      advance(11 * 60 * MINUTE);
      runCleanup(h.server.ctx);
      assert.equal(count(h, 'etas'), 1);
      advance(61 * MINUTE);
      runCleanup(h.server.ctx);
      assert.deepEqual(await b.next('eta_ended'), { id: eta.body.id });
      assert.equal(count(h, 'etas'), 0);
    } finally {
      b.close();
    }
  });

  it('deletes data past its retention', async () => {
    const { h, alice, bob, circleId, advance, at } = await world();
    await alice.api('POST', '/locations', { deviceId: alice.device.deviceId, audience: ['bob'], sealed: alice.sealed('location') });
    await bob.api('GET', `/circles/${circleId}/locations`); // access log entry
    await alice.api('POST', `/circles/${circleId}/invites`);
    const share = await alice.api('POST', '/shares', { expiresAt: at(60) });
    await alice.api('PUT', `/shares/${share.body.id}/location`, { nonce: b64(crypto.randomBytes(12)), ciphertext: b64(crypto.randomBytes(32)) });
    const grant = {
      v: 1,
      epochId: b64(crypto.randomBytes(16)),
      fromUserId: 'alice',
      fromKeyId: alice.keyId,
      createdAt: h.clock.now,
      audience: [bob.keyId],
      grants: [{ to: bob.keyId, enc: b64(crypto.randomBytes(1120)), ciphertext: b64(crypto.randomBytes(48)) }],
      signature: { ed25519: b64(crypto.randomBytes(64)), mldsa65: b64(crypto.randomBytes(3309)) },
    };
    assert.equal((await alice.api('POST', '/keys/grants', grant)).status, 204);
    const sos = await alice.api('POST', '/sos', { contacts: ['bob'], audience: [] });
    await alice.api('POST', `/sos/${sos.body.id}/end`);

    for (const table of ['locations', 'access_log', 'invites', 'shares', 'grant_sets', 'grant_recipients', 'sos', 'activity']) {
      assert.ok(count(h, table) > 0, `${table} has rows before cleanup`);
    }

    advance(2 * 60 * MINUTE);
    runCleanup(h.server.ctx);
    assert.equal(count(h, 'shares'), 0, 'expired share links go first');
    assert.equal(count(h, 'sos'), 0, 'resolved SOS is dropped after an hour');

    advance(8 * DAY);
    runCleanup(h.server.ctx);
    assert.equal(count(h, 'invites'), 0, 'invites expire after 7 days');
    assert.equal(count(h, 'locations'), 1);

    advance(23 * DAY);
    runCleanup(h.server.ctx);
    for (const table of ['locations', 'access_log', 'grant_sets', 'grant_recipients', 'activity']) {
      assert.equal(count(h, table), 0, `${table} is empty after 31 days`);
    }
    assert.equal(count(h, 'devices'), 2, 'devices are kept for 90 days');

    advance(60 * DAY);
    runCleanup(h.server.ctx);
    assert.equal(count(h, 'devices'), 0);
    assert.equal(count(h, 'key_bundles'), 0);
    // Circles and memberships are account data, not expiring data.
    assert.equal(count(h, 'circle_members'), 2);
  });
});
