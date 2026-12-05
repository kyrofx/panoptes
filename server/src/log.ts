import type { LogLevel } from './config.js';

// One JSON object per line on stdout. Callers pass only metadata: user IDs, key IDs, route
// patterns, status codes, timings and counts. Never tokens, headers, bodies, ciphertext,
// push tokens, share codes or invite codes.

const ORDER: Record<LogLevel, number> = { debug: 10, info: 20, warn: 30, error: 40 };

export type LogFields = Record<string, string | number | boolean | null | undefined>;

export interface Logger {
  debug(msg: string, fields?: LogFields): void;
  info(msg: string, fields?: LogFields): void;
  warn(msg: string, fields?: LogFields): void;
  error(msg: string, fields?: LogFields): void;
}

export function createLogger(level: LogLevel, sink: (line: string) => void = (line) => process.stdout.write(line + '\n')): Logger {
  const threshold = ORDER[level];
  const write = (lvl: LogLevel, msg: string, fields?: LogFields) => {
    if (ORDER[lvl] < threshold) return;
    sink(JSON.stringify({ ts: new Date().toISOString(), level: lvl, msg, ...fields }));
  };
  return {
    debug: (msg, fields) => write('debug', msg, fields),
    info: (msg, fields) => write('info', msg, fields),
    warn: (msg, fields) => write('warn', msg, fields),
    error: (msg, fields) => write('error', msg, fields),
  };
}

/**
 * Error name, code and (except for parse errors, whose messages quote the input) a truncated
 * message. Never the stack.
 */
export function errorFields(error: unknown): LogFields {
  if (!(error instanceof Error)) return { error: 'non-error thrown' };
  const code = (error as { code?: unknown }).code;
  return {
    error: error.name,
    code: typeof code === 'string' ? code : undefined,
    detail: error instanceof SyntaxError ? undefined : error.message.slice(0, 200),
  };
}

export const silentLogger: Logger = { debug() {}, info() {}, warn() {}, error() {} };
