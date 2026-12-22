# syntax=docker/dockerfile:1

ARG RUST_IMAGE=rust:1-bookworm
ARG RUNNER_IMAGE=debian:bookworm-slim

# ---------------------------------------------------------------------------
# Stage 1: Compile the standalone V8 function runner
# ---------------------------------------------------------------------------
FROM ${RUST_IMAGE} AS builder

WORKDIR /src

COPY Cargo.toml Cargo.lock ./
COPY src src

RUN cargo build --release --locked

# ---------------------------------------------------------------------------
# Stage 2: Minimal runtime image
# ---------------------------------------------------------------------------
FROM ${RUNNER_IMAGE} AS runtime

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      libstdc++6 && \
    rm -rf /var/lib/apt/lists/*

RUN useradd --system --create-home --shell /usr/sbin/nologin runner

COPY --from=builder /src/target/release/function-runner /usr/local/bin/function-runner

USER runner

ENV FUNCTION_RUNNER_LISTEN=0.0.0.0:9090

EXPOSE 9090

HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
  CMD bash -c 'exec 3<>/dev/tcp/127.0.0.1/9090' || exit 1

ENTRYPOINT ["/usr/local/bin/function-runner"]
