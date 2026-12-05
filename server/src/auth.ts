import { createRemoteJWKSet, errors as joseErrors, jwtVerify, type JWTVerifyGetKey } from 'jose';
import type { Config } from './config.js';
import { errorFields, type Logger } from './log.js';
import { USER_ID_RE } from './validation.js';

// Aegis access tokens are RS256 JWTs (typ at+jwt) with iss, aud, sub, client_id, scope, exp and
// iat. They are verified locally against the issuer's JWKS, found through OIDC discovery. The
// key set is cached; jose refetches it when a token names an unknown kid, at most once per
// cooldown period, so a stream of forged kids cannot hammer Aegis.

export interface TokenClaims {
  sub: string;
  clientId: string;
  /** Seconds since 1970. */
  exp: number;
}

export class AuthError extends Error {
  constructor(
    readonly status: 401 | 503,
    message: string,
  ) {
    super(message);
    this.name = 'AuthError';
  }
}

const TOKEN_RE = /^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/;
const MAX_TOKEN_LENGTH = 8192;
const MAX_DISCOVERY_BYTES = 64 * 1024;
const DISCOVERY_RETRY_MS = 10_000;

export const INVALID_TOKEN = 'Invalid or expired access token.';
const AUTH_UNAVAILABLE = 'Sign-in can’t be checked right now. Try again shortly.';

export interface VerifierOptions {
  /** JWKS cache lifetime and unknown-kid refetch cooldown, in ms. */
  cacheMaxAgeMs?: number;
  cooldownMs?: number;
}

export class TokenVerifier {
  private keySet: JWTVerifyGetKey | null = null;
  private pending: Promise<JWTVerifyGetKey> | null = null;
  private lastFailure = 0;

  constructor(
    private readonly oidc: Config['oidc'],
    private readonly log: Logger,
    private readonly options: VerifierOptions = {},
  ) {}

  /** Parses `Authorization: Bearer <token>`; returns null if absent or malformed. */
  static bearer(header: string | string[] | undefined): string | null {
    if (typeof header !== 'string') return null;
    const match = /^Bearer ([^\s]+)$/i.exec(header.trim());
    return match ? match[1]! : null;
  }

  async verify(token: string | null): Promise<TokenClaims> {
    if (!token || token.length > MAX_TOKEN_LENGTH || !TOKEN_RE.test(token)) {
      throw new AuthError(401, INVALID_TOKEN);
    }
    const keySet = await this.getKeySet();
    let payload;
    try {
      ({ payload } = await jwtVerify(token, keySet, {
        issuer: this.oidc.issuer,
        audience: this.oidc.audience,
        algorithms: this.oidc.algorithms,
        typ: 'at+jwt',
        clockTolerance: this.oidc.clockToleranceSec,
        maxTokenAge: this.oidc.maxTokenAgeSec,
        requiredClaims: ['sub', 'exp', 'iat'],
      }));
    } catch (error) {
      if (isInfrastructureError(error)) {
        this.log.warn('jwks unavailable', errorFields(error));
        throw new AuthError(503, AUTH_UNAVAILABLE);
      }
      throw new AuthError(401, INVALID_TOKEN);
    }

    const sub = payload.sub;
    if (typeof sub !== 'string' || !USER_ID_RE.test(sub)) throw new AuthError(401, INVALID_TOKEN);
    const clientId = typeof payload.client_id === 'string' ? payload.client_id : payload.azp;
    if (typeof clientId !== 'string' || !this.oidc.clientIds.includes(clientId)) {
      throw new AuthError(401, INVALID_TOKEN);
    }
    if (typeof payload.exp !== 'number') throw new AuthError(401, INVALID_TOKEN);
    return { sub, clientId, exp: payload.exp };
  }

  private async getKeySet(): Promise<JWTVerifyGetKey> {
    if (this.keySet) return this.keySet;
    if (Date.now() - this.lastFailure < DISCOVERY_RETRY_MS) throw new AuthError(503, AUTH_UNAVAILABLE);
    this.pending ??= this.discover().then(
      (keySet) => {
        this.keySet = keySet;
        this.pending = null;
        return keySet;
      },
      (error: unknown) => {
        this.lastFailure = Date.now();
        this.pending = null;
        this.log.error('oidc discovery failed', errorFields(error));
        throw new AuthError(503, AUTH_UNAVAILABLE);
      },
    );
    return this.pending;
  }

  private async discover(): Promise<JWTVerifyGetKey> {
    const issuer = new URL(this.oidc.issuer);
    const response = await fetch(`${this.oidc.issuer}/.well-known/openid-configuration`, {
      headers: { accept: 'application/json' },
      redirect: 'error',
      signal: AbortSignal.timeout(5000),
    });
    if (!response.ok) throw new Error(`discovery returned HTTP ${response.status}`);
    const text = await response.text();
    if (text.length > MAX_DISCOVERY_BYTES) throw new Error('discovery document too large');
    const doc = JSON.parse(text) as { issuer?: unknown; jwks_uri?: unknown };
    if (doc.issuer !== this.oidc.issuer) throw new Error('discovery issuer does not match OIDC_ISSUER');
    if (typeof doc.jwks_uri !== 'string') throw new Error('discovery has no jwks_uri');
    const jwksUri = new URL(doc.jwks_uri);
    // The key set must come from the issuer itself, over the same scheme (HTTPS in production).
    if (jwksUri.protocol !== issuer.protocol || jwksUri.host !== issuer.host) {
      throw new Error('jwks_uri is not on the issuer host');
    }
    this.log.info('oidc discovery complete', { issuer: this.oidc.issuer });
    return createRemoteJWKSet(jwksUri, {
      timeoutDuration: 5000,
      cooldownDuration: this.options.cooldownMs ?? 30_000,
      cacheMaxAge: this.options.cacheMaxAgeMs ?? 10 * 60_000,
    });
  }
}

/** Failures to reach or read the key set (as opposed to a bad token) map to 503. */
function isInfrastructureError(error: unknown): boolean {
  if (error instanceof joseErrors.JWKSTimeout || error instanceof joseErrors.JWKSInvalid) return true;
  if (error instanceof joseErrors.JOSEError) return error.code === 'ERR_JOSE_GENERIC';
  return !(error instanceof Error && error.name.startsWith('JW'));
}
