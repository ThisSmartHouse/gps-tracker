/// NMEA 0183 sentence parser.
///
/// Accepts a raw sentence string (with or without trailing CRLF) and returns
/// a typed [NmeaSentence] or null if it's well-formed but uninteresting
/// (e.g., a sentence type we don't care about). Throws [FormatException] on
/// malformed input or checksum mismatch.
library;

import 'sentence.dart';

class NmeaParseException extends FormatException {
  NmeaParseException(super.message, [super.source]);
}

/// Parse a single NMEA sentence. Returns null for sentence types other than
/// RMC and GGA (Pepwave may emit others; we silently ignore them).
NmeaSentence? parseNmea(String input) {
  final raw = input.trimRight();
  if (raw.isEmpty) return null;
  if (!raw.startsWith(r'$')) {
    throw NmeaParseException('Missing \$ prefix', raw);
  }

  final star = raw.lastIndexOf('*');
  if (star < 1 || star + 3 > raw.length) {
    throw NmeaParseException('Missing checksum delimiter', raw);
  }
  final body = raw.substring(1, star);
  final csumExpected = int.tryParse(raw.substring(star + 1, star + 3), radix: 16);
  if (csumExpected == null) {
    throw NmeaParseException('Malformed checksum hex', raw);
  }
  int csum = 0;
  for (final code in body.codeUnits) {
    csum ^= code;
  }
  if (csum != csumExpected) {
    throw NmeaParseException(
      'Checksum mismatch: expected 0x${csumExpected.toRadixString(16)}, got 0x${csum.toRadixString(16)}',
      raw,
    );
  }

  final fields = body.split(',');
  if (fields.isEmpty) return null;
  final addr = fields[0];
  if (addr.length < 5) {
    throw NmeaParseException('Sentence address too short: $addr', raw);
  }
  final talker = addr.substring(0, 2);
  final type = addr.substring(2);

  return switch (type) {
    'RMC' => _parseRmc(raw, talker, fields),
    'GGA' => _parseGga(raw, talker, fields),
    _ => null, // unknown sentence type — ignored, not an error
  };
}

GprmcSentence _parseRmc(String raw, String talker, List<String> f) {
  // 0:address 1:time 2:status 3:lat 4:N/S 5:lon 6:E/W 7:speed 8:course
  // 9:date 10:magvar 11:E/W ...
  if (f.length < 10) {
    throw NmeaParseException('RMC: too few fields (${f.length})', raw);
  }
  final time = _parseTimeOfDay(f[1]);
  final date = _parseDate(f[9]);
  final fixTime = DateTime.utc(
    date.year, date.month, date.day,
    time.inHours, time.inMinutes % 60, time.inSeconds % 60,
    (time.inMilliseconds % 1000),
  );
  final valid = f[2] == 'A';
  final lat = _parseLatLon(f[3], f[4]);
  final lon = _parseLatLon(f[5], f[6]);
  final speed = _parseDouble(f[7]);
  final course = _parseDouble(f[8]);
  return GprmcSentence(
    raw: raw,
    talker: talker,
    fixTime: fixTime,
    valid: valid,
    latitude: lat,
    longitude: lon,
    speedKnots: speed,
    courseDeg: course,
  );
}

GpggaSentence _parseGga(String raw, String talker, List<String> f) {
  // 0:address 1:time 2:lat 3:N/S 4:lon 5:E/W 6:quality 7:sats 8:hdop
  // 9:alt 10:M 11:geoidsep 12:M ...
  if (f.length < 10) {
    throw NmeaParseException('GGA: too few fields (${f.length})', raw);
  }
  final tod = _parseTimeOfDay(f[1]);
  final lat = _parseLatLon(f[2], f[3]);
  final lon = _parseLatLon(f[4], f[5]);
  final quality = int.tryParse(f[6]) ?? 0;
  final sats = int.tryParse(f[7]) ?? 0;
  final hdop = _parseDouble(f[8]);
  final alt = _parseDouble(f[9]);
  return GpggaSentence(
    raw: raw,
    talker: talker,
    timeOfDay: tod,
    latitude: lat,
    longitude: lon,
    fixQuality: quality,
    satellites: sats,
    hdop: hdop,
    altitudeM: alt,
  );
}

/// Parse HHMMSS or HHMMSS.sss into a Duration since midnight.
Duration _parseTimeOfDay(String s) {
  if (s.length < 6) {
    throw FormatException('Time too short: $s');
  }
  final h = int.parse(s.substring(0, 2));
  final m = int.parse(s.substring(2, 4));
  final secAndMs = double.parse(s.substring(4));
  final sec = secAndMs.truncate();
  final ms = ((secAndMs - sec) * 1000).round();
  return Duration(hours: h, minutes: m, seconds: sec, milliseconds: ms);
}

/// Parse DDMMYY into a date in 2000-2099. The TWO-DIGIT YEAR is interpreted
/// as 2000 + YY, which is fine for our use case (we won't be alive in 2100).
DateTime _parseDate(String s) {
  if (s.length != 6) {
    throw FormatException('Date must be DDMMYY, got: "$s"');
  }
  final d = int.parse(s.substring(0, 2));
  final m = int.parse(s.substring(2, 4));
  final y = 2000 + int.parse(s.substring(4));
  return DateTime.utc(y, m, d);
}

/// Convert NMEA's DDMM.MMMM / DDDMM.MMMM with a hemisphere indicator to
/// signed decimal degrees. Returns NaN if the field is empty (the receiver
/// has no fix); callers should check `valid` from GPRMC before trusting
/// the position.
double _parseLatLon(String value, String hemisphere) {
  if (value.isEmpty) return double.nan;
  // Find the decimal point — everything before the last 2 digits before it
  // is degrees, the rest is minutes.
  final dot = value.indexOf('.');
  final degDigits = dot < 0 ? value.length - 2 : dot - 2;
  if (degDigits < 0) {
    throw FormatException('Lat/lon too short: "$value"');
  }
  final degrees = double.parse(value.substring(0, degDigits));
  final minutes = double.parse(value.substring(degDigits));
  final decimal = degrees + minutes / 60.0;
  return (hemisphere == 'S' || hemisphere == 'W') ? -decimal : decimal;
}

double? _parseDouble(String s) {
  if (s.isEmpty) return null;
  return double.tryParse(s);
}
