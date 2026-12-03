import 'dart:async';

import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/screens/flight_replay_screen.dart';
import 'package:flight_vis/services/screen_wakelock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/fake_tile_provider.dart';

const _origin = 1_700_000_000_000;

FlightReplayTrack _track({int seconds = 60}) {
  return FlightReplayTrack.fromSamples(
    id: 'synth-wake',
    tail: 'CC-SYN',
    clockIsReal: true,
    raw: [
      for (var i = 0; i <= seconds; i++)
        FlightTrackSample(
          timeMs: _origin + i * 1000,
          latitude: -33.45 + i * 0.0001,
          longitude: -70.55,
          altitudeMeters: 1000 + i.toDouble(),
        ),
    ],
  )!;
}

class FakeScreenWakelock implements ScreenWakelock {
  bool enabled = false;
  int enables = 0;
  int disables = 0;
  bool failEnable = false;
  bool failDisable = false;

  @override
  Future<void> enable() async {
    enables++;
    if (failEnable) throw StateError('wakelock enable failed');
    enabled = true;
  }

  @override
  Future<void> disable() async {
    disables++;
    if (failDisable) throw StateError('wakelock disable failed');
    enabled = false;
  }
}

Future<FlightReplayScreenState> _open(
  WidgetTester tester, {
  required ScreenWakelock wake,
  FlightReplayTrack? track,
}) async {
  await tester.binding.setSurfaceSize(const Size(390, 844));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    PilotAppShell(
      locale: const Locale('es', 'CL'),
      home: FlightReplayScreen(
        track: track ?? _track(),
        title: 'CC-SYN',
        tileProvider: FakeTileProvider(),
        initialIs3d: false,
        wakelock: wake,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return tester.state<FlightReplayScreenState>(find.byType(FlightReplayScreen));
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('wakelock follows play, pause, end, and dispose', (tester) async {
    final wake = FakeScreenWakelock();
    final state = await _open(tester, wake: wake, track: _track(seconds: 2));
    expect(wake.enabled, isFalse);

    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await _flush(tester);
    expect(state.replay.playing, isTrue);
    expect(wake.enabled, isTrue);
    expect(wake.enables, 1);

    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await _flush(tester);
    expect(state.replay.playing, isFalse);
    expect(wake.enabled, isFalse);

    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await _flush(tester);
    expect(wake.enabled, isTrue);
    // 2 s track at 30× finishes inside a few 20 ms frames.
    await tester.tap(find.byKey(FlightVisTestKeys.replaySpeed(30)));
    await tester.pump();
    for (var i = 0; i < 10 && state.replay.playing; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    await _flush(tester);
    expect(state.replay.playing, isFalse);
    expect(state.replay.atEnd, isTrue);
    expect(wake.enabled, isFalse);

    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await _flush(tester);
    expect(state.replay.playing, isTrue);
    expect(wake.enabled, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await _flush(tester);
    expect(wake.enabled, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'background releases the lock and resume takes it only if playing',
    (tester) async {
      final wake = FakeScreenWakelock();
      final state = await _open(tester, wake: wake);
      await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
      await _flush(tester);
      expect(wake.enabled, isTrue);

      for (final life in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _flush(tester);
        expect(wake.enabled, isTrue, reason: 'before $life');
        tester.binding.handleAppLifecycleStateChanged(life);
        await _flush(tester);
        expect(state.replay.playing, isTrue);
        expect(wake.enabled, isFalse, reason: 'during $life');
      }

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _flush(tester);
      expect(state.replay.playing, isTrue);
      expect(wake.enabled, isTrue);

      await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
      await _flush(tester);
      expect(wake.enabled, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await _flush(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _flush(tester);
      expect(state.replay.playing, isFalse);
      expect(wake.enabled, isFalse);
      await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
      await _flush(tester);
    },
  );

  testWidgets('a throwing wakelock plugin does not stop playback', (
    tester,
  ) async {
    final wake = FakeScreenWakelock()..failEnable = true;
    final state = await _open(tester, wake: wake);
    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await _flush(tester);
    expect(tester.takeException(), isNull);
    expect(state.replay.playing, isTrue);
    expect(wake.enabled, isFalse);

    wake.failEnable = false;
    wake.failDisable = true;
    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await _flush(tester);
    expect(tester.takeException(), isNull);
    expect(state.replay.playing, isFalse);
  });

  testWidgets('enable that finishes after pause does not leave the lock on', (
    tester,
  ) async {
    final wake = _LateEnableWakelock();
    final state = await _open(tester, wake: wake);
    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await tester.pump();
    expect(state.replay.playing, isTrue);
    expect(wake.enables, 1);
    expect(wake.enabled, isFalse);

    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await tester.pump();
    expect(state.replay.playing, isFalse);
    final disablesBefore = wake.disables;

    wake.release.complete();
    await tester.pump();
    expect(wake.enabled, isFalse);
    expect(wake.disables, greaterThan(disablesBefore));
    expect(state.replay.playing, isFalse);
    expect(tester.takeException(), isNull);
  });
}

class _LateEnableWakelock implements ScreenWakelock {
  final Completer<void> release = Completer<void>();
  bool enabled = false;
  int enables = 0;
  int disables = 0;

  @override
  Future<void> enable() async {
    enables++;
    await release.future;
    enabled = true;
  }

  @override
  Future<void> disable() async {
    disables++;
    enabled = false;
  }
}
