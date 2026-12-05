import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { after, before, describe, it } from 'node:test';
import { b64, makeCircle, sleep, startHarness, WsClient, type Harness, type TestUser } from './helpers.js';

const hexToken = () => crypto.randomBytes(32).toString('hex');

describe('location fan-out over the WebSocket', () => {
  let h: Harness;
  let alice: TestUser;
  let bob: TestUser;
  let carol: TestUser;
  let circleId: string;

  before(async () => {
    h = await startHarness();
    alice = await (await h.user('alice', 'Alice')).setup();
    bob = await (await h.user('bob', 'Bob')).setup();
    carol = await (await h.user('carol', 'Carol')).setup();
    circleId = await makeCircle(alice, bob);
  });
  after(async () => {
    await h.close();
  });

  it('sends `ready` first so the app can mark the socket connected', async () => {
    const ws = await alice.connect(); // connect() resolves only after `ready`
    ws.close();
  });

  it('delivers a location to circle members only, byte for byte, without echoing it', async () => {
    const [a, b, c] = await Promise.all([alice.connect(), bob.connect(), carol.connect()]);
    try {
      const sealed = alice.sealed('location');
      a.send('location', { deviceId: alice.device.deviceId, audience: ['bob', 'carol', 'alice'], sealed });
      const got = await b.next('location');
      assert.deepEqual(got, { userId: 'alice', sealed });
      assert.deepEqual(Object.keys(got.sealed), Object.keys(sealed));
      await c.none('location');
      await a.none('location', 50);
    } finally {
      a.close();
      b.close();
      c.close();
    }
  });

  it('only delivers to members the sender addressed', async () => {
    const [a, b] = await Promise.all([alice.connect(), bob.connect()]);
    try {
      a.send('location', { deviceId: alice.device.deviceId, audience: [], sealed: alice.sealed('location') });
      await b.none('location');
    } finally {
      a.close();
      b.close();
    }
  });

  it('stores the latest location for REST reads by members only', async () => {
    const sealed = alice.sealed('location');
    const posted = await alice.api('POST', '/locations', { deviceId: alice.device.deviceId, audience: ['bob'], sealed });
    assert.equal(posted.status, 204);
    const read = await bob.api('GET', `/circles/${circleId}/locations`);
    assert.equal(read.status, 200);
    assert.deepEqual(read.body, [{ userId: 'alice', sealed }]);
    assert.equal((await carol.api('GET', `/circles/${circleId}/locations`)).status, 404);
    // The read is logged for alice.
    const log = await alice.api('GET', '/access-log');
    assert.equal(log.body[0].kind, 'viewed');
    assert.equal(log.body[0].viewerId, 'bob');
    assert.equal(log.body[0].viewerName, 'Bob');
  });

  it('stops delivering while sharing is paused, except to SOS contacts during an SOS', async () => {
    const [a, b] = await Promise.all([alice.connect(), bob.connect()]);
    try {
      assert.equal((await alice.api('PUT', `/circles/${circleId}/sharing`, { enabled: false })).status, 204);
      a.send('location', { deviceId: alice.device.deviceId, audience: ['bob'], sealed: alice.sealed('location') });
      await b.none('location');
      const paused = await bob.api('GET', `/circles/${circleId}/locations`);
      assert.deepEqual(paused.body.filter((entry: { userId: string }) => entry.userId === 'alice'), []);

      const sos = await alice.api('POST', '/sos', { contacts: ['bob'], audience: ['bob'], sealed: alice.sealed('sos') });
      assert.equal(sos.status, 201);
      const alert = await b.next('safety_alert');
      assert.equal(alert.kind, 'sos');
      assert.equal(alert.userId, 'alice');
      assert.ok(alert.sealed, 'the SOS contact gets the sealed details');

      const sealed = alice.sealed('location');
      a.send('location', { deviceId: alice.device.deviceId, audience: ['bob'], sealed });
      assert.deepEqual(await b.next('location'), { userId: 'alice', sealed });
      const during = await bob.api('GET', `/circles/${circleId}/locations`);
      assert.ok(during.body.some((entry: { userId: string }) => entry.userId === 'alice'));

      assert.equal((await alice.api('POST', `/sos/${sos.body.id}/end`)).status, 204);
      assert.equal((await b.next('safety_alert', (data) => data.kind === 'sos_ended')).userId, 'alice');
      a.send('location', { deviceId: alice.device.deviceId, audience: ['bob'], sealed: alice.sealed('location') });
      await b.none('location');
    } finally {
      await alice.api('PUT', `/circles/${circleId}/sharing`, { enabled: true });
      a.close();
      b.close();
    }
  });

  it('stops delivering to someone removed from the circle', async () => {
    const dave = await (await h.user('dave')).setup();
    const invite = await alice.api('POST', `/circles/${circleId}/invites`);
    assert.equal((await dave.api('POST', `/invites/${invite.body.code}/accept`)).status, 200);
    const [a, d] = await Promise.all([alice.connect(), dave.connect()]);
    try {
      a.send('location', { deviceId: alice.device.deviceId, audience: ['dave'], sealed: alice.sealed('location') });
      await d.next('location');
      assert.equal((await alice.api('DELETE', `/circles/${circleId}/members/dave`)).status, 204);
      assert.deepEqual(await d.next('circle_removed'), { id: circleId });
      a.send('location', { deviceId: alice.device.deviceId, audience: ['dave'], sealed: alice.sealed('location') });
      await d.none('location');
      assert.equal((await dave.api('GET', `/circles/${circleId}/locations`)).status, 404);
    } finally {
      a.close();
      d.close();
    }
  });

  it('drops a location whose sealed sender is someone else', async () => {
    const [a, b] = await Promise.all([alice.connect(), bob.connect()]);
    try {
      // Carol's own key, claiming to be alice: rejected (the socket stays open).
      a.send('location', { deviceId: alice.device.deviceId, audience: ['bob'], sealed: carol.sealed('location') });
      a.send('location', {
        deviceId: alice.device.deviceId,
        audience: ['bob'],
        sealed: { ...alice.sealed('location'), fromKeyId: carol.keyId },
      });
      await b.none('location');
      assert.equal(a.closed, null);
    } finally {
      a.close();
      b.close();
    }
  });

  it('closes a socket that keeps sending invalid messages', async () => {
    const ws = await bob.connect();
    for (let i = 0; i < 25; i++) ws.ws.send(i % 2 ? '{not json' : JSON.stringify({ type: 'nope', data: {} }));
    assert.equal((await ws.waitClosed()).code, 1008);
  });

  it('closes a socket that sends binary frames', async () => {
    const ws = await bob.connect();
    ws.ws.send(Buffer.from([1, 2, 3]));
    assert.equal((await ws.waitClosed()).code, 1003);
  });

  it('closes a message larger than the limit', async () => {
    const ws = await bob.connect();
    ws.send('location', { pad: 'x'.repeat(70 * 1024) });
    assert.equal((await ws.waitClosed()).code, 1009);
  });

  it('closes the socket when its access token expires', async () => {
    const now = Math.floor(Date.now() / 1000);
    const token = await h.issuer.token('bob', { exp: now + 2, iat: now });
    const ws = await WsClient.connect(`${h.base.replace('http', 'ws')}/v1/realtime`, { authorization: `Bearer ${token}` });
    const closed = await ws.waitClosed(5000);
    assert.equal(closed.code, 4001);
  });
});

describe('walkie-talkie relay', () => {
  let h: Harness;
  let alice: TestUser;
  let bob: TestUser;
  let carol: TestUser;
  let circleId: string;
  let bobPtt: string;

  before(async () => {
    h = await startHarness();
    bobPtt = hexToken();
    alice = await (await h.user('alice', 'Alice')).setup();
    bob = await (await h.user('bob', 'Bob')).setup({ apnsToken: hexToken(), pttToken: bobPtt });
    carol = await (await h.user('carol', 'Carol')).setup({ apnsToken: hexToken() });
    circleId = await makeCircle(alice, bob);
  });
  after(async () => {
    await h.close();
  });

  it('relays talk_start, audio and talk_end to recipients and wakes them with a pushtotalk push', async () => {
    const [a, b, c] = await Promise.all([alice.connect(), bob.connect(), carol.connect()]);
    try {
      const sessionId = crypto.randomUUID();
      const sealed = alice.sealed('talk_start');
      a.send('talk_start', { sessionId, circleId, audience: ['bob', 'carol'], sealed });
      const start = await b.next('talk_start');
      assert.deepEqual(start, { sessionId, fromUserId: 'alice', circleId, sealed });
      await c.none('talk_start', 100);

      const push = await h.push.waitFor((p) => p.type === 'pushtotalk');
      assert.equal(push.target.token, bobPtt);
      assert.equal(push.payload.sessionId, sessionId);
      assert.equal(push.payload.fromUserId, 'alice');
      assert.equal(push.payload.fromName, 'Alice');
      assert.equal(push.options.priority, 10);

      const frame = { sessionId, seq: 0, nonce: b64(crypto.randomBytes(12)), ciphertext: b64(crypto.randomBytes(160)) };
      a.send('talk_audio', frame);
      assert.deepEqual(await b.next('talk_audio'), { ...frame, fromUserId: 'alice' });

      // Bob can't inject frames into alice's session.
      b.send('talk_audio', { ...frame, seq: 1 });
      await sleep(100);

      const buffered = await bob.api('GET', `/talk/${sessionId}/audio`);
      assert.equal(buffered.status, 200);
      assert.deepEqual(buffered.body.frames, [frame]);
      assert.equal(buffered.body.start.sessionId, sessionId);
      // Someone who wasn't addressed gets the same empty answer as for an unknown session.
      const outsider = await carol.api('GET', `/talk/${sessionId}/audio`);
      assert.equal(outsider.status, 200);
      assert.deepEqual(outsider.body, { start: null, frames: [] });
      assert.deepEqual((await bob.api('GET', `/talk/${crypto.randomUUID()}/audio`)).body, { start: null, frames: [] });

      a.send('talk_end', { sessionId });
      assert.deepEqual(await b.next('talk_end'), { sessionId, fromUserId: 'alice' });
      await c.none('talk_audio', 50);
    } finally {
      a.close();
      b.close();
      c.close();
    }
  });

  it('refuses to let another user take over a live session ID', async () => {
    const [a, b] = await Promise.all([alice.connect(), bob.connect()]);
    try {
      const sessionId = crypto.randomUUID();
      a.send('talk_start', { sessionId, circleId, audience: ['bob'], sealed: alice.sealed('talk_start') });
      await b.next('talk_start');
      b.send('talk_start', { sessionId, circleId, audience: ['alice'], sealed: bob.sealed('talk_start') });
      await a.none('talk_start');
    } finally {
      a.close();
      b.close();
    }
  });

  it('only reaches named recipients who share a circle', async () => {
    const [a, b, c] = await Promise.all([alice.connect(), bob.connect(), carol.connect()]);
    try {
      const sessionId = crypto.randomUUID();
      a.send('talk_start', { sessionId, toUserIds: ['bob', 'carol'], audience: ['bob', 'carol'], sealed: alice.sealed('talk_start') });
      const start = await b.next('talk_start');
      assert.deepEqual(start.toUserIds, ['bob']);
      await c.none('talk_start');
    } finally {
      a.close();
      b.close();
      c.close();
    }
  });
});
