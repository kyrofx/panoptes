import type { TokenVerifier } from './auth.js';
import type { Config } from './config.js';
import type { DB } from './db.js';
import type { Delivery } from './delivery.js';
import type { Hub } from './hub.js';
import type { ClientIpResolver } from './ip.js';
import type { Logger } from './log.js';
import type { Profiles } from './profiles.js';
import type { PushSender } from './push.js';
import type { RateLimiter } from './ratelimit.js';
import type { Relations } from './relations.js';
import type { Sql } from './sql.js';
import type { TalkStore } from './talk.js';

export interface Context {
  config: Config;
  db: DB;
  sql: Sql;
  log: Logger;
  /** Milliseconds since 1970. Injected so tests can move time. */
  now: () => number;
  limiter: RateLimiter;
  ip: ClientIpResolver;
  verifier: TokenVerifier;
  profiles: Profiles;
  relations: Relations;
  hub: Hub;
  push: PushSender;
  delivery: Delivery;
  talk: TalkStore;
}

/** The authenticated caller of a REST request or WebSocket. */
export interface Caller {
  sub: string;
  /** Panoptes-Key-Id, if sent: base64 of 16 bytes and not another user's key. */
  keyId: string | null;
  /** True if `keyId` is a bundle this user has published. */
  keyPublished: boolean;
  /** Access token expiry, seconds since 1970. */
  exp: number;
  ip: string;
}
