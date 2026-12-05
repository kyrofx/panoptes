import type { WebSocket } from 'ws';

// In-memory registry of live WebSocket connections, by user. The server runs as a single
// instance, so this is the whole fan-out layer (see README: scaling out would need a shared
// bus such as Redis pub/sub in front of this class).

export interface Conn {
  readonly id: number;
  readonly userId: string;
  /** Panoptes-Key-Id the device connected with (format-checked, not another user's key). */
  readonly keyId: string | null;
  readonly ws: WebSocket;
  readonly ip: string;
  lastSeen: number;
  invalidMessages: number;
  expiryTimer: NodeJS.Timeout | null;
}

/** Messages that are worthless when late and may be dropped for a slow consumer. */
const DROP_AT_BYTES = 1024 * 1024;
/** A consumer this far behind is disconnected; the app reconnects and resyncs. */
const KILL_AT_BYTES = 4 * 1024 * 1024;
export const MAX_CONNECTIONS_PER_USER = 10;

export function encode(type: string, data: unknown): string {
  return JSON.stringify({ type, data });
}

export interface SendOptions {
  /** Skip connections from this device (the sender's own socket). */
  exceptKeyId?: string | null;
  droppable?: boolean;
}

export class Hub {
  private byUser = new Map<string, Set<Conn>>();
  private nextId = 1;

  newId(): number {
    return this.nextId++;
  }

  /** Registers a connection; returns connections that must be closed to respect the per-user cap. */
  add(conn: Conn): Conn[] {
    let set = this.byUser.get(conn.userId);
    if (!set) {
      set = new Set();
      this.byUser.set(conn.userId, set);
    }
    set.add(conn);
    const evicted: Conn[] = [];
    while (set.size > MAX_CONNECTIONS_PER_USER) {
      const oldest = set.values().next().value as Conn;
      set.delete(oldest);
      evicted.push(oldest);
    }
    return evicted;
  }

  remove(conn: Conn): void {
    const set = this.byUser.get(conn.userId);
    if (!set) return;
    set.delete(conn);
    if (set.size === 0) this.byUser.delete(conn.userId);
  }

  connectionsOf(userId: string): Conn[] {
    return [...(this.byUser.get(userId) ?? [])];
  }

  all(): Conn[] {
    const result: Conn[] = [];
    for (const set of this.byUser.values()) result.push(...set);
    return result;
  }

  get size(): number {
    let count = 0;
    for (const set of this.byUser.values()) count += set.size;
    return count;
  }

  isOnline(userId: string): boolean {
    return (this.byUser.get(userId)?.size ?? 0) > 0;
  }

  /** True if the device with this key has a live socket. */
  isKeyConnected(userId: string, keyId: string | null): boolean {
    if (!keyId) return false;
    for (const conn of this.byUser.get(userId) ?? []) if (conn.keyId === keyId) return true;
    return false;
  }

  sendToUser(userId: string, message: string, options: SendOptions = {}): number {
    let sent = 0;
    for (const conn of this.byUser.get(userId) ?? []) {
      if (options.exceptKeyId && conn.keyId === options.exceptKeyId) continue;
      if (this.write(conn, message, options.droppable ?? false)) sent++;
    }
    return sent;
  }

  sendToUsers(userIds: Iterable<string>, message: string, options: SendOptions = {}): void {
    for (const userId of new Set(userIds)) this.sendToUser(userId, message, options);
  }

  /** Sends only to the connections of one device (key ID) owned by `userId`. */
  sendToKey(userId: string, keyId: string, message: string): number {
    let sent = 0;
    for (const conn of this.byUser.get(userId) ?? []) {
      if (conn.keyId === keyId && this.write(conn, message, false)) sent++;
    }
    return sent;
  }

  write(conn: Conn, message: string, droppable: boolean): boolean {
    const ws = conn.ws;
    if (ws.readyState !== ws.OPEN) return false;
    if (ws.bufferedAmount > KILL_AT_BYTES) {
      ws.terminate();
      return false;
    }
    if (droppable && ws.bufferedAmount > DROP_AT_BYTES) return false;
    ws.send(message);
    return true;
  }
}
