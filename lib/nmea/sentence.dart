/// NMEA 0183 sentence representations.
///
/// Only the two sentence types we actually use are modeled:
///   - GPRMC (Recommended Minimum) — authoritative datetime + position + speed
///   - GPGGA (GPS Fix Data) — altitude + fix quality + HDOP + satellites
///
/// The Pepwave is configured to emit only these two; everything else gets
/// dropped by the parser.
library;

/// Base for parsed NMEA sentences. Talker prefix (GP / GN / GA) is preserved
/// since Pepwave may speak multi-constellation in future firmware.
sealed class NmeaSentence {
  /// The raw sentence including `$` prefix and `*HH` suffix, no trailing CRLF.
  final String raw;

  /// Two-letter talker ID (GP, GN, GA, etc.).
  final String talker;

  const NmeaSentence({required this.raw, required this.talker});
}

/// $--RMC,time,A,lat,N,lon,E,speed,course,date,magvar,E*HH
class GprmcSentence extends NmeaSentence {
  /// Full UTC datetime of the fix (combining the time and date fields).
  final DateTime fixTime;

  /// A=valid, V=invalid. False means the receiver doesn't have a fix.
  final bool valid;

  /// Decimal degrees, signed (negative south of equator).
  final double latitude;

  /// Decimal degrees, signed (negative west of prime meridian).
  final double longitude;

  /// Speed over ground in knots. Null if the receiver reported empty.
  final double? speedKnots;

  /// Course over ground in degrees true. Null if speed is zero / unknown.
  final double? courseDeg;

  const GprmcSentence({
    required super.raw,
    required super.talker,
    required this.fixTime,
    required this.valid,
    required this.latitude,
    required this.longitude,
    required this.speedKnots,
    required this.courseDeg,
  });

  /// Speed converted to miles per hour (1 knot = 1.15077945 mph).
  double? get speedMph =>
      speedKnots == null ? null : speedKnots! * 1.15077945;
}

/// $--GGA,time,lat,N,lon,E,quality,sats,hdop,alt,M,geoidsep,M,age,ref*HH
class GpggaSentence extends NmeaSentence {
  /// UTC time-of-day portion only — GGA carries no date. Use the GPRMC for
  /// the calendar date; this is just the HH:MM:SS for sentence pairing.
  final Duration timeOfDay;

  /// Decimal degrees, signed.
  final double latitude;

  /// Decimal degrees, signed.
  final double longitude;

  /// 0=invalid, 1=GPS, 2=DGPS, 4=RTK fixed, 5=RTK float, 6=estimated.
  final int fixQuality;

  /// Satellites used in fix. 0..32 typically.
  final int satellites;

  /// Horizontal Dilution of Precision. <2 excellent, 2-5 good, >5 marginal.
  final double? hdop;

  /// Altitude above mean sea level in meters.
  final double? altitudeM;

  const GpggaSentence({
    required super.raw,
    required super.talker,
    required this.timeOfDay,
    required this.latitude,
    required this.longitude,
    required this.fixQuality,
    required this.satellites,
    required this.hdop,
    required this.altitudeM,
  });
}
