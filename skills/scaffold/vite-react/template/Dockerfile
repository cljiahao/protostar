# ---- Global build arguments ----
# NODE_BUILD:     Build-stage Node.js image. Always Alpine (needs shell for
#                 apk, adduser, etc.). Not overridden by CI.
# NGINX:          Nginx image for serving the static Vite build output
# APP_UID/GID:    Non-root user/group IDs for container security
# APP_USER:       Non-root username inside the container
# APP_GROUPNAME:  Non-root group name inside the container
# APP_DIR:        Working directory for all stages
# PORT:           Port the Nginx server listens on (also used in nginx.conf.template)
# Base images are pinned by digest (scripts/check-dockerfile.sh). To bump one, edit the tag and digest together:
# `docker buildx imagetools inspect <image>:<tag>`. Rebuild with `--pull --no-cache` to pick up trust-store fixes (eMudhra intermediate CA, Oct 2026).
ARG NODE_BUILD=node:26-alpine@sha256:6bd9ab43c0ec0190ca7b2d193906cb8b7edf6e7f4afa43ddeccd6452710bffb5
ARG NGINX=nginx:1.30.5-alpine3.24@sha256:0985e772fb9f729e6fa0980da05fca5d9c468e870eed43071545afa9d2e27d94
ARG APP_UID=1001
ARG APP_GID=1001
ARG APP_USER=container-user
ARG APP_GROUPNAME=container-group
ARG APP_DIR=/app
ARG PORT=3000

# ---- Base ----
# Alpine foundation for deps/builder/dev stages (uses NODE_BUILD).
# Timezone and non-root user are created here.
FROM ${NODE_BUILD} AS base
ARG APP_DIR
ARG APP_UID
ARG APP_GID
ARG APP_USER
ARG APP_GROUPNAME

WORKDIR ${APP_DIR}

# TZ defaults to UTC — override via TZ env var in your deploy config if needed
RUN apk upgrade --no-cache \
    && addgroup -g ${APP_GID} ${APP_GROUPNAME} \
    && adduser -S -u ${APP_UID} -h ${APP_DIR} -s /sbin/nologin -G ${APP_GROUPNAME} ${APP_USER}

# ---- Dependencies ----
# Installs ALL dependencies (including devDependencies like vite, typescript,
# postcss, etc.) for builder and dev stages.
FROM base AS deps
COPY package.json yarn.lock* package-lock.json* pnpm-lock.yaml* .npmrc* pnpm-workspace.yaml* ./
# The Node image ships npm only (no corepack, pnpm or yarn): install the manager at the version package.json pins.
RUN \
  pm="$(node -p "String(require('./package.json').packageManager || '').split('+')[0]")" || exit 1; \
  if [ -f pnpm-lock.yaml ]; then \
    case "$pm" in pnpm@[0-9]*) npm install -g "pnpm@${pm#pnpm@}" && pnpm i --frozen-lockfile ;; \
      *) echo 'pnpm-lock.yaml needs "packageManager": "pnpm@<version>" in package.json' >&2; exit 1 ;; esac; \
  elif [ -f yarn.lock ]; then \
    case "$pm" in yarn@1.*) npm install -g "yarn@${pm#yarn@}" && yarn --frozen-lockfile ;; \
      *) echo 'yarn.lock needs "packageManager": "yarn@1.<minor>.<patch>" in package.json' >&2; exit 1 ;; esac; \
  elif [ -f package-lock.json ]; then npm ci; \
  else echo "Lockfile not found." && exit 1; \
  fi

# ---- Builder ----
# Runs the Vite build. Output lands in dist/ for the prod stage.
FROM deps AS builder
ENV NODE_OPTIONS=--max-old-space-size=4096
COPY ./ ./
RUN \
  if [ -f pnpm-lock.yaml ]; then pnpm run build; \
  elif [ -f yarn.lock ]; then yarn run build; \
  elif [ -f package-lock.json ]; then npm run build; \
  else echo "Lockfile not found." && exit 1; \
  fi

# ---- Development ----
# Full Node environment with all deps + source for local dev (hot reload).
# Uses docker-entrypoint.sh to auto-detect the package manager and run "dev".
FROM deps AS dev
ENV NODE_ENV="development"
COPY ./ ./
RUN apk add --no-cache curl \
    && chmod +x docker-entrypoint.sh
ENTRYPOINT ["./docker-entrypoint.sh"]
# Vite listens on localhost only, which a published port cannot reach. Set here, not in vite.config.ts, so a
# dev server outside a container stays private.
CMD ["dev", "--host", "0.0.0.0"]

# ---- Production ----
# Minimal Nginx image serving static dist/ output. No Node.js runtime needed.
FROM ${NGINX} AS prod
ARG APP_UID
ARG APP_GID
ARG APP_USER
ARG APP_GROUPNAME
ARG APP_DIR
ARG PORT

ENV PORT=${PORT}

RUN apk upgrade --no-cache \
    && mkdir -p /run \
    && addgroup -g ${APP_GID} ${APP_GROUPNAME} \
    && adduser -S -u ${APP_UID} -s /sbin/nologin -G ${APP_GROUPNAME} ${APP_USER} \
    && chown -R ${APP_UID}:${APP_GID} /run /var/cache/nginx /etc/nginx \
    && chmod -R 755 /run /var/cache/nginx /etc/nginx \
    && rm /etc/nginx/conf.d/default.conf

COPY --chown=${APP_UID}:${APP_GID} --from=builder ${APP_DIR}/dist /usr/share/nginx/html
COPY --chown=${APP_UID}:${APP_GID} ./nginx.conf.template /etc/nginx/templates/nginx.conf.template
# Sourced by the nginx entrypoint before envsubst: derives the frame headers from EMBED_PARENT_ORIGIN.
COPY --chown=${APP_UID}:${APP_GID} --chmod=755 ./docker/15-frame-protection.envsh /docker-entrypoint.d/15-frame-protection.envsh

EXPOSE ${PORT}
USER ${APP_UID}

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["sh", "-c", "wget -q -O/dev/null http://localhost:${PORT:-3000}/"]

CMD ["nginx", "-g", "daemon off;"]
