import 'package:test/test.dart';

import 'package:gps_tracker/nmea/assembler.dart';
import 'package:gps_tracker/nmea/parser.dart';
import 'package:gps_tracker/nmea/sentence.dart';
import 'package:gps_tracker/src/position.dart';

void main() {
  group('parseNmea', () {
    test('parses canonical GPRMC', () {
      // Wikipedia's reference example, slightly adjusted to have a real
      // checksum.
      const s = r'$GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W*6A';
      final p = parseNmea(s)! as GprmcSentence;
      expect(p.talker, 'GP');
      expect(p.valid, true);
      // 48°07.038' N → 48.1173°
      expect(p.latitude, closeTo(48.1173, 0.0001));
      // 11°31.000' E → 11.5167°
      expect(p.longitude, closeTo(11.5167, 0.0001));
      expect(p.speedKnots, 22.4);
      expect(p.speedMph, closeTo(25.778, 0.01));
      expect(p.courseDeg, 84.4);
      expect(p.fixTime, DateTime.utc(1994, 3, 23, 12, 35, 19));
    });

    test('parses canonical GPGGA', () {
      const s = r'$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47';
      final p = parseNmea(s)! as GpggaSentence;
      expect(p.timeOfDay, const Duration(hours: 12, minutes: 35, seconds: 19));
      expect(p.fixQuality, 1);
      expect(p.satellites, 8);
      expect(p.hdop, 0.9);
      expect(p.altitudeM, 545.4);
    });

    test('handles southern/western hemisphere with sign flip', () {
      // 38°28'12.9" S, 107°07'12.06" W (RV in western CO would be N,W of course;
      // this fixture deliberately picks S to exercise both flips).
      const s = r'$GPRMC,000000,A,3828.215,S,10707.2009,W,000.0,000.0,120526,000.0,E*45';
      // Compute the real checksum and substitute it in to make the test stable.
      final raw = _withChecksum(r'GPRMC,000000,A,3828.215,S,10707.2009,W,000.0,000.0,120526,000.0,E');
      final p = parseNmea(raw)! as GprmcSentence;
      // 38°28.215' = 38.470250°  (negative because S)
      expect(p.latitude, closeTo(-38.470250, 0.000001));
      // 107°07.2009' = 107.120015°  (negative because W)
      expect(p.longitude, closeTo(-107.120015, 0.000001));
      expect(p.fixTime, DateTime.utc(2026, 5, 12, 0, 0, 0));
    });

    test('accepts GN talker (multi-constellation)', () {
      final raw = _withChecksum(r'GNRMC,000000,A,3848.215,N,10712.0090,W,000.0,000.0,120526,000.0,E');
      final p = parseNmea(raw)! as GprmcSentence;
      expect(p.talker, 'GN');
    });

    test('returns null for sentences we do not consume', () {
      final raw = _withChecksum(r'GPGSV,3,1,11,03,82,233,40,06,55,063,38,11,42,141,27,14,06,265,12');
      expect(parseNmea(raw), isNull);
    });

    test('throws on checksum mismatch', () {
      // Same body as the canonical RMC but a wrong checksum.
      const s = r'$GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W*FF';
      expect(() => parseNmea(s), throwsA(isA<NmeaParseException>()));
    });

    test('returns null for empty input', () {
      expect(parseNmea(''), isNull);
      expect(parseNmea('\r\n'), isNull);
    });
  });

  group('assembler', () {
    test('emits a Position when both RMC and GGA arrive for the same time', () {
      final emitted = <Position>[];
      final clock = _FakeClock(DateTime.utc(2026, 5, 12, 0, 0, 0));
      final asm = NmeaAssembler(
        onPosition: emitted.add,
        deviceId: 'SARA',
        clock: clock.now,
      );

      final rmc = _withChecksum(r'GPRMC,000005,A,3848.215,N,10712.0090,W,000.0,000.0,120526,000.0,E');
      final gga = _withChecksum(r'GPGGA,000005,3848.215,N,10712.0090,W,1,08,0.9,2042.0,M,-21.2,M,,');

      asm.feed(parseNmea(rmc)!, '10.11.12.1:5031');
      expect(emitted, isEmpty, reason: 'should wait for GGA to arrive');
      asm.feed(parseNmea(gga)!, '10.11.12.1:5031');

      expect(emitted, hasLength(1));
      final p = emitted.first;
      expect(p.deviceId, 'SARA');
      expect(p.latitude, closeTo(38.803583, 0.0001));
      expect(p.longitude, closeTo(-107.200150, 0.0001));
      expect(p.altitudeM, 2042.0);
      expect(p.fixQuality, 1);
      expect(p.satellites, 8);
      expect(p.valid, true);
    });

    test('emits with null altitude when only RMC arrives', () async {
      final emitted = <Position>[];
      final asm = NmeaAssembler(
        onPosition: emitted.add,
        deviceId: 'SARA',
      );
      final rmc = _withChecksum(r'GPRMC,000005,A,3848.215,N,10712.0090,W,000.0,000.0,120526,000.0,E');
      asm.feed(parseNmea(rmc)!, '10.11.12.1:5031');

      // The reaper window is 2 s — wait it out, then verify partial emission.
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(emitted, hasLength(1));
      expect(emitted.first.altitudeM, isNull);
      asm.flush();
    });
  });
}

/// Compute the XOR checksum and return the full `$BODY*HH` sentence.
String _withChecksum(String body) {
  int csum = 0;
  for (final code in body.codeUnits) {
    csum ^= code;
  }
  return '\$$body*${csum.toRadixString(16).toUpperCase().padLeft(2, '0')}';
}

class _FakeClock {
  DateTime _now;
  _FakeClock(this._now);
  DateTime now() => _now;
  void advance(Duration d) => _now = _now.add(d);
}
