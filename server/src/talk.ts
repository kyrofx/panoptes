// Walkie-talkie sessions, in memory only. Frames are AES-GCM ciphertext under a session key the
// server never has; they are buffered for a minute so a device woken by a Push to Talk push can
// fetch what it missed (GET /talk/{sessionId}/audio), then dropped.

export interface TalkFrame {
  sessionId: string;
  seq: number;
  nonce: string;
  ciphertext: string;
}

export interface TalkSession {
  id: string;
  fromUserId: string;
  recipients: Set<string>;
  /** The relayed talk_start data, including the sealed session key. */
  start: Record<string, unknown>;
  frames: Array<{ at: number; frame: TalkFrame; bytes: number }>;
  bytes: number;
  lastActivity: number;
  ended: boolean;
}

export const TALK_BUFFER_MS = 60_000;
const MAX_SESSION_BYTES = 2 * 1024 * 1024;
const MAX_TOTAL_BYTES = 64 * 1024 * 1024;
const MAX_SESSIONS = 500;
const MAX_ACTIVE_PER_USER = 3;

export class TalkStore {
  private sessions = new Map<string, TalkSession>();
  private totalBytes = 0;

  constructor(private readonly now: () => number = Date.now) {}

  get(sessionId: string): TalkSession | undefined {
    return this.sessions.get(sessionId);
  }

  /**
   * Starts a session. Fails if the ID belongs to another user (no hijacking an existing
   * session) or the sender has too many open sessions.
   */
  start(id: string, fromUserId: string, recipients: Set<string>, start: Record<string, unknown>): TalkSession | null {
    this.prune();
    const existing = this.sessions.get(id);
    if (existing && existing.fromUserId !== fromUserId) return null;
    if (existing) this.drop(existing);
    let active = 0;
    for (const session of this.sessions.values()) if (session.fromUserId === fromUserId && !session.ended) active++;
    if (active >= MAX_ACTIVE_PER_USER || this.sessions.size >= MAX_SESSIONS) return null;
    const session: TalkSession = {
      id,
      fromUserId,
      recipients,
      start,
      frames: [],
      bytes: 0,
      lastActivity: this.now(),
      ended: false,
    };
    this.sessions.set(id, session);
    return session;
  }

  /** Buffers a frame of a session owned by `fromUserId`. Returns the session, or null to drop the frame. */
  addFrame(fromUserId: string, frame: TalkFrame): TalkSession | null {
    const session = this.sessions.get(frame.sessionId);
    if (!session || session.fromUserId !== fromUserId || session.ended) return null;
    const now = this.now();
    session.lastActivity = now;
    const bytes = frame.ciphertext.length + frame.nonce.length + 64;
    if (session.bytes + bytes <= MAX_SESSION_BYTES && this.totalBytes + bytes <= MAX_TOTAL_BYTES) {
      session.frames.push({ at: now, frame, bytes });
      session.bytes += bytes;
      this.totalBytes += bytes;
    }
    return session;
  }

  end(fromUserId: string, sessionId: string): TalkSession | null {
    const session = this.sessions.get(sessionId);
    if (!session || session.fromUserId !== fromUserId) return null;
    session.ended = true;
    session.lastActivity = this.now();
    return session;
  }

  /** Buffered audio for the sender or a recipient; null for anyone else. */
  read(userId: string, sessionId: string): { start: Record<string, unknown>; frames: TalkFrame[] } | null {
    this.prune();
    const session = this.sessions.get(sessionId);
    if (!session) return null;
    if (session.fromUserId !== userId && !session.recipients.has(userId)) return null;
    return { start: session.start, frames: session.frames.map((entry) => entry.frame) };
  }

  /** Drops frames older than a minute and sessions idle for a minute. */
  prune(): void {
    const cutoff = this.now() - TALK_BUFFER_MS;
    for (const session of this.sessions.values()) {
      if (session.lastActivity < cutoff) {
        this.drop(session);
        continue;
      }
      let index = 0;
      while (index < session.frames.length && session.frames[index]!.at < cutoff) {
        session.bytes -= session.frames[index]!.bytes;
        this.totalBytes -= session.frames[index]!.bytes;
        index++;
      }
      if (index > 0) session.frames.splice(0, index);
    }
  }

  private drop(session: TalkSession): void {
    this.totalBytes -= session.bytes;
    this.sessions.delete(session.id);
  }

  get size(): number {
    return this.sessions.size;
  }
}
