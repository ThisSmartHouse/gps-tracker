/// UDP listener for inbound NMEA datagrams from the Pepwave.
///
/// One datagram typically contains both GPRMC and GPGGA back-to-back, but
/// the wire format isn't strict — sentences may also arrive in separate
/// datagrams or with random Pepwave-only sentences interleaved. We split on
/// newlines and on `$` boundaries, parse each candidate sentence, and feed
/// recognized ones to the assembler.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../nmea/assembler.dart';
import '../nmea/parser.dart';

class UdpListener {
  final int port;
  final NmeaAssembler assembler;
  final void Function(String message, {Object? error}) log;

  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _sub;
  int _datagramCount = 0;
  int _sentenceCount = 0;
  int _parseErrorCount = 0;

  UdpListener({
    required this.port,
    required this.assembler,
    void Function(String message, {Object? error})? log,
  }) : log = log ?? _stderrLog;

  Future<void> start() async {
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port);
    _socket = socket;
    log('udp: listening on 0.0.0.0:$port');
    _sub = socket.listen(_onEvent);
  }

  Future<void> stop() async {
    await _sub?.cancel();
    _socket?.close();
    _socket = null;
    _sub = null;
    assembler.flush();
  }

  Map<String, int> get counters => {
        'datagrams': _datagramCount,
        'sentences_parsed': _sentenceCount,
        'parse_errors': _parseErrorCount,
      };

  // ── internals ─────────────────────────────────────────────────────

  void _onEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final dg = _socket?.receive();
    if (dg == null) return;
    _datagramCount++;
    final source = '${dg.address.address}:${dg.port}';
    String payload;
    try {
      payload = utf8.decode(dg.data, allowMalformed: true);
    } on FormatException catch (e) {
      log('udp: decode error from $source', error: e);
      return;
    }
    for (final candidate in _splitSentences(payload)) {
      try {
        final s = parseNmea(candidate);
        if (s != null) {
          assembler.feed(s, source);
          _sentenceCount++;
        }
      } on NmeaParseException catch (e) {
        _parseErrorCount++;
        log('udp: parse error from $source: $e', error: e);
      }
    }
  }

  /// Split a payload into candidate NMEA sentences. We split first on
  /// newlines (the canonical separator) and then on `$` (to recover when a
  /// sender concatenates without a newline).
  Iterable<String> _splitSentences(String payload) sync* {
    for (final line in const LineSplitter().convert(payload)) {
      // A line may contain multiple sentences glued together — split on $.
      var rest = line.trim();
      while (rest.isNotEmpty) {
        if (!rest.startsWith(r'$')) {
          // Discard junk before the next $.
          final next = rest.indexOf(r'$');
          if (next < 0) break;
          rest = rest.substring(next);
          continue;
        }
        final next = rest.indexOf(r'$', 1);
        if (next < 0) {
          yield rest;
          break;
        }
        yield rest.substring(0, next);
        rest = rest.substring(next);
      }
    }
  }
}

void _stderrLog(String message, {Object? error}) {
  stderr.writeln(message);
}
