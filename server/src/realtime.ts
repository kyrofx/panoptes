import http from 'node:http';
import type { Duplex } from 'node:stream';
import { WebSocketServer, type RawData, type WebSocket } from 'ws';
import { z } from 'zod';
import type { Caller, Context } from './context.js';
import { encode, type Conn } from './hub.js';
import { authenticateHeaders, HttpError, parse } from './http.js';
import { errorFields } from './log.js';
import { allowedFor, intersect, sealedFrom } from './routes/common.js';
import { reportLocation } from './routes/locations.js';
import { audience, base64Bytes, opaqueId, sessionId, userId } from './validation.js';

// GET /v1/realtime (wss at the edge). The token is verified before the upgrade completes, so
// an unauthenticated client never gets a socket. Fan-out targets are computed per message from
// the database (relations.ts), which is how every connection is "subscribed" to all of its
// user's circles without any subscription state to go stale.

export const REALTIME_PATH = '/v1/realtime';
const MAX_MESSAGE_BYTES = 64 * 1024;
const HEARTBEAT_MS = 25_000;
/** No frame, ping or pong from the client for this long: the socket is dead (app suspended). */
const IDLE_TIMEOUT_MS = 70_000;
const MAX_INVALID_MESSAGES = 20;
const MAX_TALK_FRAME_BYTES = 16 * 1024;

const envelope = z.object({ type: z.string().max(32), data: z.unknown() });

const talkStartBody = z.strictObject({
  sessionId,
  circleId: opaqueId.nullish(),
  toUserIds: z.array(userId).max(50).nullish(),
  audience,
  sealed: z.unknown(),
});
const talkAudioBody = z.strictObject({
  sessionId,
  seq: z.number().int().min(0).max(2 ** 31 - 1),
  nonce: base64Bytes(12),
  ciphertext: base64Bytes(16, MAX_TALK_FRAME_BYTES),
});
const talkEndBody = z.strictObject({ sessionId });

interface LiveConn extends Conn {
  caller: Caller;
}

function reject(socket: Duplex, status: number, message: string, headers: Record<string, string> = {}): void {
  if (socket.destroyed) return;
  const body = JSON.stringify({ error: message });
  const lines = [
    `HTTP/1.1 ${status} ${http.STATUS_CODES[status] ?? 'Error'}`,
    'Connection: close',
    'Content-Type: application/json; charset=utf-8',
    `Content-Length: ${Buffer.byteLength(body)}`,
    'Cache-Control: no-store',
    ...Object.entries(headers).map(([name, value]) => `${name}: ${value}`),
  ];
  socket.end(`${lines.join('\r\n')}\r\n\r\n${body}`);
  setTimeout(() => socket.destroy(), 1000).unref();
}

export function attachRealtime(server: http.Server, ctx: Context): { close(): void } {
  const wss = new WebSocketServer({
    noServer: true,
    maxPayload: MAX_MESSAGE_BYTES,
    // No compression: avoids compression oracles and inflate memory blowups.
    perMessageDeflate: false,
    clientTracking: false,
  });
  const allowedOrigin = new URL(ctx.config.publicBaseUrl).origin;

  server.on('upgrade', (req: http.IncomingMessage, socket: Duplex, head: Buffer) => {
    socket.on('error', () => socket.destroy());
    void (async () => {
      const path = (req.url ?? '/').split('?')[0];
      if (path !== REALTIME_PATH) return reject(socket, 404, 'Not found.');
      const ip = ctx.ip.resolve(req);
      if (!ctx.limiter.take('ipWebSocketUpgrades', ip).ok || !ctx.limiter.take('ipRequests', ip).ok) {
        return reject(socket, 429, 'Too many requests. Try again later.', { 'Retry-After': '30' });
      }
      // The app sends no Origin. Browsers always do; none of ours needs this socket.
      const origin = req.headers.origin;
      if (origin !== undefined && origin !== allowedOrigin) return reject(socket, 403, 'Origin not allowed.');
      let me: Caller;
      try {
        me = await authenticateHeaders(ctx, req.headers, ip);
      } catch (error) {
        if (error instanceof HttpError) return reject(socket, error.status, error.message, error.headers);
        ctx.log.error('websocket auth error', errorFields(error));
        return reject(socket, 500, 'Something went wrong on the server.');
      }
      if (socket.destroyed) return;
      wss.handleUpgrade(req, socket, head, (ws) => onConnection(ws, me));
    })();
  });

  function onConnection(ws: WebSocket, me: Caller): void {
    const conn: LiveConn = {
      id: ctx.hub.newId(),
      userId: me.sub,
      keyId: me.keyId,
      ws,
      ip: me.ip,
      lastSeen: Date.now(),
      invalidMessages: 0,
      expiryTimer: null,
      caller: me,
    };
    for (const old of ctx.hub.add(conn)) old.ws.close(4008, 'Too many connections');
    // docs/API.md: close when the token the socket was opened with expires; the app reconnects.
    conn.expiryTimer = setTimeout(() => ws.close(4001, 'Access token expired'), Math.max(0, me.exp * 1000 - Date.now()));
    conn.expiryTimer.unref();
    const touch = () => {
      conn.lastSeen = Date.now();
    };
    ws.on('ping', touch);
    ws.on('pong', touch);
    ws.on('message', (data: RawData, isBinary: boolean) => {
      touch();
      onMessage(conn, data, isBinary);
    });
    ws.on('error', (error) => ctx.log.debug('websocket error', { conn: conn.id, ...errorFields(error) }));
    ws.on('close', (code) => {
      if (conn.expiryTimer) clearTimeout(conn.expiryTimer);
      ctx.hub.remove(conn);
      ctx.log.info('websocket closed', { user: conn.userId, conn: conn.id, code });
    });
    ctx.log.info('websocket open', { user: conn.userId, conn: conn.id });
    // The app marks the socket connected on the first message it receives.
    ctx.hub.write(conn, encode('ready', {}), false);
  }

  function invalid(conn: LiveConn, reason: string): void {
    conn.invalidMessages++;
    ctx.log.debug('websocket message rejected', { user: conn.userId, conn: conn.id, reason });
    if (conn.invalidMessages > MAX_INVALID_MESSAGES) conn.ws.close(1008, 'Too many invalid messages');
  }

  function onMessage(conn: LiveConn, data: RawData, isBinary: boolean): void {
    if (isBinary) {
      conn.ws.close(1003, 'Text frames only');
      return;
    }
    if (!ctx.limiter.take('wsMessages', `conn:${conn.id}`).ok) return;
    let message: z.infer<typeof envelope>;
    try {
      const raw = Array.isArray(data) ? Buffer.concat(data) : Buffer.from(data as ArrayBuffer);
      const parsed = envelope.safeParse(JSON.parse(raw.toString('utf8')));
      if (!parsed.success) return invalid(conn, 'envelope');
      message = parsed.data;
    } catch {
      return invalid(conn, 'json');
    }
    try {
      switch (message.type) {
        case 'location':
          if (!ctx.limiter.take('wsLocation', `conn:${conn.id}`).ok) return;
          if (!ctx.limiter.take('locationWrite', conn.userId).ok) return;
          reportLocation(ctx, conn.caller, message.data);
          return;
        case 'talk_start':
          if (!ctx.limiter.take('wsTalkStart', `conn:${conn.id}`).ok) return;
          talkStart(conn.caller, message.data);
          return;
        case 'talk_audio':
          if (!ctx.limiter.take('wsTalkAudio', `conn:${conn.id}`).ok) return;
          talkAudio(conn.caller, message.data);
          return;
        case 'talk_end':
          talkEnd(conn.caller, message.data);
          return;
        default:
          return invalid(conn, 'type');
      }
    } catch (error) {
      if (error instanceof HttpError) return invalid(conn, `${message.type}:${error.status}`);
      ctx.log.error('websocket handler failed', { type: message.type, ...errorFields(error) });
    }
  }

  function talkStart(me: Caller, raw: unknown): void {
    const body = parse(talkStartBody, raw);
    const sealed = sealedFrom(ctx, me, body.sealed, 'talk_start');
    let allowed: Set<string>;
    let toUserIds: string[] | undefined;
    if (body.toUserIds && body.toUserIds.length > 0) {
      toUserIds = [...new Set(body.toUserIds)].filter((id) => id !== me.sub && ctx.relations.sharesCircle(me.sub, id));
      allowed = new Set(toUserIds);
    } else if (body.circleId) {
      allowed = allowedFor(ctx, me, { circleId: body.circleId });
    } else {
      throw new HttpError(400, 'Name a circle or recipients.');
    }
    const recipients = intersect(body.audience, allowed, me.sub);
    const data = {
      sessionId: body.sessionId,
      fromUserId: me.sub,
      ...(body.circleId ? { circleId: body.circleId } : {}),
      ...(toUserIds ? { toUserIds } : {}),
      sealed,
    };
    if (!ctx.talk.start(body.sessionId, me.sub, new Set(recipients), data)) throw new HttpError(409, 'Session unavailable.');
    ctx.delivery.send(recipients, 'talk_start', data);
    ctx.delivery.pushToTalk(recipients, body.sessionId, me.sub);
  }

  function talkAudio(me: Caller, raw: unknown): void {
    const frame = parse(talkAudioBody, raw);
    const session = ctx.talk.addFrame(me.sub, frame);
    if (!session) return;
    ctx.delivery.send(session.recipients, 'talk_audio', { ...frame, fromUserId: me.sub }, { droppable: true });
  }

  function talkEnd(me: Caller, raw: unknown): void {
    const body = parse(talkEndBody, raw);
    const session = ctx.talk.end(me.sub, body.sessionId);
    if (!session) return;
    ctx.delivery.send(session.recipients, 'talk_end', { sessionId: body.sessionId, fromUserId: me.sub });
  }

  const heartbeat = setInterval(() => {
    const now = Date.now();
    for (const conn of ctx.hub.all()) {
      if (now - conn.lastSeen > IDLE_TIMEOUT_MS) conn.ws.terminate();
      else if (conn.ws.readyState === conn.ws.OPEN) conn.ws.ping();
    }
  }, HEARTBEAT_MS);
  heartbeat.unref();

  return {
    close() {
      clearInterval(heartbeat);
      for (const conn of ctx.hub.all()) conn.ws.close(1001, 'Server shutting down');
      wss.close();
    },
  };
}
