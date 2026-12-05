import http2 from 'node:http2';
import { importPKCS8, SignJWT, type CryptoKey } from 'jose';
import type { ApnsConfig } from './config.js';
import { errorFields, type Logger } from './log.js';

// Token-based APNs over HTTP/2 (node:http2), with an ES256 provider token signed by jose.
// Payloads never carry content: alert banners name only the sender and the kind of event.

export type PushType = 'alert' | 'background' | 'pushtotalk';
export type TokenKind = 'apns' | 'ptt';

export interface PushTarget {
  userId: string;
  deviceId: string;
  token: string;
  /** From the device registration: "development" (sandbox) or "production". */
  environment: string;
}

export interface PushOptions {
  priority: 5 | 10;
  /** Unix seconds after which APNs may drop it; 0 = deliver now or never. */
  expiration: number;
  collapseId?: string;
}

export interface PushResult {
  status: number;
  reason?: string;
}

export const APNS_ORIGINS = {
  production: 'https://api.push.apple.com',
  sandbox: 'https://api.sandbox.push.apple.com',
};

const PROVIDER_TOKEN_TTL_SEC = 50 * 60;
const REQUEST_TIMEOUT_MS = 10_000;
const SESSION_IDLE_MS = 15 * 60_000;
const MAX_PAYLOAD_BYTES = 4096;

export interface PushSender {
  readonly enabled: boolean;
  send(type: PushType, target: PushTarget, payload: object, options: PushOptions): Promise<PushResult | null>;
  close(): void;
}

export class Apns implements PushSender {
  private key: CryptoKey | null = null;
  private providerToken: { value: string; issuedAt: number } | null = null;
  private sessions = new Map<string, http2.ClientHttp2Session>();
  private ready = false;

  constructor(
    private readonly config: ApnsConfig | null,
    private readonly log: Logger,
    /** Called when APNs says a token is no longer valid for the topic (HTTP 410). */
    private readonly onUnregistered: (token: string, kind: TokenKind) => void,
    private readonly origins: { production: string; sandbox: string } = APNS_ORIGINS,
  ) {}

  get enabled(): boolean {
    return this.ready;
  }

  /** Imports the .p8 key. On failure pushes stay off and the reason is logged once. */
  async init(): Promise<void> {
    if (!this.config) return;
    try {
      this.key = await importPKCS8(this.config.privateKeyPem, 'ES256');
      this.ready = true;
      this.log.info('apns enabled', { topic: this.config.topic, defaultEnv: this.config.defaultEnv });
    } catch (error) {
      this.log.error('apns disabled: APNS_KEY_P8 is not a valid ES256 private key', errorFields(error));
    }
  }

  async send(type: PushType, target: PushTarget, payload: object, options: PushOptions): Promise<PushResult | null> {
    if (!this.ready || !this.config) return null;
    const body = JSON.stringify(payload);
    if (Buffer.byteLength(body) > MAX_PAYLOAD_BYTES) {
      this.log.error('apns payload too large', { type });
      return null;
    }
    const origin = this.originFor(target.environment);
    const topic = type === 'pushtotalk' ? `${this.config.topic}.voip-ptt` : this.config.topic;
    const headers: http2.OutgoingHttpHeaders = {
      ':method': 'POST',
      ':path': `/3/device/${target.token}`,
      authorization: `bearer ${await this.token()}`,
      'apns-topic': topic,
      'apns-push-type': type,
      'apns-priority': String(options.priority),
      'apns-expiration': String(options.expiration),
      'content-type': 'application/json',
    };
    if (options.collapseId) headers['apns-collapse-id'] = options.collapseId.slice(0, 64);

    let result: PushResult;
    try {
      result = await this.request(origin, headers, body);
    } catch (error) {
      this.log.warn('apns request failed', { type, device: target.deviceId, ...errorFields(error) });
      return null;
    }
    if (result.status === 200) {
      this.log.debug('apns sent', { type, user: target.userId, device: target.deviceId });
    } else {
      this.log.warn('apns rejected', { type, device: target.deviceId, status: result.status, reason: result.reason });
      if (result.status === 410) this.onUnregistered(target.token, type === 'pushtotalk' ? 'ptt' : 'apns');
      if (result.status === 403 && /ProviderToken/.test(result.reason ?? '')) this.providerToken = null;
    }
    return result;
  }

  close(): void {
    for (const session of this.sessions.values()) session.close();
    this.sessions.clear();
  }

  private originFor(environment: string): string {
    if (environment === 'development') return this.origins.sandbox;
    if (environment === 'production') return this.origins.production;
    return this.config?.defaultEnv === 'sandbox' ? this.origins.sandbox : this.origins.production;
  }

  private async token(): Promise<string> {
    const now = Math.floor(Date.now() / 1000);
    if (this.providerToken && now - this.providerToken.issuedAt < PROVIDER_TOKEN_TTL_SEC) {
      return this.providerToken.value;
    }
    const value = await new SignJWT({})
      .setProtectedHeader({ alg: 'ES256', kid: this.config!.keyId })
      .setIssuer(this.config!.teamId)
      .setIssuedAt(now)
      .sign(this.key!);
    this.providerToken = { value, issuedAt: now };
    return value;
  }

  private session(origin: string): http2.ClientHttp2Session {
    const existing = this.sessions.get(origin);
    if (existing && !existing.closed && !existing.destroyed) return existing;
    const session = http2.connect(origin);
    session.on('error', (error) => this.log.warn('apns connection error', errorFields(error)));
    session.on('goaway', () => {
      if (this.sessions.get(origin) === session) this.sessions.delete(origin);
    });
    session.on('close', () => {
      if (this.sessions.get(origin) === session) this.sessions.delete(origin);
    });
    session.setTimeout(SESSION_IDLE_MS, () => session.close());
    session.unref();
    this.sessions.set(origin, session);
    return session;
  }

  private request(origin: string, headers: http2.OutgoingHttpHeaders, body: string): Promise<PushResult> {
    return new Promise((resolve, reject) => {
      const stream = this.session(origin).request(headers);
      let status = 0;
      let data = '';
      stream.setEncoding('utf8');
      stream.setTimeout(REQUEST_TIMEOUT_MS, () => {
        stream.close(http2.constants.NGHTTP2_CANCEL);
        reject(new Error('apns request timed out'));
      });
      stream.on('response', (responseHeaders) => {
        status = Number(responseHeaders[':status'] ?? 0);
      });
      stream.on('data', (chunk: string) => {
        if (data.length < 4096) data += chunk;
      });
      stream.on('end', () => {
        let reason: string | undefined;
        if (data) {
          try {
            const parsed = JSON.parse(data) as { reason?: unknown };
            if (typeof parsed.reason === 'string') reason = parsed.reason.slice(0, 100);
          } catch {
            // APNs always answers JSON; ignore anything else.
          }
        }
        resolve({ status, ...(reason ? { reason } : {}) });
      });
      stream.on('error', reject);
      stream.end(body);
    });
  }
}
