import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { after, before, describe, it } from 'node:test';
import { b64, makeCircle, startHarness, type Harness, type TestUser } from './helpers.js';

const hexToken = () => crypto.randomBytes(32).toString('hex');
const inMinutes = (minutes: number) => new Date(Date.now() + minutes * 60_000).toISOString();

describe('authorization', () => {
  let h: Harness;
  let alice: TestUser; // circle owner
  let bob: TestUser; // circle member
  let carol: TestUser; // outsider
  let circleId: string;
  let bobApns: string;

  before(async () => {
    h = await startHarness();
    bobApns = hexToken();
    alice = await (await h.user('alice', 'Alice')).setup({ apnsToken: hexToken() });
    bob = await (await h.user('bob', 'Bob')).setup({ apnsToken: bobApns });
    carol = await (await h.user('carol', 'Carol')).setup({ apnsToken: hexToken() });
    circleId = await makeCircle(alice, bob);
  });
  after(async () => {
    await h.close();
  });

  it('hides a circle from non-members (404 on every circle endpoint)', async () => {
    const calls: Array<[string, string, unknown?]> = [
      ['PATCH', `/circles/${circleId}`, { name: 'Mine now' }],
      ['POST', `/circles/${circleId}/leave`],
      ['POST', `/circles/${circleId}/invites`],
      ['DELETE', `/circles/${circleId}/members/bob`],
      ['PUT', `/circles/${circleId}/sharing`, { enabled: false }],
      ['GET', `/circles/${circleId}/locations`],
    ];
    for (const [method, route, body] of calls) {
      assert.equal((await carol.api(method, route, body)).status, 404, `${method} ${route}`);
    }
    assert.deepEqual((await carol.api('GET', '/circles')).body, []);
  });

  it('keeps owner actions to the owner (403 for members)', async () => {
    assert.equal((await bob.api('PATCH', `/circles/${circleId}`, { name: 'Renamed' })).status, 403);
    assert.equal((await bob.api('DELETE', `/circles/${circleId}/members/alice`)).status, 403);
    const circles = await bob.api('GET', '/circles');
    assert.equal(circles.body[0].name, 'Roommates');
  });

  it('rejects an invalid invite code without revealing anything', async () => {
    const response = await carol.api('POST', '/invites/ZZZZZZ/accept');
    assert.equal(response.status, 404);
    assert.deepEqual(Object.keys(response.body), ['error']);
  });

  it('refuses sealed messages that claim another sender or another account’s key', async () => {
    const asCarol = await alice.api('POST', '/locations', {
      deviceId: alice.device.deviceId,
      audience: ['bob'],
      sealed: carol.sealed('location'),
    });
    assert.equal(asCarol.status, 403);
    const bobsKey = await alice.api('POST', '/locations', {
      deviceId: alice.device.deviceId,
      audience: ['bob'],
      sealed: { ...alice.sealed('location'), fromKeyId: bob.keyId },
    });
    assert.equal(bobsKey.status, 403);
    const wrongKind = await alice.api('POST', '/locations', {
      deviceId: alice.device.deviceId,
      audience: ['bob'],
      sealed: alice.sealed('ping'),
    });
    assert.equal(wrongKind.status, 400);
    const extraField = await alice.api('POST', '/locations', {
      deviceId: alice.device.deviceId,
      audience: ['bob'],
      sealed: { ...alice.sealed('location'), lat: 51.5 },
    });
    assert.equal(extraField.status, 400);
  });

  it('only relays pings and requests between people who share a circle', async () => {
    const ping = (to: object, audience: string[]) => alice.api('POST', '/pings', { to, audience, sealed: alice.sealed('ping') });
    assert.equal((await ping({ userId: 'carol' }, ['carol'])).status, 404);
    assert.equal((await ping({ circleId: 'c_doesnotexist' }, ['carol'])).status, 404);
    assert.equal((await ping({ userId: 'alice' }, ['alice'])).status, 400);
    assert.equal((await alice.api('POST', '/requests', { kind: 'location', userId: 'carol' })).status, 404);
    assert.equal((await carol.api('POST', '/requests', { kind: 'eta', userId: 'alice' })).status, 404);
  });

  it('delivers a ping with a content-free push to a member whose app is not connected', async () => {
    const c = await carol.connect();
    try {
      h.push.sent = [];
      const response = await alice.api('POST', '/pings', { to: { circleId }, audience: ['bob', 'carol'], sealed: alice.sealed('ping') });
      assert.equal(response.status, 204);
      const push = await h.push.waitFor((p) => p.type === 'alert');
      assert.equal(push.target.token, bobApns);
      assert.deepEqual(push.payload.aps, { alert: { body: 'Alice sent you a ping' }, sound: 'default', category: 'PING' });
      assert.equal(push.payload.userId, 'alice');
      assert.ok(!JSON.stringify(push.payload).includes('ciphertext'));
      await c.none('ping');
      assert.ok(h.push.sent.every((p) => p.target.userId === 'bob'));
    } finally {
      c.close();
    }
  });

  it('lets a location request wake the target’s phone with a silent push', async () => {
    h.push.sent = [];
    assert.equal((await alice.api('POST', '/requests', { kind: 'location', userId: 'bob' })).status, 204);
    const silent = await h.push.waitFor((p) => p.type === 'background');
    assert.deepEqual(silent.payload, { aps: { 'content-available': 1 }, type: 'location_request', userId: 'alice' });
    assert.equal(silent.options.priority, 5);
    const log = await bob.api('GET', '/access-log');
    assert.equal(log.body[0].kind, 'requested');
    assert.equal(log.body[0].viewerName, 'Alice');
  });

  it('only finds the caller’s own devices', async () => {
    assert.equal((await carol.api('POST', `/devices/${alice.device.deviceId}/find`)).status, 404);
    h.push.sent = [];
    assert.equal((await alice.api('POST', `/devices/${alice.device.deviceId}/find`)).status, 204);
    const push = await h.push.waitFor((p) => p.type === 'background');
    assert.equal(push.payload.type, 'find_device');
    assert.equal(push.target.userId, 'alice');
    const devices = await carol.api('GET', '/devices');
    assert.equal(devices.body.length, 1);
    assert.equal(devices.body[0].id, carol.device.deviceId);
  });

  it('refuses to register a device under another account’s key, and moves a reused push token', async () => {
    const stolen = await carol.api('PUT', `/devices/${crypto.randomUUID()}`, {
      name: 'x',
      model: 'iPhone',
      platform: 'ios',
      appVersion: '1.0',
      apnsEnvironment: 'production',
      keyId: alice.keyId,
    });
    assert.equal(stolen.status, 403);

    // Bob's phone signs in as carol: the token stops pushing to bob.
    const moved = await carol.api('PUT', `/devices/${carol.device.deviceId}`, {
      name: 'carol phone',
      model: 'iPhone',
      platform: 'ios',
      appVersion: '1.0',
      apnsToken: bobApns,
      apnsEnvironment: 'production',
      keyId: carol.keyId,
    });
    assert.equal(moved.status, 204);
    h.push.sent = [];
    await alice.api('POST', '/pings', { to: { userId: 'bob' }, audience: ['bob'], sealed: alice.sealed('ping') });
    await new Promise((resolve) => setTimeout(resolve, 100));
    assert.ok(h.push.sent.every((p) => p.target.userId !== 'bob' || p.target.token !== bobApns));
    // Give bob a fresh token for the remaining tests.
    bobApns = hexToken();
    await bob.api('PUT', `/devices/${bob.device.deviceId}`, {
      name: 'bob phone',
      model: 'iPhone',
      platform: 'ios',
      appVersion: '1.0',
      apnsToken: bobApns,
      apnsEnvironment: 'production',
      keyId: bob.keyId,
    });
  });

  it('keeps share links to their owner', async () => {
    const share = await alice.api('POST', '/shares', { expiresAt: inMinutes(60) });
    assert.equal(share.status, 201);
    const upload = { nonce: b64(crypto.randomBytes(12)), ciphertext: b64(crypto.randomBytes(64)) };
    assert.equal((await bob.api('PUT', `/shares/${share.body.id}/location`, upload)).status, 404);
    assert.equal((await bob.api('DELETE', `/shares/${share.body.id}`)).status, 204);
    assert.equal((await alice.api('GET', '/shares')).body.length, 1);
    assert.deepEqual((await bob.api('GET', '/shares')).body, []);
    await alice.api('DELETE', `/shares/${share.body.id}`);
  });

  it('keeps ETAs, SOS, check-ins and trips to their owner', async () => {
    const eta = await alice.api('POST', '/etas', { to: { userId: 'bob' }, audience: ['bob'], sealed: alice.sealed('eta') });
    assert.equal(eta.status, 201);
    assert.equal((await bob.api('PATCH', `/etas/${eta.body.id}`, { audience: ['alice'], sealed: bob.sealed('eta') })).status, 404);
    assert.equal((await bob.api('DELETE', `/etas/${eta.body.id}`)).status, 404);
    assert.equal((await alice.api('POST', '/etas', { to: { userId: 'carol' }, audience: ['carol'], sealed: alice.sealed('eta') })).status, 404);

    const sos = await alice.api('POST', '/sos', { contacts: ['bob'], audience: [] });
    assert.equal(sos.status, 201);
    assert.equal((await bob.api('POST', `/sos/${sos.body.id}/end`)).status, 404);
    assert.equal((await alice.api('POST', `/sos/${sos.body.id}/end`)).status, 204);

    const checkIn = await alice.api('POST', '/checkins', { deadline: inMinutes(30), contacts: ['bob'] });
    assert.equal(checkIn.status, 201);
    assert.equal((await bob.api('POST', `/checkins/${checkIn.body.id}/confirm`)).status, 404);
    assert.equal((await alice.api('POST', `/checkins/${checkIn.body.id}/confirm`)).status, 204);

    const trip = await alice.api('POST', '/trips', {
      expectedArrival: inMinutes(45),
      watchers: ['bob'],
      audience: ['bob'],
      sealed: alice.sealed('trip'),
    });
    assert.equal(trip.status, 201);
    assert.equal((await bob.api('PATCH', `/trips/${trip.body.id}`, { expectedArrival: inMinutes(50) })).status, 404);
    assert.equal((await bob.api('POST', `/trips/${trip.body.id}/events`, { kind: 'late', audience: [] })).status, 404);
    assert.equal((await alice.api('POST', `/trips/${trip.body.id}/events`, { kind: 'ended', audience: [] })).status, 204);
  });

  it('sends safety alerts only to contacts who share a circle', async () => {
    const [b, c] = await Promise.all([bob.connect(), carol.connect()]);
    try {
      const sos = await alice.api('POST', '/sos', { contacts: ['bob', 'carol'], audience: ['bob', 'carol'], sealed: alice.sealed('sos') });
      assert.equal(sos.status, 201);
      assert.equal((await b.next('safety_alert')).kind, 'sos');
      await c.none('safety_alert');
      await alice.api('POST', `/sos/${sos.body.id}/end`);
      await b.next('safety_alert', (data) => data.kind === 'sos_ended');

      assert.equal((await alice.api('PUT', '/safety', { contacts: ['carol', 'bob'], lowBatteryAlerts: true, connectivityAlerts: false })).status, 204);
      assert.equal((await alice.api('POST', '/alerts', { kind: 'low_battery', audience: [] })).status, 204);
      const lowBattery = await b.next('safety_alert', (data) => data.kind === 'low_battery');
      assert.equal(lowBattery.sealed, undefined);
      await c.none('safety_alert');

      // Low-battery alerts switched off: nothing goes out.
      await alice.api('PUT', '/safety', { contacts: ['bob'], lowBatteryAlerts: false, connectivityAlerts: false });
      assert.equal((await alice.api('POST', '/alerts', { kind: 'low_battery', audience: [] })).status, 204);
      await b.none('safety_alert');
    } finally {
      b.close();
      c.close();
    }
  });

  it('relays nearby tokens only between people who share with each other', async () => {
    const b = await bob.connect();
    try {
      const send = () => alice.api('POST', '/nearby/tokens', { toUserId: 'bob', audience: ['bob'], sealed: alice.sealed('nearby_token') });
      assert.equal((await send()).status, 204);
      assert.equal((await b.next('nearby_token')).fromUserId, 'alice');

      await bob.api('PUT', `/circles/${circleId}/sharing`, { enabled: false });
      assert.equal((await send()).status, 204);
      await b.none('nearby_token');
      await bob.api('PUT', `/circles/${circleId}/sharing`, { enabled: true });

      assert.equal(
        (await alice.api('POST', '/nearby/tokens', { toUserId: 'carol', audience: ['carol'], sealed: alice.sealed('nearby_token') })).status,
        404,
      );
    } finally {
      b.close();
    }
  });

  it('deletes the circle for everyone when the owner leaves', async () => {
    const extra = await makeCircle(alice, bob);
    const b = await bob.connect();
    try {
      assert.equal((await alice.api('POST', `/circles/${extra}/leave`)).status, 204);
      assert.deepEqual(await b.next('circle_removed', (data) => data.id === extra), { id: extra });
      assert.equal((await bob.api('GET', `/circles/${extra}/locations`)).status, 404);
    } finally {
      b.close();
    }
  });
});
