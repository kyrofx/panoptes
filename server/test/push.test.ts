import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import http2 from 'node:http2';
import type { AddressInfo } from 'node:net';
import { after, before, describe, it } from 'node:test';
import { decodeProtectedHeader, importSPKI, jwtVerify } from 'jose';
import type { ApnsConfig } from '../src/config.js';
import { silentLogger } from '../src/log.js';
import { Apns } from '../src/push.js';
import { makeCircle, sleep, startHarness } from './helpers.js';

const KEY_ID = 'ABC123DEFG';
const TEAM_ID = 'TEAM123456';

interface ApnsRequest {
  headers: http2.IncomingHttpHeaders;
  body: string;
}

/** A cleartext HTTP/2 server that speaks enough of the APNs provider API. */
class FakeApns {
  url = '';
  requests: ApnsRequest[] = [];
  unregistered = new Set<string>();
  private server = http2.createServer();

  async start(): Promise<this> {
    this.server.on('stream', (stream: http2.ServerHttp2Stream, headers: http2.IncomingHttpHeaders) => {
      let body = '';
      stream.setEncoding('utf8');
      stream.on('data', (chunk: string) => (body += chunk));
      stream.on('end', () => {
        this.requests.push({ headers, body });
        const token = String(headers[':path']).split('/').pop()!;
        if (this.unregistered.has(token)) {
          stream.respond({ ':status': 410, 'content-type': 'application/json' });
          stream.end(JSON.stringify({ reason: 'Unregistered', timestamp: Date.now() }));
        } else {
          stream.respond({ ':status': 200, 'apns-id': crypto.randomUUID() });
          stream.end();
        }
      });
    });
    await new Promise<void>((resolve) => this.server.listen(0, '127.0.0.1', resolve));
    this.url = `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
    return this;
  }

  async waitFor(count: number, timeoutMs = 3000): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    while (this.requests.length < count) {
      if (Date.now() > deadline) throw new Error(`fake APNs got ${this.requests.length} of ${count} requests`);
      await sleep(10);
    }
  }

  close(): Promise<void> {
    return new Promise((resolve) => this.server.close(() => resolve()));
  }
}

function makeP8() {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  return {
    pem: privateKey.export({ format: 'pem', type: 'pkcs8' }).toString(),
    publicPem: publicKey.export({ format: 'pem', type: 'spki' }).toString(),
  };
}

const token = () => crypto.randomBytes(32).toString('hex');

describe('APNs client', () => {
  let production: FakeApns;
  let sandbox: FakeApns;
  let key: ReturnType<typeof makeP8>;
  let apns: Apns;
  const dropped: Array<[string, string]> = [];

  before(async () => {
    production = await new FakeApns().start();
    sandbox = await new FakeApns().start();
    key = makeP8();
    const config: ApnsConfig = { keyId: KEY_ID, teamId: TEAM_ID, privateKeyPem: key.pem, topic: 'dog.kyro.panoptes', defaultEnv: 'production' };
    apns = new Apns(config, silentLogger, (t, kind) => dropped.push([t, kind]), { production: production.url, sandbox: sandbox.url });
    await apns.init();
  });
  after(async () => {
    apns.close();
    await production.close();
    await sandbox.close();
  });

  const target = (environment: string, t = token()) => ({ userId: 'u', deviceId: 'd', token: t, environment });

  it('sends an alert with an ES256 provider token to the device’s environment', async () => {
    const t = token();
    const payload = { aps: { alert: { body: 'Alice sent you a ping' }, sound: 'default', category: 'PING' }, userId: 'alice' };
    const result = await apns.send('alert', target('production', t), payload, { priority: 10, expiration: 1_900_000_000 });
    assert.equal(result?.status, 200);
    const request = production.requests.at(-1)!;
    assert.equal(request.headers[':method'], 'POST');
    assert.equal(request.headers[':path'], `/3/device/${t}`);
    assert.equal(request.headers['apns-topic'], 'dog.kyro.panoptes');
    assert.equal(request.headers['apns-push-type'], 'alert');
    assert.equal(request.headers['apns-priority'], '10');
    assert.equal(request.headers['apns-expiration'], '1900000000');
    assert.deepEqual(JSON.parse(request.body), payload);

    const jwt = String(request.headers.authorization).replace(/^bearer /, '');
    assert.deepEqual(decodeProtectedHeader(jwt), { alg: 'ES256', kid: KEY_ID });
    const { payload: claims } = await jwtVerify(jwt, await importSPKI(key.publicPem, 'ES256'), { issuer: TEAM_ID });
    assert.ok(typeof claims.iat === 'number' && Math.abs(claims.iat - Date.now() / 1000) < 60);
  });

  it('routes development tokens to the sandbox and reuses the provider token', async () => {
    await apns.send('background', target('development'), { aps: { 'content-available': 1 } }, { priority: 5, expiration: 0 });
    const request = sandbox.requests.at(-1)!;
    assert.equal(request.headers['apns-push-type'], 'background');
    assert.equal(request.headers['apns-priority'], '5');
    assert.equal(request.headers.authorization, production.requests.at(-1)!.headers.authorization);
  });

  it('sends Push to Talk pushes to the voip-ptt topic', async () => {
    await apns.send('pushtotalk', target('production'), { aps: {}, sessionId: 's' }, { priority: 10, expiration: 0 });
    const request = production.requests.at(-1)!;
    assert.equal(request.headers['apns-topic'], 'dog.kyro.panoptes.voip-ptt');
    assert.equal(request.headers['apns-push-type'], 'pushtotalk');
  });

  it('reports tokens APNs says are unregistered', async () => {
    const dead = token();
    production.unregistered.add(dead);
    const result = await apns.send('pushtotalk', target('production', dead), { aps: {} }, { priority: 10, expiration: 0 });
    assert.deepEqual(result, { status: 410, reason: 'Unregistered' });
    assert.deepEqual(dropped.at(-1), [dead, 'ptt']);
  });

  it('stays off with an invalid key instead of failing', async () => {
    const config: ApnsConfig = { keyId: KEY_ID, teamId: TEAM_ID, privateKeyPem: 'nope', topic: 't', defaultEnv: 'production' };
    const broken = new Apns(config, silentLogger, () => {});
    await broken.init();
    assert.equal(broken.enabled, false);
    assert.equal(await broken.send('alert', target('production'), {}, { priority: 10, expiration: 0 }), null);
  });
});

describe('APNs through the server', () => {
  it('drops a device token when APNs answers 410', async () => {
    const fake = await new FakeApns().start();
    const key = makeP8();
    const h = await startHarness(
      { APNS_KEY_ID: KEY_ID, APNS_TEAM_ID: TEAM_ID, APNS_KEY_P8: Buffer.from(key.pem).toString('base64') },
      { apnsOrigins: { production: fake.url, sandbox: fake.url } },
    );
    try {
      assert.equal(h.server.ctx.push.enabled, true);
      const dead = token();
      fake.unregistered.add(dead);
      const alice = await (await h.user('alice', 'Alice')).setup();
      const bob = await (await h.user('bob', 'Bob')).setup({ apnsToken: dead });
      await makeCircle(alice, bob);
      const ping = await alice.api('POST', '/pings', { to: { userId: 'bob' }, audience: ['bob'], sealed: alice.sealed('ping') });
      assert.equal(ping.status, 204);
      await fake.waitFor(1);
      assert.equal(JSON.parse(fake.requests[0]!.body).aps.alert.body, 'Alice sent you a ping');
      const deadline = Date.now() + 2000;
      let stored: string | null = dead;
      while (stored && Date.now() < deadline) {
        stored = h.server.ctx.sql.get<{ apns_token: string | null }>('SELECT apns_token FROM devices WHERE user_id = ?', 'bob')!.apns_token;
        await sleep(10);
      }
      assert.equal(stored, null);
    } finally {
      await h.close();
      await fake.close();
    }
  });

  it('runs without APNs configured and skips pushes', async () => {
    const fake = await new FakeApns().start();
    const h = await startHarness({}, { apnsOrigins: { production: fake.url, sandbox: fake.url } });
    try {
      assert.equal(h.server.ctx.push.enabled, false);
      const alice = await (await h.user('alice')).setup();
      const bob = await (await h.user('bob')).setup({ apnsToken: token() });
      await makeCircle(alice, bob);
      const ping = await alice.api('POST', '/pings', { to: { userId: 'bob' }, audience: ['bob'], sealed: alice.sealed('ping') });
      assert.equal(ping.status, 204);
      await sleep(100);
      assert.equal(fake.requests.length, 0);
    } finally {
      await h.close();
      await fake.close();
    }
  });
});
