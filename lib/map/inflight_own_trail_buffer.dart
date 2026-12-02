import 'dart:collection';

import '../services/native_fix_queue.dart';
import 'globe_bridge.dart';
import 'own_trail_buffer.dart';

/// Retains every own-aircraft fix since flight start for in-flight 3D seeding.
///
/// Independent of [OwnTrailBuffer]'s rolling 2D window/cap. Bridge payloads are
/// capped via [fixesForGlobeBridge].
class InflightOwnTrailBuffer {
  InflightOwnTrailBuffer({this.minFixTimeMs});

  final int? minFixTimeMs;
  final ListQueue<LocalFix> _fixes = ListQueue<LocalFix>();

  int get length => _fixes.length;
  List<LocalFix> get allFixes => List<LocalFix>.unmodifiable(_fixes);
  LocalFix? get firstFix => _fixes.isEmpty ? null : _fixes.first;
  LocalFix? get latestFix => _fixes.isEmpty ? null : _fixes.last;

  bool add(LocalFix fix) {
    if (!fix.hasValidCoordinates) return false;
    if (!isFixAtOrAfterFlightStart(
      tMs: fix.timeMs,
      startedAtMs: minFixTimeMs,
    )) {
      return false;
    }
    if (_fixes.isNotEmpty) {
      final last = _fixes.last;
      if (fix.timeMs == last.timeMs &&
          fix.latitude == last.latitude &&
          fix.longitude == last.longitude) {
        return false;
      }
    }
    if (_fixes.isNotEmpty && fix.timeMs < _fixes.last.timeMs) {
      // Re-seed path: merge out-of-order fixes chronologically.
      final merged = [..._fixes, fix]
        ..sort((a, b) => a.timeMs.compareTo(b.timeMs));
      _fixes
        ..clear()
        ..addAll(merged);
      return true;
    }
    _fixes.addLast(fix);
    return true;
  }

  bool addAll(Iterable<LocalFix> fixes) {
    var changed = false;
    for (final fix in fixes) {
      if (add(fix)) changed = true;
    }
    return changed;
  }

  /// Chronological fixes for `GlobeBridgeEncoder.flights`, decimated when over
  /// [globeBridgeMaxPointsPerFlight] (first and last points always kept).
  List<LocalFix> fixesForGlobeBridge({
    int maxPoints = globeBridgeMaxPointsPerFlight,
  }) =>
      decimateTrailFixesForBridge(_fixes.toList(growable: false),
          maxPoints: maxPoints);
}