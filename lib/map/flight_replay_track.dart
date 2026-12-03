import 'dart:isolate';
import 'dart:math' as math;

import '../services/gpx_xml_scan.dart';
import 'own_trail_buffer.dart';
import '../models/local_flight.dart';

/// One stored position. [timeMs] may be null before the track normalizes it
/// (a GPX point with no `<time>`).
class FlightTrackSample {
  const FlightTrackSample({
    required this.timeMs,
    required this.latitude,
    required this.longitude,
    this.altitudeMeters,
    this.speedMps,
    this.bearingDeg,
  });

  final int? timeMs;
  final double latitude;
  final double longitude;

  /// Meters. Optional; vertical speed and the altitude readout need it.
  final double? altitudeMeters;

  /// Device speed in m/s when a recorder stored one. Replay does not require
  /// it: ground speed is derived from positions.
  final double? speedMps;
  final double? bearingDeg;

  bool get hasValidCoordinates =>
      latitude.isFinite &&
      longitude.isFinite &&
      latitude >= -90 &&
      latitude <= 90 &&
      longitude >= -180 &&
      longitude <= 180;

  factory FlightTrackSample.fromLocalFix(LocalFix fix) {
    return FlightTrackSample(
      timeMs: fix.timeMs,
      latitude: fix.latitude,
      longitude: fix.longitude,
      altitudeMeters: fix.altitude,
      speedMps: fix.speed,
      bearingDeg: fix.bearing,
    );
  }

  FlightTrackSample withTime(int timeMs) {
    return FlightTrackSample(
      timeMs: timeMs,
      latitude: latitude,
      longitude: longitude,
      altitudeMeters: altitudeMeters,
      speedMps: speedMps,
      bearingDeg: bearingDeg,
    );
  }

  LocalFix toLocalFix() {
    return LocalFix(
      timeMs: timeMs ?? 0,
      latitude: latitude,
      longitude: longitude,
      altitude: altitudeMeters,
      speed: speedMps,
      bearing: bearingDeg,
    );
  }
}

/// Source-agnostic local track for replay.
///
/// On-device recordings are [LocalFlight] values already loaded from GPX.
/// A foreign GPX (no FlightVis `fv:flight` extension, no `<speed>`) parses
/// through [FlightReplayTrack.fromGpxXml]. That is the seam for an imported
/// file: PR #28 uploads a picked GPX to the account and does not keep a local
/// copy, so the library action replays stored [LocalFlight] tracks today. When
/// an import is also saved on the phone, build the track with [fromGpxXml] or
/// [fromLocalFlight] and open the same player.
class FlightReplayTrack {
  const FlightReplayTrack({
    required this.id,
    required this.samples,
    required this.clockIsReal,
    this.tail,
  });

  final String id;
  final String? tail;

  /// Chronological, non-decreasing timestamps, every [FlightTrackSample.timeMs]
  /// set. At least one sample.
  final List<FlightTrackSample> samples;

  /// False when no source point had a timestamp and the timeline is synthetic
  /// (1 s per point). The clock readout stays empty in that case.
  final bool clockIsReal;

  int get originTimeMs => samples.first.timeMs!;

  int get endTimeMs => samples.last.timeMs!;

  Duration get duration {
    final span = endTimeMs - originTimeMs;
    return Duration(milliseconds: span < 0 ? 0 : span);
  }

  int timeMsAt(Duration elapsed) {
    final ms = originTimeMs + elapsed.inMilliseconds;
    if (ms < originTimeMs) return originTimeMs;
    if (ms > endTimeMs) return endTimeMs;
    return ms;
  }

  /// How many samples have a timestamp strictly before [timeMs].
  ///
  /// Binary search. Replay samples are non-decreasing, so this is the prefix
  /// the playhead has already passed.
  int countStrictlyBefore(int timeMs) {
    var lo = 0;
    var hi = samples.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (samples[mid].timeMs! < timeMs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// Position at [elapsed], linearly interpolated across gaps.
  FlightTrackSample sampleAt(Duration elapsed) {
    final timeMs = timeMsAt(elapsed);
    if (samples.length == 1) return samples.first;
    var lo = 0;
    var hi = samples.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (samples[mid].timeMs! < timeMs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo == 0) return samples.first;
    final end = samples[lo];
    final start = samples[lo - 1];
    final dt = end.timeMs! - start.timeMs!;
    if (dt <= 0) {
      return end.timeMs! <= timeMs ? end : start;
    }
    final u = ((timeMs - start.timeMs!) / dt).clamp(0.0, 1.0);
    final alt =
        (start.altitudeMeters != null && end.altitudeMeters != null)
            ? start.altitudeMeters! +
                (end.altitudeMeters! - start.altitudeMeters!) * u
            : (u < 0.5 ? start.altitudeMeters : end.altitudeMeters);
    return FlightTrackSample(
      timeMs: timeMs,
      latitude: start.latitude + (end.latitude - start.latitude) * u,
      longitude: start.longitude + (end.longitude - start.longitude) * u,
      altitudeMeters: alt,
      bearingDeg:
          _lerpHeading(start.bearingDeg, end.bearingDeg, u) ??
          _initialBearing(start, end),
    );
  }

  /// Samples up to and including the interpolated playhead.
  ///
  /// Prefer [ReplayTrailBuffer.sync] on the playback tick. This copies the
  /// prefix and is for one-shot reads.
  List<FlightTrackSample> trailThrough(Duration elapsed) {
    final buffer = ReplayTrailBuffer(samples);
    buffer.sync(this, elapsed);
    return List<FlightTrackSample>.of(buffer.points);
  }

  /// Full route traced out and back so the last point is the departure.
  ///
  /// The 3D embed places the aircraft on the last bridge point. Sending the
  /// route and its reverse keeps that aircraft on the start while the line
  /// still covers the whole track for the opening camera.
  List<FlightTrackSample> openingFrameSamples() {
    if (samples.length < 2) return samples;
    return <FlightTrackSample>[
      ...samples,
      for (var i = samples.length - 2; i >= 0; i--) samples[i],
    ];
  }

  static FlightReplayTrack? fromLocalFlight(LocalFlight flight) {
    return fromSamples(
      id: flight.id,
      tail: flight.tail,
      clockIsReal: true,
      raw: [
        for (final fix in flight.fixes) FlightTrackSample.fromLocalFix(fix),
      ],
    );
  }

  static FlightReplayTrack? fromSamples({
    required String id,
    required List<FlightTrackSample> raw,
    required bool clockIsReal,
    String? tail,
  }) {
    final valid = <FlightTrackSample>[
      for (final sample in raw)
        if (sample.hasValidCoordinates) sample,
    ];
    if (valid.isEmpty) return null;
    final timedIndexes = <int>[
      for (var i = 0; i < valid.length; i++)
        if (valid[i].timeMs != null) i,
    ];
    final normalized = List<FlightTrackSample>.from(valid);
    var realClock = clockIsReal && timedIndexes.isNotEmpty;
    if (timedIndexes.isEmpty) {
      realClock = false;
      for (var i = 0; i < normalized.length; i++) {
        normalized[i] = normalized[i].withTime(i * 1000);
      }
    } else {
      final first = timedIndexes.first;
      final firstTime = valid[first].timeMs!;
      for (var i = first - 1; i >= 0; i--) {
        normalized[i] = normalized[i].withTime(firstTime - (first - i) * 1000);
      }
      for (var k = 0; k < timedIndexes.length - 1; k++) {
        final i0 = timedIndexes[k];
        final i1 = timedIndexes[k + 1];
        final t0 = valid[i0].timeMs!;
        final t1 = valid[i1].timeMs!;
        final span = i1 - i0;
        for (var i = i0 + 1; i < i1; i++) {
          final u = (i - i0) / span;
          normalized[i] = normalized[i].withTime(t0 + ((t1 - t0) * u).round());
        }
      }
      final last = timedIndexes.last;
      final lastTime = valid[last].timeMs!;
      for (var i = last + 1; i < normalized.length; i++) {
        normalized[i] = normalized[i].withTime(lastTime + (i - last) * 1000);
      }
      for (var i = 1; i < normalized.length; i++) {
        final previous = normalized[i - 1].timeMs!;
        final current = normalized[i].timeMs!;
        if (current < previous) {
          normalized[i] = normalized[i].withTime(previous);
        }
      }
    }
    final cleanId = id.trim().isEmpty ? 'replay' : id.trim();
    return FlightReplayTrack(
      id: cleanId,
      tail: tail,
      samples: List<FlightTrackSample>.unmodifiable(normalized),
      clockIsReal: realClock,
    );
  }

  /// Parses `trkpt` / `rtept` off the UI isolate.
  ///
  /// Does not require the FlightVis extension or a speed field. Points without
  /// `<time>` stay in order and receive a synthetic time. A DOCTYPE event
  /// rejects the document. Input above 25 MiB or 200000 points is rejected.
  static Future<FlightReplayTrack?> fromGpxXml(
    String xml, {
    String id = 'gpx',
    String? tail,
  }) {
    return Isolate.run(() => replayTrackFromGpxXml(xml, id: id, tail: tail));
  }
}

/// Top-level so [Isolate.run] can send it. Same result as
/// [FlightReplayTrack.fromGpxXml].
FlightReplayTrack? replayTrackFromGpxXml(
  String xml, {
  String id = 'gpx',
  String? tail,
}) {
  final scan = scanGpxXml(xml);
  if (!scan.accepted || scan.points.isEmpty) return null;
  final parsedTail =
      tail ?? _cleanTail(scan.aircraftId) ?? _cleanTail(scan.trackName);
  return FlightReplayTrack.fromSamples(
    id: id,
    tail: parsedTail,
    clockIsReal: scan.sawTimedPoint,
    raw: [
      for (final point in scan.points)
        FlightTrackSample(
          timeMs: point.timeMs,
          latitude: point.latitude,
          longitude: point.longitude,
          altitudeMeters: point.altitudeMeters,
        ),
    ],
  );
}

/// Growing trail for one playhead. Each [sync] appends only the samples the
/// playhead newly passed, and moves the interpolated tip in place.
class ReplayTrailBuffer {
  ReplayTrailBuffer(this.samples);

  final List<FlightTrackSample> samples;
  final List<FlightTrackSample> points = <FlightTrackSample>[];
  int storedCount = 0;

  /// Brings [points] in line with [elapsed].
  ///
  /// Returns the samples appended since the previous call, including a moved
  /// tip. Returns null when the playhead jumped backward and [points] was
  /// rebuilt from the start of the track.
  List<FlightTrackSample>? sync(FlightReplayTrack track, Duration elapsed) {
    final timeMs = track.timeMsAt(elapsed);
    final prefix = track.countStrictlyBefore(timeMs);
    final tip = track.sampleAt(elapsed);
    final rewound = prefix < storedCount;
    if (rewound) {
      points.clear();
      storedCount = 0;
    }
    final added = rewound ? null : <FlightTrackSample>[];
    while (storedCount < prefix) {
      final sample = samples[storedCount++];
      points.add(sample);
      added?.add(sample);
    }
    final tipAlreadyStored =
        points.length == storedCount &&
        storedCount > 0 &&
        points[storedCount - 1].timeMs == tip.timeMs &&
        points[storedCount - 1].latitude == tip.latitude &&
        points[storedCount - 1].longitude == tip.longitude;
    if (tipAlreadyStored) {
      if (points.length > storedCount) {
        points.removeRange(storedCount, points.length);
      }
      return added ?? List<FlightTrackSample>.of(points);
    }
    if (points.length == storedCount) {
      points.add(tip);
      added?.add(tip);
    } else {
      points[storedCount] = tip;
      if (points.length > storedCount + 1) {
        points.removeRange(storedCount + 1, points.length);
      }
      added?.add(tip);
    }
    return added ?? List<FlightTrackSample>.of(points);
  }
}

/// Shortest-arc heading from [startDeg] toward [endDeg]. Wraps at 0/360,
/// so 350° to 10° passes through 0°, not 180°.
double? _lerpHeading(double? startDeg, double? endDeg, double u) {
  if (startDeg == null || endDeg == null) return null;
  if (!startDeg.isFinite || !endDeg.isFinite) return null;
  var delta = (endDeg - startDeg) % 360.0;
  if (delta < 0) delta += 360.0;
  if (delta > 180.0) delta -= 360.0;
  var value = (startDeg + delta * u) % 360.0;
  if (value < 0) value += 360.0;
  return value;
}

double? _initialBearing(FlightTrackSample start, FlightTrackSample end) {
  const deg = math.pi / 180;
  final phi1 = start.latitude * deg;
  final phi2 = end.latitude * deg;
  final dLambda = (end.longitude - start.longitude) * deg;
  final y = math.sin(dLambda) * math.cos(phi2);
  final x =
      math.cos(phi1) * math.sin(phi2) -
      math.sin(phi1) * math.cos(phi2) * math.cos(dLambda);
  if (x == 0 && y == 0) return start.bearingDeg;
  final degrees = math.atan2(y, x) * 180 / math.pi;
  return (degrees + 360) % 360;
}

String? _cleanTail(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  return trimmed.length <= 16 ? trimmed : trimmed.substring(0, 16);
}
