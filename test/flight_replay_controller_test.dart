import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/map/flight_replay_controller.dart';
import 'package:flight_vis/map/flight_replay_track.dart';

FlightReplayTrack _twoMinuteTrack() {
  const origin = 1_700_000_000_000;
  return FlightReplayTrack.fromSamples(
    id: 'synth',
    tail: 'CC-SYN',
    clockIsReal: true,
    raw: [
      for (var i = 0; i <= 120; i++)
        FlightTrackSample(
          timeMs: origin + i * 1000,
          latitude: -33.45 + i * 0.0001,
          longitude: -70.55,
          altitudeMeters: 1000 + i.toDouble(),
        ),
    ],
  )!;
}

void main() {
  test('seek clamps, skip steps, and the end pauses', () {
    final replay = FlightReplayController(track: _twoMinuteTrack());
    replay.seek(const Duration(seconds: -30));
    expect(replay.position, Duration.zero);
    expect(replay.playing, isFalse);

    replay.skip(const Duration(seconds: 10));
    expect(replay.position, const Duration(seconds: 10));
    replay.skip(const Duration(minutes: 1));
    expect(replay.position, const Duration(seconds: 70));
    replay.skip(const Duration(seconds: -10));
    expect(replay.position, const Duration(seconds: 60));

    replay.play();
    expect(replay.playing, isTrue);
    replay.seek(const Duration(hours: 3));
    expect(replay.position, const Duration(minutes: 2));
    expect(replay.playing, isFalse);
    expect(replay.atEnd, isTrue);
  });

  test('speed changes do not move the playhead', () {
    final replay = FlightReplayController(track: _twoMinuteTrack());
    replay.seek(const Duration(seconds: 40));
    replay.setSpeed(FlightReplaySpeed.x30);
    expect(replay.position, const Duration(seconds: 40));
    expect(replay.speed, FlightReplaySpeed.x30);
    replay.setSpeed(FlightReplaySpeed.x2);
    expect(replay.position, const Duration(seconds: 40));
    expect(replay.speed, FlightReplaySpeed.x2);
  });

  test('advance scales by speed and pauses at the end', () {
    final replay = FlightReplayController(track: _twoMinuteTrack());
    replay.advance(const Duration(seconds: 5));
    expect(replay.position, Duration.zero);

    replay.play();
    replay.setSpeed(FlightReplaySpeed.x10);
    replay.advance(const Duration(milliseconds: 500));
    expect(replay.position, const Duration(seconds: 5));
    expect(replay.playing, isTrue);

    replay.advance(const Duration(seconds: 30));
    expect(replay.position, const Duration(minutes: 2));
    expect(replay.playing, isFalse);
  });

  test('play at the end restarts from the beginning', () {
    final replay = FlightReplayController(track: _twoMinuteTrack());
    replay.seek(replay.total);
    expect(replay.playing, isFalse);
    replay.play();
    expect(replay.playing, isTrue);
    expect(replay.position, Duration.zero);
  });

  test('a single-point track cannot play', () {
    final track =
        FlightReplayTrack.fromSamples(
          id: 'one',
          clockIsReal: true,
          raw: const [
            FlightTrackSample(
              timeMs: 1_700_000_000_000,
              latitude: -33.45,
              longitude: -70.55,
              altitudeMeters: 100,
            ),
          ],
        )!;
    final replay = FlightReplayController(track: track);
    replay.play();
    expect(replay.playing, isFalse);
    expect(replay.total, Duration.zero);
    replay.skip(const Duration(minutes: 1));
    expect(replay.position, Duration.zero);
  });

  test('playhead interpolation crosses a gap', () {
    const origin = 1_700_000_000_000;
    final track =
        FlightReplayTrack.fromSamples(
          id: 'gap',
          clockIsReal: true,
          raw: [
            FlightTrackSample(
              timeMs: origin,
              latitude: -33.50,
              longitude: -70.60,
              altitudeMeters: 1000,
            ),
            FlightTrackSample(
              timeMs: origin + 60000,
              latitude: -33.40,
              longitude: -70.50,
              altitudeMeters: 1600,
            ),
          ],
        )!;
    final replay = FlightReplayController(track: track);
    replay.seek(const Duration(seconds: 30));
    expect(replay.playhead.latitude, closeTo(-33.45, 1e-9));
    expect(replay.playhead.longitude, closeTo(-70.55, 1e-9));
    expect(replay.playhead.altitudeMeters, closeTo(1300, 1e-6));
    expect(replay.trailSoFar.length, greaterThanOrEqualTo(2));
    expect(replay.instruments.verticalSpeedFpm, isNull);
    expect(replay.instruments.groundSpeedKt, isNotNull);
  });
}
