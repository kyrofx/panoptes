import { encode, type Hub, type SendOptions } from './hub.js';
import { errorFields, type Logger } from './log.js';
import type { Profiles } from './profiles.js';
import type { PushSender, PushTarget } from './push.js';
import type { Sql } from './sql.js';

// Delivery = WebSocket fan-out plus APNs for devices that aren't connected. Push payloads
// carry the sender's display name and the kind of event, never content (docs/API.md, APNs).

export interface DeviceRow {
  user_id: string;
  device_id: string;
  apns_token: string | null;
  ptt_token: string | null;
  apns_env: string;
  key_id: string | null;
}

export type SafetyKind =
  | 'sos'
  | 'sos_ended'
  | 'check_in_missed'
  | 'low_battery'
  | 'offline'
  | 'crash'
  | 'trip_started'
  | 'trip_deviation'
  | 'trip_stationary'
  | 'trip_late'
  | 'trip_arrived'
  | 'trip_ended';

export const SAFETY_BANNERS: Record<SafetyKind, (name: string) => string> = {
  sos: (n) => `${n} started an SOS`,
  sos_ended: (n) => `${n} ended their SOS`,
  check_in_missed: (n) => `${n} missed a check-in`,
  low_battery: (n) => `${n}’s battery is low`,
  offline: (n) => `${n}’s phone went offline`,
  crash: (n) => `${n} may have been in a crash`,
  trip_started: (n) => `${n} started a trip`,
  trip_deviation: (n) => `${n} left their route`,
  trip_stationary: (n) => `${n} stopped moving during a trip`,
  trip_late: (n) => `${n} is running late`,
  trip_arrived: (n) => `${n} arrived`,
  trip_ended: (n) => `${n} ended their trip`,
};

/**
 * Safety alerts that are pushed to every device of the recipient, even one with an open socket:
 * a socket can look alive for up to a minute after iOS suspends the app, and these must not
 * be missed.
 */
export const URGENT_SAFETY: ReadonlySet<SafetyKind> = new Set(['sos', 'crash', 'check_in_missed', 'offline', 'trip_late']);

export interface AlertSpec {
  /** The user the banner is about; their Aegis display name is the only name in it. */
  aboutUserId: string;
  banner: (name: string) => string;
  category: string;
  extra?: Record<string, string>;
  timeSensitive?: boolean;
  /** Push even to devices with a live socket. */
  always?: boolean;
  ttlSec?: number;
}

export class Delivery {
  constructor(
    private readonly sql: Sql,
    private readonly hub: Hub,
    private readonly push: PushSender,
    private readonly profiles: Profiles,
    private readonly log: Logger,
  ) {}

  /** Socket fan-out to every live connection of `userIds`. */
  send(userIds: Iterable<string>, type: string, data: unknown, options: SendOptions = {}): void {
    this.hub.sendToUsers(userIds, encode(type, data), options);
  }

  devicesOf(userId: string): DeviceRow[] {
    return this.sql.all<DeviceRow>(
      'SELECT user_id, device_id, apns_token, ptt_token, apns_env, key_id FROM devices WHERE user_id = ?',
      userId,
    );
  }

  device(userId: string, deviceId: string): DeviceRow | undefined {
    return this.sql.get<DeviceRow>(
      'SELECT user_id, device_id, apns_token, ptt_token, apns_env, key_id FROM devices WHERE user_id = ? AND device_id = ?',
      userId,
      deviceId,
    );
  }

  /** Visible push (fire and forget). */
  alert(userIds: Iterable<string>, spec: AlertSpec): void {
    if (!this.push.enabled) return;
    const recipients = [...new Set(userIds)];
    if (recipients.length === 0) return;
    void this.sendAlerts(recipients, spec).catch((error) => this.log.warn('push failed', errorFields(error)));
  }

  private async sendAlerts(recipients: string[], spec: AlertSpec): Promise<void> {
    const name = await this.profiles.displayName(spec.aboutUserId);
    const aps: Record<string, unknown> = {
      alert: { body: spec.banner(name) },
      sound: 'default',
      category: spec.category,
    };
    if (spec.timeSensitive) aps['interruption-level'] = 'time-sensitive';
    const payload = { aps, userId: spec.aboutUserId, ...spec.extra };
    const expiration = Math.floor(Date.now() / 1000) + (spec.ttlSec ?? 3600);
    const sends: Promise<unknown>[] = [];
    for (const userId of recipients) {
      for (const device of this.devicesOf(userId)) {
        if (!device.apns_token) continue;
        if (!spec.always && this.hub.isKeyConnected(userId, device.key_id)) continue;
        sends.push(this.push.send('alert', this.target(device, device.apns_token), payload, { priority: 10, expiration }));
      }
    }
    await Promise.allSettled(sends);
  }

  /** Silent background push to specific devices (fire and forget). */
  silent(devices: DeviceRow[], payload: Record<string, string>, ttlSec: number): void {
    if (!this.push.enabled) return;
    const body = { aps: { 'content-available': 1 }, ...payload };
    const expiration = Math.floor(Date.now() / 1000) + ttlSec;
    for (const device of devices) {
      if (!device.apns_token) continue;
      void this.push
        .send('background', this.target(device, device.apns_token), body, { priority: 5, expiration })
        .catch((error) => this.log.warn('push failed', errorFields(error)));
    }
  }

  /**
   * Push to Talk: a pushtotalk push to every recipient device that has a PTT token. Devices
   * without one get a visible TALK banner instead, if they aren't connected.
   */
  pushToTalk(userIds: Iterable<string>, sessionId: string, fromUserId: string): void {
    if (!this.push.enabled) return;
    const recipients = [...new Set(userIds)];
    void (async () => {
      const fromName = await this.profiles.displayName(fromUserId);
      const fallback: string[] = [];
      for (const userId of recipients) {
        let hasPtt = false;
        for (const device of this.devicesOf(userId)) {
          if (!device.ptt_token) continue;
          hasPtt = true;
          void this.push
            .send(
              'pushtotalk',
              this.target(device, device.ptt_token),
              { aps: {}, sessionId, fromUserId, fromName },
              { priority: 10, expiration: 0 },
            )
            .catch((error) => this.log.warn('push failed', errorFields(error)));
        }
        if (!hasPtt) fallback.push(userId);
      }
      this.alert(fallback, { aboutUserId: fromUserId, banner: (n) => `${n} is talking`, category: 'TALK', ttlSec: 60 });
    })().catch((error) => this.log.warn('push failed', errorFields(error)));
  }

  private target(device: DeviceRow, token: string): PushTarget {
    return { userId: device.user_id, deviceId: device.device_id, token, environment: device.apns_env };
  }
}
