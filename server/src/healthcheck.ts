// Container HEALTHCHECK: exits 0 if GET /healthz on this container answers 200.
const port = Number(process.env.PORT ?? 8080);

try {
  const response = await fetch(`http://127.0.0.1:${port}/healthz`, { signal: AbortSignal.timeout(4000) });
  process.exit(response.status === 200 ? 0 : 1);
} catch {
  process.exit(1);
}
