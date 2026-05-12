# Build stage — compile Dart to a self-contained native binary for the
# target architecture (matches host because buildx/buildkit will target
# linux/arm64 on the Pi).
FROM dart:stable AS build

WORKDIR /app

# Resolve deps first so we can cache the network round-trip across edits.
COPY pubspec.yaml pubspec.lock* ./
RUN dart pub get

COPY . .
RUN dart pub get --offline
RUN dart compile exe bin/server.dart -o /app/gps-tracker

# Runtime stage — slim Debian with just libsqlite3 (the Dart `sqlite3`
# package uses FFI to the system library).
FROM debian:bookworm-slim AS runtime

RUN apt-get update \
 && apt-get install -y --no-install-recommends libsqlite3-0 ca-certificates wget \
 && rm -rf /var/lib/apt/lists/* \
 && ln -sf /usr/lib/aarch64-linux-gnu/libsqlite3.so.0 /usr/lib/aarch64-linux-gnu/libsqlite3.so

COPY --from=build /app/gps-tracker /usr/local/bin/gps-tracker

# Default ports. Overridable at runtime.
ENV GPS_UDP_PORT=5031 \
    GPS_HTTP_PORT=8002 \
    GPS_DB_PATH=/data/positions.db \
    GPS_DEVICE_ID=SARA

VOLUME ["/data"]
EXPOSE 5031/udp 8002/tcp

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD wget -qO- http://127.0.0.1:${GPS_HTTP_PORT}/healthz || exit 1

ENTRYPOINT ["/usr/local/bin/gps-tracker"]
