import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/map/globe_bridge.dart';
import 'package:flight_vis/map/inflight_own_trail_buffer.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/services/local_fix_source.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/widgets/globe_view.dart';
import 'package:flight_vis/widgets/in_flight_map_view.dart';

import 'helpers/fake_globe_webview.dart';
import 'helpers/fake_tile_provider.dart';

Map<String, dynamic> _decodeJsPayload(String js) {
  final start = js.indexOf('(');
  final end = js.lastIndexOf(')');
  final literal = js.substring(start + 1, end).trim();
  return jsonDecode(jsonDecode(literal) as String) as Map<String, dynamic>;
}

List<dynamic> _ownPointsFromFullSnapshot(FakeGlobeWebViewController fake) {
  final flights = fake.javaScriptCalls
      .map(_decodeJsPayload)
      .where((m) => m['type'] == 'flights' && m['mode'] == 'full')
      .toList();
  expect(flights, isNotEmpty);
  final own = (flights.last['flights'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((f) => f['layer'] == 'own');
  return own['points'] as List<dynamic>;
}

Widget _wrap(Widget child) => PilotAppShell(home: Scaffold(body: child));

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GlobeViewTestHooks.livenessSilenceLimitOverride = null;
    GlobeViewTestHooks.livenessProbeIntervalOverride = null;
    GlobeViewTestHooks.lastLivenessWatchdog = null;
  });

  testWidgets(
    'render process crash falls back to 2D without losing fixes',
    (tester) async {
      final prefs = await PreferencesStore.open();
      final fixSource = InMemoryLocalFixSource();
      final trail = InflightOwnTrailBuffer();
      final fake = FakeGlobeWebViewController(autoEmitReady: false);

      await tester.pumpWidget(
        _wrap(
          InFlightMapView(
            client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
            prefs: prefs,
            mapFixSource: fixSource,
            ownTail: 'CC-TST',
            enablePolling: false,
            isOnline: () async => true,
            globeControllerFactory: () => fake,
            tileProvider: FakeTileProvider(),
            inflightOwnTrailBuffer: trail,
          ),
        ),
      );
      await tester.pumpAndSettle();

      fixSource.emit(
        const LocalFix(
          timeMs: 1_700_000_000_000,
          latitude: -33.45,
          longitude: -70.55,
          altitude: 500,
        ),
      );
      fixSource.emit(
        const LocalFix(
          timeMs: 1_700_000_001_000,
          latitude: -33.46,
          longitude: -70.56,
          altitude: 520,
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
      await tester.pump();
      fake.emitReady();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1100));

      expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsOneWidget);
      expect(trail.length, 2);

      fixSource.emit(
        const LocalFix(
          timeMs: 1_700_000_002_000,
          latitude: -33.47,
          longitude: -70.57,
          altitude: 540,
        ),
      );
      await tester.pump();

      fake.simulateRenderProcessGone();
      await tester.pumpAndSettle();

      expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsNothing);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(trail.length, 3);
    },
  );

  testWidgets('offline 3D switch shows in-flight fallback and keeps 2D', (tester) async {
    final prefs = await PreferencesStore.open();
    final fixSource = InMemoryLocalFixSource();
    final trail = InflightOwnTrailBuffer();

    await tester.pumpWidget(
      _wrap(
        Scaffold(
          body: InFlightMapView(
            client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
            prefs: prefs,
            mapFixSource: fixSource,
            ownTail: 'CC-TST',
            enablePolling: false,
            isOnline: () async => false,
            globeControllerFactory: () => FakeGlobeWebViewController(),
            tileProvider: FakeTileProvider(),
            inflightOwnTrailBuffer: trail,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    fixSource.emit(
      const LocalFix(
        timeMs: 1_700_000_000_000,
        latitude: -33.45,
        longitude: -70.55,
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pumpAndSettle();

    expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsNothing);
    expect(prefs.mapViewIs3d(), isFalse);
    expect(trail.length, 1);
    expect(find.byType(SnackBar), findsOneWidget);
  });

  testWidgets('3D toggle choice is persisted', (tester) async {
    final prefs = await PreferencesStore.open();
    final fixSource = InMemoryLocalFixSource();

    await tester.pumpWidget(
      _wrap(
        InFlightMapView(
          client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
          prefs: prefs,
          mapFixSource: fixSource,
          ownTail: 'CC-TST',
          enablePolling: false,
          isOnline: () async => true,
          globeControllerFactory: () => FakeGlobeWebViewController(),
          tileProvider: FakeTileProvider(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(prefs.mapViewIs3d(), isTrue);

    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle2d));
    await tester.pumpAndSettle();
    expect(prefs.mapViewIs3d(), isFalse);
  });

  testWidgets(
    'local recording without tail sends own full snapshot after ready',
    (tester) async {
      final prefs = await PreferencesStore.open();
      final fixSource = InMemoryLocalFixSource();
      final fake = FakeGlobeWebViewController(autoEmitReady: false);

      await tester.pumpWidget(
        _wrap(
          InFlightMapView(
            client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
            prefs: prefs,
            mapFixSource: fixSource,
            ownTail: null,
            ownFlightId: 'local-flt-uuid',
            ownFlightMode: 'personal',
            enablePolling: false,
            isOnline: () async => true,
            globeControllerFactory: () => fake,
            tileProvider: FakeTileProvider(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      fixSource.emit(
        const LocalFix(
          timeMs: 1_700_000_000_000,
          latitude: -33.45,
          longitude: -70.55,
          altitude: 500,
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
      await tester.pump();

      final beforeReady = fake.javaScriptCalls
          .map(_decodeJsPayload)
          .where((m) => m['type'] == 'flights')
          .length;
      expect(beforeReady, 0);

      fake.emitReady();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1100));

      final full = fake.javaScriptCalls
          .map(_decodeJsPayload)
          .where((m) => m['type'] == 'flights' && m['mode'] == 'full')
          .toList();
      expect(full, isNotEmpty);
      final own = (full.last['flights'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((f) => f['layer'] == 'own');
      expect(own['tail'], globeBridgeLocalOwnTailPlaceholder);
      expect(own['id'], 'local-flt-uuid');
      expect(own['tailSource'], 'pilot');
      expect((own['points'] as List), isNotEmpty);

      final init = fake.javaScriptCalls
          .map(_decodeJsPayload)
          .where((m) => m['type'] == 'init')
          .toList();
      expect(init, isNotEmpty);
      expect(init.last['ownFlightId'], 'local-flt-uuid');
    },
  );

  testWidgets('bridge flight updates are throttled to about 1 Hz', (tester) async {
    final prefs = await PreferencesStore.open();
    final fixSource = InMemoryLocalFixSource();
    final fake = FakeGlobeWebViewController(autoEmitReady: false);

    await tester.pumpWidget(
      _wrap(
        InFlightMapView(
          client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
          prefs: prefs,
          mapFixSource: fixSource,
          ownTail: 'CC-TST',
          enablePolling: false,
          isOnline: () async => true,
          globeControllerFactory: () => fake,
          tileProvider: FakeTileProvider(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pump();
    fake.emitReady();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1100));

    fake.javaScriptCalls.clear();
    for (var i = 0; i < 5; i++) {
      fixSource.emit(
        LocalFix(
          timeMs: 1_700_000_000_000 + i * 100,
          latitude: -33.45 + i * 0.001,
          longitude: -70.55,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pump(const Duration(milliseconds: 1100));

    final flightMessages = fake.javaScriptCalls
        .map(_decodeJsPayload)
        .where((m) => m['type'] == 'flights')
        .length;
    expect(flightMessages, lessThanOrEqualTo(2));
  });

  testWidgets('mid-flight 3D reload re-seeds trail from first fix', (tester) async {
    final prefs = await PreferencesStore.open();
    final fixSource = InMemoryLocalFixSource();
    final trail = InflightOwnTrailBuffer();
    final startedAt = 1_700_000_000_000;
    final firstFix = LocalFix(
      timeMs: startedAt,
      latitude: -33.40,
      longitude: -70.50,
      altitude: 400,
    );
    fixSource.emit(firstFix);
    for (var i = 1; i <= 8; i++) {
      fixSource.emit(
        LocalFix(
          timeMs: startedAt + i * 1000,
          latitude: -33.40 - i * 0.001,
          longitude: -70.50 - i * 0.001,
          altitude: 400 + i * 10,
        ),
      );
    }

    FakeGlobeWebViewController? fake =
        FakeGlobeWebViewController(autoEmitReady: false);
    await tester.pumpWidget(
      _wrap(
        InFlightMapView(
          client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
          prefs: prefs,
          mapFixSource: fixSource,
          ownTail: 'CC-TST',
          ownFlightId: 'flt-tst',
          enablePolling: false,
          isOnline: () async => true,
          globeControllerFactory: () => fake!,
          tileProvider: FakeTileProvider(),
          inflightOwnTrailBuffer: trail,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pump();
    fake.emitReady();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1100));

    final pointsBefore = _ownPointsFromFullSnapshot(fake);
    expect(pointsBefore.first[0], firstFix.timeMs);
    expect(pointsBefore.length, trail.length);

    fake.simulateRenderProcessGone();
    await tester.pumpAndSettle();

    fake = FakeGlobeWebViewController(autoEmitReady: false);
    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pump();
    fake.emitReady();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1100));

    final pointsAfter = _ownPointsFromFullSnapshot(fake);
    expect(pointsAfter.first[0], firstFix.timeMs);
    expect(pointsAfter.length, trail.length);
  });

  testWidgets('liveness watchdog falls back when JS probes fail', (tester) async {
    GlobeViewTestHooks.livenessSilenceLimitOverride =
        const Duration(milliseconds: 120);
    GlobeViewTestHooks.livenessProbeIntervalOverride =
        const Duration(milliseconds: 40);
    final prefs = await PreferencesStore.open();
    final fixSource = InMemoryLocalFixSource();
    final trail = InflightOwnTrailBuffer();
    final fake = FakeGlobeWebViewController(
      autoEmitReady: true,
      readyDelay: const Duration(milliseconds: 20),
    );
    fake.javaScriptEngineAlive = false;

    await tester.pumpWidget(
      _wrap(
        InFlightMapView(
          client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
          prefs: prefs,
          mapFixSource: fixSource,
          ownTail: 'CC-TST',
          enablePolling: false,
          isOnline: () async => true,
          globeControllerFactory: () => fake,
          tileProvider: FakeTileProvider(),
          inflightOwnTrailBuffer: trail,
        ),
      ),
    );
    await tester.pumpAndSettle();

    fixSource.emit(
      const LocalFix(
        timeMs: 1_700_000_000_000,
        latitude: -33.45,
        longitude: -70.55,
      ),
    );

    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    fake.emitReady();
    await tester.pump();
    await tester.runAsync(() async {
      final watchdog = GlobeViewTestHooks.lastLivenessWatchdog;
      expect(watchdog, isNotNull);
      await watchdog!.runProbeCycleForTest();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await watchdog.runProbeCycleForTest();
    });
    await tester.pump();

    expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsNothing);
    expect(trail.length, 1);
    fixSource.emit(
      const LocalFix(
        timeMs: 1_700_000_010_000,
        latitude: -33.48,
        longitude: -70.58,
      ),
    );
    await tester.pump();
    expect(trail.length, 2);
  });

  testWidgets('liveness watchdog does not fire while backgrounded', (tester) async {
    final prefs = await PreferencesStore.open();
    final fixSource = InMemoryLocalFixSource();
    final fake = FakeGlobeWebViewController(autoEmitReady: false);

    await tester.pumpWidget(
      _wrap(
        InFlightMapView(
          client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
          prefs: prefs,
          mapFixSource: fixSource,
          ownTail: 'CC-TST',
          enablePolling: false,
          isOnline: () async => true,
          globeControllerFactory: () => fake,
          tileProvider: FakeTileProvider(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pump();
    fake.emitReady();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1100));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    fake.javaScriptEngineAlive = false;
    await tester.pump(const Duration(seconds: 15));

    expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsOneWidget);
  });
}