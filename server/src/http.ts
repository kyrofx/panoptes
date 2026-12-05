import express, { type NextFunction, type Request, type RequestHandler, type Response } from 'express';
import type { IncomingHttpHeaders } from 'node:http';
import type { z } from 'zod';
import { AuthError, TokenVerifier } from './auth.js';
import type { Caller, Context } from './context.js';
import { errorFields } from './log.js';
import type { LimitName } from './ratelimit.js';
import { isBase64, decodedLength } from './validation.js';

declare global {
  // eslint-disable-next-line @typescript-eslint/no-namespace
  namespace Express {
    interface Request {
      caller?: Caller;
      clientIp?: string;
    }
  }
}

export class HttpError extends Error {
  constructor(
    readonly status: number,
    message: string,
    readonly headers: Record<string, string> = {},
  ) {
    super(message);
    this.name = 'HttpError';
  }
}

export const badRequest = (message = 'Invalid request.') => new HttpError(400, message);
export const forbidden = (message = 'Not allowed.') => new HttpError(403, message);
export const notFound = (message = 'Not found.') => new HttpError(404, message);
export const conflict = (message: string) => new HttpError(409, message);
export const tooMany = (retryAfterSec: number) =>
  new HttpError(429, 'Too many requests. Try again later.', { 'Retry-After': String(retryAfterSec) });

/** Validates input; the error never echoes what was sent. */
export function parse<S extends z.ZodType>(schema: S, value: unknown, message = 'Invalid request.'): z.output<S> {
  const result = schema.safeParse(value);
  if (!result.success) throw badRequest(message);
  return result.data;
}

export function caller(req: Request): Caller {
  if (!req.caller) throw new HttpError(401, 'Not signed in.');
  return req.caller;
}

/** Path parameter checked against a pattern; anything else is a 404. */
export function param(req: Request, name: string, pattern: RegExp): string {
  const value = req.params[name];
  if (typeof value !== 'string' || !pattern.test(value)) throw notFound();
  return value;
}

/** JSON body parser with a per-route size limit. Other content types are refused. */
export function jsonBody(limit: string): RequestHandler[] {
  return [
    (req, _res, next) => {
      const hasBody = Number(req.headers['content-length'] ?? 0) > 0 || req.headers['transfer-encoding'] !== undefined;
      if (hasBody && !req.is('application/json')) return next(new HttpError(415, 'Send JSON.'));
      next();
    },
    express.json({ limit, strict: true, type: 'application/json' }),
  ];
}

export function securityHeaders(_req: Request, res: Response, next: NextFunction): void {
  res.setHeader('Strict-Transport-Security', 'max-age=63072000; includeSubDomains');
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('Referrer-Policy', 'no-referrer');
  res.setHeader('X-Frame-Options', 'DENY');
  res.setHeader('Cross-Origin-Opener-Policy', 'same-origin');
  res.setHeader('Cross-Origin-Resource-Policy', 'same-origin');
  res.setHeader('Permissions-Policy', 'geolocation=(), camera=(), microphone=(), payment=()');
  res.setHeader('Content-Security-Policy', "default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'");
  res.setHeader('Cache-Control', 'no-store');
  next();
}

export function clientIp(ctx: Context): RequestHandler {
  return (req, _res, next) => {
    req.clientIp = ctx.ip.resolve(req);
    next();
  };
}

/** Logs method, route pattern (never the raw path, which can hold codes), status, user and time. */
export function requestLogger(ctx: Context): RequestHandler {
  return (req, res, next) => {
    const started = process.hrtime.bigint();
    res.on('finish', () => {
      const route = req.route ? `${req.baseUrl}${String(req.route.path)}` : '(unmatched)';
      const ms = Number(process.hrtime.bigint() - started) / 1e6;
      const fields = {
        method: req.method,
        route,
        status: res.statusCode,
        ms: Math.round(ms * 10) / 10,
        user: req.caller?.sub,
      };
      if (res.statusCode >= 500) ctx.log.error('request', fields);
      else ctx.log.info('request', fields);
    });
    next();
  };
}

/** Rate limit keyed by client IP. */
export function limitIp(ctx: Context, name: LimitName): RequestHandler {
  return (req, _res, next) => {
    const result = ctx.limiter.take(name, req.clientIp ?? 'unknown');
    next(result.ok ? undefined : tooMany(result.retryAfterSec));
  };
}

/** Rate limit keyed by the authenticated user. */
export function limitUser(ctx: Context, name: LimitName): RequestHandler {
  return (req, _res, next) => {
    const result = ctx.limiter.take(name, caller(req).sub);
    next(result.ok ? undefined : tooMany(result.retryAfterSec));
  };
}

export function takeOrThrow(ctx: Context, name: LimitName, key: string): void {
  const result = ctx.limiter.take(name, key);
  if (!result.ok) throw tooMany(result.retryAfterSec);
}

/**
 * Authenticates a request (REST or WebSocket upgrade): Aegis access token, then the optional
 * Panoptes-Key-Id.
 *
 * A valid token is always accepted, so one client sending garbage can't lock out others behind
 * the same address (carrier NAT, or a proxy whose client IP header isn't configured). Invalid
 * tokens cost the IP a token from an auth-failure bucket; once it's empty they get 429 instead
 * of 401. Verification itself is local and cheap (the JWKS refetch has its own cooldown), and
 * the per-IP request limit bounds it.
 */
export async function authenticateHeaders(ctx: Context, headers: IncomingHttpHeaders, ip: string): Promise<Caller> {
  let claims;
  try {
    claims = await ctx.verifier.verify(TokenVerifier.bearer(headers.authorization));
  } catch (error) {
    if (error instanceof AuthError) {
      if (error.status === 401) {
        const throttle = ctx.limiter.take('ipAuthFailures', ip);
        if (!throttle.ok) throw tooMany(throttle.retryAfterSec);
        throw new HttpError(401, error.message, { 'WWW-Authenticate': 'Bearer error="invalid_token"' });
      }
      throw new HttpError(503, error.message, { 'Retry-After': '10' });
    }
    throw error;
  }

  const rawKey = headers['panoptes-key-id'];
  let keyId: string | null = null;
  let keyPublished = false;
  if (rawKey !== undefined) {
    if (typeof rawKey !== 'string' || !isBase64(rawKey) || decodedLength(rawKey) !== 16) {
      throw badRequest('Panoptes-Key-Id must be the base64 key ID of this device.');
    }
    const owner = ctx.relations.keyOwner(rawKey);
    if (owner !== undefined && owner !== claims.sub) throw forbidden('That device key belongs to another account.');
    keyId = rawKey;
    keyPublished = owner === claims.sub;
  }
  return { sub: claims.sub, keyId, keyPublished, exp: claims.exp, ip };
}

export function authenticate(ctx: Context): RequestHandler {
  return async (req, _res, next) => {
    req.caller = await authenticateHeaders(ctx, req.headers, req.clientIp ?? 'unknown');
    const result = ctx.limiter.take('userRequests', req.caller.sub);
    if (!result.ok) throw tooMany(result.retryAfterSec);
    next();
  };
}

export function errorHandler(ctx: Context) {
  return (error: unknown, req: Request, res: Response, _next: NextFunction): void => {
    let status = 500;
    let message = 'Something went wrong on the server.';
    let headers: Record<string, string> = {};
    const type = (error as { type?: unknown })?.type;
    if (error instanceof HttpError) {
      status = error.status;
      message = error.message;
      headers = error.headers;
    } else if (type === 'entity.too.large') {
      status = 413;
      message = 'Request body too large.';
    } else if (type === 'entity.parse.failed') {
      status = 400;
      message = 'Malformed JSON.';
    } else if (type === 'encoding.unsupported' || type === 'charset.unsupported') {
      status = 415;
      message = 'Send UTF-8 JSON.';
    } else {
      ctx.log.error('unhandled error', { route: req.route ? String(req.route.path) : '(unmatched)', ...errorFields(error) });
    }
    if (res.headersSent) {
      res.end();
      return;
    }
    for (const [name, value] of Object.entries(headers)) res.setHeader(name, value);
    res.status(status).json({ error: message });
  };
}
