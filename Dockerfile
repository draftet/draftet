# syntax=docker/dockerfile:1

ARG NODE_IMAGE=node:22-bookworm-slim
ARG RUST_IMAGE=rust:1-bookworm
ARG ELIXIR_IMAGE=hexpm/elixir:1.20.3-erlang-28.3.3-debian-bookworm-20260824-slim
ARG RUNNER_IMAGE=debian:bookworm-slim

# ---------------------------------------------------------------------------
# Stage 1: Build the React/Vite web client and shared TS workspace packages
# ---------------------------------------------------------------------------
FROM ${NODE_IMAGE} AS web-builder

WORKDIR /src

COPY package.json package-lock.json ./
COPY apps/agent-runner/package.json apps/agent-runner/package.json
COPY apps/mobile/package.json apps/mobile/package.json
COPY apps/push-relay/package.json apps/push-relay/package.json
COPY apps/web/package.json apps/web/package.json
COPY packages/app-cli/package.json packages/app-cli/package.json
COPY packages/db-js/package.json packages/db-js/package.json
COPY packages/protocol-js/package.json packages/protocol-js/package.json
COPY packages/text-crdt-js/package.json packages/text-crdt-js/package.json

RUN npm ci

COPY packages/protocol-js packages/protocol-js
COPY packages/db-js packages/db-js
COPY packages/text-crdt-js packages/text-crdt-js
COPY apps/web apps/web

RUN npm run build

# The server sends these to browsers that take gzip; it doesn't compress static files itself.
RUN find apps/web/dist -type f -size +1k \
      \( -name '*.js' -o -name '*.css' -o -name '*.wasm' -o -name '*.svg' -o -name '*.json' \) \
      -exec gzip -9 -k -n {} +

# ---------------------------------------------------------------------------
# Stage 2: Rust toolchain (for compiling backend/native/text_crdt_nif)
# ---------------------------------------------------------------------------
FROM ${RUST_IMAGE} AS rust-toolchain

# ---------------------------------------------------------------------------
# Stage 3: Build the Phoenix release and bundle apps/web/dist into priv/static
# ---------------------------------------------------------------------------
FROM ${ELIXIR_IMAGE} AS backend-builder

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends \
      build-essential \
      ca-certificates \
      git \
      libssl-dev \
      pkg-config && \
    rm -rf /var/lib/apt/lists/*

COPY --from=rust-toolchain /usr/local/rustup /usr/local/rustup
COPY --from=rust-toolchain /usr/local/cargo /usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH="/usr/local/cargo/bin:${PATH}"

WORKDIR /src/backend
ENV MIX_ENV=prod

RUN mix local.hex --force && mix local.rebar --force

COPY backend/mix.exs backend/mix.lock ./
RUN mix deps.get --only prod

RUN mkdir config
COPY backend/config/config.exs backend/config/prod.exs config/
RUN mix deps.compile

COPY backend/priv priv
COPY backend/lib lib
COPY backend/native native
COPY --from=web-builder /src/apps/web/dist/ priv/static/

RUN mix compile

COPY backend/config/runtime.exs config/
RUN mix release

# ---------------------------------------------------------------------------
# Stage 4: Minimal production runtime image
# ---------------------------------------------------------------------------
FROM ${RUNNER_IMAGE} AS runtime

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      libncurses6 \
      libstdc++6 \
      locales \
      openssl && \
    sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && \
    locale-gen && \
    rm -rf /var/lib/apt/lists/*

ENV LANG=en_US.UTF-8 \
    LANGUAGE=en_US:en \
    LC_ALL=en_US.UTF-8 \
    MIX_ENV=prod \
    PHX_SERVER=true \
    PORT=4000 \
    FILE_STORAGE_PATH=/data/storage

RUN useradd --system --create-home --shell /usr/sbin/nologin app && \
    mkdir -p /app /data/storage && \
    chown -R app:app /app /data/storage

WORKDIR /app

COPY --from=backend-builder --chown=app:app /src/backend/_build/prod/rel/backend ./

RUN printf '#!/bin/sh\nset -eu\nif [ "${AUTO_MIGRATE:-true}" = "true" ]; then\n  /app/bin/backend eval "Backend.Release.migrate"\nfi\nexec /app/bin/backend start\n' \
      > /app/bin/docker-entrypoint && \
    chmod +x /app/bin/docker-entrypoint && \
    chown app:app /app/bin/docker-entrypoint

USER app

EXPOSE 4000
VOLUME ["/data/storage"]

HEALTHCHECK --interval=15s --timeout=5s --start-period=20s --retries=5 \
  CMD curl -fsS "http://127.0.0.1:${PORT:-4000}/api/health" > /dev/null || exit 1

ENTRYPOINT ["/app/bin/docker-entrypoint"]
