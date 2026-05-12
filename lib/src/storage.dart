/// SQLite-backed position storage.
///
/// Single table, WAL mode, single writer (the UDP listener), many readers
/// (HTTP + MCP). Schema is created on first open and is intended to be
/// stable — additive migrations only.
library;

import 'dart:math' as math;

import 'package:sqlite3/sqlite3.dart';

import 'position.dart';

class Storage {
  final Database _db;
  final PreparedStatement _insertStmt;

  Storage._(this._db, this._insertStmt);

  factory Storage.open(String dbPath) {
    final db = sqlite3.open(dbPath);
    // WAL gives concurrent reads while we write; synchronous=NORMAL is the
    // pragmatic default — durability is one fsync per checkpoint, not per
    // insert. Acceptable for GPS fixes that arrive every ~6 minutes.
    db.execute('PRAGMA journal_mode = WAL;');
    db.execute('PRAGMA synchronous = NORMAL;');
    db.execute('PRAGMA foreign_keys = ON;');

    db.execute('''
      CREATE TABLE IF NOT EXISTS positions (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        device_id    TEXT NOT NULL,
        fixtime      TEXT NOT NULL,
        latitude     REAL NOT NULL,
        longitude    REAL NOT NULL,
        speed_mph    REAL,
        heading_deg  REAL,
        altitude_m   REAL,
        fix_quality  INTEGER,
        hdop         REAL,
        satellites   INTEGER,
        valid        INTEGER NOT NULL DEFAULT 1,
        raw_gprmc    TEXT NOT NULL,
        raw_gpgga    TEXT,
        received_at  TEXT NOT NULL,
        source_addr  TEXT NOT NULL
      );
    ''');
    db.execute('CREATE INDEX IF NOT EXISTS idx_pos_device_time ON positions(device_id, fixtime);');
    db.execute('CREATE INDEX IF NOT EXISTS idx_pos_fixtime ON positions(fixtime);');

    final stmt = db.prepare('''
      INSERT INTO positions (
        device_id, fixtime, latitude, longitude,
        speed_mph, heading_deg, altitude_m,
        fix_quality, hdop, satellites,
        valid, raw_gprmc, raw_gpgga, received_at, source_addr
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''');
    return Storage._(db, stmt);
  }

  void insert(Position p) {
    _insertStmt.execute([
      p.deviceId,
      p.fixTime.toUtc().toIso8601String(),
      p.latitude,
      p.longitude,
      p.speedMph,
      p.courseDeg,
      p.altitudeM,
      p.fixQuality,
      p.hdop,
      p.satellites,
      p.valid ? 1 : 0,
      p.rawGprmc,
      p.rawGpgga,
      p.receivedAt.toUtc().toIso8601String(),
      p.sourceAddr,
    ]);
  }

  /// Most recent fix for the device (highest fixtime, valid only).
  Map<String, Object?>? latest(String deviceId) {
    final result = _db.select(
      'SELECT * FROM positions WHERE device_id = ? AND valid = 1 ORDER BY fixtime DESC LIMIT 1',
      [deviceId],
    );
    return result.isEmpty ? null : result.first;
  }

  /// Positions in a time window, optionally thinned by distance/time gap.
  /// Returns rows in chronological order.
  List<Map<String, Object?>> history({
    required String deviceId,
    required DateTime start,
    required DateTime end,
    int minDistanceM = 0,
    int minGapMinutes = 0,
  }) {
    final hasThinning = minDistanceM > 0 || minGapMinutes > 0;
    if (!hasThinning) {
      final res = _db.select('''
        SELECT * FROM positions
        WHERE device_id = ? AND valid = 1
          AND fixtime >= ? AND fixtime <= ?
        ORDER BY fixtime ASC
      ''', [deviceId, _iso(start), _iso(end)]);
      return res.toList();
    }
    // Thin in SQL using window functions — matches the bash export script's
    // haversine-distance / time-gap algorithm.
    final res = _db.select('''
      WITH pos AS (
        SELECT id, fixtime, latitude, longitude, speed_mph, heading_deg,
               altitude_m, fix_quality, hdop, satellites
        FROM positions
        WHERE device_id = ? AND valid = 1
          AND fixtime >= ? AND fixtime <= ?
      ),
      w AS (
        SELECT *,
          LAG(latitude)  OVER (ORDER BY fixtime) AS prev_lat,
          LAG(longitude) OVER (ORDER BY fixtime) AS prev_lon,
          LAG(fixtime)   OVER (ORDER BY fixtime) AS prev_time
        FROM pos
      )
      SELECT id, fixtime, latitude, longitude, speed_mph, heading_deg,
             altitude_m, fix_quality, hdop, satellites
      FROM (
        SELECT *,
          CASE WHEN prev_lat IS NULL THEN NULL ELSE
            2 * 6371000 * ASIN(SQRT(
              POWER(SIN(RADIANS((latitude - prev_lat) / 2)), 2) +
              COS(RADIANS(prev_lat)) * COS(RADIANS(latitude)) *
              POWER(SIN(RADIANS((longitude - prev_lon) / 2)), 2)
            ))
          END AS meters_from_prev,
          CASE WHEN prev_time IS NULL THEN NULL ELSE
            (julianday(fixtime) - julianday(prev_time)) * 1440.0
          END AS minutes_from_prev
        FROM w
      )
      WHERE prev_lat IS NULL
         OR meters_from_prev >= ?
         OR minutes_from_prev >= ?
      ORDER BY fixtime ASC
    ''', [deviceId, _iso(start), _iso(end), minDistanceM, minGapMinutes]);
    return res.toList();
  }

  /// Aggregate stats over a time window.
  Map<String, Object?> stats({
    required String deviceId,
    required DateTime start,
    required DateTime end,
  }) {
    final res = _db.select('''
      SELECT
        COUNT(*)                       AS fix_count,
        MIN(fixtime)                   AS first_fix,
        MAX(fixtime)                   AS last_fix,
        MAX(altitude_m)                AS max_altitude_m,
        MIN(altitude_m)                AS min_altitude_m,
        MAX(speed_mph)                 AS max_speed_mph,
        AVG(satellites)                AS avg_satellites,
        AVG(hdop)                      AS avg_hdop,
        COUNT(DISTINCT DATE(fixtime))  AS distinct_days
      FROM positions
      WHERE device_id = ? AND valid = 1
        AND fixtime >= ? AND fixtime <= ?
    ''', [deviceId, _iso(start), _iso(end)]);
    return res.first;
  }

  /// Full path length in meters (no thinning). Computed in app code rather
  /// than SQL to keep precision predictable.
  double totalDistanceMeters({
    required String deviceId,
    required DateTime start,
    required DateTime end,
  }) {
    final res = _db.select('''
      SELECT latitude, longitude FROM positions
      WHERE device_id = ? AND valid = 1
        AND fixtime >= ? AND fixtime <= ?
      ORDER BY fixtime ASC
    ''', [deviceId, _iso(start), _iso(end)]);
    if (res.length < 2) return 0.0;
    double total = 0.0;
    double? prevLat;
    double? prevLon;
    for (final row in res) {
      final lat = row['latitude'] as double;
      final lon = row['longitude'] as double;
      if (prevLat != null) {
        total += _haversineM(prevLat, prevLon!, lat, lon);
      }
      prevLat = lat;
      prevLon = lon;
    }
    return total;
  }

  void close() {
    _insertStmt.dispose();
    _db.dispose();
  }

  static String _iso(DateTime t) => t.toUtc().toIso8601String();
}

double _haversineM(double lat1, double lon1, double lat2, double lon2) {
  const r = 6371000.0;
  final dLat = _rad(lat2 - lat1);
  final dLon = _rad(lon2 - lon1);
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(_rad(lat1)) * math.cos(_rad(lat2)) *
          math.sin(dLon / 2) * math.sin(dLon / 2);
  return 2 * r * math.asin(math.sqrt(a));
}

double _rad(double deg) => deg * math.pi / 180.0;
