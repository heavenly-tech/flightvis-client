import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/map/flight_kinematics.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/models/local_flight.dart';

void main() {
  const origin = 1_700_000_000_000;

  FlightTrackSample at({
    required int seconds,
    required double latitude,
    required double longitude,
    double? altitudeMeters,
    int? timeMs,
  }) {
    return FlightTrackSample(
      timeMs: timeMs ?? origin + seconds * 1000,
      latitude: latitude,
      longitude: longitude,
      altitudeMeters: altitudeMeters,
    );
  }

  test('ground speed and vertical speed from 1 Hz points', () {
    // 10 m north per second and +1 m altitude per second.
    const meters = 10.0;
    final dLat = meters / (flightEarthRadiusMeters * 3.141592653589793 / 180);
    final samples = <FlightTrackSample>[
      for (var i = 0; i <= 8; i++)
        at(
          seconds: i,
          latitude: -33.4 + dLat * i,
          longitude: -70.6,
          altitudeMeters: 1000 + i.toDouble(),
        ),
    ];
    final playhead = samples[6];
    final snapshot = deriveFlightInstruments(
      samples: samples,
      playhead: playhead,
      originTimeMs: origin,
      clockIsReal: true,
    );

    expect(snapshot.groundSpeedKt, isNotNull);
    expect(snapshot.groundSpeedKt!, closeTo(10 * metersPerSecondToKnots, 0.05));
    // Window is 5 s: altitude 1001 m at t=1s through 1006 m at t=6s.
    expect(
      snapshot.verticalSpeedFpm,
      closeTo(metersPerSecondToFeetPerMinute, 0.5),
    );
    expect(snapshot.altitudeFt, closeTo(1006 * metersToFeet, 0.1));
    expect(snapshot.elapsed, const Duration(seconds: 6));
    expect(snapshot.clockLocal, isNotNull);
    expect(
      snapshot.clockLocal!.toUtc().millisecondsSinceEpoch,
      playhead.timeMs,
    );
  });

  test('single point has altitude and clock but no speeds', () {
    final sample = at(
      seconds: 0,
      latitude: -33.4,
      longitude: -70.6,
      altitudeMeters: 500,
    );
    final snapshot = deriveFlightInstruments(
      samples: [sample],
      playhead: sample,
      originTimeMs: origin,
      clockIsReal: true,
    );
    expect(snapshot.groundSpeedKt, isNull);
    expect(snapshot.verticalSpeedFpm, isNull);
    expect(snapshot.altitudeFt, closeTo(500 * metersToFeet, 0.1));
    expect(snapshot.elapsed, Duration.zero);
    expect(snapshot.clockLocal, isNotNull);
  });

  test('missing timestamps do not invent a speed', () {
    final samples = [
      const FlightTrackSample(timeMs: null, latitude: -33.4, longitude: -70.6),
      const FlightTrackSample(
        timeMs: null,
        latitude: -33.39,
        longitude: -70.59,
        altitudeMeters: 800,
      ),
    ];
    expect(groundSpeedKnotsAt(samples, origin), isNull);
    expect(verticalSpeedFpmAt(samples, origin), isNull);
    final snapshot = deriveFlightInstruments(
      samples: samples,
      playhead: samples.last,
      originTimeMs: origin,
      clockIsReal: false,
    );
    expect(snapshot.groundSpeedKt, isNull);
    expect(snapshot.verticalSpeedFpm, isNull);
    expect(snapshot.clockLocal, isNull);
    expect(snapshot.altitudeFt, isNotNull);
  });

  test('zero dt and duplicate timestamps are not infinite speed', () {
    final samples = [
      at(seconds: 0, latitude: -33.4, longitude: -70.6, altitudeMeters: 100),
      at(
        seconds: 0,
        latitude: -33.39,
        longitude: -70.59,
        altitudeMeters: 400,
        timeMs: origin,
      ),
      at(
        seconds: 0,
        latitude: -33.38,
        longitude: -70.58,
        altitudeMeters: 900,
        timeMs: origin,
      ),
    ];
    expect(groundSpeedKnotsAt(samples, origin), isNull);
    expect(verticalSpeedFpmAt(samples, origin), isNull);
  });

  test(
    'a gap does not spike vertical speed and still yields segment ground speed',
    () {
      final samples = [
        at(
          seconds: 0,
          latitude: -33.40,
          longitude: -70.60,
          altitudeMeters: 1000,
        ),
        at(
          seconds: 60,
          latitude: -33.39,
          longitude: -70.60,
          altitudeMeters: 1300,
        ),
      ];
      final mid =
          FlightReplayTrack.fromSamples(
            id: 'gap',
            clockIsReal: true,
            raw: samples,
          )!;
      final atHalf = mid.sampleAt(const Duration(seconds: 30));
      expect(atHalf.latitude, closeTo(-33.395, 1e-9));
      final snapshot = deriveFlightInstruments(
        samples: mid.samples,
        playhead: atHalf,
        originTimeMs: mid.originTimeMs,
        clockIsReal: true,
      );
      expect(snapshot.verticalSpeedFpm, isNull);
      expect(snapshot.groundSpeedKt, isNotNull);
      expect(snapshot.groundSpeedKt!, greaterThan(0));
      final segment = groundSpeedKnotsAt(samples, samples.last.timeMs!);
      expect(snapshot.groundSpeedKt, closeTo(segment!, 0.01));
    },
  );

  test(
    'foreign GPX without speed derives ground speed and keeps altitude',
    () async {
      const xml = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1">
  <trk><name>CC-SYN</name><trkseg>
    <trkpt lat="-33.450000" lon="-70.550000">
      <ele>1000</ele><time>2024-06-01T15:00:00Z</time>
    </trkpt>
    <trkpt lat="-33.449910" lon="-70.550000">
      <ele>1005</ele><time>2024-06-01T15:00:05Z</time>
    </trkpt>
    <trkpt lat="-33.449820" lon="-70.550000">
      <ele>1010</ele><time>2024-06-01T15:00:10Z</time>
    </trkpt>
  </trkseg></trk>
</gpx>
''';
      final track = await FlightReplayTrack.fromGpxXml(xml, id: 'imported');
      expect(track, isNotNull);
      expect(track!.clockIsReal, isTrue);
      expect(track.tail, 'CC-SYN');
      expect(track.samples, hasLength(3));
      expect(track.samples.every((s) => s.speedMps == null), isTrue);
      final snapshot = deriveFlightInstruments(
        samples: track.samples,
        playhead: track.sampleAt(track.duration),
        originTimeMs: track.originTimeMs,
        clockIsReal: track.clockIsReal,
      );
      expect(snapshot.groundSpeedKt, isNotNull);
      expect(snapshot.groundSpeedKt!, greaterThan(3));
      expect(snapshot.groundSpeedKt!, lessThan(6));
      expect(snapshot.altitudeFt, closeTo(1010 * metersToFeet, 1));
      expect(snapshot.verticalSpeedFpm, isNotNull);
    },
  );

  test(
    'GPX with no times still builds a playable synthetic timeline',
    () async {
      const xml = '''
<gpx version="1.1"><rte>
  <rtept lat="-33.45" lon="-70.55"><ele>10</ele></rtept>
  <rtept lat="-33.44" lon="-70.54"><ele>20</ele></rtept>
</rte></gpx>
''';
      final track = await FlightReplayTrack.fromGpxXml(xml);
      expect(track, isNotNull);
      expect(track!.clockIsReal, isFalse);
      expect(track.duration, const Duration(seconds: 1));
      final snapshot = deriveFlightInstruments(
        samples: track.samples,
        playhead: track.sampleAt(track.duration),
        originTimeMs: track.originTimeMs,
        clockIsReal: track.clockIsReal,
      );
      expect(snapshot.clockLocal, isNull);
      expect(snapshot.groundSpeedKt, isNotNull);
    },
  );

  test('GPX with a doctype is rejected', () async {
    expect(
      await FlightReplayTrack.fromGpxXml(
        '<!DOCTYPE gpx [<!ENTITY x "y">]><gpx/>',
      ),
      isNull,
    );
  });

  test('stored flight JSON keeps speed so a reload is not stripped', () {
    final flight = LocalFlight(
      id: 'local-1',
      flightUuid: '00000000-0000-4000-8000-000000000001',
      startedAtMs: origin,
      endedAtMs: origin + 2000,
      tail: 'CC-SYN',
      fixes: const [
        LocalFix(
          timeMs: origin,
          latitude: -33.45,
          longitude: -70.55,
          altitude: 100,
          speed: 25,
          bearing: 90,
        ),
      ],
    );
    final restored = LocalFlight.fromJson(flight.toJson());
    expect(restored, isNotNull);
    expect(restored!.fixes.single.speed, 25);
    expect(restored.fixes.single.bearing, 90);
    expect(restored.fixes.single.altitude, 100);
  });
}
