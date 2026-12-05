import type { IncomingMessage } from 'node:http';
import net from 'node:net';
import type { ClientIpHeader } from './config.js';

// Client IP for rate limiting. A forwarding header is believed only when the TCP peer is one
// of TRUSTED_PROXIES (by default loopback and private ranges, i.e. Traefik on the Docker
// network). Behind Cloudflare set CLIENT_IP_HEADER=cf-connecting-ip, and make sure the origin
// only accepts traffic from Cloudflare, or anyone reaching Traefik directly can pick their IP.

export function normalizeIp(address: string | undefined): string {
  if (!address) return 'unknown';
  const trimmed = address.trim();
  const mapped = /^::ffff:(\d+\.\d+\.\d+\.\d+)$/i.exec(trimmed);
  return mapped ? mapped[1]! : trimmed;
}

export class ClientIpResolver {
  private readonly trusted = new net.BlockList();
  private proxyHintReported = false;

  constructor(
    private readonly header: ClientIpHeader,
    trustedProxies: string[],
    /**
     * Called once if CLIENT_IP_HEADER is `none` but requests arrive from a trusted proxy that
     * adds forwarding headers: every client then shares the proxy's IP in the rate limits.
     */
    private readonly onUnusedProxyHeaders: () => void = () => {},
  ) {
    for (const entry of trustedProxies) {
      const [address, prefixText] = entry.split('/');
      const family = net.isIP(address ?? '');
      if (!address || family === 0) throw new Error(`TRUSTED_PROXIES: "${entry}" is not an IP address or CIDR`);
      const type = family === 6 ? 'ipv6' : 'ipv4';
      if (prefixText === undefined) {
        this.trusted.addAddress(address, type);
      } else {
        const prefix = Number(prefixText);
        if (!Number.isInteger(prefix) || prefix < 0 || prefix > (family === 6 ? 128 : 32)) {
          throw new Error(`TRUSTED_PROXIES: "${entry}" has a bad prefix length`);
        }
        this.trusted.addSubnet(address, prefix, type);
      }
    }
  }

  isTrusted(address: string): boolean {
    const family = net.isIP(address);
    if (family === 0) return false;
    return this.trusted.check(address, family === 6 ? 'ipv6' : 'ipv4');
  }

  resolve(req: IncomingMessage): string {
    const peer = normalizeIp(req.socket.remoteAddress);
    if (this.header === 'none') {
      if (
        !this.proxyHintReported &&
        (req.headers['x-forwarded-for'] !== undefined || req.headers['cf-connecting-ip'] !== undefined) &&
        this.isTrusted(peer)
      ) {
        this.proxyHintReported = true;
        this.onUnusedProxyHeaders();
      }
      return peer;
    }
    if (!this.isTrusted(peer)) return peer;

    if (this.header === 'cf-connecting-ip') {
      const value = req.headers['cf-connecting-ip'];
      const candidate = normalizeIp(Array.isArray(value) ? value[0] : value);
      return net.isIP(candidate) ? candidate : peer;
    }

    // X-Forwarded-For: walk from the right, skipping our own proxies; the first address that
    // is not a trusted proxy is the client. Anything further left was written by the client.
    const raw = req.headers['x-forwarded-for'];
    const joined = Array.isArray(raw) ? raw.join(',') : (raw ?? '');
    const hops = joined
      .split(',')
      .map((hop) => normalizeIp(hop))
      .filter((hop) => hop !== 'unknown' && hop !== '');
    for (let index = hops.length - 1; index >= 0; index--) {
      const hop = hops[index]!;
      if (net.isIP(hop) === 0) return peer;
      if (!this.isTrusted(hop)) return hop;
    }
    return hops[0] && net.isIP(hops[0]) ? hops[0] : peer;
  }
}
