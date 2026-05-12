/// A fully-assembled GPS position, ready for storage.
///
/// Combines the GPRMC datetime/lat/lon/speed/course with the optional GGA
/// altitude/quality/HDOP/satellites. Either source may be absent if its
/// sentence didn't arrive within the assembler's reaper window.
library;

class Position {
  /// The device id (e.g., "SARA"). Currently we have one device; this field
  /// exists for future multi-device support without schema migration.
  final String deviceId;

  /// Full UTC datetime of the fix, from GPRMC's date+time fields.
  final DateTime fixTime;

  final double latitude;
  final double longitude;

  /// Speed in mph (converted from knots).
  final double? speedMph;

  /// Course over ground in degrees true.
  final double? courseDeg;

  /// Altitude above mean sea level, meters. From GPGGA.
  final double? altitudeM;

  /// Fix quality: 0=invalid, 1=GPS, 2=DGPS, 4=RTK fixed, 5=RTK float. From GGA.
  final int? fixQuality;

  /// Horizontal Dilution of Precision. From GGA. Lower is better.
  final double? hdop;

  /// Satellites used in the fix. From GGA.
  final int? satellites;

  /// GPRMC A/V status — true means the receiver had a fix.
  final bool valid;

  /// The raw GPRMC sentence (always present — we don't emit without it).
  final String rawGprmc;

  /// The raw GPGGA sentence, if it arrived.
  final String? rawGpgga;

  /// Server clock when the sentence(s) were received.
  final DateTime receivedAt;

  /// Source IP:port of the sender, for forensics.
  final String sourceAddr;

  const Position({
    required this.deviceId,
    required this.fixTime,
    required this.latitude,
    required this.longitude,
    required this.speedMph,
    required this.courseDeg,
    required this.altitudeM,
    required this.fixQuality,
    required this.hdop,
    required this.satellites,
    required this.valid,
    required this.rawGprmc,
    required this.rawGpgga,
    required this.receivedAt,
    required this.sourceAddr,
  });

  Map<String, Object?> toJson() => {
        'device_id': deviceId,
        'fixtime': fixTime.toIso8601String(),
        'latitude': latitude,
        'longitude': longitude,
        'speed_mph': speedMph,
        'heading_deg': courseDeg,
        'altitude_m': altitudeM,
        'fix_quality': fixQuality,
        'hdop': hdop,
        'satellites': satellites,
        'valid': valid,
        'received_at': receivedAt.toUtc().toIso8601String(),
        'source_addr': sourceAddr,
      };
}
