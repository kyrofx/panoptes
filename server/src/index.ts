import { createServer } from './app.js';
import { ConfigError, loadConfig } from './config.js';
import { createLogger, errorFields } from './log.js';

const bootLog = createLogger('info');

let config;
try {
  config = loadConfig();
} catch (error) {
  bootLog.error(error instanceof ConfigError ? error.message : 'could not read configuration', errorFields(error));
  process.exit(1);
}

const log = createLogger(config.logLevel);
const app = await createServer({ config, log });
const port = await app.listen();
log.info('panoptes server listening', {
  port,
  issuer: config.oidc.issuer,
  audience: config.oidc.audience,
  clientIpHeader: config.proxy.clientIpHeader,
  push: app.ctx.push.enabled,
});

let stopping = false;
const shutdown = (signal: string) => {
  if (stopping) return;
  stopping = true;
  log.info('shutting down', { signal });
  const force = setTimeout(() => process.exit(1), 10_000);
  force.unref();
  app.close().then(
    () => process.exit(0),
    (error: unknown) => {
      log.error('shutdown failed', errorFields(error));
      process.exit(1);
    },
  );
};
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
process.on('unhandledRejection', (error) => log.error('unhandled rejection', errorFields(error)));
