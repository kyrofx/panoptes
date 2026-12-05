import type Database from 'better-sqlite3';
import type { DB } from './db.js';

type Param = string | number | bigint | null | Buffer;

/** Prepared-statement cache. All SQL in the server is static text with bound parameters. */
export class Sql {
  private statements = new Map<string, Database.Statement>();

  constructor(readonly db: DB) {}

  private stmt(sql: string): Database.Statement {
    let statement = this.statements.get(sql);
    if (!statement) {
      statement = this.db.prepare(sql);
      this.statements.set(sql, statement);
    }
    return statement;
  }

  get<T>(sql: string, ...params: Param[]): T | undefined {
    return this.stmt(sql).get(...params) as T | undefined;
  }

  all<T>(sql: string, ...params: Param[]): T[] {
    return this.stmt(sql).all(...params) as T[];
  }

  run(sql: string, ...params: Param[]): Database.RunResult {
    return this.stmt(sql).run(...params);
  }

  tx<T>(fn: () => T): T {
    return this.db.transaction(fn)();
  }
}

export function parseJsonArray(text: string): string[] {
  try {
    const value: unknown = JSON.parse(text);
    return Array.isArray(value) ? value.filter((item): item is string => typeof item === 'string') : [];
  } catch {
    return [];
  }
}
