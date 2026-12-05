import { z } from 'zod';
import type { Config } from './config.js';
import { errorFields, type Logger } from './log.js';
import { USER_ID_RE } from './validation.js';

// Names and avatars come from Aegis (GET /api/v1/users/{id} with an API key that has the
// user:read scope), never from the app. Results are cached briefly. Without AEGIS_API_KEY, or
// when Aegis is unreachable, a neutral placeholder is used.

export interface Profile {
  /** Null when Aegis has no name for the user or could not be asked. */
  name: string | null;
  avatarURL: string | null;
}

const aegisUser = z.object({
  id: z.string(),
  username: z.string().nullish(),
  display_name: z.string().nullish(),
  first_name: z.string().nullish(),
  last_name: z.string().nullish(),
  avatar_url: z.string().nullish(),
});

const HIT_TTL_MS = 10 * 60_000;
const MISS_TTL_MS = 60_000;
const MAX_ENTRIES = 10_000;
const MAX_CONCURRENT = 8;
const MAX_RESPONSE_BYTES = 64 * 1024;

export const MEMBER_FALLBACK_NAME = 'Panoptes user';

function cleanText(value: string | null | undefined, max: number): string | null {
  if (!value) return null;
  const cleaned = value.replace(/[\u0000-\u001f\u007f​-‏‪-‮⁦-⁩]/g, '').trim();
  return cleaned ? cleaned.slice(0, max) : null;
}

export class Profiles {
  private cache = new Map<string, { profile: Profile; expires: number }>();
  private inflight = new Map<string, Promise<Profile>>();
  private active = 0;
  private waiting: Array<() => void> = [];

  constructor(
    private readonly aegis: Config['aegis'],
    private readonly log: Logger,
    private readonly now: () => number = Date.now,
  ) {}

  get enabled(): boolean {
    return this.aegis.apiKey !== null;
  }

  async get(userId: string): Promise<Profile> {
    const cached = this.cache.get(userId);
    if (cached && cached.expires > this.now()) return cached.profile;
    if (!this.enabled || !USER_ID_RE.test(userId)) return { name: null, avatarURL: null };
    let pending = this.inflight.get(userId);
    if (!pending) {
      pending = this.fetchProfile(userId).finally(() => this.inflight.delete(userId));
      this.inflight.set(userId, pending);
    }
    return pending;
  }

  async getMany(userIds: Iterable<string>): Promise<Map<string, Profile>> {
    const unique = [...new Set(userIds)];
    const profiles = await Promise.all(unique.map((id) => this.get(id)));
    return new Map(unique.map((id, index) => [id, profiles[index]!]));
  }

  /** Display name for push banners: "Sam sent you a ping". */
  async displayName(userId: string): Promise<string> {
    return (await this.get(userId)).name ?? 'Someone';
  }

  private async fetchProfile(userId: string): Promise<Profile> {
    await this.acquire();
    let profile: Profile = { name: null, avatarURL: null };
    let ttl = MISS_TTL_MS;
    try {
      const response = await fetch(`${this.aegis.apiUrl}/api/v1/users/${encodeURIComponent(userId)}`, {
        headers: { authorization: `Bearer ${this.aegis.apiKey}`, accept: 'application/json' },
        redirect: 'error',
        signal: AbortSignal.timeout(3000),
      });
      if (response.ok) {
        const text = await response.text();
        if (text.length <= MAX_RESPONSE_BYTES) {
          const parsed = aegisUser.safeParse(JSON.parse(text));
          if (parsed.success && parsed.data.id === userId) {
            profile = this.toProfile(parsed.data);
            ttl = HIT_TTL_MS;
          }
        }
      } else if (response.status !== 404) {
        this.log.warn('aegis profile lookup failed', { status: response.status });
      } else {
        ttl = HIT_TTL_MS;
      }
    } catch (error) {
      this.log.warn('aegis profile lookup failed', errorFields(error));
    } finally {
      this.release();
    }
    this.remember(userId, profile, ttl);
    return profile;
  }

  private toProfile(user: z.infer<typeof aegisUser>): Profile {
    const full = [cleanText(user.first_name, 50), cleanText(user.last_name, 50)].filter(Boolean).join(' ');
    const name = cleanText(user.display_name, 100) ?? (full || null) ?? cleanText(user.username, 100);
    return { name, avatarURL: this.avatarURL(user.avatar_url) };
  }

  /** Aegis stores uploaded avatars as paths on its own host. Only HTTPS URLs are passed on. */
  private avatarURL(raw: string | null | undefined): string | null {
    if (!raw) return null;
    try {
      const url = new URL(raw, this.aegis.apiUrl);
      if (url.protocol !== 'https:') return null;
      if (url.username || url.password) return null;
      return url.href.length <= 2048 ? url.href : null;
    } catch {
      return null;
    }
  }

  private remember(userId: string, profile: Profile, ttl: number): void {
    if (this.cache.size >= MAX_ENTRIES) {
      const oldest = this.cache.keys().next().value;
      if (oldest !== undefined) this.cache.delete(oldest);
    }
    this.cache.delete(userId);
    this.cache.set(userId, { profile, expires: this.now() + ttl });
  }

  private async acquire(): Promise<void> {
    if (this.active < MAX_CONCURRENT) {
      this.active++;
      return;
    }
    await new Promise<void>((resolve) => this.waiting.push(resolve));
    this.active++;
  }

  private release(): void {
    this.active--;
    this.waiting.shift()?.();
  }
}
