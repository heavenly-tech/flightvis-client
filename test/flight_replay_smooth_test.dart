import 'dart:convert';

import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/screens/flight_replay_screen.dart';
import 'package:flight_vis/services/screen_wakelock.dart';
import 'package:flight_vis/widgets/globe_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/fake_globe_webview.dart';
import 'helpers/fake_tile_provider.dart';

const _origin = 1_700_000_000_000;
const _frame = Duration(milliseconds: 20);
const _frames = 50;

FlightReplayTrack _sparse() {
  return FlightReplayTrack.fromSamples(
    id: 'synth-smooth',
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

class _QuietWake implements ScreenWakelock {
  const _QuietWake();

  @override
  Future<void> enable() async {}

  @override
  Future<void> disable() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GlobeViewTestHooks.livenessProbeIntervalOverride = const Duration(hours: 1);
    GlobeViewTestHooks.livenessSilenceLimitOverride = const Duration(hours: 1);
  });

  tearDown(() {
    GlobeViewTestHooks.livenessProbeIntervalOverride = null;
    GlobeViewTestHooks.livenessSilenceLimitOverride = null;
  });

  testWidgets('2D steps at least 30 Hz at 1×, 5×, 10×, and 30×', (
    tester,
  ) async {
    final counts = <int, int>{};
    final ends = <int, int>{};
    for (final speed in [1, 5, 10, 30]) {
      final run = await _drive2d(tester, speed);
      counts[speed] = run.steps;
      ends[speed] = run.endUs;
      expect(run.steps, greaterThanOrEqualTo(30));
      expect(run.maxStep, lessThan(const Duration(seconds: 2)));
      expect(run.endLat, greaterThan(-33.50));
      expect(run.endLat, lessThan(-33.40));
    }
    expect(counts[5], counts[1], reason: 'counts=$counts ends=$ends');
    expect(counts[10], counts[1], reason: 'counts=$counts ends=$ends');
    expect(counts[30], counts[1], reason: 'counts=$counts ends=$ends');
    expect(
      ends[5]! / ends[1]!,
      closeTo(5, 0.02),
      reason: 'counts=$counts ends=$ends',
    );
    expect(
      ends[10]! / ends[1]!,
      closeTo(10, 0.02),
      reason: 'counts=$counts ends=$ends',
    );
    expect(
      ends[30]! / ends[1]!,
      closeTo(30, 0.02),
      reason: 'counts=$counts ends=$ends',
    );
  });

  testWidgets(
    '3D pushes an interpolated position at least 30 Hz even with a 1s throttle',
    (tester) async {
      final counts = <int, int>{};
      final ends = <int, int>{};
      for (final speed in [1, 5, 10, 30]) {
        final run = await _drive3d(tester, speed);
        counts[speed] = run.pushes;
        ends[speed] = run.endUs;
        expect(
          run.pushes,
          greaterThanOrEqualTo(30),
          reason: 'speed ${speed}x pushed ${run.pushes} times in 1s',
        );
        expect(run.maxPointStep, lessThan(0.02));
        expect(run.endLat, closeTo(run.playheadLat, 1e-9));
        expect(run.endLat, greaterThan(-33.50));
        expect(run.endLat, lessThan(-33.40));
      }
      expect(counts[5], counts[1]);
      expect(counts[10], counts[1]);
      expect(counts[30], counts[1]);
      expect(ends[5]! / ends[1]!, closeTo(5, 0.02));
      expect(ends[10]! / ends[1]!, closeTo(10, 0.02));
      expect(ends[30]! / ends[1]!, closeTo(30, 0.02));
    },
  );
}

class _Drive2d {
  _Drive2d({
    required this.steps,
    required this.endUs,
    required this.maxStep,
    required this.endLat,
  });

  final int steps;
  final int endUs;
  final Duration maxStep;
  final double endLat;
}

Future<_Drive2d> _drive2d(WidgetTester tester, int speed) async {
  await tester.binding.setSurfaceSize(const Size(390, 844));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    PilotAppShell(
      locale: const Locale('es', 'CL'),
      home: FlightReplayScreen(
        key: ValueKey('2d-$speed'),
        track: _sparse(),
        title: 'CC-SYN',
        tileProvider: FakeTileProvider(),
        initialIs3d: false,
        wakelock: const _QuietWake(),
        globeThrottleInterval: const Duration(seconds: 1),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(FlightVisTestKeys.replaySpeed(speed)));
  await tester.pump();
  await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
  await tester.pump();

  final state = tester.state<FlightReplayScreenState>(
    find.byType(FlightReplayScreen),
  );
  var previous = state.replay.position;
  var steps = 0;
  var maxStep = Duration.zero;
  for (var i = 0; i < _frames; i++) {
    await tester.pump(_frame);
    final step = state.replay.position - previous;
    if (step > Duration.zero) {
      steps++;
      if (step > maxStep) maxStep = step;
    }
    previous = state.replay.position;
  }
  final endLat = state.replay.playhead.latitude;
  final endUs = state.replay.position.inMicroseconds;
  await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
  await tester.pump();
  return _Drive2d(steps: steps, endUs: endUs, maxStep: maxStep, endLat: endLat);
}

class _Drive3d {
  _Drive3d({
    required this.pushes,
    required this.endUs,
    required this.maxPointStep,
    required this.endLat,
    required this.playheadLat,
  });

  final int pushes;
  final int endUs;
  final double maxPointStep;
  final double endLat;
  final double playheadLat;
}

Future<_Drive3d> _drive3d(WidgetTester tester, int speed) async {
  await tester.binding.setSurfaceSize(const Size(390, 844));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final globe = FakeGlobeWebViewController();
  await tester.pumpWidget(
    PilotAppShell(
      locale: const Locale('es', 'CL'),
      home: FlightReplayScreen(
        key: ValueKey('3d-$speed'),
        track: _sparse(),
        title: 'CC-SYN',
        embedUri: Uri.parse('https://example.test/embed/3d?ui=mobile&v=1'),
        tileProvider: FakeTileProvider(),
        globeControllerFactory: () => globe,
        isOnline: () async => true,
        initialIs3d: true,
        wakelock: const _QuietWake(),
        // The bug: production forwards the 1s live-trail interval.
        globeThrottleInterval: const Duration(seconds: 1),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsOneWidget);

  await tester.tap(find.byKey(FlightVisTestKeys.replaySpeed(speed)));
  await tester.pump();
  await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
  await tester.pump();

  final before = globe.javaScriptCalls.length;
  final state = tester.state<FlightReplayScreenState>(
    find.byType(FlightReplayScreen),
  );
  double? previousLat;
  var maxPointStep = 0.0;
  for (var i = 0; i < _frames; i++) {
    await tester.pump(_frame);
    final lat = _lastFlightLatitude(globe);
    if (lat != null && previousLat != null) {
      final step = (lat - previousLat).abs();
      if (step > maxPointStep) maxPointStep = step;
    }
    if (lat != null) previousLat = lat;
  }
  final pushes = globe.javaScriptCalls.length - before;
  final endLat = _lastFlightLatitude(globe);
  final playheadLat = state.replay.playhead.latitude;
  final endUs = state.replay.position.inMicroseconds;
  await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
  await tester.pump();
  expect(
    endLat,
    isNotNull,
    reason:
        'speed=$speed calls=${globe.javaScriptCalls.length} '
        'sample=${globe.javaScriptCalls.isEmpty ? '' : globe.javaScriptCalls.last}',
  );
  return _Drive3d(
    pushes: pushes,
    endUs: endUs,
    maxPointStep: maxPointStep,
    endLat: endLat!,
    playheadLat: playheadLat,
  );
}

double? _lastFlightLatitude(FakeGlobeWebViewController globe) {
  for (var i = globe.javaScriptCalls.length - 1; i >= 0; i--) {
    final payload = _decodeBridge(globe.javaScriptCalls[i]);
    if (payload == null || payload['type'] != 'flights') continue;
    final flights = payload['flights'];
    if (flights is! List || flights.isEmpty) continue;
    final points = (flights.last as Map)['points'];
    if (points is! List || points.isEmpty) continue;
    final point = points.last;
    if (point is! List || point.length < 3) continue;
    final lat = point[1];
    if (lat is num) return lat.toDouble();
  }
  return null;
}

Map<String, dynamic>? _decodeBridge(String js) {
  const prefix = 'window.fvBridge.receive(';
  if (!js.startsWith(prefix) || !js.endsWith(')')) return null;
  final literal = js.substring(prefix.length, js.length - 1);
  final encoded = jsonDecode(literal);
  if (encoded is! String) return null;
  final payload = jsonDecode(encoded);
  if (payload is! Map) return null;
  return Map<String, dynamic>.from(payload);
}
