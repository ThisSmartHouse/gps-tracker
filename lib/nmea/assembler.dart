/// Combines GPRMC + GPGGA sentence pairs into a single [Position].
///
/// The Pepwave emits both sentences for the same fix moment, usually back-to-
/// back. We buffer by (HH:MM:SS, source-addr) and emit a [Position] when both
/// arrive — or when the reaper window elapses, whichever comes first.
///
/// Time-of-day is unique enough to use as a key for our scale (one fix per
/// ~6 minutes; the assembler holds entries for at most ~2 seconds). Source
/// address is included to keep multi-device futures clean.
library;

import 'dart:async';

import '../src/position.dart';
import 'sentence.dart';

/// Time to wait for the partner sentence before emitting whatever we have.
/// 2s is generous — Pepwave normally emits GPRMC and GPGGA within the same
/// UDP datagram or back-to-back. If one sentence is missing we'd rather
/// record what we have than discard the fix.
const Duration kReaperWindow = Duration(seconds: 2);

typedef Clock = DateTime Function();

class NmeaAssembler {
  final void Function(Position) onPosition;
  final String deviceId;
  final Clock _clock;

  // (HHMMSS, sourceAddr) → in-progress entry
  final Map<String, _Pending> _pending = {};
  Timer? _reaperTimer;

  NmeaAssembler({
    required this.onPosition,
    this.deviceId = 'SARA',
    Clock? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Feed a parsed sentence into the assembler. The [sourceAddr] should be a
  /// stable string identifying the sender (e.g. "10.11.12.1:5031").
  void feed(NmeaSentence sentence, String sourceAddr) {
    final now = _clock();
    switch (sentence) {
      case final GprmcSentence rmc:
        final key = _keyFor(rmc.fixTime, sourceAddr);
        final p = _pending.putIfAbsent(
          key,
          () => _Pending(receivedAt: now, sourceAddr: sourceAddr),
        );
        p.rmc = rmc;
        _maybeEmit(key, p);
      case final GpggaSentence gga:
        // GGA carries time-of-day only — but our key uses the same UTC date
        // as a recent RMC (if any). We try to match the closest pending key.
        final matched = _matchGgaKey(gga.timeOfDay, sourceAddr);
        if (matched != null) {
          final p = _pending[matched]!;
          p.gga = gga;
          _maybeEmit(matched, p);
        } else {
          // No RMC seen yet for this time-of-day. Stash as orphan keyed on
          // a synthetic timestamp built from the GGA's HH:MM:SS and *now*'s
          // date. If RMC follows shortly, _maybeEmit will pair them.
          final ggaSyntheticTime = _syntheticUtc(now, gga.timeOfDay);
          final key = _keyFor(ggaSyntheticTime, sourceAddr);
          final p = _pending.putIfAbsent(
            key,
            () => _Pending(receivedAt: now, sourceAddr: sourceAddr),
          );
          p.gga = gga;
          _maybeEmit(key, p);
        }
    }
    _scheduleReaper();
  }

  /// Force emission of any held partial entries. Call before shutdown.
  void flush() {
    final now = _clock();
    for (final entry in _pending.entries.toList()) {
      _emit(entry.key, entry.value, now, forced: true);
    }
    _reaperTimer?.cancel();
    _reaperTimer = null;
  }

  // ── internals ─────────────────────────────────────────────────────

  String _keyFor(DateTime t, String sourceAddr) {
    final h = t.hour.toString().padLeft(2, '0');
    final m = t.minute.toString().padLeft(2, '0');
    final s = t.second.toString().padLeft(2, '0');
    return '$h$m$s|$sourceAddr';
  }

  /// Find the pending entry whose key prefix matches the GGA's time-of-day
  /// and source address. Returns the key, or null if no match.
  String? _matchGgaKey(Duration tod, String sourceAddr) {
    final h = tod.inHours.toString().padLeft(2, '0');
    final m = (tod.inMinutes % 60).toString().padLeft(2, '0');
    final s = (tod.inSeconds % 60).toString().padLeft(2, '0');
    final prefix = '$h$m$s|$sourceAddr';
    return _pending.containsKey(prefix) ? prefix : null;
  }

  /// Build a UTC DateTime by combining `now`'s date with `tod`. If `tod` is
  /// already past now's time-of-day, assume it belongs to yesterday's date
  /// (handles wraparound near UTC midnight).
  DateTime _syntheticUtc(DateTime now, Duration tod) {
    final base = DateTime.utc(now.year, now.month, now.day).add(tod);
    if (base.isAfter(now.toUtc().add(const Duration(seconds: 5)))) {
      return base.subtract(const Duration(days: 1));
    }
    return base;
  }

  void _maybeEmit(String key, _Pending p) {
    // Need RMC for the datetime — without it we can't build a fixTime.
    if (p.rmc == null) return;
    // Need GGA for altitude/quality. If it hasn't arrived yet, wait for the
    // reaper (which will emit with NULL altitude after kReaperWindow).
    if (p.gga == null) return;
    _emit(key, p, _clock(), forced: false);
  }

  void _emit(String key, _Pending p, DateTime now, {required bool forced}) {
    if (p.rmc == null) {
      // Forced flush of orphan GGA. Drop — we can't build a Position.
      _pending.remove(key);
      return;
    }
    final rmc = p.rmc!;
    final gga = p.gga;
    final pos = Position(
      deviceId: deviceId,
      fixTime: rmc.fixTime,
      latitude: rmc.latitude,
      longitude: rmc.longitude,
      speedMph: rmc.speedMph,
      courseDeg: rmc.courseDeg,
      altitudeM: gga?.altitudeM,
      fixQuality: gga?.fixQuality,
      hdop: gga?.hdop,
      satellites: gga?.satellites,
      valid: rmc.valid,
      rawGprmc: rmc.raw,
      rawGpgga: gga?.raw,
      receivedAt: p.receivedAt,
      sourceAddr: p.sourceAddr,
    );
    _pending.remove(key);
    onPosition(pos);
  }

  void _scheduleReaper() {
    _reaperTimer?.cancel();
    if (_pending.isEmpty) return;
    _reaperTimer = Timer(kReaperWindow, _runReaper);
  }

  void _runReaper() {
    final now = _clock();
    final cutoff = now.subtract(kReaperWindow);
    for (final entry in _pending.entries.toList()) {
      if (entry.value.receivedAt.isBefore(cutoff)) {
        _emit(entry.key, entry.value, now, forced: true);
      }
    }
    _scheduleReaper();
  }
}

class _Pending {
  GprmcSentence? rmc;
  GpggaSentence? gga;
  final DateTime receivedAt;
  final String sourceAddr;

  _Pending({required this.receivedAt, required this.sourceAddr});
}
