# Multi-stage Dockerfile for self-hosted Saturn Web (behind an auth reverse proxy / SSO)
#
# Build (after running `flutter build web --release`):
#   docker build -f native/saturn_web_server/Dockerfile -t saturn-web .
#
# Run:
#   docker run -d --name saturn-web \
#     -p 8080:8080 \
#     -e SATURN_SHARED_MODE=true \
#     -v saturn_web_data:/data \
#     saturn-web

FROM rust:1.85-slim-bookworm AS rust-builder
WORKDIR /src
COPY native/saturn_web_server/Cargo.toml native/saturn_web_server/Cargo.lock* ./
COPY native/saturn_web_server/src ./src
RUN cargo build --release

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /app

COPY --from=rust-builder /src/target/release/saturn_web_server /usr/local/bin/saturn_web_server
COPY build/web /app/web

ENV SATURN_HOST=0.0.0.0 \
    SATURN_PORT=8080 \
    SATURN_WEB_DIR=/app/web \
    SATURN_DATA_DIR=/data \
    SATURN_SHARED_MODE=true

VOLUME ["/data"]
EXPOSE 8080

ENTRYPOINT ["/usr/local/bin/saturn_web_server"]
