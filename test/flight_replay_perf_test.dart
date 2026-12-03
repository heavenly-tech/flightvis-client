import 'package:flight_vis/map/flight_kinematics.dart';
import 'package:flight_vis/map/flight_replay_controller.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/map/globe_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

/// Synthetic track only. Not a recorded flight.
FlightReplayTrack _largeTrack(int count) {
  const origin = 1_700_000_000_000;
  const dLat = 0.00001;
  return FlightReplayTrack.fromSamples(
    id: 'synth-large',
    tail: 'CC-SYN',
    clockIsReal: true,
    raw: [
      for (var i = 0; i < count; i++)
        FlightTrackSample(
          timeMs: origin + i * 1000,
          latitude: -33.4 + (i % 400) * dLat,
          longitude: -70.6 + (i % 250) * dLat,
          altitudeMeters: 1000 + (i % 20).toDouble(),
        ),
    ],
  )!;
}

void main() {
  test('200k-point replay ticks stay far below a linear scan', () async {
    const count = 200000;
    const ticks = 100;
    final track = _largeTrack(count);
    final prepare = Stopwatch()..start();
    final kinematics = await prepareFlightTrackKinematics(track.samples);
    prepare.stop();

    final replay = FlightReplayController(track: track);
    await replay.kinematicsReady;
    final buffer = ReplayTrailBuffer(track.samples);
    buffer.sync(track, Duration.zero);

    final perTick = <int>[];
    final clock = Stopwatch();
    for (var i = 1; i <= ticks; i++) {
      final elapsed = Duration(seconds: i);
      clock
        ..reset()
        ..start();
      final playhead = track.sampleAt(elapsed);
      final snapshot = deriveFlightInstruments(
        samples: track.samples,
        playhead: playhead,
        originTimeMs: track.originTimeMs,
        clockIsReal: true,
        kinematics: kinematics,
      );
      final added = buffer.sync(track, elapsed);
      clock.stop();
      perTick.add(clock.elapsedMicroseconds);
      expect(snapshot.groundSpeedKt, isNotNull);
      expect(added, isNotNull);
      expect(added!.length, lessThan(5));
    }

    perTick.sort();
    final average = perTick.reduce((a, b) => a + b) / perTick.length;
    final maxUs = perTick.last;
    // ignore: avoid_print
    print(
      'L-142 replay perf n=$count ticks=$ticks '
      'precomputeMs=${prepare.elapsedMilliseconds} '
      'perTickUs=${average.toStringAsFixed(1)} '
      'maxTickUs=$maxUs',
    );
    expect(average, lessThan(2000));
    expect(maxUs, lessThan(8000));

    final bridge = <GlobeBridgePoint>[
      GlobeBridgePoint(
        timeMs: track.samples.first.timeMs!,
        latitude: track.samples.first.latitude,
        longitude: track.samples.first.longitude,
        altitudeMeters: track.samples.first.altitudeMeters,
      ),
    ];
    final tracker = GlobeFlightSyncTracker();
    tracker.buildNextMessage([
      GlobeBridgeFlight(
        id: 'synth-large',
        tail: 'CC-SYN',
        tailSource: 'pilot',
        layer: 'own',
        points: List<GlobeBridgePoint>.of(bridge),
      ),
    ]);
    for (var i = 1; i < 50; i++) {
      final sample = track.samples[i];
      bridge.add(
        GlobeBridgePoint(
          timeMs: sample.timeMs!,
          latitude: sample.latitude,
          longitude: sample.longitude,
          altitudeMeters: sample.altitudeMeters,
        ),
      );
    }
    final deltaWatch = Stopwatch()..start();
    final delta = tracker.buildNextMessage([
      GlobeBridgeFlight(
        id: 'synth-large',
        tail: 'CC-SYN',
        tailSource: 'pilot',
        layer: 'own',
        points: bridge,
      ),
    ]);
    deltaWatch.stop();
    expect(delta?['mode'], 'delta');
    final flights = delta?['flights'] as List<dynamic>;
    final points = (flights.single as Map)['points'] as List<dynamic>;
    expect(points.length, lessThan(60));
    expect(deltaWatch.elapsedMicroseconds, lessThan(5000));
    replay.dispose();
  });
}
