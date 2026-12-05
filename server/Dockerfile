# No `# syntax=` line on purpose: the frontend built into BuildKit is used, so the build pulls
# no unpinned frontend image.
#
# Panoptes server image. The build context is the REPOSITORY ROOT, so the share viewer comes
# straight from docs/ (one source of truth):
#
#   docker build -f server/Dockerfile -t panoptes-server .
#
# Files the build may see are listed in server/Dockerfile.dockerignore.

ARG NODE_IMAGE=node:26.14.0-alpine3.25@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb

FROM ${NODE_IMAGE} AS build
WORKDIR /app
COPY server/package.json server/package-lock.json server/.npmrc ./
# No install scripts: better-sqlite3 ships prebuilt N-API binaries for linux-musl.
RUN npm ci --ignore-scripts --no-audit --no-fund
COPY server/tsconfig.json server/tsconfig.build.json ./
COPY server/src ./src
RUN npm run build && npm prune --omit=dev --ignore-scripts --no-audit --no-fund

FROM ${NODE_IMAGE}
ENV NODE_ENV=production \
    PORT=8080 \
    DATABASE_PATH=/data/panoptes.db \
    VIEWER_DIR=/app/viewer
WORKDIR /app
# The runtime needs only node: drop the package managers, and give the unprivileged user a
# data directory. Application files stay owned by root and read-only to the server.
RUN rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
      /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
      /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn-* \
 && mkdir -p /data \
 && chown node:node /data
COPY --from=build /app/package.json ./package.json
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/dist ./dist
COPY docs/share-viewer.html docs/share-viewer.js docs/share-viewer.css ./viewer/
USER node
VOLUME ["/data"]
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 CMD ["node", "dist/healthcheck.js"]
CMD ["node", "dist/index.js"]
