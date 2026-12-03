import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart' as http_testing;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/map/flight_kinematics.dart';
import 'package:flight_vis/map/flight_replay_controller.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/map/live_trails_source.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/screens/flight_replay_screen.dart';
import 'package:flight_vis/screens/local_flights_list_screen.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/services/device_location_provider.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';
import 'package:flight_vis/widgets/globe_view.dart';
import 'package:flight_vis/widgets/tracking_map_card.dart';

import 'helpers/fake_globe_webview.dart';
import 'helpers/fake_tile_provider.dart';
import 'helpers/sample_local_flight.dart';

const _originMs = 1_700_000_000_000;

FlightReplayTrack syntheticTrack() {
  final dLat = 10 / (flightEarthRadiusMeters * 3.141592653589793 / 180);
  return FlightReplayTrack.fromSamples(
    id: 'synth-replay',
    tail: 'CC-SYN',
    clockIsReal: true,
    raw: [
      for (var i = 0; i <= 60; i++)
        FlightTrackSample(
          timeMs: _originMs + i * 1000,
          latitude: -33.45 + dLat * i,
          longitude: -70.55,
          altitudeMeters: 1000 + i.toDouble(),
        ),
    ],
  )!;
}

LocalFlight syntheticFlight() {
  final track = syntheticTrack();
  return LocalFlight(
    id: 'synth-replay',
    flightUuid: testFlightUuid('1'),
    startedAtMs: _originMs,
    endedAtMs: _originMs + 60000,
    tail: 'CC-SYN',
    fixes: [for (final sample in track.samples) sample.toLocalFix()],
  );
}

class _QuietSecure extends SecureStore {
  @override
  Future<String?> readDeviceToken() async => null;
  @override
  Future<String?> readSessionId() async => null;
  @override
  Future<void> writeDeviceToken(String token) async {}
  @override
  Future<void> clearDeviceToken() async {}
  @override
  Future<void> writeSessionId(String sessionId) async {}
  @override
  Future<void> clearSessionId() async {}
  @override
  Future<void> clearAll() async {}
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

  testWidgets('library action opens the stored flight with its track', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final network = http_testing.MockClient((request) async {
      fail('replay must not call the network: ${request.url}');
    });
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final repo = AppRepository(
      secure: _QuietSecure(),
      prefs: prefs,
      client: FlightVisClient(
        baseUrl: 'https://example.test',
        httpClient: network,
      ),
    );
    final flight = syntheticFlight();
    final store = InMemoryLocalFlightStore(initial: [flight]);
    final globe = FakeGlobeWebViewController();

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: LocalFlightsListScreen(
          repo: repo,
          store: store,
          tileProvider: FakeTileProvider(),
          replayGlobeControllerFactory: () => globe,
          replayIsOnline: () async => true,
          globeThrottleInterval: Duration.zero,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Ver vuelo'), findsOneWidget);
    expect(
      find.byKey(FlightVisTestKeys.localFlightReplay(flight.id)),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(FlightVisTestKeys.localFlightReplay(flight.id)),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(FlightVisTestKeys.replayScreen), findsOneWidget);
    expect(find.text('CC-SYN'), findsWidgets);
    expect(find.byKey(FlightVisTestKeys.flightReadout), findsOneWidget);
    expect(find.text('00:00 / 01:00'), findsOneWidget);
    expect(globe.loadedUris, hasLength(1));
    expect(globe.loadedUris.single.path, '/embed/3d');
    expect(globe.loadedUris.single.queryParameters['ui'], 'mobile');
    expect(globe.javaScriptCalls.join('\n'), contains('-33.45'));
  });

  testWidgets(
    'readouts follow the scrubber in 2D and 3D and the toggle keeps the playhead',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final globe = FakeGlobeWebViewController();
      final track = syntheticTrack();

      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: FlightReplayScreen(
            track: track,
            title: 'CC-SYN',
            embedUri: Uri.parse('https://example.test/embed/3d?ui=mobile&v=1'),
            tileProvider: FakeTileProvider(),
            globeControllerFactory: () => globe,
            isOnline: () async => true,
            initialIs3d: false,
            globeThrottleInterval: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(FlightVisTestKeys.trackingMap), findsOneWidget);
      expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsNothing);
      expect(find.byKey(FlightVisTestKeys.replayAircraft), findsOneWidget);
      expect(globe.loadedUris, isEmpty);
      expect(
        _readoutText(tester, FlightVisTestKeys.flightReadoutVerticalSpeed),
        '—',
      );

      await tester.tap(find.byKey(FlightVisTestKeys.replaySkipForward10));
      await tester.pump();

      final state = tester.state<FlightReplayScreenState>(
        find.byType(FlightReplayScreen),
      );
      expect(state.replay.position, const Duration(seconds: 10));
      expect(state.replay.playing, isFalse);
      expect(state.replay.speed.factor, 1);
      final instruments = state.replay.instruments;
      expect(instruments.groundSpeedKt, isNotNull);
      expect(instruments.verticalSpeedFpm, isNotNull);
      expect(instruments.elapsed, const Duration(seconds: 10));
      expect(
        _readoutText(tester, FlightVisTestKeys.flightReadoutGroundSpeed),
        '${formatFlightKnots(instruments.groundSpeedKt!)} kt',
      );
      expect(
        _readoutText(tester, FlightVisTestKeys.flightReadoutVerticalSpeed),
        '${formatFlightFpm(instruments.verticalSpeedFpm!)} ft/min',
      );
      expect(
        _readoutText(tester, FlightVisTestKeys.flightReadoutAltitude),
        '${formatFlightFeet(instruments.altitudeFt!)} ft',
      );
      expect(
        _readoutText(tester, FlightVisTestKeys.flightReadoutElapsed),
        '00:10',
      );
      expect(find.text('00:10 / 01:00'), findsOneWidget);
      expect(find.byTooltip('Reproducir'), findsOneWidget);
      expect(find.byTooltip('Retroceder 10 s'), findsOneWidget);
      expect(find.byTooltip('Avanzar 1 min'), findsOneWidget);
      expect(find.text('Velocidad'), findsOneWidget);

      await tester.tap(find.byKey(FlightVisTestKeys.replaySpeed(30)));
      await tester.pump();
      expect(state.replay.speed, FlightReplaySpeed.x30);
      expect(state.replay.position, const Duration(seconds: 10));

      await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
      await tester.pump();
      expect(state.replay.playing, isTrue);
      expect(find.byTooltip('Pausar'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 100));
      expect(state.replay.position, const Duration(milliseconds: 13000));

      final heldPosition = state.replay.position;
      final heldSpeed = state.replay.speed;
      await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
      await tester.pump();
      expect(state.replay.playing, isFalse);

      await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
      await tester.pumpAndSettle();

      expect(state.replay.position, heldPosition);
      expect(state.replay.speed, heldSpeed);
      expect(state.replay.playing, isFalse);
      expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsOneWidget);
      expect(find.byKey(FlightVisTestKeys.flightReadout), findsOneWidget);
      expect(
        _readoutText(tester, FlightVisTestKeys.flightReadoutElapsed),
        formatFlightElapsed(heldPosition),
      );
      expect(globe.loadedUris, hasLength(1));
      expect(globe.loadedUris.single.host, 'example.test');
      expect(globe.loadedUris.single.path, '/embed/3d');
      expect(globe.javaScriptCalls.join('\n'), contains('flights'));

      await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle2d));
      await tester.pumpAndSettle();
      expect(state.replay.position, heldPosition);
      expect(state.replay.speed, heldSpeed);
      expect(find.byKey(FlightVisTestKeys.trackingMap), findsOneWidget);
      expect(
        _readoutText(tester, FlightVisTestKeys.flightReadoutGroundSpeed),
        '${formatFlightKnots(state.replay.instruments.groundSpeedKt!)} kt',
      );
    },
  );

  testWidgets('playing to the end pauses and seeks stay inside the track', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: FlightReplayScreen(
          track: syntheticTrack(),
          title: 'CC-SYN',
          tileProvider: FakeTileProvider(),
          initialIs3d: false,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(FlightVisTestKeys.replaySkipForward60));
    await tester.pump();
    await tester.tap(find.byKey(FlightVisTestKeys.replaySkipForward60));
    await tester.pump();

    final state = tester.state<FlightReplayScreenState>(
      find.byType(FlightReplayScreen),
    );
    expect(state.replay.position, const Duration(minutes: 1));
    expect(state.replay.playing, isFalse);
    expect(find.text('01:00 / 01:00'), findsOneWidget);

    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await tester.pump();
    expect(state.replay.playing, isTrue);
    expect(state.replay.position, Duration.zero);
    await tester.tap(find.byKey(FlightVisTestKeys.replayPlayPause));
    await tester.pump();
  });

  testWidgets('offline 3D degrades to the 2D track without loading the embed', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final globe = FakeGlobeWebViewController();
    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: FlightReplayScreen(
          track: syntheticTrack(),
          title: 'CC-SYN',
          embedUri: Uri.parse('https://example.test/embed/3d?ui=mobile&v=1'),
          tileProvider: FakeTileProvider(),
          globeControllerFactory: () => globe,
          isOnline: () async => false,
          initialIs3d: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(FlightVisTestKeys.replayTerrainNotice), findsOneWidget);
    expect(find.textContaining('terreno 3D'), findsOneWidget);
    expect(find.byKey(FlightVisTestKeys.trackingMap), findsOneWidget);
    expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsNothing);
    expect(globe.loadedUris, isEmpty);
    expect(find.byKey(FlightVisTestKeys.flightReadout), findsOneWidget);
  });

  testWidgets(
    'saves 2D and 3D replay frames when an artifact directory exists',
    (tester) async {
      final artifacts = Directory('/opt/cursor/artifacts');
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final globe = FakeGlobeWebViewController();
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: FlightReplayScreen(
            track: syntheticTrack(),
            title: 'CC-SYN',
            embedUri: Uri.parse('https://example.test/embed/3d?ui=mobile&v=1'),
            tileProvider: FakeTileProvider(),
            globeControllerFactory: () => globe,
            isOnline: () async => true,
            initialIs3d: false,
            globeThrottleInterval: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(FlightVisTestKeys.replaySkipForward10));
      await tester.pumpAndSettle();
      if (artifacts.existsSync()) {
        await _savePng(tester, '${artifacts.path}/replay-2d.png');
      }

      await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
      await tester.pumpAndSettle();
      expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsOneWidget);
      if (artifacts.existsSync()) {
        await _savePng(tester, '${artifacts.path}/replay-3d.png');
      }
    },
  );

  testWidgets('live 2D and 3D show the same derived readouts', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues({
      PreferencesStore.mapViewModeKey: '2d',
    });
    final prefs = await PreferencesStore.open();
    final network = http_testing.MockClient((request) async {
      fail('live readout must not fetch a flight: ${request.url}');
    });
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      httpClient: network,
    );
    final dLat = 10 / (flightEarthRadiusMeters * 3.141592653589793 / 180);
    final fixes = <LocalFix>[
      for (var i = 0; i <= 8; i++)
        LocalFix(
          timeMs: _originMs + i * 1000,
          latitude: -33.45 + dLat * i,
          longitude: -70.55,
          altitude: 1000 + i.toDouble(),
        ),
    ];
    final globe = FakeGlobeWebViewController();

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: TrackingMapCard(
            client: client,
            prefs: prefs,
            ownTail: 'CC-SYN',
            ownFlightId: 'live-synth',
            trailsSource: const StaticLiveTrailsSource(),
            deviceLocationProvider: FakeDeviceLocationProvider(),
            enable3dToggle: true,
            enablePolling: false,
            tileProvider: FakeTileProvider(),
            initialOwnFixes: fixes,
            globeControllerFactory: () => globe,
            isOnline: () async => true,
            globeThrottleInterval: Duration.zero,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(FlightVisTestKeys.flightReadout), findsOneWidget);
    final ground = _readoutText(
      tester,
      FlightVisTestKeys.flightReadoutGroundSpeed,
    );
    final vertical = _readoutText(
      tester,
      FlightVisTestKeys.flightReadoutVerticalSpeed,
    );
    final altitude = _readoutText(
      tester,
      FlightVisTestKeys.flightReadoutAltitude,
    );
    final clock = _readoutText(tester, FlightVisTestKeys.flightReadoutClock);
    expect(ground, isNot('—'));
    expect(ground, endsWith('kt'));
    expect(vertical, contains('ft/min'));
    expect(altitude, endsWith('ft'));
    expect(clock, isNot('—'));

    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pumpAndSettle();
    expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsOneWidget);
    expect(
      _readoutText(tester, FlightVisTestKeys.flightReadoutGroundSpeed),
      ground,
    );
    expect(
      _readoutText(tester, FlightVisTestKeys.flightReadoutVerticalSpeed),
      vertical,
    );
    expect(
      _readoutText(tester, FlightVisTestKeys.flightReadoutAltitude),
      altitude,
    );
    expect(_readoutText(tester, FlightVisTestKeys.flightReadoutClock), clock);
  });
}

String _readoutText(WidgetTester tester, Key key) {
  final text = tester.widget<Text>(find.byKey(key));
  return text.data ?? '';
}

Future<void> _savePng(WidgetTester tester, String path) async {
  await tester.runAsync(() async {
    final element = find.byType(MaterialApp).evaluate().single;
    final image = await captureImage(element);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (data == null) return;
    await File(path).writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}
