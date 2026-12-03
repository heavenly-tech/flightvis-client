import 'dart:isolate';
import 'dart:math' as math;

import 'flight_replay_track.dart';

/// Tracks at least this long are indexed off the UI isolate.
const int flightKinematicsIsolateThreshold = 10000;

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
///
/// Pass [kinematics] from [prepareFlightTrackKinematics] so each call is a
/// binary search. Without it, the same search runs on [samples] directly and
/// does not walk the whole track.
FlightInstrumentSnapshot deriveFlightInstruments({
  required List<FlightTrackSample> samples,
  required FlightTrackSample playhead,
  required int originTimeMs,
  required bool clockIsReal,
  Duration verticalWindow = flightVerticalSpeedWindow,
  FlightTrackKinematics? kinematics,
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
    groundSpeedKt: groundSpeedKnotsAt(samples, timeMs, kinematics: kinematics),
    verticalSpeedFpm: verticalSpeedFpmAt(
      samples,
      timeMs,
      window: verticalWindow,
      kinematics: kinematics,
    ),
    altitudeFt: altitudeFt,
  );
}

/// Ground speed in knots at [timeMs], from the bracketing segment.
double? groundSpeedKnotsAt(
  List<FlightTrackSample> samples,
  int timeMs, {
  FlightTrackKinematics? kinematics,
}) {
  if (kinematics != null) return kinematics.groundSpeedKnotsAt(timeMs);
  if (samples.length < 2) return null;
  final end = _firstIndexAtOrAfter(samples, timeMs);
  final direct = _knotsForSegment(samples, end, timeMs, allowFallback: false);
  if (direct != null) return direct;
  final last = math.min(end, samples.length - 1);
  for (var i = last; i >= 1; i--) {
    final knots = _knotsForSegment(samples, i, timeMs, allowFallback: true);
    if (knots != null) return knots;
  }
  return null;
}

/// Smoothed vertical speed in ft/min over [window] ending at [timeMs].
double? verticalSpeedFpmAt(
  List<FlightTrackSample> samples,
  int timeMs, {
  Duration window = flightVerticalSpeedWindow,
  FlightTrackKinematics? kinematics,
}) {
  if (kinematics != null) {
    return kinematics.verticalSpeedFpmAt(timeMs, window: window);
  }
  if (window <= Duration.zero || samples.isEmpty) return null;
  final start = timeMs - window.inMilliseconds;
  final lo = _firstIndexAtOrAfter(samples, start);
  final hiExclusive = _firstIndexAtOrAfter(samples, timeMs + 1);
  if (lo >= hiExclusive) return null;
  FlightTrackSample? first;
  FlightTrackSample? last;
  for (var i = lo; i < hiExclusive; i++) {
    final sample = samples[i];
    final t = sample.timeMs;
    final alt = sample.altitudeMeters;
    if (t == null || alt == null || !alt.isFinite) continue;
    if (t < start || t > timeMs) continue;
    first ??= sample;
    last = sample;
  }
  return _verticalSpeedBetween(first, last);
}

/// Precomputed segment speeds and altitude samples for one track.
///
/// Built once. Each playhead query is a binary search.
class FlightTrackKinematics {
  FlightTrackKinematics._(this._raw);

  final _KinematicsRaw _raw;

  static FlightTrackKinematics build(List<FlightTrackSample> samples) {
    return FlightTrackKinematics._(_kinematicsRawFromSamples(samples));
  }

  double? groundSpeedKnotsAt(int timeMs) {
    final ends = _raw.segmentEndMs;
    if (ends.isEmpty) return null;
    var lo = 0;
    var hi = ends.length - 1;
    var firstEndingAtOrAfter = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (ends[mid] >= timeMs) {
        firstEndingAtOrAfter = mid;
        hi = mid - 1;
      } else {
        lo = mid + 1;
      }
    }
    if (firstEndingAtOrAfter >= 0 &&
        _raw.segmentStartMs[firstEndingAtOrAfter] <= timeMs &&
        ends[firstEndingAtOrAfter] >= timeMs) {
      return _raw.segmentKnots[firstEndingAtOrAfter];
    }
    final fallback =
        firstEndingAtOrAfter < 0 ? ends.length - 1 : firstEndingAtOrAfter - 1;
    if (fallback < 0) return null;
    if (ends[fallback] <= timeMs) return _raw.segmentKnots[fallback];
    return null;
  }

  double? verticalSpeedFpmAt(
    int timeMs, {
    Duration window = flightVerticalSpeedWindow,
  }) {
    final times = _raw.altTimeMs;
    if (window <= Duration.zero || times.isEmpty) return null;
    final start = timeMs - window.inMilliseconds;
    final first = _firstAltAtOrAfter(start);
    final last = _lastAltAtOrBefore(timeMs);
    if (first < 0 || last < 0 || first > last) return null;
    final dtSeconds = (times[last] - times[first]) / 1000.0;
    if (dtSeconds <= 0 || !dtSeconds.isFinite) return null;
    final metersPerSecond =
        (_raw.altMeters[last] - _raw.altMeters[first]) / dtSeconds;
    if (!metersPerSecond.isFinite) return null;
    return metersPerSecond * metersPerSecondToFeetPerMinute;
  }

  int _firstAltAtOrAfter(int timeMs) {
    final times = _raw.altTimeMs;
    var lo = 0;
    var hi = times.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (times[mid] < timeMs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo < times.length ? lo : -1;
  }

  int _lastAltAtOrBefore(int timeMs) {
    final times = _raw.altTimeMs;
    var lo = 0;
    var hi = times.length - 1;
    var best = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (times[mid] <= timeMs) {
        best = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return best;
  }
}

/// Builds [kinematics] on this isolate for short tracks and in a background
/// isolate once the track is long enough to hitch a frame.
Future<FlightTrackKinematics> prepareFlightTrackKinematics(
  List<FlightTrackSample> samples,
) async {
  if (samples.length < flightKinematicsIsolateThreshold) {
    return FlightTrackKinematics.build(samples);
  }
  final times = <int?>[for (final sample in samples) sample.timeMs];
  final lats = <double>[for (final sample in samples) sample.latitude];
  final lons = <double>[for (final sample in samples) sample.longitude];
  final alts = <double?>[for (final sample in samples) sample.altitudeMeters];
  final raw = await Isolate.run(
    () => _kinematicsRawFromSeries(times, lats, lons, alts),
  );
  return FlightTrackKinematics._(raw);
}

class _KinematicsRaw {
  const _KinematicsRaw({
    required this.segmentStartMs,
    required this.segmentEndMs,
    required this.segmentKnots,
    required this.altTimeMs,
    required this.altMeters,
  });

  final List<int> segmentStartMs;
  final List<int> segmentEndMs;
  final List<double?> segmentKnots;
  final List<int> altTimeMs;
  final List<double> altMeters;
}

_KinematicsRaw _kinematicsRawFromSamples(List<FlightTrackSample> samples) {
  return _kinematicsRawFromSeries(
    [for (final sample in samples) sample.timeMs],
    [for (final sample in samples) sample.latitude],
    [for (final sample in samples) sample.longitude],
    [for (final sample in samples) sample.altitudeMeters],
  );
}

/// Top-level so [Isolate.run] can send it. [times] may contain nulls.
_KinematicsRaw _kinematicsRawFromSeries(
  List<int?> times,
  List<double> latitudes,
  List<double> longitudes,
  List<double?> altitudes,
) {
  final segmentStartMs = <int>[];
  final segmentEndMs = <int>[];
  final segmentKnots = <double?>[];
  final altTimeMs = <int>[];
  final altMeters = <double>[];
  for (var i = 0; i < times.length; i++) {
    final time = times[i];
    final alt = i < altitudes.length ? altitudes[i] : null;
    if (time != null && alt != null && alt.isFinite) {
      altTimeMs.add(time);
      altMeters.add(alt);
    }
    if (i == 0) continue;
    final t0 = times[i - 1];
    final t1 = time;
    if (t0 == null || t1 == null || t1 <= t0) continue;
    final dtSeconds = (t1 - t0) / 1000.0;
    double? knots;
    if (dtSeconds > 0 && dtSeconds.isFinite) {
      final meters = haversineMeters(
        latitudes[i - 1],
        longitudes[i - 1],
        latitudes[i],
        longitudes[i],
      );
      if (meters != null && meters.isFinite) {
        final candidate = meters / dtSeconds * metersPerSecondToKnots;
        if (candidate.isFinite && candidate >= 0) knots = candidate;
      }
    }
    segmentStartMs.add(t0);
    segmentEndMs.add(t1);
    segmentKnots.add(knots);
  }
  return _KinematicsRaw(
    segmentStartMs: segmentStartMs,
    segmentEndMs: segmentEndMs,
    segmentKnots: segmentKnots,
    altTimeMs: altTimeMs,
    altMeters: altMeters,
  );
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

/// First index whose timestamp is >= [timeMs]. Null timestamps sort first.
int _firstIndexAtOrAfter(List<FlightTrackSample> samples, int timeMs) {
  var lo = 0;
  var hi = samples.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    final time = samples[mid].timeMs;
    if (time == null || time < timeMs) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

double? _knotsForSegment(
  List<FlightTrackSample> samples,
  int endIndex,
  int timeMs, {
  required bool allowFallback,
}) {
  if (endIndex <= 0 || endIndex >= samples.length) return null;
  final start = samples[endIndex - 1];
  final end = samples[endIndex];
  final t0 = start.timeMs;
  final t1 = end.timeMs;
  if (t0 == null || t1 == null || t1 <= t0) return null;
  final contains = t0 <= timeMs && timeMs <= t1;
  final fallback = allowFallback && t1 <= timeMs;
  if (!contains && !fallback) return null;
  final dtSeconds = (t1 - t0) / 1000.0;
  if (dtSeconds <= 0 || !dtSeconds.isFinite) return null;
  final meters = haversineMeters(
    start.latitude,
    start.longitude,
    end.latitude,
    end.longitude,
  );
  if (meters == null || !meters.isFinite) return null;
  final knots = meters / dtSeconds * metersPerSecondToKnots;
  if (!knots.isFinite || knots < 0) return null;
  return knots;
}

double? _verticalSpeedBetween(
  FlightTrackSample? first,
  FlightTrackSample? last,
) {
  if (first == null || last == null) return null;
  final dtSeconds = (last.timeMs! - first.timeMs!) / 1000.0;
  if (dtSeconds <= 0 || !dtSeconds.isFinite) return null;
  final metersPerSecond =
      (last.altitudeMeters! - first.altitudeMeters!) / dtSeconds;
  if (!metersPerSecond.isFinite) return null;
  return metersPerSecond * metersPerSecondToFeetPerMinute;
}
