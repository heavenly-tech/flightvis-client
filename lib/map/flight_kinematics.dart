import 'dart:math' as math;

import 'flight_replay_track.dart';

/// Mean Earth radius used to turn successive fixes into ground speed.
const double flightEarthRadiusMeters = 6371000;

/// 1 m/s in knots.
const double metersPerSecondToKnots = 1.9438444924406;

/// 1 meter in feet.
const double metersToFeet = 3.2808398950131;

/// 1 m/s in feet per minute.
const double metersPerSecondToFeetPerMinute = 196.8503937007874;

/// Vertical-speed smoothing window. A few seconds of GPS (about 1 Hz) without
/// reaching across a long gap, which would look like a spike or a fake average.
const Duration flightVerticalSpeedWindow = Duration(seconds: 5);

/// Instrument values at one moment on a track.
///
/// Speeds are derived from consecutive timestamped positions. A stored GPX or
/// [LocalFix] often has no speed element, and nothing on the live map used to
/// read time, ground speed, vertical speed, or altitude.
class FlightInstrumentSnapshot {
  const FlightInstrumentSnapshot({
    this.clockLocal,
    this.elapsed,
    this.groundSpeedKt,
    this.verticalSpeedFpm,
    this.altitudeFt,
  });

  /// Device-local clock for this sample, or null when the track has no real
  /// timestamps (points were given a synthetic timeline).
  final DateTime? clockLocal;

  /// Time since the first sample.
  final Duration? elapsed;

  /// Ground speed in knots, or null when it cannot be derived.
  final double? groundSpeedKt;

  /// Smoothed vertical speed in ft/min, or null when it cannot be derived.
  final double? verticalSpeedFpm;

  /// Altitude in feet, or null when the sample has no altitude.
  final double? altitudeFt;

  static const empty = FlightInstrumentSnapshot();
}

/// Great-circle distance in meters. Returns null when an input is non-finite.
double? haversineMeters(double lat1, double lon1, double lat2, double lon2) {
  if (!lat1.isFinite || !lon1.isFinite || !lat2.isFinite || !lon2.isFinite) {
    return null;
  }
  final phi1 = lat1 * math.pi / 180;
  final phi2 = lat2 * math.pi / 180;
  final dPhi = (lat2 - lat1) * math.pi / 180;
  final dLambda = (lon2 - lon1) * math.pi / 180;
  final h =
      math.pow(math.sin(dPhi / 2), 2) +
      math.cos(phi1) * math.cos(phi2) * math.pow(math.sin(dLambda / 2), 2);
  final c =
      2 * math.atan2(math.sqrt(h.toDouble()), math.sqrt(1 - h.toDouble()));
  return flightEarthRadiusMeters * c;
}

/// Instruments at [playhead].
///
/// Ground speed uses the track segment that contains [playhead.timeMs]. A
/// segment with zero or negative dt is skipped so duplicate timestamps do not
/// produce an infinite speed. Vertical speed uses the first and last altitude
/// samples inside [verticalWindow] ending at the playhead; a single sample, a
/// zero dt, or a gap wider than the window yields null instead of a spike.
FlightInstrumentSnapshot deriveFlightInstruments({
  required List<FlightTrackSample> samples,
  required FlightTrackSample playhead,
  required int originTimeMs,
  required bool clockIsReal,
  Duration verticalWindow = flightVerticalSpeedWindow,
}) {
  final timeMs = playhead.timeMs;
  final altM = playhead.altitudeMeters;
  final altitudeFt =
      (altM != null && altM.isFinite) ? altM * metersToFeet : null;
  if (timeMs == null) {
    return FlightInstrumentSnapshot(altitudeFt: altitudeFt);
  }
  final elapsedMs = timeMs - originTimeMs;
  return FlightInstrumentSnapshot(
    clockLocal:
        clockIsReal ? DateTime.fromMillisecondsSinceEpoch(timeMs) : null,
    elapsed: Duration(milliseconds: elapsedMs < 0 ? 0 : elapsedMs),
    groundSpeedKt: groundSpeedKnotsAt(samples, timeMs),
    verticalSpeedFpm: verticalSpeedFpmAt(
      samples,
      timeMs,
      window: verticalWindow,
    ),
    altitudeFt: altitudeFt,
  );
}

/// Ground speed in knots at [timeMs], from the bracketing segment.
double? groundSpeedKnotsAt(List<FlightTrackSample> samples, int timeMs) {
  final segment = _segmentContaining(samples, timeMs);
  if (segment == null) return null;
  final dtSeconds = (segment.$2.timeMs! - segment.$1.timeMs!) / 1000.0;
  if (dtSeconds <= 0 || !dtSeconds.isFinite) return null;
  final meters = haversineMeters(
    segment.$1.latitude,
    segment.$1.longitude,
    segment.$2.latitude,
    segment.$2.longitude,
  );
  if (meters == null || !meters.isFinite) return null;
  final knots = meters / dtSeconds * metersPerSecondToKnots;
  if (!knots.isFinite || knots < 0) return null;
  return knots;
}

/// Smoothed vertical speed in ft/min over [window] ending at [timeMs].
double? verticalSpeedFpmAt(
  List<FlightTrackSample> samples,
  int timeMs, {
  Duration window = flightVerticalSpeedWindow,
}) {
  if (window <= Duration.zero) return null;
  final start = timeMs - window.inMilliseconds;
  FlightTrackSample? first;
  FlightTrackSample? last;
  for (final sample in samples) {
    final t = sample.timeMs;
    final alt = sample.altitudeMeters;
    if (t == null || alt == null || !alt.isFinite) continue;
    if (t < start || t > timeMs) continue;
    first ??= sample;
    last = sample;
  }
  if (first == null || last == null) return null;
  final dtSeconds = (last.timeMs! - first.timeMs!) / 1000.0;
  if (dtSeconds <= 0 || !dtSeconds.isFinite) return null;
  final metersPerSecond =
      (last.altitudeMeters! - first.altitudeMeters!) / dtSeconds;
  if (!metersPerSecond.isFinite) return null;
  return metersPerSecond * metersPerSecondToFeetPerMinute;
}

/// `HH:mm:ss` in the DateTime's own zone (device local when built from epoch).
String formatFlightClock(DateTime local) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

/// `mm:ss`, or `h:mm:ss` once the duration reaches an hour.
String formatFlightElapsed(Duration duration) {
  final safe = duration.isNegative ? Duration.zero : duration;
  final hours = safe.inHours;
  final minutes = safe.inMinutes.remainder(60);
  final seconds = safe.inSeconds.remainder(60);
  String two(int value) => value.toString().padLeft(2, '0');
  if (hours > 0) return '$hours:${two(minutes)}:${two(seconds)}';
  return '${two(minutes)}:${two(seconds)}';
}

String formatFlightKnots(double knots) => knots.round().toString();

String formatFlightFpm(double fpm) {
  final rounded = fpm.round();
  if (rounded > 0) return '+$rounded';
  return rounded.toString();
}

String formatFlightFeet(double feet) => feet.round().toString();

(FlightTrackSample, FlightTrackSample)? _segmentContaining(
  List<FlightTrackSample> samples,
  int timeMs,
) {
  (FlightTrackSample, FlightTrackSample)? fallback;
  for (var i = 1; i < samples.length; i++) {
    final start = samples[i - 1];
    final end = samples[i];
    final t0 = start.timeMs;
    final t1 = end.timeMs;
    if (t0 == null || t1 == null || t1 <= t0) continue;
    if (t0 <= timeMs && timeMs <= t1) {
      return (start, end);
    }
    if (t1 <= timeMs) fallback = (start, end);
  }
  return fallback;
}
