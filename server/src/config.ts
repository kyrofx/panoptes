import path from 'node:path';
import { z } from 'zod';

// All configuration comes from the environment. Secrets: AEGIS_API_KEY and APNS_KEY_P8.
// Anything that would weaken authentication (a missing client allowlist, a plain-HTTP issuer
// that is not loopback) stops the server at startup instead of running with a default.

export type ClientIpHeader = 'none' | 'cf-connecting-ip' | 'x-forwarded-for';
export type LogLevel = 'debug' | 'info' | 'warn' | 'error';

export interface ApnsConfig {
  keyId: string;
  teamId: string;
  /** PEM text of the .p8 key. */
  privateKeyPem: string;
  topic: string;
  /** Used when a device did not say which APNs environment its token belongs to. */
  defaultEnv: 'production' | 'sandbox';
}

export interface Config {
  port: number;
  databasePath: string;
  /** Origin the share links point at, e.g. https://panoptes.kyro.dog */
  publicBaseUrl: string;
  oidc: {
    issuer: string;
    audience: string;
    clientIds: string[];
    algorithms: string[];
    clockToleranceSec: number;
    maxTokenAgeSec: number;
  };
  aegis: { apiUrl: string; apiKey: string | null };
  /** Null when APNs is not configured: pushes are skipped. */
  apns: ApnsConfig | null;
  /** Why APNs is off, logged once at startup. */
  apnsDisabledReason: string | null;
  proxy: { clientIpHeader: ClientIpHeader; trustedProxies: string[] };
  viewerDir: string;
  inviteUrlBase: string;
  connectivityTimeoutMs: number;
  logLevel: LogLevel;
}

const ASYMMETRIC_ALGS = ['RS256', 'RS384', 'RS512', 'PS256', 'PS384', 'PS512', 'ES256', 'ES384', 'ES512', 'EdDSA'];
const DEFAULT_TRUSTED_PROXIES = '127.0.0.0/8,::1/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7';

function isLoopbackHost(hostname: string): boolean {
  return hostname === 'localhost' || hostname === '127.0.0.1' || hostname === '[::1]' || hostname === '::1';
}

/** An absolute origin-like URL without trailing slash. HTTPS, or HTTP on loopback (tests, local dev). */
function secureUrl(name: string) {
  return z
    .string()
    .trim()
    .transform((value, ctx) => {
      let url: URL;
      try {
        url = new URL(value);
      } catch {
        ctx.addIssue({ code: 'custom', message: `${name} must be an absolute URL` });
        return z.NEVER;
      }
      const loopbackHttp = url.protocol === 'http:' && isLoopbackHost(url.hostname);
      if (url.protocol !== 'https:' && !loopbackHttp) {
        ctx.addIssue({ code: 'custom', message: `${name} must use https` });
        return z.NEVER;
      }
      if (url.username || url.password || url.search || url.hash) {
        ctx.addIssue({ code: 'custom', message: `${name} must not contain credentials, a query or a fragment` });
        return z.NEVER;
      }
      return value.replace(/\/+$/, '');
    });
}

function list(value: string | undefined): string[] {
  return (value ?? '')
    .split(',')
    .map((item) => item.trim())
    .filter(Boolean);
}

function intInRange(name: string, fallback: number, min: number, max: number) {
  return z
    .string()
    .optional()
    .transform((value, ctx) => {
      if (value === undefined || value.trim() === '') return fallback;
      const parsed = Number(value);
      if (!Number.isInteger(parsed) || parsed < min || parsed > max) {
        ctx.addIssue({ code: 'custom', message: `${name} must be an integer between ${min} and ${max}` });
        return z.NEVER;
      }
      return parsed;
    });
}

const envSchema = z.object({
  PORT: intInRange('PORT', 8080, 1, 65535),
  DATABASE_PATH: z.string().trim().min(1).default('/data/panoptes.db'),
  PUBLIC_BASE_URL: secureUrl('PUBLIC_BASE_URL').default('https://panoptes.kyro.dog'),
  OIDC_ISSUER: secureUrl('OIDC_ISSUER').default('https://auth.kyro.dog'),
  OIDC_AUDIENCE: z.string().trim().min(1).default('https://panoptes.kyro.dog'),
  OIDC_CLIENT_IDS: z.string().optional(),
  OIDC_ALGORITHMS: z.string().default('RS256'),
  OIDC_CLOCK_TOLERANCE_SECONDS: intInRange('OIDC_CLOCK_TOLERANCE_SECONDS', 30, 0, 60),
  OIDC_MAX_TOKEN_AGE_SECONDS: intInRange('OIDC_MAX_TOKEN_AGE_SECONDS', 86400, 60, 7 * 86400),
  AEGIS_API_URL: secureUrl('AEGIS_API_URL').optional(),
  AEGIS_API_KEY: z.string().trim().optional(),
  APNS_KEY_ID: z.string().trim().optional(),
  APNS_TEAM_ID: z.string().trim().optional(),
  APNS_KEY_P8: z.string().trim().optional(),
  APNS_TOPIC: z
    .string()
    .trim()
    .regex(/^[A-Za-z0-9.-]{1,200}$/, 'APNS_TOPIC must be a bundle identifier')
    .default('dog.kyro.panoptes'),
  APNS_ENV: z.enum(['production', 'sandbox']).default('production'),
  CLIENT_IP_HEADER: z.enum(['none', 'cf-connecting-ip', 'x-forwarded-for']).default('none'),
  TRUSTED_PROXIES: z.string().default(DEFAULT_TRUSTED_PROXIES),
  VIEWER_DIR: z.string().trim().optional(),
  INVITE_URL_BASE: z.string().trim().min(1).default('dog.kyro.panoptes://join/'),
  CONNECTIVITY_TIMEOUT_MINUTES: intInRange('CONNECTIVITY_TIMEOUT_MINUTES', 30, 5, 1440),
  LOG_LEVEL: z.enum(['debug', 'info', 'warn', 'error']).default('info'),
});

function decodeP8(raw: string): string | null {
  if (raw.includes('-----BEGIN PRIVATE KEY-----')) return raw.replace(/\\n/g, '\n');
  try {
    const decoded = Buffer.from(raw, 'base64').toString('utf8');
    if (decoded.includes('-----BEGIN PRIVATE KEY-----')) return decoded;
  } catch {
    // fall through
  }
  return null;
}

export class ConfigError extends Error {}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  const parsed = envSchema.safeParse(env);
  if (!parsed.success) {
    const problems = parsed.error.issues.map((issue) => `${issue.path.join('.')}: ${issue.message}`);
    throw new ConfigError(`Invalid environment: ${problems.join('; ')}`);
  }
  const e = parsed.data;

  const clientIds = list(e.OIDC_CLIENT_IDS);
  if (clientIds.length === 0) {
    throw new ConfigError('OIDC_CLIENT_IDS must list the Aegis client ID(s) of the Panoptes app');
  }
  const algorithms = list(e.OIDC_ALGORITHMS);
  if (algorithms.length === 0 || algorithms.some((alg) => !ASYMMETRIC_ALGS.includes(alg))) {
    throw new ConfigError(`OIDC_ALGORITHMS may only contain ${ASYMMETRIC_ALGS.join(', ')}`);
  }

  let apns: ApnsConfig | null = null;
  let apnsDisabledReason: string | null = null;
  const apnsVars = [e.APNS_KEY_ID, e.APNS_TEAM_ID, e.APNS_KEY_P8];
  if (apnsVars.every((value) => !value)) {
    apnsDisabledReason = 'APNS_KEY_ID, APNS_TEAM_ID and APNS_KEY_P8 are not set';
  } else if (apnsVars.some((value) => !value)) {
    apnsDisabledReason = 'APNs is partly configured: APNS_KEY_ID, APNS_TEAM_ID and APNS_KEY_P8 are all required';
  } else if (!/^[A-Z0-9]{10}$/.test(e.APNS_KEY_ID!) || !/^[A-Z0-9]{10}$/.test(e.APNS_TEAM_ID!)) {
    apnsDisabledReason = 'APNS_KEY_ID and APNS_TEAM_ID must be 10-character Apple identifiers';
  } else {
    const pem = decodeP8(e.APNS_KEY_P8!);
    if (!pem) {
      apnsDisabledReason = 'APNS_KEY_P8 is not a base64-encoded .p8 private key';
    } else {
      apns = {
        keyId: e.APNS_KEY_ID!,
        teamId: e.APNS_TEAM_ID!,
        privateKeyPem: pem,
        topic: e.APNS_TOPIC,
        defaultEnv: e.APNS_ENV,
      };
    }
  }

  return {
    port: e.PORT,
    databasePath: e.DATABASE_PATH,
    publicBaseUrl: e.PUBLIC_BASE_URL,
    oidc: {
      issuer: e.OIDC_ISSUER,
      audience: e.OIDC_AUDIENCE,
      clientIds,
      algorithms,
      clockToleranceSec: e.OIDC_CLOCK_TOLERANCE_SECONDS,
      maxTokenAgeSec: e.OIDC_MAX_TOKEN_AGE_SECONDS,
    },
    aegis: { apiUrl: e.AEGIS_API_URL ?? e.OIDC_ISSUER, apiKey: e.AEGIS_API_KEY || null },
    apns,
    apnsDisabledReason,
    proxy: { clientIpHeader: e.CLIENT_IP_HEADER, trustedProxies: list(e.TRUSTED_PROXIES) },
    viewerDir: e.VIEWER_DIR ? path.resolve(e.VIEWER_DIR) : path.resolve(process.cwd(), '../docs'),
    inviteUrlBase: e.INVITE_URL_BASE,
    connectivityTimeoutMs: e.CONNECTIVITY_TIMEOUT_MINUTES * 60_000,
    logLevel: e.LOG_LEVEL,
  };
}
