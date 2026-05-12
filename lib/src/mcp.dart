/// MCP (Model Context Protocol) server implementing the three GPS tools.
///
/// Streamable-HTTP transport: a single POST endpoint that accepts JSON-RPC
/// 2.0 requests and returns JSON-RPC responses. No SSE streaming required
/// for these tools — all responses are bounded-size and immediate.
///
/// Implements the minimal MCP surface:
///   - initialize
///   - tools/list
///   - tools/call            for: get_current_position, get_position_history,
///                                get_travel_stats
///   - notifications/* (ignored — no streaming needs yet)
library;

import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';

import 'storage.dart';

const _protocolVersion = '2025-06-18';
const _serverInfo = {
  'name': 'gps-tracker',
  'version': '0.1.0',
};

/// Build a shelf handler that responds to MCP JSON-RPC requests at the
/// configured mount path. Caller typically wires it as `router.post('/mcp', ...)`.
Handler buildMcpHandler({required Storage storage, required String defaultDeviceId}) {
  return (Request req) async {
    if (req.method != 'POST') {
      return Response(405, body: 'Method Not Allowed');
    }
    final body = await req.readAsString();
    Object? parsed;
    try {
      parsed = jsonDecode(body);
    } on FormatException {
      return _rpcError(null, -32700, 'Parse error');
    }
    if (parsed is! Map<String, Object?>) {
      return _rpcError(null, -32600, 'Invalid Request — expected JSON object');
    }
    final id = parsed['id'];
    final method = parsed['method'] as String?;
    final params = parsed['params'] as Map<String, Object?>? ?? const {};
    if (method == null) {
      return _rpcError(id, -32600, 'Invalid Request — missing method');
    }

    try {
      final result = await _dispatch(
        method: method,
        params: params,
        storage: storage,
        defaultDeviceId: defaultDeviceId,
      );
      // Notifications (id == null and method.startsWith('notifications/')) get
      // no response. Anything else gets a result.
      if (id == null && method.startsWith('notifications/')) {
        return Response(204);
      }
      return _rpcResult(id, result);
    } on _RpcException catch (e) {
      return _rpcError(id, e.code, e.message, data: e.data);
    } catch (e, st) {
      return _rpcError(id, -32603, 'Internal error: $e', data: st.toString());
    }
  };
}

Future<Object?> _dispatch({
  required String method,
  required Map<String, Object?> params,
  required Storage storage,
  required String defaultDeviceId,
}) async {
  switch (method) {
    case 'initialize':
      return {
        'protocolVersion': _protocolVersion,
        'serverInfo': _serverInfo,
        'capabilities': {
          'tools': {'listChanged': false},
        },
      };

    case 'tools/list':
      return {'tools': _toolDescriptors};

    case 'tools/call':
      final name = params['name'] as String?;
      final args = params['arguments'] as Map<String, Object?>? ?? const {};
      if (name == null) {
        throw _RpcException(-32602, 'tools/call: missing `name`');
      }
      final content = await _callTool(name, args, storage, defaultDeviceId);
      return {
        'content': [
          {'type': 'text', 'text': _pretty(content)},
        ],
        'isError': false,
        'structuredContent': content,
      };

    case 'ping':
      return <String, Object?>{};

    default:
      if (method.startsWith('notifications/')) {
        return null; // ignored
      }
      throw _RpcException(-32601, 'Method not found: $method');
  }
}

/// Tool descriptors — these are the prompts the LLM reads when deciding which
/// tool to call. Wording matters: it's prompt material, not API docs.
const _toolDescriptors = <Map<String, Object?>>[
  {
    'name': 'get_current_position',
    'description':
        'Return the most recent valid GPS position of the RV. Use for '
            '"where is the rig right now" questions. Includes timestamp, '
            'lat/lon, speed, altitude, fix quality. Returns null if no valid '
            'fix has been recorded for the device.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'device_id': {
          'type': 'string',
          'description': 'Device identifier. Defaults to the configured device (the RV).',
        },
      },
      'additionalProperties': false,
    },
  },
  {
    'name': 'get_position_history',
    'description':
        'Return historical GPS positions of the RV between two times. By '
            'default, thins to one point per 100 m moved or 30 min elapsed — '
            'good for rendering a path on a map. Use for questions like '
            '"where were we in March" or "show our path through Utah". '
            'Returns chronologically-ordered positions in JSON or GeoJSON.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'start': {
          'type': 'string',
          'description': 'ISO-8601 UTC timestamp. Required.',
        },
        'end': {
          'type': 'string',
          'description': 'ISO-8601 UTC timestamp. Defaults to now.',
        },
        'device_id': {'type': 'string'},
        'min_distance_m': {
          'type': 'integer',
          'description':
              'Skip points closer than N meters to the previous kept point. Defaults to 100. Pass 0 for no thinning.',
        },
        'min_gap_min': {
          'type': 'integer',
          'description':
              'Skip points closer than N minutes to the previous kept point. Defaults to 30. Pass 0 for no thinning.',
        },
        'format': {
          'type': 'string',
          'enum': ['json', 'geojson'],
          'description': 'Output format. geojson is ready to drop into a map.',
        },
      },
      'required': ['start'],
      'additionalProperties': false,
    },
  },
  {
    'name': 'get_travel_stats',
    'description':
        'Aggregate travel statistics for the RV over a time window. Total '
            'distance traveled, days with fixes, altitude range, max speed, '
            'and average fix quality. Use for "how much have we travelled '
            'this year" or "where have we been" summary questions.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'start': {
          'type': 'string',
          'description': 'ISO-8601 UTC timestamp. Defaults to the epoch.',
        },
        'end': {
          'type': 'string',
          'description': 'ISO-8601 UTC timestamp. Defaults to now.',
        },
        'device_id': {'type': 'string'},
      },
      'additionalProperties': false,
    },
  },
];

Future<Object?> _callTool(
  String name,
  Map<String, Object?> args,
  Storage storage,
  String defaultDeviceId,
) async {
  final device = (args['device_id'] as String?) ?? defaultDeviceId;
  switch (name) {
    case 'get_current_position':
      final row = storage.latest(device);
      return row == null
          ? {'device_id': device, 'position': null}
          : {'device_id': device, 'position': _publicRow(row)};

    case 'get_position_history':
      final start = _requireIso(args['start'] as String?, 'start');
      final end = _parseIso(args['end'] as String?) ?? DateTime.now().toUtc();
      final minDist = (args['min_distance_m'] as int?) ?? 100;
      final minGap = (args['min_gap_min'] as int?) ?? 30;
      final format = (args['format'] as String?) ?? 'json';
      final rows = storage.history(
        deviceId: device,
        start: start,
        end: end,
        minDistanceM: minDist,
        minGapMinutes: minGap,
      );
      if (format == 'geojson') {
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
            'start': start.toIso8601String(),
            'end': end.toIso8601String(),
          },
        };
      }
      return {
        'device_id': device,
        'start': start.toIso8601String(),
        'end': end.toIso8601String(),
        'count': rows.length,
        'thinning': {'min_distance_m': minDist, 'min_gap_min': minGap},
        'positions': rows.map(_publicRow).toList(),
      };

    case 'get_travel_stats':
      final start = _parseIso(args['start'] as String?) ?? DateTime.utc(1970);
      final end = _parseIso(args['end'] as String?) ?? DateTime.now().toUtc();
      final s = storage.stats(deviceId: device, start: start, end: end);
      final distM = storage.totalDistanceMeters(deviceId: device, start: start, end: end);
      return {
        'device_id': device,
        'start': start.toIso8601String(),
        'end': end.toIso8601String(),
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
      };

    default:
      throw _RpcException(-32602, 'Unknown tool: $name');
  }
}

Map<String, Object?> _publicRow(Map<String, Object?> row) => {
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

DateTime _requireIso(String? s, String fieldName) {
  if (s == null || s.isEmpty) {
    throw _RpcException(-32602, 'Required parameter missing: $fieldName');
  }
  final t = DateTime.tryParse(s);
  if (t == null) {
    throw _RpcException(-32602, 'Invalid ISO-8601 timestamp for $fieldName: $s');
  }
  return t.toUtc();
}

DateTime? _parseIso(String? s) {
  if (s == null || s.isEmpty) return null;
  return DateTime.tryParse(s)?.toUtc();
}

String _pretty(Object? o) =>
    const JsonEncoder.withIndent('  ').convert(o);

Response _rpcResult(Object? id, Object? result) => Response.ok(
      jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}),
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );

Response _rpcError(Object? id, int code, String message, {Object? data}) {
  final error = <String, Object?>{'code': code, 'message': message};
  if (data != null) error['data'] = data;
  return Response.ok(
    jsonEncode({'jsonrpc': '2.0', 'id': id, 'error': error}),
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

class _RpcException implements Exception {
  final int code;
  final String message;
  final Object? data;
  _RpcException(this.code, this.message, [this.data]);
  @override
  String toString() => 'RpcException($code, $message)';
}
