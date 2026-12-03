import 'dart:math' as math;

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
      bearingDeg: _initialBearing(start, end),
    );
  }

  /// Samples up to and including the interpolated playhead.
  List<FlightTrackSample> trailThrough(Duration elapsed) {
    final tip = sampleAt(elapsed);
    final timeMs = tip.timeMs!;
    final prior = <FlightTrackSample>[
      for (final sample in samples)
        if (sample.timeMs! < timeMs) sample,
    ];
    if (prior.isNotEmpty &&
        prior.last.timeMs == tip.timeMs &&
        prior.last.latitude == tip.latitude &&
        prior.last.longitude == tip.longitude) {
      return prior;
    }
    return <FlightTrackSample>[...prior, tip];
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

  /// Parses `trkpt` / `rtept` from a GPX document.
  ///
  /// Does not require the FlightVis extension or a speed field. Points without
  /// `<time>` stay in order and receive a synthetic time. Rejects documents
  /// that declare a DOCTYPE or entity (no external resolution).
  static FlightReplayTrack? fromGpxXml(
    String xml, {
    String id = 'gpx',
    String? tail,
  }) {
    if (xml.contains('<!DOCTYPE') || xml.contains('<!ENTITY')) return null;
    final pointPattern = RegExp(
      r'<(?:trkpt|rtept)\b([^>]*)>(.*?)</(?:trkpt|rtept)>',
      dotAll: true,
    );
    final selfClosing = RegExp(r'<(?:trkpt|rtept)\b([^>]*)/>');
    final raw = <FlightTrackSample>[];
    var sawTime = false;
    void addBlock(String attrs, String inner) {
      final lat = _attrDouble(attrs, 'lat');
      final lon = _attrDouble(attrs, 'lon');
      if (lat == null || lon == null) return;
      final eleMatch = RegExp(r'<ele>([^<]+)</ele>').firstMatch(inner);
      final timeMatch = RegExp(r'<time>([^<]+)</time>').firstMatch(inner);
      final alt =
          eleMatch == null ? null : double.tryParse(eleMatch.group(1)!.trim());
      int? timeMs;
      if (timeMatch != null) {
        timeMs = _parseGpxTime(timeMatch.group(1)!.trim());
        if (timeMs != null) sawTime = true;
      }
      raw.add(
        FlightTrackSample(
          timeMs: timeMs,
          latitude: lat,
          longitude: lon,
          altitudeMeters: alt,
        ),
      );
    }

    final consumed = <int>{};
    for (final match in pointPattern.allMatches(xml)) {
      consumed.add(match.start);
      addBlock(match.group(1) ?? '', match.group(2) ?? '');
    }
    for (final match in selfClosing.allMatches(xml)) {
      if (consumed.contains(match.start)) continue;
      addBlock(match.group(1) ?? '', '');
    }
    if (raw.isEmpty) return null;
    final nameMatch = RegExp(r'<name>([^<]*)</name>').firstMatch(xml);
    final parsedTail = tail ?? _cleanTail(nameMatch?.group(1));
    return fromSamples(
      id: id,
      tail: parsedTail,
      clockIsReal: sawTime,
      raw: raw,
    );
  }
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

double? _attrDouble(String attrs, String name) {
  final match = RegExp('$name="([^"]+)"').firstMatch(attrs);
  if (match == null) return null;
  return double.tryParse(match.group(1)!.trim());
}

String? _cleanTail(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  return trimmed.length <= 16 ? trimmed : trimmed.substring(0, 16);
}

int? _parseGpxTime(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return null;
  final hasZone =
      text.endsWith('Z') || RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(text);
  if (!hasZone && text.contains('T')) {
    text = '${text}Z';
  }
  return DateTime.tryParse(text)?.millisecondsSinceEpoch;
}
