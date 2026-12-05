import http from 'node:http';
import type { AddressInfo } from 'node:net';
import express, { Router } from 'express';
import { TokenVerifier, type VerifierOptions } from './auth.js';
import type { Config } from './config.js';
import type { Context } from './context.js';
import { openDatabase } from './db.js';
import { Delivery } from './delivery.js';
import { authenticate, clientIp, errorHandler, limitIp, requestLogger, securityHeaders } from './http.js';
import { Hub } from './hub.js';
import { ClientIpResolver } from './ip.js';
import { startJobs } from './jobs.js';
import { createLogger, type Logger } from './log.js';
import { Profiles } from './profiles.js';
import { Apns, type PushSender } from './push.js';
import { RateLimiter } from './ratelimit.js';
import { attachRealtime } from './realtime.js';
import { Relations } from './relations.js';
import { circleRoutes } from './routes/circles.js';
import { commsRoutes } from './routes/comms.js';
import { deviceRoutes } from './routes/devices.js';
import { keyRoutes } from './routes/keys.js';
import { locationRoutes } from './routes/locations.js';
import { safetyRoutes } from './routes/safety.js';
import { loadViewer, shareRoutes, viewerRoutes } from './routes/shares.js';
import { Sql } from './sql.js';
import { TalkStore } from './talk.js';

export interface ServerOptions {
  config: Config;
  log?: Logger;
  now?: () => number;
  /** Replaces APNs (tests). */
  push?: PushSender;
  apnsOrigins?: { production: string; sandbox: string };
  verifier?: VerifierOptions;
  /** Start the deadline and cleanup timers (default true). */
  jobs?: boolean;
}

export interface PanoptesServer {
  ctx: Context;
  server: http.Server;
  listen(port?: number): Promise<number>;
  close(): Promise<void>;
}

export function createApp(ctx: Context): express.Express {
  const viewer = loadViewer(ctx.config.viewerDir);
  const app = express();
  app.disable('x-powered-by');
  app.set('etag', false);
  app.set('trust proxy', false); // client IPs come from ClientIpResolver
  app.set('query parser', 'simple');

  app.use(securityHeaders);
  // Health first: not logged, not rate limited, no details.
  app.get('/healthz', (_req, res) => {
    try {
      ctx.sql.get('SELECT 1');
      res.json({ status: 'ok' });
    } catch {
      res.status(503).json({ status: 'unavailable' });
    }
  });
  app.use(clientIp(ctx));
  app.use(requestLogger(ctx));
  app.use(limitIp(ctx, 'ipRequests'));

  app.use(viewerRoutes(ctx, viewer));

  const api = Router();
  api.use(authenticate(ctx));
  api.use(circleRoutes(ctx));
  api.use(locationRoutes(ctx));
  api.use(keyRoutes(ctx));
  api.use(deviceRoutes(ctx));
  api.use(commsRoutes(ctx));
  api.use(safetyRoutes(ctx));
  api.use(shareRoutes(ctx));
  app.use('/v1', api);

  app.use((_req, res) => {
    res.status(404).json({ error: 'Not found.' });
  });
  app.use(errorHandler(ctx));
  return app;
}

export async function createServer(options: ServerOptions): Promise<PanoptesServer> {
  const { config } = options;
  const log = options.log ?? createLogger(config.logLevel);
  const now = options.now ?? Date.now;
  const db = openDatabase(config.databasePath);
  const sql = new Sql(db);
  const hub = new Hub();
  const profiles = new Profiles(config.aegis, log, now);
  if (!profiles.enabled) log.warn('AEGIS_API_KEY is not set: member names and avatars are placeholders');

  let push = options.push;
  if (!push) {
    const apns = new Apns(
      config.apns,
      log,
      (token, kind) => {
        const column = kind === 'ptt' ? 'ptt_token' : 'apns_token';
        const result = sql.run(`UPDATE devices SET ${column} = NULL WHERE ${column} = ?`, token);
        log.info('dropped unregistered push token', { kind, devices: result.changes });
      },
      options.apnsOrigins,
    );
    if (config.apns) await apns.init();
    else log.warn('push notifications are off', { reason: config.apnsDisabledReason });
    push = apns;
  }

  const ctx: Context = {
    config,
    db,
    sql,
    log,
    now,
    limiter: new RateLimiter(now),
    ip: new ClientIpResolver(config.proxy.clientIpHeader, config.proxy.trustedProxies, () =>
      log.warn(
        'requests come through a proxy but CLIENT_IP_HEADER is none: every client shares one IP in the rate limits. ' +
          'Set CLIENT_IP_HEADER (cf-connecting-ip behind Cloudflare)',
      ),
    ),
    verifier: new TokenVerifier(config.oidc, log, options.verifier),
    profiles,
    relations: new Relations(sql, now),
    hub,
    push,
    delivery: new Delivery(sql, hub, push, profiles, log),
    talk: new TalkStore(now),
  };

  const server = http.createServer({ maxHeaderSize: 16 * 1024 }, createApp(ctx));
  server.headersTimeout = 15_000;
  server.requestTimeout = 30_000;
  // Longer than Traefik's idle timeout so the proxy, not us, closes idle keep-alive connections.
  server.keepAliveTimeout = 95_000;
  const realtime = attachRealtime(server, ctx);
  const stopJobs = options.jobs === false ? () => {} : startJobs(ctx);

  return {
    ctx,
    server,
    listen(port = config.port) {
      return new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(port, () => {
          server.off('error', reject);
          resolve((server.address() as AddressInfo).port);
        });
      });
    },
    async close() {
      stopJobs();
      realtime.close();
      await new Promise<void>((resolve) => {
        server.close(() => resolve());
        server.closeAllConnections();
      });
      ctx.push.close();
      db.close();
    },
  };
}
