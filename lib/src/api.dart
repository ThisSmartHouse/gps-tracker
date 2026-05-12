/// HTTP API — the substrate the MCP server delegates to and the form a
/// browser or curl would hit.
///
/// Endpoints:
///   GET /healthz                        liveness
///   GET /positions/latest               most recent fix (JSON)
///   GET /positions                      ?start=ISO&end=ISO&min_distance_m=N&min_gap_min=N&format=json|geojson
///   GET /stats                          ?start=ISO&end=ISO
library;

import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'storage.dart';

Handler buildApi({required Storage storage, required String defaultDeviceId}) {
  final router = Router();

  router.get('/healthz', (Request _) => Response.ok('ok'));

  router.get('/positions/latest', (Request req) {
    final device = req.url.queryParameters['device_id'] ?? defaultDeviceId;
    final row = storage.latest(device);
    if (row == null) {
      return Response.notFound(_json({'error': 'no fixes for device', 'device_id': device}),
          headers: _jsonHeaders);
    }
    return Response.ok(_json(_rowToPublicJson(row)), headers: _jsonHeaders);
  });

  router.get('/positions', (Request req) {
    final q = req.url.queryParameters;
    final device = q['device_id'] ?? defaultDeviceId;
    final start = _parseTime(q['start']);
    final end = _parseTime(q['end']) ?? DateTime.now().toUtc();
    if (start == null) {
      return Response(400, body: _json({'error': 'missing or invalid `start`'}),
          headers: _jsonHeaders);
    }
    final minDist = int.tryParse(q['min_distance_m'] ?? '') ?? 0;
    final minGap = int.tryParse(q['min_gap_min'] ?? '') ?? 0;
    final format = q['format'] ?? 'json';

    final rows = storage.history(
      deviceId: device,
      start: start,
      end: end,
      minDistanceM: minDist,
      minGapMinutes: minGap,
    );

    if (format == 'geojson') {
      return Response.ok(
        _json(_toGeoJsonFeature(rows, device, start, end, minDist, minGap)),
        headers: _jsonHeaders,
      );
    }
    return Response.ok(
      _json({
        'device_id': device,
        'start': start.toUtc().toIso8601String(),
        'end': end.toUtc().toIso8601String(),
        'count': rows.length,
        'thinning': {'min_distance_m': minDist, 'min_gap_min': minGap},
        'positions': rows.map(_rowToPublicJson).toList(),
      }),
      headers: _jsonHeaders,
    );
  });

  router.get('/stats', (Request req) {
    final q = req.url.queryParameters;
    final device = q['device_id'] ?? defaultDeviceId;
    final start = _parseTime(q['start']) ?? DateTime.utc(1970);
    final end = _parseTime(q['end']) ?? DateTime.now().toUtc();
    final s = storage.stats(deviceId: device, start: start, end: end);
    final distM = storage.totalDistanceMeters(deviceId: device, start: start, end: end);
    return Response.ok(
      _json({
        'device_id': device,
        'start': start.toUtc().toIso8601String(),
        'end': end.toUtc().toIso8601String(),
        'fix_count': s['fix_count'],
        'first_fix': s['first_fix'],
        'last_fix': s['last_fix'],
        'distinct_days': s['distinct_days'],
        'max_altitude_m': s['max_altitude_m'],
        'min_altitude_m': s['min_altitude_m'],
        'max_speed_mph': s['max_speed_mph'],
        'avg_satellites': s['avg_satellites'],
        'avg_hdop': s['avg_hdop'],
        'total_distance_m': distM,
        'total_distance_mi': distM / 1609.344,
      }),
      headers: _jsonHeaders,
    );
  });

  return router.call;
}

const _jsonHeaders = {'content-type': 'application/json; charset=utf-8'};

String _json(Object? o) => const JsonEncoder.withIndent('  ').convert(o);

DateTime? _parseTime(String? s) {
  if (s == null || s.isEmpty) return null;
  return DateTime.tryParse(s)?.toUtc();
}

Map<String, Object?> _rowToPublicJson(Map<String, Object?> row) => {
      'id': row['id'],
      'fixtime': row['fixtime'],
      'latitude': row['latitude'],
      'longitude': row['longitude'],
      'speed_mph': row['speed_mph'],
      'heading_deg': row['heading_deg'],
      'altitude_m': row['altitude_m'],
      'fix_quality': row['fix_quality'],
      'hdop': row['hdop'],
      'satellites': row['satellites'],
    };

Map<String, Object?> _toGeoJsonFeature(
  List<Map<String, Object?>> rows,
  String device,
  DateTime start,
  DateTime end,
  int minDist,
  int minGap,
) {
  return {
    'type': 'Feature',
    'geometry': {
      'type': 'LineString',
      'coordinates': [
        for (final r in rows) [r['longitude'], r['latitude']],
      ],
    },
    'properties': {
      'device_id': device,
      'points': rows.length,
      'start': start.toUtc().toIso8601String(),
      'end': end.toUtc().toIso8601String(),
      'thinning': {'min_distance_m': minDist, 'min_gap_min': minGap},
    },
  };
}
