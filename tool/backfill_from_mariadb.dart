/// One-shot migration: read every position from the legacy traccar MariaDB
/// and insert it into the new gps-tracker SQLite. Idempotent — runs an
/// "INSERT OR IGNORE" on a unique (device_id, fixtime) constraint so it can
/// be re-run safely if interrupted.
///
/// Run via:
///   dart run tool/backfill_from_mariadb.dart \
///     --mysql-host mysql-traccar --mysql-port 3307 --mysql-user traccar \
///     --mysql-pass <pw> --mysql-db traccar \
///     --sqlite /srv/library/gps/positions.db \
///     --device-id SARA
///
/// Notes
///  * The traccar schema we're consuming is `tc_positions` and `tc_devices`.
///  * traccar stores speeds in knots; we convert to mph.
///  * traccar's `attributes` JSON sometimes carries altitude/hdop/satellites
///    instead of using the dedicated columns. We try the column first,
///    then fall back to attributes.
///  * No raw NMEA is available for historical rows — `raw_gprmc` gets a
///    synthetic stub `BACKFILL:<id>`.
///
/// Requires the `mysql_client` package — added on-demand to pubspec when
/// this tool is needed. Until then it's a stub that documents the plan.
library;

import 'dart:io';

import 'package:args/args.dart';

void main(List<String> argv) {
  final parser = ArgParser()
    ..addOption('mysql-host', defaultsTo: '127.0.0.1')
    ..addOption('mysql-port', defaultsTo: '3307')
    ..addOption('mysql-user', defaultsTo: 'traccar')
    ..addOption('mysql-pass', defaultsTo: '')
    ..addOption('mysql-db', defaultsTo: 'traccar')
    ..addOption('sqlite', defaultsTo: '/srv/library/gps/positions.db')
    ..addOption('device-id', defaultsTo: 'SARA')
    ..addFlag('help', abbr: 'h', negatable: false);

  final args = parser.parse(argv);
  if (args['help'] as bool) {
    stdout.writeln('Backfill historical positions from MariaDB → SQLite.\n');
    stdout.writeln(parser.usage);
    exit(0);
  }

  stderr.writeln('NOT YET IMPLEMENTED.');
  stderr.writeln('');
  stderr.writeln('When ready, this tool will:');
  stderr.writeln('  1. Open MySQL at ${args['mysql-host']}:${args['mysql-port']}');
  stderr.writeln('     (db=${args['mysql-db']}, user=${args['mysql-user']})');
  stderr.writeln('  2. SELECT p.deviceid, d.uniqueid, p.fixtime, p.latitude,');
  stderr.writeln('         p.longitude, p.speed, p.course, p.altitude,');
  stderr.writeln('         p.attributes, p.valid');
  stderr.writeln('     FROM tc_positions p JOIN tc_devices d ON p.deviceid=d.id');
  stderr.writeln('     WHERE d.uniqueid = "${args['device-id']}"');
  stderr.writeln('     ORDER BY p.fixtime ASC');
  stderr.writeln('  3. INSERT into SQLite at ${args['sqlite']} via the same');
  stderr.writeln('     storage layer the listener uses.');
  stderr.writeln('  4. Print summary: rows read, rows inserted, rows skipped.');
  stderr.writeln('');
  stderr.writeln('Implementation deferred until the gps-tracker service is');
  stderr.writeln('proven receiving live NMEA fixes alongside traccar.');
  exit(2);
}
