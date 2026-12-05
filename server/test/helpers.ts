import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { exportJWK, generateKeyPair, SignJWT, type CryptoKey, type JWK } from 'jose';
import WebSocket from 'ws';
import { createServer, type PanoptesServer } from '../src/app.js';
import { loadConfig } from '../src/config.js';
import { bundleTranscript, deriveKeyId } from '../src/keys.js';
import { silentLogger } from '../src/log.js';
import type { PushOptions, PushResult, PushSender, PushTarget, PushType } from '../src/push.js';

export const CLIENT_ID = 'panoptes-ios-test';
export const AUDIENCE = 'https://panoptes.kyro.dog';
export const PUBLIC_BASE = 'https://panoptes.test';
export const AEGIS_API_KEY = 'aegis-test-api-key';
export const VIEWER_DIR = fileURLToPath(new URL('../../../docs/', import.meta.url));

// ---------------------------------------------------------------------------------------------
// Fake Aegis: OIDC discovery, JWKS and the user lookup API.

interface SigningKey {
  kid: string;
  alg: string;
  privateKey: CryptoKey;
  publicJwk: JWK;
}

export class FakeIssuer {
  url = '';
  jwksFetches = 0;
  users = new Map<string, { display_name?: string; username?: string; avatar_url?: string }>();
  private server!: http.Server;
  private keys: SigningKey[] = [];

  static async start(): Promise<FakeIssuer> {
    const issuer = new FakeIssuer();
    issuer.keys.push(await FakeIssuer.makeKey('RS256', 'rsa-main'));
    issuer.server = http.createServer((req, res) => issuer.handle(req, res));
    await new Promise<void>((resolve) => issuer.server.listen(0, '127.0.0.1', resolve));
    issuer.url = `http://127.0.0.1:${(issuer.server.address() as AddressInfo).port}`;
    return issuer;
  }

  static async makeKey(alg: string, kid: string): Promise<SigningKey> {
    const { privateKey, publicKey } = await generateKeyPair(alg, { extractable: true });
    const publicJwk = { ...(await exportJWK(publicKey)), kid, alg, use: 'sig' };
    return { kid, alg, privateKey, publicJwk };
  }

  /** Publishes another key in the JWKS (e.g. an ES256 key, to prove the alg allowlist holds). */
  addKey(key: SigningKey): void {
    this.keys.push(key);
  }

  private handle(req: http.IncomingMessage, res: http.ServerResponse): void {
    const url = new URL(req.url ?? '/', this.url);
    const json = (status: number, body: unknown) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(body));
    };
    if (url.pathname === '/.well-known/openid-configuration') {
      return json(200, { issuer: this.url, jwks_uri: `${this.url}/jwks` });
    }
    if (url.pathname === '/jwks') {
      this.jwksFetches++;
      return json(200, { keys: this.keys.map((key) => key.publicJwk) });
    }
    const user = /^\/api\/v1\/users\/([^/]+)$/.exec(url.pathname);
    if (user) {
      if (req.headers.authorization !== `Bearer ${AEGIS_API_KEY}`) return json(401, { error: 'no' });
      const id = decodeURIComponent(user[1]!);
      const profile = this.users.get(id);
      return profile ? json(200, { id, ...profile }) : json(404, { error: 'User not found' });
    }
    json(404, { error: 'not found' });
  }

  get mainKey(): SigningKey {
    return this.keys[0]!;
  }

  async token(sub: string, options: TokenOptions = {}): Promise<string> {
    const key = options.key ?? this.mainKey;
    const now = Math.floor(Date.now() / 1000);
    const claims: Record<string, unknown> = { scope: 'openid profile email offline_access' };
    if (options.clientId !== null) claims.client_id = options.clientId ?? CLIENT_ID;
    if (options.azp) claims.azp = options.azp;
    let jwt = new SignJWT(claims)
      .setProtectedHeader({ alg: options.alg ?? key.alg, kid: options.kid ?? key.kid, typ: options.typ ?? 'at+jwt' })
      .setIssuer(options.iss ?? this.url)
      .setAudience(options.aud ?? AUDIENCE)
      .setSubject(sub)
      .setIssuedAt(options.iat ?? now)
      .setExpirationTime(options.exp ?? now + 3600)
      .setJti(crypto.randomUUID());
    if (options.nbf !== undefined) jwt = jwt.setNotBefore(options.nbf);
    return jwt.sign(options.signingKey ?? key.privateKey);
  }

  close(): Promise<void> {
    return new Promise((resolve) => this.server.close(() => resolve()));
  }
}

export interface TokenOptions {
  aud?: string | string[];
  iss?: string;
  clientId?: string | null;
  azp?: string;
  exp?: number;
  iat?: number;
  nbf?: number;
  typ?: string;
  alg?: string;
  kid?: string;
  key?: SigningKey;
  signingKey?: CryptoKey | Uint8Array;
}

// ---------------------------------------------------------------------------------------------
// Push sender that records instead of calling Apple.

export interface RecordedPush {
  type: PushType;
  target: PushTarget;
  payload: Record<string, unknown>;
  options: PushOptions;
}

export class RecordingPush implements PushSender {
  readonly enabled = true;
  sent: RecordedPush[] = [];

  async send(type: PushType, target: PushTarget, payload: object, options: PushOptions): Promise<PushResult> {
    this.sent.push({ type, target, payload: payload as Record<string, unknown>, options });
    return { status: 200 };
  }

  close(): void {}

  async waitFor(predicate: (push: RecordedPush) => boolean, timeoutMs = 2000): Promise<RecordedPush> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const found = this.sent.find(predicate);
      if (found) return found;
      await sleep(10);
    }
    throw new Error('expected push was not sent');
  }
}

// ---------------------------------------------------------------------------------------------
// Test server.

export interface Harness {
  issuer: FakeIssuer;
  server: PanoptesServer;
  base: string;
  push: RecordingPush;
  clock: { now: number; real: boolean };
  user(sub: string, displayName?: string): Promise<TestUser>;
  close(): Promise<void>;
}

export interface HarnessOptions {
  jwksCooldownMs?: number;
  apnsOrigins?: { production: string; sandbox: string };
}

export async function startHarness(env: Record<string, string> = {}, options: HarnessOptions = {}): Promise<Harness> {
  const issuer = await FakeIssuer.start();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'panoptes-test-'));
  const config = loadConfig({
    OIDC_ISSUER: issuer.url,
    OIDC_CLIENT_IDS: `${CLIENT_ID},other-allowed-client`,
    OIDC_AUDIENCE: AUDIENCE,
    PUBLIC_BASE_URL: PUBLIC_BASE,
    DATABASE_PATH: path.join(dir, 'panoptes.db'),
    VIEWER_DIR,
    AEGIS_API_KEY,
    AEGIS_API_URL: issuer.url,
    LOG_LEVEL: 'error',
    ...env,
  });
  const clock = { now: Date.now(), real: true };
  const push = new RecordingPush();
  const server = await createServer({
    config,
    log: silentLogger,
    now: () => (clock.real ? Date.now() : clock.now),
    // With apnsOrigins the real APNs client runs (against a fake APNs server); otherwise pushes are recorded.
    ...(options.apnsOrigins ? { apnsOrigins: options.apnsOrigins } : { push }),
    jobs: false,
    verifier: { cooldownMs: options.jwksCooldownMs ?? 30_000 },
  });
  const port = await server.listen(0);
  const base = `http://127.0.0.1:${port}`;
  const harness: Harness = {
    issuer,
    server,
    base,
    push,
    clock,
    async user(sub: string, displayName?: string) {
      if (displayName) issuer.users.set(sub, { display_name: displayName });
      return new TestUser(harness, sub, await issuer.token(sub));
    },
    async close() {
      await server.close();
      await issuer.close();
      fs.rmSync(dir, { recursive: true, force: true });
    },
  };
  return harness;
}

/** Freezes the server clock at the current time; returns a function to move it forward. */
export function freezeClock(harness: Harness): (ms: number) => void {
  harness.clock.now = Date.now();
  harness.clock.real = false;
  return (ms: number) => {
    harness.clock.now += ms;
  };
}

// ---------------------------------------------------------------------------------------------
// A user with one device identity (Ed25519 key, random X-Wing/ML-DSA public key bytes).

export function b64(bytes: Buffer): string {
  return bytes.toString('base64');
}

export interface DeviceIdentity {
  deviceId: string;
  keyId: string;
  bundle: Record<string, unknown>;
}

export function makeIdentity(userId: string, deviceId: string = crypto.randomUUID()): DeviceIdentity {
  const { publicKey, privateKey } = crypto.generateKeyPairSync('ed25519');
  const ed = publicKey.export({ format: 'der', type: 'spki' }).subarray(12);
  const kem = crypto.randomBytes(1216);
  const mldsa = crypto.randomBytes(1952);
  const keyId = b64(deriveKeyId(kem, mldsa, ed));
  const createdAt = Date.now();
  const fields = { userId, keyId, kem: b64(kem), mldsa65: b64(mldsa), ed25519: b64(ed), createdAt };
  const signature = crypto.sign(null, bundleTranscript(fields), privateKey);
  return {
    deviceId,
    keyId,
    bundle: { v: 1, ...fields, signature: { ed25519: b64(signature), mldsa65: b64(crypto.randomBytes(3309)) } },
  };
}

let seqCounter = 1;

export function sealed(fromUserId: string, fromKeyId: string, kind: string, extra: Record<string, unknown> = {}) {
  return {
    v: 1,
    kind,
    fromUserId,
    fromKeyId,
    epochId: b64(crypto.randomBytes(16)),
    seq: seqCounter++,
    sentAt: Date.now(),
    nonce: b64(crypto.randomBytes(12)),
    ciphertext: b64(crypto.randomBytes(48)),
    signature: b64(crypto.randomBytes(64)),
    ...extra,
  };
}

export interface ApiResponse<T = any> {
  status: number;
  body: T;
  headers: Headers;
}

export class TestUser {
  device: DeviceIdentity;

  constructor(
    readonly harness: Harness,
    readonly sub: string,
    public token: string,
  ) {
    this.device = makeIdentity(sub);
  }

  get keyId(): string {
    return this.device.keyId;
  }

  headers(extra: Record<string, string> = {}): Record<string, string> {
    return { authorization: `Bearer ${this.token}`, 'panoptes-key-id': this.device.keyId, ...extra };
  }

  async api<T = any>(method: string, route: string, body?: unknown, extraHeaders: Record<string, string> = {}): Promise<ApiResponse<T>> {
    const headers = this.headers(extraHeaders);
    if (body !== undefined) headers['content-type'] = 'application/json';
    const response = await fetch(`${this.harness.base}/v1${route}`, {
      method,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const text = await response.text();
    return { status: response.status, body: text ? JSON.parse(text) : undefined, headers: response.headers };
  }

  /** Registers the device and publishes its key bundle. */
  async setup(options: { apnsToken?: string; pttToken?: string } = {}): Promise<this> {
    const reg = await this.api('PUT', `/devices/${this.device.deviceId}`, {
      name: `${this.sub}'s iPhone`,
      model: 'iPhone',
      platform: 'ios',
      appVersion: '1.0',
      apnsToken: options.apnsToken ?? null,
      pttToken: options.pttToken ?? null,
      apnsEnvironment: 'production',
      keyId: this.device.keyId,
    });
    if (reg.status !== 204) throw new Error(`device registration failed: ${reg.status} ${JSON.stringify(reg.body)}`);
    const keys = await this.api('PUT', `/devices/${this.device.deviceId}/keys`, this.device.bundle);
    if (keys.status !== 204) throw new Error(`key publish failed: ${keys.status} ${JSON.stringify(keys.body)}`);
    return this;
  }

  sealed(kind: string, extra: Record<string, unknown> = {}) {
    return sealed(this.sub, this.device.keyId, kind, extra);
  }

  async connect(): Promise<WsClient> {
    return WsClient.connect(`${this.harness.base.replace('http', 'ws')}/v1/realtime`, this.headers());
  }
}

/** Creates a circle owned by `owner` and has every other user join it. Returns the circle ID. */
export async function makeCircle(owner: TestUser, ...members: TestUser[]): Promise<string> {
  const created = await owner.api('POST', '/circles', { name: 'Roommates' });
  if (created.status !== 201) throw new Error(`create circle failed: ${created.status}`);
  const circleId = created.body.id as string;
  for (const member of members) {
    const invite = await owner.api('POST', `/circles/${circleId}/invites`);
    const joined = await member.api('POST', `/invites/${invite.body.code}/accept`);
    if (joined.status !== 200) throw new Error(`join failed: ${joined.status}`);
  }
  return circleId;
}

// ---------------------------------------------------------------------------------------------
// WebSocket client.

export interface WsMessage {
  type: string;
  data: any;
}

export class WsClient {
  messages: WsMessage[] = [];
  closed: { code: number; reason: string } | null = null;

  private constructor(readonly ws: WebSocket) {
    ws.on('message', (raw) => this.messages.push(JSON.parse(raw.toString())));
    ws.on('close', (code, reason) => {
      this.closed = { code, reason: reason.toString() };
    });
  }

  static connect(url: string, headers: Record<string, string>): Promise<WsClient> {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(url, { headers });
      const client = new WsClient(ws);
      ws.once('unexpected-response', (_req, res) => reject(new UpgradeRejected(res.statusCode ?? 0)));
      ws.once('error', reject);
      ws.once('open', () => {
        client.next('ready').then(() => resolve(client), reject);
      });
    });
  }

  send(type: string, data: unknown): void {
    this.ws.send(JSON.stringify({ type, data }));
  }

  async next(type: string, predicate: (data: any) => boolean = () => true, timeoutMs = 2000): Promise<any> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const index = this.messages.findIndex((message) => message.type === type && predicate(message.data));
      if (index >= 0) return this.messages.splice(index, 1)[0]!.data;
      await sleep(10);
    }
    throw new Error(`no ${type} message within ${timeoutMs} ms (got ${this.messages.map((m) => m.type).join(', ') || 'nothing'})`);
  }

  /** Asserts that no message of `type` arrives within `ms`. */
  async none(type: string, ms = 300): Promise<void> {
    await sleep(ms);
    const found = this.messages.find((message) => message.type === type);
    if (found) throw new Error(`unexpected ${type} message: ${JSON.stringify(found.data)}`);
  }

  async waitClosed(timeoutMs = 3000): Promise<{ code: number; reason: string }> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      if (this.closed) return this.closed;
      await sleep(10);
    }
    throw new Error('socket did not close');
  }

  close(): void {
    this.ws.close();
  }
}

export class UpgradeRejected extends Error {
  constructor(readonly status: number) {
    super(`upgrade rejected with ${status}`);
  }
}

export async function upgradeStatus(url: string, headers: Record<string, string>): Promise<number> {
  try {
    const client = await WsClient.connect(url, headers);
    client.close();
    return 101;
  } catch (error) {
    if (error instanceof UpgradeRejected) return error.status;
    throw error;
  }
}

export function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
