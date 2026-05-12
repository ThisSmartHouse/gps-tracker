/// gps-tracker main entrypoint.
///
///   * Opens the SQLite store.
///   * Binds a UDP listener for NMEA datagrams (Pepwave is configured to
///     send GPRMC + GPGGA every ~6 minutes on port 5031).
///   * Serves a small HTTP API + MCP server on the configured TCP port.
///
/// Single-process, single-event-loop. The UDP socket and the HTTP server
/// share the Dart isolate; under load (which we don't have — ~240 fixes/day)
/// this is fine.
library;

import 'dart:async';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import 'package:gps_tracker/nmea/assembler.dart';
import 'package:gps_tracker/src/api.dart';
import 'package:gps_tracker/src/config.dart';
import 'package:gps_tracker/src/listener.dart';
import 'package:gps_tracker/src/mcp.dart';
import 'package:gps_tracker/src/storage.dart';

Future<void> main(List<String> argv) async {
  final config = Config.fromEnv();
  _log('config: db=${config.dbPath} udp=${config.udpPort} http=${config.httpPort} device=${config.deviceId}');

  // Ensure the DB directory exists before SQLite tries to open the file.
  final dbDir = Directory(_dirname(config.dbPath));
  if (!dbDir.existsSync()) {
    dbDir.createSync(recursive: true);
    _log('created ${dbDir.path}');
  }

  final storage = Storage.open(config.dbPath);
  _log('storage opened');

  final assembler = NmeaAssembler(
    deviceId: config.deviceId,
    onPosition: (pos) {
      storage.insert(pos);
      _log('fix: ${pos.fixTime.toIso8601String()} '
          '${pos.latitude.toStringAsFixed(5)},${pos.longitude.toStringAsFixed(5)} '
          'alt=${pos.altitudeM?.toStringAsFixed(0) ?? "-"}m '
          'q=${pos.fixQuality ?? "-"} '
          'sats=${pos.satellites ?? "-"}');
    },
  );

  final udp = UdpListener(
    port: config.udpPort,
    assembler: assembler,
    log: (msg, {error}) => _log(msg),
  );
  await udp.start();

  final router = Router();
  // HTTP API endpoints
  router.mount('/', buildApi(storage: storage, defaultDeviceId: config.deviceId));
  // MCP JSON-RPC endpoint
  router.post(
    '/mcp',
    buildMcpHandler(storage: storage, defaultDeviceId: config.deviceId),
  );

  final pipeline = const Pipeline()
      .addMiddleware(_requestLog)
      .addHandler(router.call);

  final server = await shelf_io.serve(pipeline, InternetAddress.anyIPv4, config.httpPort);
  _log('http: listening on 0.0.0.0:${server.port} (api+mcp)');

  // Graceful shutdown on SIGTERM/SIGINT.
  Future<void> shutdown(String signalName) async {
    _log('shutdown: received $signalName');
    await udp.stop();
    await server.close(force: false);
    storage.close();
    _log('shutdown: complete');
    exit(0);
  }

  ProcessSignal.sigint.watch().listen((_) => shutdown('SIGINT'));
  ProcessSignal.sigterm.watch().listen((_) => shutdown('SIGTERM'));
}

Middleware get _requestLog => (Handler inner) {
      return (Request req) async {
        final start = DateTime.now();
        final res = await inner(req);
        final ms = DateTime.now().difference(start).inMilliseconds;
        _log('http: ${res.statusCode} ${req.method} ${req.requestedUri.path} ${ms}ms');
        return res;
      };
    };

void _log(String message) {
  stderr.writeln('[${DateTime.now().toIso8601String()}] $message');
}

String _dirname(String path) {
  final idx = path.lastIndexOf('/');
  return idx <= 0 ? '.' : path.substring(0, idx);
}
