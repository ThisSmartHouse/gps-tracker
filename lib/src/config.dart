/// Environment-driven configuration. Defaults match the production plan
/// documented in the project memory (see `project_gps_tracker.md`).
library;

import 'dart:io' show Platform;

class Config {
  /// SQLite database path. Defaults to /srv/library/gps/positions.db.
  final String dbPath;

  /// UDP port for NMEA ingest. Pepwave is configured for 5031.
  final int udpPort;

  /// TCP port for the HTTP API.
  final int httpPort;

  /// Default device id when we don't have a better signal.
  final String deviceId;

  const Config({
    required this.dbPath,
    required this.udpPort,
    required this.httpPort,
    required this.deviceId,
  });

  factory Config.fromEnv([Map<String, String>? env]) {
    final e = env ?? Platform.environment;
    return Config(
      dbPath: e['GPS_DB_PATH'] ?? '/srv/library/gps/positions.db',
      udpPort: int.tryParse(e['GPS_UDP_PORT'] ?? '') ?? 5031,
      httpPort: int.tryParse(e['GPS_HTTP_PORT'] ?? '') ?? 8002,
      deviceId: e['GPS_DEVICE_ID'] ?? 'SARA',
    );
  }
}
