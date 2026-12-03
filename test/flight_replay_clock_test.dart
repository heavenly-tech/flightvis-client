import 'dart:convert';

import 'package:flight_vis/map/flight_replay_controller.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/map/globe_bridge.dart';
import 'package:flight_vis/screens/flight_replay_screen.dart';
import 'package:flutter_test/flutter_test.dart';

const _origin = 1_700_000_000_000;

/// One minute between fixes. Playback must glide across the gap, not snap
/// to the next stored point.
FlightReplayTrack sparseTrack() {
  return FlightReplayTrack.fromSamples(
    id: 'synth-sparse',
    tail: 'CC-SYN',
    clockIsReal: true,
    raw: const [
      FlightTrackSample(
        timeMs: _origin,
        latitude: -33.50,
        longitude: -70.60,
        altitudeMeters: 1000,
        bearingDeg: 350,
      ),
      FlightTrackSample(
        timeMs: _origin + 60000,
        latitude: -33.40,
        longitude: -70.50,
        altitudeMeters: 1600,
        bearingDeg: 10,
      ),
    ],
  )!;
}

/// 60 Hz wall frame. 30× then steps half a second of track, not the 60 s gap.
const _frame = Duration(microseconds: 1000000 ~/ 60);

class _ClockRun {
  _ClockRun(this.positions, this.samples);

  final List<Duration> positions;
  final List<FlightTrackSample> samples;
}

_ClockRun _run(FlightReplaySpeed speed, {int frames = 60}) {
  final replay = FlightReplayController(track: sparseTrack());
  replay.setSpeed(speed);
  replay.play();
  replay.anchorWall(Duration.zero);
  final positions = <Duration>[replay.position];
  final samples = <FlightTrackSample>[replay.playhead];
  var wall = Duration.zero;
  for (var i = 0; i < frames; i++) {
    wall += _frame;
    replay.syncToWall(wall);
    positions.add(replay.position);
    samples.add(replay.playhead);
  }
  replay.dispose();
  return _ClockRun(positions, samples);
}

void main() {
  test('5× and 10× advance simulated time at the same update rate', () {
    final x1 = _run(FlightReplaySpeed.x1);
    final x5 = _run(FlightReplaySpeed.x5);
    final x10 = _run(FlightReplaySpeed.x10);

    expect(x1.positions.length, x5.positions.length);
    expect(x1.positions.length, x10.positions.length);
    expect(x1.positions.length, 61);

    final end1 = x1.positions.last.inMicroseconds;
    final end5 = x5.positions.last.inMicroseconds;
    final end10 = x10.positions.last.inMicroseconds;
    expect(end1, greaterThan(0));
    expect(end5 / end1, closeTo(5, 0.01));
    expect(end10 / end1, closeTo(10, 0.01));

    for (final run in [x1, x5, x10]) {
      final moved = <Duration>[];
      for (var i = 1; i < run.positions.length; i++) {
        final step = run.positions[i] - run.positions[i - 1];
        expect(step, greaterThan(Duration.zero));
        expect(step, lessThan(const Duration(seconds: 60)));
        moved.add(step);
      }
      expect(moved.length, 60);
    }
  });

  test('30× steps about 30/frameRate and does not jump to the next fix', () {
    final replay = FlightReplayController(track: sparseTrack());
    replay.setSpeed(FlightReplaySpeed.x30);
    replay.play();
    replay.anchorWall(Duration.zero);
    const frames = 60;
    final expectedStepUs = _frame.inMicroseconds * 30;
    Duration? previous = replay.position;
    for (var i = 1; i <= frames; i++) {
      replay.syncToWall(_frame * i);
      final step = replay.position - previous!;
      expect(step.inMicroseconds, closeTo(expectedStepUs, 5));
      expect(step, lessThan(const Duration(seconds: 2)));
      final sample = replay.playhead;
      expect(sample.latitude, greaterThan(-33.50));
      expect(sample.latitude, lessThan(-33.40));
      expect(sample.timeMs, lessThan(_origin + 60000));
      previous = replay.position;
    }
    // 60 frames × 0.5 s = 30 s, the middle of the gap, not the next fix.
    expect(
      replay.position,
      const Duration(seconds: 30) - const Duration(microseconds: 1200),
    );
    expect(replay.position.inMilliseconds, inInclusiveRange(29990, 30000));
    final mid = replay.playhead;
    // sampleAt quantizes to whole milliseconds, so the midpoint is a hair
    // off the exact 30 s mark. Still the middle of the gap, not a stored fix.
    expect(mid.latitude, closeTo(-33.45, 1e-4));
    expect(mid.longitude, closeTo(-70.55, 1e-4));
    expect(mid.altitudeMeters, closeTo(1300, 0.05));
    replay.dispose();
  });

  test(
    'heading wraps across 0/360 while position and altitude interpolate',
    () {
      final replay = FlightReplayController(track: sparseTrack());
      replay.seek(const Duration(seconds: 30));
      final sample = replay.playhead;
      expect(sample.latitude, closeTo(-33.45, 1e-9));
      expect(sample.longitude, closeTo(-70.55, 1e-9));
      expect(sample.altitudeMeters, closeTo(1300, 1e-6));
      expect(sample.bearingDeg, closeTo(0, 1e-6));
      replay.seek(Duration.zero);
      expect(replay.playhead.bearingDeg, closeTo(350, 1e-6));
      replay.seek(const Duration(seconds: 60));
      expect(replay.playhead.bearingDeg, closeTo(10, 1e-6));
      replay.dispose();
    },
  );

  test('changing speed rebases the clock without moving the playhead', () {
    final replay = FlightReplayController(track: sparseTrack());
    replay.play();
    replay.anchorWall(Duration.zero);
    replay.syncToWall(const Duration(seconds: 1));
    expect(replay.position, const Duration(seconds: 1));
    final held = replay.position;
    replay.setSpeed(FlightReplaySpeed.x10);
    expect(replay.position, held);
    replay.syncToWall(const Duration(seconds: 1) + _frame);
    final step = replay.position - held;
    expect(step.inMicroseconds, closeTo(_frame.inMicroseconds * 10, 5));
    expect(replay.playhead.latitude, greaterThan(-33.50));
    expect(replay.playhead.latitude, lessThan(-33.40));
    replay.dispose();
  });

  test('2D and 3D read the same playhead sample', () {
    final replay = FlightReplayController(track: sparseTrack());
    replay.setSpeed(FlightReplaySpeed.x5);
    replay.play();
    replay.anchorWall(Duration.zero);
    replay.syncToWall(const Duration(milliseconds: 400));
    final sample = replay.playhead;
    final point =
        GlobeBridgePoint.tryCreate(
          timeMs: sample.timeMs ?? 0,
          latitude: sample.latitude,
          longitude: sample.longitude,
          altitudeMeters: sample.altitudeMeters,
        )!;
    // The 2D marker and the globe tip are this one sample.
    expect(point.latitude, sample.latitude);
    expect(point.longitude, sample.longitude);
    expect(point.altitudeMeters, sample.altitudeMeters);
    expect(sample.latitude, isNot(closeTo(-33.40, 1e-4)));
    expect(replay.position, const Duration(seconds: 2));
    replay.dispose();
  });

  test('a 1s globe interval is not used for replay pushes', () {
    expect(replayGlobePushInterval(globeBridgeThrottleInterval), Duration.zero);
    expect(replayGlobePushInterval(const Duration(seconds: 1)), Duration.zero);
    expect(replayGlobePushInterval(Duration.zero), Duration.zero);
    expect(
      replayGlobePushInterval(const Duration(milliseconds: 16)),
      const Duration(milliseconds: 16),
    );
  });

  test('decode helper stays available for globe payload checks', () {
    final payload = GlobeBridgeEncoder.flights(
      mode: 'delta',
      flights: [
        GlobeBridgeFlight(
          id: 'synth-sparse',
          tail: 'CC-SYN',
          tailSource: 'pilot',
          layer: 'own',
          points: [
            GlobeBridgePoint(
              timeMs: _origin,
              latitude: -33.45,
              longitude: -70.55,
              altitudeMeters: 1300,
            ),
          ],
        ),
      ],
    );
    final js = GlobeBridgeEncoder.toReceiveJavaScript(payload);
    final decoded = _decodeBridge(js);
    expect(decoded?['type'], 'flights');
    final points =
        ((decoded!['flights'] as List).single as Map)['points'] as List;
    expect((points.single as List)[1], closeTo(-33.45, 1e-9));
  });
}

Map<String, dynamic>? _decodeBridge(String js) {
  const prefix = 'window.fvBridge.receive(';
  if (!js.startsWith(prefix) || !js.endsWith(')')) return null;
  final literal = js.substring(prefix.length, js.length - 1);
  final encoded = jsonDecode(literal);
  if (encoded is! String) return null;
  final payload = jsonDecode(encoded);
  if (payload is! Map<String, dynamic>) return null;
  return payload;
}
