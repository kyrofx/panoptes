// In-memory token buckets. Single instance only (see README): limits reset on restart.

export interface BucketSpec {
  /** Burst size. */
  capacity: number;
  /** Tokens added per second. */
  refillPerSec: number;
}

/** Every limit the server applies, in one place. */
export const LIMITS = {
  // Per client IP.
  ipRequests: { capacity: 600, refillPerSec: 10 },
  ipAuthFailures: { capacity: 30, refillPerSec: 0.5 },
  ipWebSocketUpgrades: { capacity: 30, refillPerSec: 0.5 },
  ipInviteFailures: { capacity: 30, refillPerSec: 30 / 3600 },
  ipShareViewer: { capacity: 60, refillPerSec: 1 },
  shareCodeReads: { capacity: 120, refillPerSec: 2 },
  // Per user.
  userRequests: { capacity: 300, refillPerSec: 10 },
  inviteAccept: { capacity: 10, refillPerSec: 1 / 60 },
  inviteFailures: { capacity: 20, refillPerSec: 20 / 3600 },
  inviteCreate: { capacity: 20, refillPerSec: 20 / 3600 },
  circleCreate: { capacity: 10, refillPerSec: 10 / 3600 },
  circleWrite: { capacity: 60, refillPerSec: 1 },
  locationWrite: { capacity: 60, refillPerSec: 2 },
  eventWrite: { capacity: 30, refillPerSec: 0.5 },
  ping: { capacity: 20, refillPerSec: 1 / 6 },
  userRequest: { capacity: 10, refillPerSec: 0.1 },
  eta: { capacity: 30, refillPerSec: 0.5 },
  sos: { capacity: 5, refillPerSec: 1 / 60 },
  safetyWrite: { capacity: 20, refillPerSec: 1 / 6 },
  alert: { capacity: 10, refillPerSec: 1 / 60 },
  share: { capacity: 10, refillPerSec: 1 / 60 },
  shareLocation: { capacity: 60, refillPerSec: 2 },
  keysPublish: { capacity: 10, refillPerSec: 1 / 60 },
  keysRead: { capacity: 120, refillPerSec: 2 },
  grantPublish: { capacity: 120, refillPerSec: 2 },
  grantRequest: { capacity: 60, refillPerSec: 1 },
  /** docs/API.md: at most one key_request a minute per (requester device, sender device). */
  grantRequestPair: { capacity: 1, refillPerSec: 1 / 60 },
  deviceWrite: { capacity: 20, refillPerSec: 1 / 30 },
  findDevice: { capacity: 6, refillPerSec: 1 / 30 },
  nearby: { capacity: 30, refillPerSec: 1 },
  talkRead: { capacity: 60, refillPerSec: 2 },
  // Per WebSocket connection.
  wsMessages: { capacity: 400, refillPerSec: 100 },
  wsLocation: { capacity: 30, refillPerSec: 2 },
  wsTalkStart: { capacity: 10, refillPerSec: 0.5 },
  wsTalkAudio: { capacity: 300, refillPerSec: 80 },
} satisfies Record<string, BucketSpec>;

export type LimitName = keyof typeof LIMITS;

interface Bucket {
  tokens: number;
  updated: number;
  spec: BucketSpec;
}

export interface TakeResult {
  ok: boolean;
  retryAfterSec: number;
}

const MAX_BUCKETS = 200_000;

export class RateLimiter {
  private buckets = new Map<string, Bucket>();

  constructor(private readonly now: () => number = Date.now) {}

  take(name: LimitName, key: string, cost = 1): TakeResult {
    return this.takeSpec(name, LIMITS[name], key, cost);
  }

  /** Checks without consuming. */
  peek(name: LimitName, key: string, cost = 1): boolean {
    const bucket = this.refill(`${name}:${key}`, LIMITS[name]);
    return bucket.tokens >= cost;
  }

  takeSpec(name: string, spec: BucketSpec, key: string, cost = 1): TakeResult {
    const bucket = this.refill(`${name}:${key}`, spec);
    if (bucket.tokens >= cost) {
      bucket.tokens -= cost;
      return { ok: true, retryAfterSec: 0 };
    }
    const missing = cost - bucket.tokens;
    return { ok: false, retryAfterSec: Math.max(1, Math.ceil(missing / spec.refillPerSec)) };
  }

  private refill(id: string, spec: BucketSpec): Bucket {
    const now = this.now();
    let bucket = this.buckets.get(id);
    if (!bucket) {
      if (this.buckets.size >= MAX_BUCKETS) this.evict();
      bucket = { tokens: spec.capacity, updated: now, spec };
      this.buckets.set(id, bucket);
      return bucket;
    }
    const elapsed = Math.max(0, now - bucket.updated) / 1000;
    bucket.tokens = Math.min(spec.capacity, bucket.tokens + elapsed * spec.refillPerSec);
    bucket.updated = now;
    return bucket;
  }

  /** Drops buckets that have refilled completely; they carry no state. */
  sweep(): void {
    const now = this.now();
    for (const [id, bucket] of this.buckets) {
      const elapsed = Math.max(0, now - bucket.updated) / 1000;
      if (bucket.tokens + elapsed * bucket.spec.refillPerSec >= bucket.spec.capacity) this.buckets.delete(id);
    }
  }

  private evict(): void {
    this.sweep();
    if (this.buckets.size < MAX_BUCKETS) return;
    // Still full: drop the oldest half (Map keeps insertion order).
    let toDrop = Math.floor(this.buckets.size / 2);
    for (const id of this.buckets.keys()) {
      if (toDrop-- <= 0) break;
      this.buckets.delete(id);
    }
  }

  get size(): number {
    return this.buckets.size;
  }
}
