import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:traccar_client_sdk/traccar_client_sdk.dart';

import 'package:flight_vis/api/flight_vis_api_paths.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/main.dart';
import 'package:flight_vis/map/map_tile_config.dart';
import 'package:flight_vis/screens/home_hub_screen.dart';
import 'package:flight_vis/screens/login_screen.dart';
import 'package:flight_vis/screens/tracking_screen.dart';
import 'package:flight_vis/services/magic_link_errors.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/services/deep_link_dispatcher.dart';
import 'package:flight_vis/services/fix_upload_worker.dart';
import 'package:flight_vis/services/flight_permissions.dart';
import 'package:flight_vis/services/local_fix_source.dart';
import 'package:flight_vis/services/native_fix_queue.dart';
import 'package:flight_vis/services/tracking_service.dart';
import 'package:flight_vis/storage/fix_upload_queue.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';
import 'package:flight_vis/util/checkin_expiry_format.dart';
import 'package:flight_vis/util/flight_deep_link.dart';

import 'helpers/fake_tile_provider.dart';

class _TestSecureStore extends SecureStore {
  _TestSecureStore({
    this.sessionId,
    this.accountSessionId,
    this.deviceToken,
    this.personalDeviceToken,
  });

  String? sessionId;
  String? accountSessionId;
  String? deviceToken;
  String? personalDeviceToken;
  String? pendingMagicLinkJson;

  @override
  Future<String?> readDeviceToken() async => deviceToken;
  @override
  Future<void> writeDeviceToken(String token) async =>
      deviceToken = token.trim();
  @override
  Future<void> clearDeviceToken() async => deviceToken = null;

  @override
  Future<String?> readPersonalDeviceToken() async => personalDeviceToken;
  @override
  Future<void> writePersonalDeviceToken(String token) async =>
      personalDeviceToken = token.trim();
  @override
  Future<void> clearPersonalDeviceToken() async => personalDeviceToken = null;

  @override
  Future<String?> readSessionId() async => sessionId;
  @override
  Future<void> writeSessionId(String id) async => sessionId = id.trim();
  @override
  Future<void> clearSessionId() async => sessionId = null;

  @override
  Future<String?> readAccountSessionId() async => accountSessionId;
  @override
  Future<void> writeAccountSessionId(String id) async =>
      accountSessionId = id.trim();
  @override
  Future<void> clearAccountSessionId() async => accountSessionId = null;

  @override
  Future<String?> readPendingMagicLinkRequestJson() async =>
      pendingMagicLinkJson;

  @override
  Future<void> writePendingMagicLinkRequestJson(String json) async {
    pendingMagicLinkJson = json;
  }

  @override
  Future<void> clearPendingMagicLinkRequest() async {
    pendingMagicLinkJson = null;
  }

  @override
  Future<void> clearAll() async {
    deviceToken = null;
    personalDeviceToken = null;
    sessionId = null;
    accountSessionId = null;
    pendingMagicLinkJson = null;
  }
}

class _TestPermissions extends FlightPermissionsClient {
  @override
  Future<FlightPermissionStatus> check() async => const FlightPermissionStatus(
        fineLocationGranted: true,
        backgroundLocationGranted: true,
        notificationsGranted: true,
        batteryUnrestricted: true,
      );

  @override
  Future<bool> requestFineLocation() async => true;
  @override
  Future<bool> requestBackgroundLocation() async => true;
  @override
  Future<bool> requestNotifications() async => true;
  @override
  Future<bool> requestBatteryExemption() async => true;
  @override
  Future<bool> openSettings() async => true;
  @override
  Future<void> openGapSettings(PermissionGap gap) async {}
}

class _TestTracker extends Fake implements TraccarClientSdk {
  bool started = false;
  int stopCalls = 0;
  final List<String> events = [];

  @override
  Future<void> init(Config config) async {}
  @override
  Future<void> setConfig(Config config) async {}

  @override
  Future<void> start() async {
    started = true;
    events.add('tracker.start');
  }

  @override
  Future<void> stop() async {
    started = false;
    stopCalls++;
    events.add('tracker.stop');
  }

  @override
  Future<bool> isTracking() async => started;
  @override
  Future<List<LogEntry>> getLogs() async => const [];
}

class _ThrowingEnqueueStore extends InMemoryFixUploadQueueStore {
  @override
  Future<int> enqueueAll(Iterable<QueuedFixInput> fixes) async {
    throw StateError('disk full');
  }
}

QueuedFixInput _fix(
  int index, {
  required String flightId,
  int baseMs = 1_760_000_000_000,
  String flightMode = 'club',
}) =>
    QueuedFixInput(
      flightId: flightId,
      tMs: baseMs + index * 1000,
      lat: -33.45 + index * 0.0001,
      lon: -70.55 - index * 0.0001,
      alt: 850.0 + index,
      speed: 40.0,
      course: 180.0,
      flightMode: flightMode,
    );

String _jwtWithEmail(String email) {
  String b64(Map<String, dynamic> obj) =>
      base64Url.encode(utf8.encode(jsonEncode(obj))).replaceAll('=', '');
  return '${b64({'alg': 'HS256', 'typ': 'JWT'})}.${b64({'email': email})}.sig';
}

class _NoncelessPeek {
  _NoncelessPeek({
    required this.handled,
    required this.secure,
    required this.completeCalls,
    required this.passwordCalls,
  });

  final Future<void> handled;
  final _TestSecureStore secure;
  final List<int> completeCalls;
  final List<int> passwordCalls;
}

Future<_NoncelessPeek> _dispatchNoncelessPeek(
  WidgetTester tester, {
  required Future<http.Response> Function(http.Request request) onPeek,
  String token = 'tok_peek_branch',
}) async {
  tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
  addTearDown(tester.platformDispatcher.clearLocaleTestValue);
  final clockNow = DateTime.utc(2026, 11, 27, 18, 0, 0);
  SharedPreferences.setMockInitialValues({
    PreferencesStore.permissionsOnboardingKey: true,
  });
  final prefs = await PreferencesStore.open();
  final secure = _TestSecureStore();
  final completeCalls = <int>[0];
  final passwordCalls = <int>[0];
  final client = FlightVisClient(
    baseUrl: 'https://flight.heavenly.cl',
    httpClient: http_testing.MockClient((request) async {
      if (request.url.path == '/api/account/password') {
        passwordCalls[0]++;
        return http.Response(jsonEncode({'ok': true}), 200);
      }
      if (request.method == 'GET' &&
          request.url.path == FlightVisApiPaths.accountAuthMagicConsume) {
        return onPeek(request);
      }
      if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
        completeCalls[0]++;
        return http.Response(
          jsonEncode({
            'ok': true,
            'nonceMatched': false,
            'account': {
              'id': 'acct-peek',
              'email': 'peeked@example.cl',
              'emailVerified': true,
            },
            'activeMembershipId': null,
            'memberships': [],
          }),
          200,
          headers: {'set-cookie': 'fv_account_session=sess-peek; Path=/'},
        );
      }
      return http.Response('{}', 200);
    }),
  );
  final repo = AppRepository(
    secure: secure,
    prefs: prefs,
    client: client,
    installIdProvider: () async => 'test-install-id',
    deviceModelProvider: () async => 'Pixel Test',
    clock: () => clockNow,
  );
  await tester.pumpWidget(
    FlightVisApp(
      autoStartDistress: false,
      repo: repo,
      clock: () => clockNow,
      bindPlatformDeepLinks: false,
      stopStickyTrackerOnRestore: false,
      trackingService: TrackingService(
        tracker: _TestTracker(),
        fixSource: InMemoryLocalFixSource(),
      ),
      permissions: _TestPermissions(),
      localFlightStore: InMemoryLocalFlightStore(),
      tileProvider: FakeTileProvider(),
      enableMapPolling: false,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  final handled = DeepLinkTestHooks.dispatch(
    AccountMagicLinkDeepLink(token: token),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  return _NoncelessPeek(
    handled: handled,
    secure: secure,
    completeCalls: completeCalls,
    passwordCalls: passwordCalls,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  CheckinExpiryFormat.ensureInitialized();

  const trackingChannel = MethodChannel('cl.heavenly.flightvis/tracking');

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  const gpxExportChannel = MethodChannel('cl.heavenly.flightvis/gpx_export');

  setUp(() {
    TrackingMapTestHooks.tileProviderOverride = FakeTileProvider();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(trackingChannel, (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(gpxExportChannel, (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return '/tmp/flightvis-test-docs';
      }
      return null;
    });
  });

  tearDown(() {
    TrackingMapTestHooks.tileProviderOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(trackingChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(gpxExportChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
  });

  // ---------------------------------------------------------------------------
  // H-8 (BLOCKING): Flight-ID scoping, local-only retention, and Stop drain
  // ---------------------------------------------------------------------------
  group('H-8: Flight-ID isolation, bounded retention, and full Stop drain', () {
    test('leftovers from flight A exist while flight B is open -> NOTHING from A is POSTed, only B', () async {
      final queue = InMemoryFixUploadQueueStore();
      await queue.enqueueAll([
        _fix(0, flightId: 'flt-A', baseMs: 1_700_000_000_000),
        _fix(1, flightId: 'flt-A', baseMs: 1_700_000_000_000),
        _fix(2, flightId: 'flt-A', baseMs: 1_700_000_000_000),
        _fix(0, flightId: 'flt-B', baseMs: 1_700_000_100_000),
        _fix(1, flightId: 'flt-B', baseMs: 1_700_000_100_000),
      ]);

      final postedFlightIds = <String>[];
      final postedTimestamps = <int>[];
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        deviceToken: 'tok_club_0123456789abcdef0123456789ab',
        httpClient: http_testing.MockClient((request) async {
          expect(request.url.path, FlightVisApiPaths.ingest);
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final fixes =
              (body['fixes'] as List<dynamic>).cast<Map<String, dynamic>>();
          for (final f in fixes) {
            postedFlightIds.add(f['flight_id'] as String);
            postedTimestamps.add(f['t'] as int);
          }
          return http.Response(
            jsonEncode({'ok': true, 'accepted': fixes.length}),
            200,
          );
        }),
      );

      final worker = FixUploadWorker(
        queue: queue,
        activeFlightId: 'flt-B',
        sleep: (_) async {},
        uploadBatch: (batch, {required String flightMode}) => client.ingestBatch(
          [for (final f in batch) f.toIngestJson()],
          deviceToken: client.deviceTokenForFlightMode(flightMode),
        ),
      );

      await worker.refreshPendingCount();
      // Pending upload count reflects ONLY open flight B (not orphaned A).
      expect(worker.pendingCount, 2);

      await worker.drain();

      // MockClient saw ONLY flight B's fixes — zero fixes from flight A.
      expect(postedFlightIds, ['flt-B', 'flt-B']);
      expect(postedFlightIds.contains('flt-A'), isFalse);
      expect(postedTimestamps, [1_700_000_100_000, 1_700_000_101_000]);

      // Flight A's leftovers remain local-only tagged to flt-A (never retagged/dropped).
      expect(await queue.count(flightId: 'flt-B'), 0);
      expect(await queue.count(flightId: 'flt-A'), 3);
      final orphans = await queue.listOrphanedByFlight(activeFlightId: 'flt-B');
      expect(orphans.keys, ['flt-A']);
      expect(orphans['flt-A'], hasLength(3));
      expect(orphans['flt-A']!.every((f) => f.flightId == 'flt-A'), isTrue);
    });

    test('fail-closed: worker with no open flightId posts nothing', () async {
      final queue = InMemoryFixUploadQueueStore();
      await queue.enqueue(_fix(0, flightId: 'flt-A'));
      var uploadCalls = 0;
      final worker = FixUploadWorker(
        queue: queue,
        activeFlightIdProvider: () => null,
        sleep: (_) async {},
        uploadBatch: (batch, {required String flightMode}) async {
          uploadCalls++;
          return IngestBatchResult(ok: true, accepted: batch.length);
        },
      );
      await worker.drain();
      expect(uploadCalls, 0);
      expect(await queue.count(flightId: 'flt-A'), 1);
    });

    testWidgets('Stop drains ALL of flight A fixes (including 429 retry and visible sending state) BEFORE POST /api/flights/A/end', (tester) async {
      SharedPreferences.setMockInitialValues({
        PreferencesStore.activeFlightIdKey: 'flt-A',
        PreferencesStore.activeFlightModeKey: 'personal',
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore(
        accountSessionId: 'acct-sess',
        personalDeviceToken: 'pers_tok_0123456789abcdef0123456789ab',
      );

      final queue = InMemoryFixUploadQueueStore();
      // Plant leftover from an older ended flight Z -> must never be posted.
      await queue.enqueue(_fix(0, flightId: 'flt-Z', flightMode: 'personal'));

      final events = <String>[];
      final postedA = <int>[];
      var ingestCalls = 0;
      final holdFirstIngest = Completer<void>();

      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        accountSessionId: 'acct-sess',
        personalDeviceToken: 'pers_tok_0123456789abcdef0123456789ab',
        httpClient: http_testing.MockClient((request) async {
          if (request.method == 'POST' &&
              request.url.path == FlightVisApiPaths.ingest) {
            ingestCalls++;
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final fixes =
                (body['fixes'] as List<dynamic>).cast<Map<String, dynamic>>();
            for (final f in fixes) {
              expect(f['flight_id'], 'flt-A');
            }
            if (ingestCalls == 1) {
              await holdFirstIngest.future;
              events.add('ingest:429');
              return http.Response(
                jsonEncode({'error': 'rate limited'}),
                429,
                headers: {'retry-after': '2'},
              );
            }
            postedA.addAll(fixes.map((f) => f['t'] as int));
            events.add('ingest:200:${fixes.length}');
            return http.Response(
              jsonEncode({'ok': true, 'accepted': fixes.length}),
              200,
            );
          }
          if (request.method == 'POST' &&
              request.url.path == FlightVisApiPaths.flightEnd('flt-A')) {
            events.add('end:flt-A');
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 200);
        }),
      );

      final repo = AppRepository(secure: secure, prefs: prefs, client: client);
      var clockNow = DateTime.utc(2026, 11, 27, 12, 0, 0);
      final slept = <Duration>[];
      final worker = FixUploadWorker(
        queue: queue,
        activeFlightIdProvider: () =>
            prefs.activeFlightId() == 'flt-A' ? 'flt-A' : null,
        clock: () => clockNow,
        randomDouble: () => 0.0,
        sleep: (d) async {
          slept.add(d);
          clockNow = clockNow.add(d);
        },
        uploadBatch: (batch, {required String flightMode}) => client.ingestBatch(
          [for (final f in batch) f.toIngestJson()],
          deviceToken: client.deviceTokenForFlightMode(flightMode),
        ),
      );
      // Pause worker before tapping Stop so all 230 fixes are drained by Stop.
      worker.pause();

      var stopped = false;
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: TrackingScreen(
            autoStartDistress: false,
            key: const ValueKey('track-flt-A'),
            repo: repo,
            flightId: 'flt-A',
            tail: 'CC-A',
            flightMode: 'personal',
            tracking: TrackingService(
              tracker: _TestTracker(),
              fixSource: InMemoryLocalFixSource(),
            ),
            uploadQueue: queue,
            uploadWorker: worker,
            onStopped: () => stopped = true,
            tileProvider: FakeTileProvider(),
            enableMapPolling: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Now enqueue 230 offline fixes captured during flight A (paused until Stop drains).
      worker.pause();
      for (var i = 0; i < 230; i++) {
        await queue.enqueue(_fix(i, flightId: 'flt-A', flightMode: 'personal'));
      }
      await worker.refreshPendingCount();

      // Tap Stop and confirm.
      await tester.tap(find.byKey(FlightVisTestKeys.trackingStop));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(FlightVisTestKeys.trackingStopConfirm));
      await tester.pump();
      await tester.pump();

      // Visible "Enviando posiciones pendientes…" state shown while draining!
      expect(find.byKey(FlightVisTestKeys.trackingSendingPending), findsOneWidget);
      expect(find.text('Enviando posiciones pendientes…'), findsOneWidget);

      // Release held ingest -> drains all 230 fixes (100 + 100 + 30) after 429 retry, then ends.
      holdFirstIngest.complete();
      await tester.pumpAndSettle();

      expect(stopped, isTrue);
      expect(postedA, hasLength(230));
      expect(slept, [const Duration(seconds: 2)]);
      // Order strictly asserted: every ingest happens BEFORE POST /api/flights/flt-A/end.
      expect(events, [
        'ingest:429',
        'ingest:200:100',
        'ingest:200:100',
        'ingest:200:30',
        'end:flt-A',
      ]);
      expect(await queue.count(flightId: 'flt-A'), 0);
      // Older flight Z stayed local-only untouched.
      expect(await queue.count(flightId: 'flt-Z'), 1);
      expect(prefs.activeFlightId(), isNull);
    });

    testWidgets('Stop with persistent failure ends after cap, leaves A fixes tagged to A, then flight B starts and A fixes are still not posted', (tester) async {
      SharedPreferences.setMockInitialValues({
        PreferencesStore.activeFlightIdKey: 'flt-A',
        PreferencesStore.activeFlightModeKey: 'personal',
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore(
        accountSessionId: 'acct-sess',
        personalDeviceToken: 'pers_tok_0123456789abcdef0123456789ab',
      );

      final sharedQueue = InMemoryFixUploadQueueStore();

      var failIngest = true;
      var endACalls = 0;
      final postedInFlightB = <String>[];

      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        accountSessionId: 'acct-sess',
        personalDeviceToken: 'pers_tok_0123456789abcdef0123456789ab',
        httpClient: http_testing.MockClient((request) async {
          if (request.method == 'POST' &&
              request.url.path == FlightVisApiPaths.ingest) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final fixes =
                (body['fixes'] as List<dynamic>).cast<Map<String, dynamic>>();
            if (failIngest) {
              return http.Response(
                jsonEncode({'error': 'rate limited'}),
                429,
                headers: {'retry-after': '25'},
              );
            }
            for (final f in fixes) {
              postedInFlightB.add(f['flight_id'] as String);
            }
            return http.Response(
              jsonEncode({'ok': true, 'accepted': fixes.length}),
              200,
            );
          }
          if (request.method == 'POST' &&
              request.url.path == FlightVisApiPaths.flightEnd('flt-A')) {
            endACalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 200);
        }),
      );

      final repo = AppRepository(secure: secure, prefs: prefs, client: client);
      var clockNow = DateTime.utc(2026, 11, 27, 12, 0, 0);
      final sleptA = <Duration>[];
      final workerA = FixUploadWorker(
        queue: sharedQueue,
        activeFlightIdProvider: () =>
            prefs.activeFlightId() == 'flt-A' ? 'flt-A' : null,
        clock: () => clockNow,
        randomDouble: () => 0.0,
        sleep: (d) async {
          sleptA.add(d);
          clockNow = clockNow.add(d);
        },
        uploadBatch: (batch, {required String flightMode}) => client.ingestBatch(
          [for (final f in batch) f.toIngestJson()],
          deviceToken: client.deviceTokenForFlightMode(flightMode),
        ),
      );
      workerA.pause();

      var stoppedA = false;
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: TrackingScreen(
            autoStartDistress: false,
            key: const ValueKey('track-flt-A'),
            repo: repo,
            flightId: 'flt-A',
            tail: 'CC-A',
            flightMode: 'personal',
            tracking: TrackingService(
              tracker: _TestTracker(),
              fixSource: InMemoryLocalFixSource(),
            ),
            uploadQueue: sharedQueue,
            uploadWorker: workerA,
            stopDrainTimeout: const Duration(seconds: 60),
            onStopped: () => stoppedA = true,
            tileProvider: FakeTileProvider(),
            enableMapPolling: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Queue 2 fixes accumulated while offline/rate-limited during flight A.
      workerA.pause();
      await sharedQueue.enqueueAll([
        _fix(0, flightId: 'flt-A', flightMode: 'personal'),
        _fix(1, flightId: 'flt-A', flightMode: 'personal'),
      ]);
      await workerA.refreshPendingCount();

      await tester.tap(find.byKey(FlightVisTestKeys.trackingStop));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(FlightVisTestKeys.trackingStopConfirm));
      await tester.pumpAndSettle();

      // Hit the 60s cap (25s + 25s = 50s slept; next 25s exceeds remaining 10s),
      // then ended flight A anyway and kept A's fixes tagged to flt-A!
      expect(stoppedA, isTrue);
      expect(endACalls, 1);
      expect(
        sleptA.fold<int>(0, (sum, d) => sum + d.inSeconds),
        lessThanOrEqualTo(60),
      );
      expect(await sharedQueue.count(flightId: 'flt-A'), 2);
      expect(prefs.activeFlightId(), isNull);

      // Now flight B starts online with the SAME shared queue + its own fix.
      failIngest = false;
      await prefs.setActiveFlightId('flt-B');
      await prefs.setActiveFlightMode('personal');
      await sharedQueue.enqueue(
        _fix(0, flightId: 'flt-B', baseMs: 1_760_005_000_000, flightMode: 'personal'),
      );

      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: TrackingScreen(
            autoStartDistress: false,
            key: const ValueKey('track-flt-B'),
            repo: repo,
            flightId: 'flt-B',
            tail: 'CC-B',
            flightMode: 'personal',
            tracking: TrackingService(
              tracker: _TestTracker(),
              fixSource: InMemoryLocalFixSource(),
            ),
            uploadQueue: sharedQueue,
            onStopped: () {},
            tileProvider: FakeTileProvider(),
            enableMapPolling: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // ONLY flight B was uploaded; flight A's leftovers remain local-only tagged to A!
      expect(postedInFlightB, ['flt-B']);
      expect(postedInFlightB.contains('flt-A'), isFalse);
      expect(await sharedQueue.count(flightId: 'flt-B'), 0);
      expect(await sharedQueue.count(flightId: 'flt-A'), 2);
    });

    test('bounded orphaned retention keeps active flight and prunes orphans >7 days or >20 flights', () async {
      var now = DateTime.utc(2026, 11, 1, 12, 0, 0);
      final tempDir = await Directory.systemTemp.createTemp('fv_orphan_ret_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final store = FileFixUploadQueueStore(
        directoryProvider: () async => tempDir,
        accountBucket: 'acct_ret',
        clock: () => now,
      );

      // Enqueue active flight + 1 old orphaned flight on day 0.
      await store.enqueue(_fix(0, flightId: 'flt-active'));
      await store.enqueue(_fix(0, flightId: 'flt-old-day0'));

      // Advance 8 days -> enqueue 22 recent orphaned flights (1 minute apart).
      now = now.add(const Duration(days: 8));
      for (var i = 1; i <= 22; i++) {
        now = now.add(const Duration(minutes: 1));
        await store.enqueue(_fix(0, flightId: 'flt-recent-$i'));
      }

      final pruned = await store.pruneOrphaned(
        activeFlightId: 'flt-active',
        now: now,
      );
      // Dropped: flt-old-day0 (>7 days) + flt-recent-1 + flt-recent-2 (beyond 20 newest).
      expect(pruned, 3);
      // Active flight is NEVER pruned even though it is 8 days old.
      expect(await store.count(flightId: 'flt-active'), 1);

      // Reopen from disk to confirm retention was persisted.
      final reopened = FileFixUploadQueueStore(
        directoryProvider: () async => tempDir,
        accountBucket: 'acct_ret',
        clock: () => now,
      );
      final orphans = await reopened.listOrphanedByFlight(
        activeFlightId: 'flt-active',
      );
      expect(orphans.length, FixUploadQueueStore.maxOrphanedFlights);
      expect(orphans.containsKey('flt-old-day0'), isFalse);
      expect(orphans.containsKey('flt-recent-1'), isFalse);
      expect(orphans.containsKey('flt-recent-2'), isFalse);
      expect(orphans.containsKey('flt-recent-3'), isTrue);
      expect(orphans.containsKey('flt-recent-22'), isTrue);
    });
  });

  // ---------------------------------------------------------------------------
  // NATIVE QUEUE (Dart boundary via fake MethodChannel)
  // ---------------------------------------------------------------------------
  group('Native fix queue: tagging, import/merge/dedup, truncation, and H-8', () {
    test('TrackingService persists native active flight on start and clears on stop', () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trackingChannel, (call) async {
        calls.add(call);
        return null;
      });

      final service = TrackingService(
        tracker: _TestTracker(),
        fixSource: InMemoryLocalFixSource(),
      );
      await service.initForFlight(
        baseUrl: 'https://flight.heavenly.cl',
        deviceToken: 'pers_tok_0123456789abcdef0123456789ab',
        flightId: 'flt-native-1',
        flightMode: 'personal',
      );
      expect(await service.start(), isTrue);

      final setCall =
          calls.firstWhere((c) => c.method == 'setActiveNativeFlight');
      expect(setCall.arguments, {
        'flightId': 'flt-native-1',
        'flightMode': 'personal',
      });

      await service.stop();
      expect(calls.any((c) => c.method == 'clearActiveNativeFlight'), isTrue);
    });

    test('importIntoStore merges native fixes, deduplicates by (flightId, tMs), truncates only after store persistence, and enforces H-8', () async {
      final nativeEntries = <Map<String, dynamic>>[
        // Flight A leftover recorded while Dart was dead
        {
          'flightId': 'flt-A',
          'flightMode': 'personal',
          'tMs': 1_760_000_001_000,
          'lat': -33.45,
          'lon': -70.55,
          'alt': 900.0,
        },
        // Duplicate of flt-A fix inside native payload
        {
          'flightId': 'flt-A',
          'flightMode': 'personal',
          'tMs': 1_760_000_001_000,
          'lat': -33.45,
          'lon': -70.55,
          'alt': 900.0,
        },
        // Flight B fix already present in Dart store (must dedup)
        {
          'flightId': 'flt-B',
          'flightMode': 'personal',
          'tMs': 1_760_000_010_000,
          'lat': -33.46,
          'lon': -70.56,
        },
        // Brand-new Flight B fix captured while Dart was dead
        {
          'flightId': 'flt-B',
          'flightMode': 'personal',
          'tMs': 1_760_000_011_000,
          'lat': -33.47,
          'lon': -70.57,
          'speed': 50.0,
          'course': 90.0,
        },
        // Invalid entry missing flightId -> skipped
        {
          'flightId': '',
          'tMs': 1_760_000_012_000,
          'lat': -33.48,
          'lon': -70.58,
        },
      ];

      final truncatedKeysCalls = <List<String>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trackingChannel, (call) async {
        if (call.method == 'readNativeFixQueue') {
          return nativeEntries;
        }
        if (call.method == 'truncateNativeFixQueue') {
          final args = call.arguments as Map<Object?, Object?>?;
          final keys = (args?['keys'] as List<Object?>?)
                  ?.whereType<String>()
                  .toList() ??
              <String>[];
          truncatedKeysCalls.add(keys);
          nativeEntries.removeWhere(
            (e) => keys.contains('${e['flightId']}|${e['tMs']}'),
          );
          return null;
        }
        return null;
      });

      final bridge = const NativeFixQueueBridge();

      // If store persistence fails, native queue MUST NOT be truncated.
      await expectLater(
        bridge.importIntoStore(_ThrowingEnqueueStore()),
        throwsStateError,
      );
      expect(truncatedKeysCalls, isEmpty);

      // Now import into real store pre-seeded with one flt-B fix for dedup test.
      final store = InMemoryFixUploadQueueStore();
      await store.enqueue(
        const QueuedFixInput(
          flightId: 'flt-B',
          flightMode: 'personal',
          tMs: 1_760_000_010_000,
          lat: -33.46,
          lon: -70.56,
        ),
      );

      final result = await bridge.importIntoStore(store);
      expect(result.readCount, 4); // 4 valid entries read
      expect(result.addedCount, 2); // 1 new flt-A + 1 new flt-B (2 deduped)
      expect(result.truncated, isTrue);
      expect(truncatedKeysCalls, hasLength(1));
      expect(
        truncatedKeysCalls.single.toSet(),
        {
          'flt-A|1760000001000',
          'flt-B|1760000010000',
          'flt-B|1760000011000',
        },
      );
      // Only the invalid blank-flightId entry wasn't in imported keys.
      expect(
        nativeEntries.where((e) => (e['flightId'] as String).isNotEmpty),
        isEmpty,
      );

      // H-8 check: draining while flt-B is open uploads ONLY flt-B, never flt-A!
      final postedFlightIds = <String>[];
      final postedTMs = <int>[];
      final worker = FixUploadWorker(
        queue: store,
        activeFlightId: 'flt-B',
        sleep: (_) async {},
        uploadBatch: (batch, {required String flightMode}) async {
          expect(flightMode, 'personal');
          for (final f in batch) {
            postedFlightIds.add(f.flightId);
            postedTMs.add(f.tMs);
          }
          return IngestBatchResult(ok: true, accepted: batch.length);
        },
      );

      await worker.drain();

      expect(postedFlightIds, ['flt-B', 'flt-B']);
      expect(postedTMs, [1_760_000_010_000, 1_760_000_011_000]);
      expect(postedFlightIds.contains('flt-A'), isFalse);
      // Imported flight A fix stays preserved local-only tagged to flt-A.
      expect(await store.count(flightId: 'flt-A'), 1);
      expect(await store.count(flightId: 'flt-B'), 0);
    });

    testWidgets('TrackingScreen imports native queue on start/resume, truncates it, and never POSTs flight A fixes while flight B is open', (tester) async {
      SharedPreferences.setMockInitialValues({
        PreferencesStore.activeFlightIdKey: 'flt-B',
        PreferencesStore.activeFlightModeKey: 'personal',
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore(
        accountSessionId: 'acct-sess',
        personalDeviceToken: 'pers_tok_0123456789abcdef0123456789ab',
      );

      final nativeEntries = <Map<String, dynamic>>[
        {
          'flightId': 'flt-A',
          'flightMode': 'personal',
          'tMs': 1_760_000_001_000,
          'lat': -33.45,
          'lon': -70.55,
        },
        {
          'flightId': 'flt-B',
          'flightMode': 'personal',
          'tMs': 1_760_000_050_000,
          'lat': -33.46,
          'lon': -70.56,
        },
      ];
      var truncateCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trackingChannel, (call) async {
        if (call.method == 'readNativeFixQueue') {
          return List<Map<String, dynamic>>.from(nativeEntries);
        }
        if (call.method == 'truncateNativeFixQueue') {
          truncateCalls++;
          final args = call.arguments as Map<Object?, Object?>?;
          final keys = (args?['keys'] as List<Object?>?)
                  ?.whereType<String>()
                  .toSet() ??
              <String>{};
          nativeEntries.removeWhere(
            (e) => keys.contains('${e['flightId']}|${e['tMs']}'),
          );
          return null;
        }
        return null;
      });

      final postedFlightIds = <String>[];
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        accountSessionId: 'acct-sess',
        personalDeviceToken: 'pers_tok_0123456789abcdef0123456789ab',
        httpClient: http_testing.MockClient((request) async {
          if (request.method == 'POST' &&
              request.url.path == FlightVisApiPaths.ingest) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final fixes =
                (body['fixes'] as List<dynamic>).cast<Map<String, dynamic>>();
            for (final f in fixes) {
              postedFlightIds.add(f['flight_id'] as String);
            }
            return http.Response(
              jsonEncode({'ok': true, 'accepted': fixes.length}),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(secure: secure, prefs: prefs, client: client);
      final queue = InMemoryFixUploadQueueStore();

      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: TrackingScreen(
            autoStartDistress: false,
            key: const ValueKey('native-track-B'),
            repo: repo,
            flightId: 'flt-B',
            tail: 'CC-B',
            flightMode: 'personal',
            tracking: TrackingService(
              tracker: _TestTracker(),
              fixSource: InMemoryLocalFixSource(),
            ),
            uploadQueue: queue,
            onStopped: () {},
            tileProvider: FakeTileProvider(),
            enableMapPolling: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(truncateCalls, greaterThanOrEqualTo(1));
      expect(nativeEntries, isEmpty);
      expect(postedFlightIds, ['flt-B']);
      expect(postedFlightIds.contains('flt-A'), isFalse);
      expect(await queue.count(flightId: 'flt-B'), 0);
      expect(await queue.count(flightId: 'flt-A'), 1);
    });
  });

  // ---------------------------------------------------------------------------
  // M-30: Magic-link auto-complete marker & confirmation dialog
  // ---------------------------------------------------------------------------
  group('M-30: Account magic-link marker & confirmation dialog', () {
    test('pure auto-complete gate and deep-link email extraction from query or JWT claims', () {
      const now = 1_760_000_000_000;
      const fresh = PendingMagicLinkRequest(
        nonce: 'n1',
        email: 'pilot@example.cl',
        expiresAtMs: now + 60_000,
      );
      const expired = PendingMagicLinkRequest(
        nonce: 'n2',
        email: 'pilot@example.cl',
        expiresAtMs: now - 1,
      );

      expect(
        shouldAutoCompleteAccountMagicLink(
          pendingRequest: fresh,
          nowMs: now,
          isSignedIn: false,
          isTracking: false,
        ),
        isTrue,
      );
      expect(
        shouldAutoCompleteAccountMagicLink(
          pendingRequest: null,
          nowMs: now,
          isSignedIn: false,
          isTracking: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoCompleteAccountMagicLink(
          pendingRequest: expired,
          nowMs: now,
          isSignedIn: false,
          isTracking: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoCompleteAccountMagicLink(
          pendingRequest: fresh,
          nowMs: now,
          isSignedIn: true,
          isTracking: false,
        ),
        isFalse,
      );
      expect(
        shouldAutoCompleteAccountMagicLink(
          pendingRequest: fresh,
          nowMs: now,
          isSignedIn: false,
          isTracking: true,
        ),
        isFalse,
      );

      final fromQuery = FlightDeepLink.parseIncoming(
        Uri.parse(
          'https://flight.heavenly.cl/api/account/auth/magic?token=opaque_1&email=ana@example.cl',
        ),
      ) as AccountMagicLinkDeepLink;
      expect(fromQuery.email, 'ana@example.cl');

      final jwt = _jwtWithEmail('jwtpilot@example.cl');
      final fromJwt = FlightDeepLink.parseIncoming(
        Uri.parse(
          'https://flight.heavenly.cl/api/account/auth/magic?token=$jwt',
        ),
      ) as AccountMagicLinkDeepLink;
      expect(fromJwt.email, 'jwtpilot@example.cl');

      final opaque = FlightDeepLink.parseIncoming(
        Uri.parse(
          'https://flight.heavenly.cl/api/account/auth/magic?token=opaque_no_email',
        ),
      ) as AccountMagicLinkDeepLink;
      expect(opaque.email, isNull);
    });

    testWidgets('LoginScreen sends nonce on magic-link request and records 15-min marker', (tester) async {
      final fixedNow = DateTime.utc(2026, 11, 27, 15, 0, 0);
      SharedPreferences.setMockInitialValues({});
      final prefs = await PreferencesStore.open();
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.accountMagicLink) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            expect(body['nonce'], isNotEmpty);
            expect(body['email'], 'magic@example.cl');
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          if (request.url.path == FlightVisApiPaths.accountSignup) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            expect(body['nonce'], isNotEmpty);
            expect(body['email'], 'signup@example.cl');
            return http.Response(jsonEncode({'ok': true}), 201);
          }
          return http.Response('{}', 404);
        }),
      );
      final repo = AppRepository(
        secure: _TestSecureStore(),
        prefs: prefs,
        client: client,
        clock: () => fixedNow,
      );

      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: LoginScreen(
            repo: repo,
            onLoggedIn: () {},
            signupAvailabilityProbe: (_) async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.widgetWithText(TextField, 'Correo'),
        'magic@example.cl',
      );
      await tester.tap(find.text('Enviar enlace mágico'));
      await tester.pumpAndSettle();

      final magicMarker = await repo.pendingMagicLinkRequest();
      expect(magicMarker, isNotNull);
      expect(magicMarker!.email, 'magic@example.cl');
      expect(magicMarker.nonce, isNotEmpty);
      expect(
        magicMarker.expiresAtMs,
        fixedNow.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
      );

      await repo.clearPendingMagicLinkRequest();
      await tester.tap(find.byKey(FlightVisTestKeys.loginRegister));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(FlightVisTestKeys.loginSignupEmail),
        'signup@example.cl',
      );
      await tester.tap(find.byKey(FlightVisTestKeys.loginSignupSubmit));
      await tester.pumpAndSettle();

      final signupMarker = await repo.pendingMagicLinkRequest();
      expect(signupMarker, isNotNull);
      expect(signupMarker!.email, 'signup@example.cl');
      expect(signupMarker.isFresh(fixedNow.millisecondsSinceEpoch), isTrue);
    });

    testWidgets('fresh marker sends its nonce and signs in when nonceMatched is true', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 16, 0, 0);

      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore();
      var completeCalls = 0;
      var peekCalls = 0;
      Map<String, dynamic>? completeBody;

      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.method == 'GET' &&
              request.url.path == FlightVisApiPaths.accountAuthMagicConsume) {
            peekCalls++;
            return http.Response(jsonEncode({'email': 'fresh@example.cl'}), 200);
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            completeCalls++;
            completeBody = jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': true,
                'account': {
                  'id': 'acct-fresh',
                  'email': 'fresh@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-fresh; Path=/'},
            );
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {'id': 'acct-fresh', 'email': 'fresh@example.cl'},
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );
      await repo.recordMagicLinkRequest(
        email: 'fresh@example.cl',
        nonce: 'fresh_nonce_0123456789abcdef',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pumpAndSettle();

      final handled = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_fresh'),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsNothing);
      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsOneWidget);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityContinue));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await handled;
      expect(completeCalls, 1);
      expect(peekCalls, 0);
      expect(completeBody, isNotNull);
      expect(completeBody!['nonce'], 'fresh_nonce_0123456789abcdef');
      expect(completeBody!.containsKey('password'), isFalse);
      expect(await secure.readAccountSessionId(), 'sess-fresh');
      expect(await repo.pendingMagicLinkRequest(), isNull);
    });

    testWidgets('no local marker signs in when nonceMatched is false and omits nonce', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 16, 0, 0);

      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore();
      var completeCalls = 0;
      var peekCalls = 0;
      String? peekAccept;
      String? peekToken;
      var passwordCalls = 0;
      var logoutCalls = 0;
      Map<String, dynamic>? completeBody;
      String? completeCookie;

      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == '/api/account/password') {
            passwordCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          if (request.url.path == FlightVisApiPaths.accountLogout) {
            logoutCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          if (request.method == 'GET' &&
              request.url.path == FlightVisApiPaths.accountAuthMagicConsume) {
            peekCalls++;
            peekAccept = request.headers['accept'];
            peekToken = request.url.queryParameters['token'];
            return http.Response(
              jsonEncode({'email': 'other@example.cl'}),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            completeCalls++;
            completeBody = jsonDecode(request.body) as Map<String, dynamic>;
            completeCookie = request.headers['cookie'];
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': false,
                'account': {
                  'id': 'acct-other-phone',
                  'email': 'other@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {
                'set-cookie': 'fv_account_session=sess-other-phone; Path=/',
              },
            );
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {
                  'id': 'acct-other-phone',
                  'email': 'other@example.cl',
                },
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );
      client.setSignupNonceForTest('pending-signup-secret');
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );

      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pumpAndSettle();

      final handled = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_other_phone'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsOneWidget);
      expect(find.text('Vas a iniciar sesión como other@example.cl'), findsOneWidget);
      expect(completeCalls, 0);
      expect(peekCalls, 1);
      expect(peekAccept, 'application/json');
      expect(peekToken, 'tok_other_phone');
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmProceed));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsOneWidget);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityContinue));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await handled;

      expect(completeCalls, 1);
      expect(completeBody, isNotNull);
      expect(completeBody!.containsKey('nonce'), isFalse);
      expect(completeBody!.containsKey('password'), isFalse);
      expect(completeCookie ?? '', isNot(contains('pending-signup-secret')));
      expect(completeCookie ?? '', isNot(contains('fv_account_signup_nonce')));
      expect(passwordCalls, 0);
      expect(logoutCalls, 0);
      expect(await secure.readAccountSessionId(), 'sess-other-phone');
    });

    testWidgets('stale marker omits nonce and signs in when nonceMatched is false', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      var clockNow = DateTime.utc(2026, 11, 27, 16, 0, 0);

      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore();
      Map<String, dynamic>? completeBody;
      var passwordCalls = 0;

      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == '/api/account/password') {
            passwordCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          if (request.method == 'GET' &&
              request.url.path == FlightVisApiPaths.accountAuthMagicConsume) {
            return http.Response(
              jsonEncode({'email': 'now@example.cl'}),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            completeBody = jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': false,
                'account': {
                  'id': 'acct-stale',
                  'email': 'stale@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-stale; Path=/'},
            );
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {'id': 'acct-stale', 'email': 'stale@example.cl'},
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );
      await repo.recordMagicLinkRequest(
        email: 'old@example.cl',
        nonce: 'stale_nonce_0123456789abcdef',
        nowMs: clockNow.millisecondsSinceEpoch,
      );
      clockNow = clockNow.add(const Duration(minutes: 16));

      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(await repo.pendingMagicLinkRequest(), isNull);

      final handled = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_stale_marker'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsOneWidget);
      expect(find.text('Vas a iniciar sesión como now@example.cl'), findsOneWidget);
      expect(completeBody, isNull);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmProceed));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityContinue));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await handled;

      expect(completeBody, isNotNull);
      expect(completeBody!.containsKey('nonce'), isFalse);
      expect(completeBody!.containsKey('password'), isFalse);
      expect(completeBody!.containsValue('stale_nonce_0123456789abcdef'), isFalse);
      expect(passwordCalls, 0);
      expect(await secure.readAccountSessionId(), 'sess-stale');
    });

    testWidgets('already signed in requires confirmation even with fresh marker; Cancel keeps current user, Confirm switches', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 16, 0, 0);

      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      await prefs.setCachedAccountProfile(
        const AccountProfile(
          id: 'acct-A',
          email: 'userA@example.cl',
          emailVerified: true,
        ),
      );
      final secure = _TestSecureStore(
        accountSessionId: 'sess-userA',
        personalDeviceToken: 'pers_tok_userA_0123456789abcdef0123456',
      );
      var currentAcct = 'acct-A';
      var completeCalls = 0;

      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {
                  'id': currentAcct,
                  'email': currentAcct == 'acct-A'
                      ? 'userA@example.cl'
                      : 'userB@example.cl',
                },
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            completeCalls++;
            currentAcct = 'acct-B';
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': true,
                'account': {
                  'id': 'acct-B',
                  'email': 'userB@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-userB; Path=/'},
            );
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );
      client.setAccountSessionId('sess-userA');

      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      await repo.recordMagicLinkRequest(
        email: 'userB@example.cl',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      const link = AccountMagicLinkDeepLink(
        token: 'tok_swap',
        email: 'userB@example.cl',
      );
      // Cancel -> stays signed in as userA, no complete call.
      final fCancel = DeepLinkTestHooks.dispatch(link);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsOneWidget);
      expect(find.text('¿Iniciar sesión con este enlace?'), findsOneWidget);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmCancel));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await fCancel;
      expect(completeCalls, 0);
      expect(await secure.readAccountSessionId(), 'sess-userA');

      await repo.recordMagicLinkRequest(
        email: 'userB@example.cl',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      // Confirm -> completes and switches to userB (and M-31 clears userA's personal token!).
      final fConfirm = DeepLinkTestHooks.dispatch(link);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsOneWidget);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmProceed));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (completeCalls >= 1) break;
      }
      expect(completeCalls, 1);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find
            .byKey(FlightVisTestKeys.magicLinkIdentityDialog)
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsOneWidget);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityContinue));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await fConfirm;
      expect(completeCalls, 1);
      expect(await secure.readAccountSessionId(), 'sess-userB');
      expect(await secure.readPersonalDeviceToken(), isNull);
      expect(client.personalDeviceToken, isNull);
    });

    testWidgets('while tracking, magic link confirms first; Cancel keeps tracking, Confirm stops tracking via M-24 BEFORE completing', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 16, 0, 0);

      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
        PreferencesStore.activeFlightIdKey: 'flt-live-1',
        PreferencesStore.activeFlightModeKey: 'personal',
        PreferencesStore.activeFlightTailKey: 'CC-LIVE',
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore(
        accountSessionId: 'sess-acctA',
        personalDeviceToken: 'pers_tok_acctA_0123456789abcdef0123456',
      );
      final tracker = _TestTracker();
      var currentAcct = 'acct-A';
      var completeCalls = 0;

      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {
                  'id': currentAcct,
                  'email': currentAcct == 'acct-A'
                      ? 'a@example.cl'
                      : 'b@example.cl',
                },
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.meFlights) {
            return http.Response(
              jsonEncode({
                'flights': [
                  {'id': 'flt-live-1', 'tail': 'CC-LIVE', 'status': 'active'},
                ],
              }),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            tracker.events.add('magic.complete');
            completeCalls++;
            currentAcct = 'acct-B';
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': true,
                'account': {
                  'id': 'acct-B',
                  'email': 'b@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-acctB; Path=/'},
            );
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );
      await repo.recordMagicLinkRequest(
        email: 'b@example.cl',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: tracker,
            fixSource: InMemoryLocalFixSource(),
          ),
          uploadQueue: InMemoryFixUploadQueueStore(),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(TrackingScreen), findsOneWidget);
      expect(tracker.started, isTrue);
      final stopsBefore = tracker.stopCalls;

      // Cancel -> tracking continues untouched, zero complete calls.
      final fCancel = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_midflight'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsOneWidget);
      expect(
        find.text(
          'Tienes un vuelo en curso. Si continúas, se detendrá el seguimiento actual.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmCancel));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await fCancel;

      expect(completeCalls, 0);
      expect(tracker.stopCalls, stopsBefore);
      expect(tracker.started, isTrue);
      expect(prefs.activeFlightId(), 'flt-live-1');
      expect(find.byType(TrackingScreen), findsOneWidget);

      await repo.recordMagicLinkRequest(
        email: 'b@example.cl',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      // Confirm -> stops tracking via M-24 path FIRST, THEN calls magic/complete!
      tracker.events.clear();
      final fConfirm = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_midflight'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmProceed));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityContinue));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await fConfirm;

      expect(completeCalls, 1);
      expect(tracker.started, isFalse);
      expect(prefs.activeFlightId(), isNull);
      expect(find.byType(TrackingScreen), findsNothing);
      expect(find.byKey(FlightVisTestKeys.hub), findsOneWidget);
      // Assert M-24 stop happened strictly BEFORE magic/complete.
      final stopIdx = tracker.events.indexOf('tracker.stop');
      final completeIdx = tracker.events.indexOf('magic.complete');
      expect(stopIdx, greaterThanOrEqualTo(0));
      expect(completeIdx, greaterThan(stopIdx));
    });

    test('maps 400 invalid magic complete to consumed error (browser-used link)', () {
      expect(
        isAccountMagicLinkConsumedError(
          FlightVisException(
            'bad',
            statusCode: 400,
            body: const {'error': 'invalid'},
          ),
        ),
        isTrue,
      );
      expect(
        isAccountMagicLinkWrongNonceError(
          FlightVisException(
            'bad nonce',
            statusCode: 400,
            body: const {'error': 'invalid nonce'},
          ),
        ),
        isTrue,
      );
      expect(
        isAccountMagicLinkConsumedError(
          FlightVisException(
            'bad nonce',
            statusCode: 400,
            body: const {'error': 'invalid nonce'},
          ),
        ),
        isFalse,
      );
      expect(
        isAccountMagicLinkNonceMismatchError(
          FlightVisException(
            'mismatch',
            statusCode: 400,
            body: const {'error': 'nonce_mismatch'},
          ),
        ),
        isTrue,
      );
      expect(
        isAccountMagicLinkWrongNonceError(
          FlightVisException(
            'mismatch',
            statusCode: 400,
            body: const {'error': 'nonce_mismatch'},
          ),
        ),
        isTrue,
      );
      expect(
        isAccountMagicLinkConsumedError(
          FlightVisException(
            'mismatch',
            statusCode: 400,
            body: const {'error': 'nonce_mismatch'},
          ),
        ),
        isFalse,
      );
      expect(
        isAccountMagicLinkConsumedError(
          FlightVisException('nope', statusCode: 401),
        ),
        isFalse,
      );
    });

    testWidgets('wrong-nonce 400 keeps pending marker (L-110)', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 16, 0, 0);
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore();
      var logoutCalls = 0;
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            return http.Response(
              jsonEncode({'error': 'invalid nonce'}),
              400,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountLogout) {
            logoutCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );
      await repo.recordMagicLinkRequest(
        email: 'keep@example.cl',
        nonce: 'wrong_nonce_0123456789abcdef',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      await tester.pumpWidget(
        FlightVisApp(
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      final f = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_wrong_nonce'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await f;

      expect(await repo.pendingMagicLinkRequest(), isNotNull);
      expect(logoutCalls, 0);
    });

    testWidgets('M-40 signup posts nonce then completes like magic-link sign-in',
        (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 16, 30, 0);
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore();
      Map<String, dynamic>? signupBody;
      Map<String, dynamic>? completeBody;
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.accountSignup) {
            signupBody = jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response(jsonEncode({'ok': true}), 201);
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            completeBody = jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': true,
                'account': {
                  'id': 'acct-signup-flow',
                  'email': 'm40@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-m40; Path=/'},
            );
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {
                  'id': 'acct-signup-flow',
                  'email': 'm40@example.cl',
                },
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'install-m40',
        deviceModelProvider: () async => 'Pixel',
        clock: () => clockNow,
      );

      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: LoginScreen(
            repo: repo,
            onLoggedIn: () {},
            signupAvailabilityProbe: (_) async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(FlightVisTestKeys.loginRegister));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(FlightVisTestKeys.loginSignupEmail),
        'm40@example.cl',
      );
      await tester.tap(find.byKey(FlightVisTestKeys.loginSignupSubmit));
      await tester.pumpAndSettle();

      final marker = await repo.pendingMagicLinkRequest();
      expect(marker, isNotNull);
      expect(signupBody!['nonce'], marker!.nonce);
      expect(signupBody!['email'], 'm40@example.cl');

      await tester.pumpWidget(
        FlightVisApp(
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      final handled = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(
          token: 'tok_signup_m40',
          purpose: 'account_signup',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityContinue));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await handled;

      expect(completeBody!['nonce'], marker.nonce);
      expect(await repo.pendingMagicLinkRequest(), isNull);
      expect(await secure.readAccountSessionId(), 'sess-m40');
    });

    testWidgets('HTTP 200 with nonceMatched false stores the session and does not set a password',
        (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 17, 0, 0);
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore();
      var logoutCalls = 0;
      var passwordCalls = 0;
      Map<String, dynamic>? completeBody;
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == '/api/account/password') {
            passwordCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            completeBody = jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': false,
                'account': {
                  'id': 'acct-unmatched',
                  'email': 'bad@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-unmatched; Path=/'},
            );
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {
                  'id': 'acct-unmatched',
                  'email': 'bad@example.cl',
                },
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountLogout) {
            logoutCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );
      await repo.recordMagicLinkRequest(
        email: 'bad@example.cl',
        nonce: 'sent_nonce_0123456789abcdef',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      await tester.pumpWidget(
        FlightVisApp(
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      final f = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_bad_nonce_match'),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsOneWidget);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityContinue));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await f;

      expect(completeBody, isNotNull);
      expect(completeBody!['nonce'], 'sent_nonce_0123456789abcdef');
      expect(completeBody!.containsKey('password'), isFalse);
      expect(passwordCalls, 0);
      expect(logoutCalls, 0);
      expect(await secure.readAccountSessionId(), 'sess-unmatched');
    });

    testWidgets('identity dialog ignores barrier and back; No soy yo signs out', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 17, 15, 0);
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore();
      var logoutCalls = 0;
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.method == 'GET' &&
              request.url.path == FlightVisApiPaths.accountAuthMagicConsume) {
            return http.Response(
              jsonEncode({'email': 'attacker@example.cl'}),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': false,
                'account': {
                  'id': 'acct-attacker',
                  'email': 'attacker@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-attacker; Path=/'},
            );
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {
                  'id': 'acct-attacker',
                  'email': 'attacker@example.cl',
                },
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountLogout) {
            logoutCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );

      await tester.pumpWidget(
        FlightVisApp(
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      final handled = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_attacker_identity'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsOneWidget);
      expect(
        find.text('Vas a iniciar sesión como attacker@example.cl'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmProceed));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find.byKey(FlightVisTestKeys.magicLinkIdentityDialog).evaluate().isNotEmpty) {
          break;
        }
      }

      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsOneWidget);
      expect(find.text('Sí, soy yo'), findsOneWidget);
      expect(find.text('No soy yo'), findsOneWidget);
      expect(await secure.readAccountSessionId(), 'sess-attacker');

      final route = ModalRoute.of(
        tester.element(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog)),
      )!;
      expect(route.barrierDismissible, isFalse);
      expect(route.popDisposition, RoutePopDisposition.doNotPop);

      await tester.tapAt(const Offset(8, 8));
      await tester.pump();
      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsOneWidget);
      expect(await secure.readAccountSessionId(), 'sess-attacker');

      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityNotMe));
      var finished = false;
      handled.whenComplete(() => finished = true);
      for (var i = 0; i < 40 && !finished; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(finished, isTrue);
      expect(logoutCalls, 1);
      expect(await secure.readAccountSessionId(), isNull);
      expect(client.accountSessionId, isNull);
      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsNothing);
    });

    testWidgets('peek 400 shows invalid and does not complete', (tester) async {
      final opened = await _dispatchNoncelessPeek(
        tester,
        onPeek: (_) async =>
            http.Response(jsonEncode({'error': 'invalid'}), 400),
      );
      expect(find.text('Este enlace ya no es válido'), findsOneWidget);
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsNothing);
      expect(opened.completeCalls.single, 0);
      await opened.handled;
      expect(await opened.secure.readAccountSessionId(), isNull);
    });

    testWidgets('peek 410 shows expired and does not complete', (tester) async {
      final opened = await _dispatchNoncelessPeek(
        tester,
        onPeek: (_) async =>
            http.Response(jsonEncode({'error': 'expired'}), 410),
      );
      expect(find.text('Este enlace expiró'), findsOneWidget);
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsNothing);
      expect(opened.completeCalls.single, 0);
      await opened.handled;
    });

    testWidgets('peek 404 does not complete and asks for a new link', (tester) async {
      final opened = await _dispatchNoncelessPeek(
        tester,
        onPeek: (_) async => http.Response(jsonEncode({'error': 'not found'}), 404),
      );
      expect(
        find.text(
          'No pudimos comprobar este enlace. Pide uno nuevo desde la app.',
        ),
        findsOneWidget,
      );
      expect(opened.completeCalls.single, 0);
      await opened.handled;
      expect(await opened.secure.readAccountSessionId(), isNull);
    });

    testWidgets('non-JSON peek does not complete and asks for a new link', (tester) async {
      final opened = await _dispatchNoncelessPeek(
        tester,
        onPeek: (_) async => http.Response('<html>confirm</html>', 200),
      );
      expect(
        find.text(
          'No pudimos comprobar este enlace. Pide uno nuevo desde la app.',
        ),
        findsOneWidget,
      );
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsNothing);
      expect(opened.completeCalls.single, 0);
      await opened.handled;
    });

    testWidgets('network peek failure does not complete and asks for a new link',
        (tester) async {
      final opened = await _dispatchNoncelessPeek(
        tester,
        onPeek: (_) async => throw http.ClientException('offline'),
      );
      expect(
        find.text(
          'No pudimos comprobar este enlace. Pide uno nuevo desde la app.',
        ),
        findsOneWidget,
      );
      expect(opened.completeCalls.single, 0);
      expect(opened.passwordCalls.single, 0);
      await opened.handled;
    });

    testWidgets('nonce_mismatch shows es-CL error and does not sign out', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 17, 30, 0);
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      await prefs.setCachedAccountProfile(
        const AccountProfile(
          id: 'acct-keep',
          email: 'keep@example.cl',
          emailVerified: true,
        ),
      );
      final secure = _TestSecureStore(
        accountSessionId: 'sess-keep',
        personalDeviceToken: 'pers_tok_keep_0123456789abcdef0123456',
      );
      var logoutCalls = 0;
      var passwordCalls = 0;
      Map<String, dynamic>? completeBody;
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == '/api/account/password') {
            passwordCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {
                  'id': 'acct-keep',
                  'email': 'keep@example.cl',
                },
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          if (request.method == 'GET' &&
              request.url.path == FlightVisApiPaths.accountAuthMagicConsume) {
            return http.Response(
              jsonEncode({'email': 'attacker@example.cl'}),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            completeBody = jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response(
              jsonEncode({'error': 'nonce_mismatch'}),
              400,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountLogout) {
            logoutCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 200);
        }),
      );
      client.setAccountSessionId('sess-keep');
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );

      await tester.pumpWidget(
        FlightVisApp(
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      await repo.recordMagicLinkRequest(
        email: 'other@example.cl',
        nonce: 'mismatch_nonce_0123456789abcd',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      final handled = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_nonce_mismatch'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(FlightVisTestKeys.magicLinkConfirmDialog), findsOneWidget);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmProceed));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find
            .text('Vas a iniciar sesión como attacker@example.cl')
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
      expect(
        find.text('Vas a iniciar sesión como attacker@example.cl'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmCancel));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await handled;

      expect(
        find.text(
          'Este enlace no coincide con el que pediste en este teléfono. No se usó: ábrelo en ese teléfono o pide uno nuevo.',
        ),
        findsOneWidget,
      );
      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsNothing);
      expect(completeBody, isNotNull);
      expect(completeBody!['nonce'], 'mismatch_nonce_0123456789abcd');
      expect(completeBody!.containsKey('password'), isFalse);
      expect(passwordCalls, 0);
      expect(logoutCalls, 0);
      expect(await secure.readAccountSessionId(), 'sess-keep');
      expect(client.accountSessionId, 'sess-keep');
      expect(
        await secure.readPersonalDeviceToken(),
        'pers_tok_keep_0123456789abcdef0123456',
      );
      expect(await repo.pendingMagicLinkRequest(), isNotNull);
    });

    testWidgets('nonce_mismatch retry omits nonce behind the peeked email and skips the password',
        (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final clockNow = DateTime.utc(2026, 11, 27, 17, 45, 0);
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore(
        accountSessionId: 'sess-keep',
        personalDeviceToken: 'pers_tok_keep_0123456789abcdef0123456',
      );
      var passwordCalls = 0;
      final completeBodies = <Map<String, dynamic>>[];
      final completeCookies = <String?>[];
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == '/api/account/password') {
            passwordCalls++;
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          if (request.method == 'GET' &&
              request.url.path == FlightVisApiPaths.accountAuthMagicConsume) {
            return http.Response(
              jsonEncode({'email': 'attacker@example.cl'}),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {
                  'id': 'acct-attacker',
                  'email': 'attacker@example.cl',
                },
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountAuthMagicComplete) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            completeBodies.add(body);
            completeCookies.add(request.headers['cookie']);
            if (completeBodies.length == 1) {
              return http.Response(
                jsonEncode({'error': 'nonce_mismatch'}),
                400,
              );
            }
            return http.Response(
              jsonEncode({
                'ok': true,
                'nonceMatched': false,
                'account': {
                  'id': 'acct-attacker',
                  'email': 'attacker@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-attacker; Path=/'},
            );
          }
          return http.Response('{}', 200);
        }),
      );
      client.setAccountSessionId('sess-keep');
      client.setSignupNonceForTest('pending-signup-secret');
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'test-install-id',
        deviceModelProvider: () async => 'Pixel Test',
        clock: () => clockNow,
      );
      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          repo: repo,
          clock: () => clockNow,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await repo.recordMagicLinkRequest(
        email: 'mine@example.cl',
        nonce: 'mismatch_nonce_0123456789abcd',
        nowMs: clockNow.millisecondsSinceEpoch,
      );

      final handled = DeepLinkTestHooks.dispatch(
        const AccountMagicLinkDeepLink(token: 'tok_retry_without_nonce'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmProceed));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find
            .text('Vas a iniciar sesión como attacker@example.cl')
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
      expect(
        find.text('Vas a iniciar sesión como attacker@example.cl'),
        findsOneWidget,
      );
      expect(completeBodies, hasLength(1));
      expect(completeBodies.single['nonce'], 'mismatch_nonce_0123456789abcd');
      expect(completeBodies.single.containsKey('password'), isFalse);

      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkConfirmProceed));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find.byKey(FlightVisTestKeys.magicLinkIdentityDialog).evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.byKey(FlightVisTestKeys.magicLinkIdentityDialog), findsOneWidget);
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkIdentityContinue));
      var finished = false;
      handled.whenComplete(() => finished = true);
      for (var i = 0; i < 40 && !finished; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(finished, isTrue);
      expect(completeBodies, hasLength(2));
      expect(completeBodies.last.containsKey('nonce'), isFalse);
      expect(completeBodies.last.containsKey('password'), isFalse);
      expect(completeCookies.last ?? '', isNot(contains('pending-signup-secret')));
      expect(passwordCalls, 0);
      expect(await secure.readAccountSessionId(), 'sess-attacker');
    });

    testWidgets('hub renders consumed magic-link banner with request-new action',
        (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      SharedPreferences.setMockInitialValues({});
      final prefs = await PreferencesStore.open();
      final repo = AppRepository(
        secure: _TestSecureStore(),
        prefs: prefs,
        client: FlightVisClient(baseUrl: 'https://flight.heavenly.cl'),
      );
      var tapped = false;
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: HomeHubScreen(
            repo: repo,
            onStartFlight: (_, _) {},
            onRequestLogin: () {},
            onLogout: () {},
            magicLinkNotice:
                'Este enlace ya se usó o venció. Pide uno nuevo desde la app.',
            magicLinkNoticeIsError: true,
            magicLinkNoticeActionLabel: 'Pedir nuevo enlace',
            onMagicLinkNoticeAction: () => tapped = true,
          ),
        ),
      );
      await tester.pump();
      expect(
        find.text(
          'Este enlace ya se usó o venció. Pide uno nuevo desde la app.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(FlightVisTestKeys.magicLinkRequestNew));
      await tester.pump();
      expect(tapped, isTrue);
    });
  });

  // ---------------------------------------------------------------------------
  // M-31: Clear fv_personal_device_token on logout, expiry (M-24), account change
  // ---------------------------------------------------------------------------
  group('M-31: Clear fv_personal_device_token on logout, session expiry, and account change', () {
    testWidgets('logout clears fv_personal_device_token from SecureStore and client', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore(
        accountSessionId: 'acct-sess-out',
        personalDeviceToken: 'pers_tok_to_clear_0123456789abcdef012',
      );
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {'id': 'acct-out', 'email': 'out@example.cl'},
                'email_verified': true,
                'activeMembershipId': null,
                'memberships': [],
              }),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.accountLogout) {
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(secure: secure, prefs: prefs, client: client);

      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          repo: repo,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          uploadQueue: InMemoryFixUploadQueueStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pumpAndSettle();

      expect(
        await secure.readPersonalDeviceToken(),
        'pers_tok_to_clear_0123456789abcdef012',
      );
      expect(client.personalDeviceToken, isNotNull);

      await tester.tap(find.byIcon(Icons.logout));
      await tester.pumpAndSettle();

      expect(await secure.readPersonalDeviceToken(), isNull);
      expect(client.personalDeviceToken, isNull);
    });

    testWidgets('session expiry (M-24 401 and 200 pilot:null) clears fv_personal_device_token', (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);

      // 1) Account session 401 expiry (without invalid_device reason!)
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs1 = await PreferencesStore.open();
      final secure1 = _TestSecureStore(
        accountSessionId: 'expired-acct-sess',
        personalDeviceToken: 'pers_tok_401_0123456789abcdef01234567',
      );
      final client1 = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(jsonEncode({'error': 'unauthorized'}), 401);
          }
          return http.Response('{}', 200);
        }),
      );
      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          key: const ValueKey('expiry-401-app'),
          repo: AppRepository(secure: secure1, prefs: prefs1, client: client1),
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pumpAndSettle();

      expect(await secure1.readPersonalDeviceToken(), isNull);
      expect(client1.personalDeviceToken, isNull);
      expect(find.byKey(FlightVisTestKeys.hubSessionExpiredBanner), findsOneWidget);

      // 2) Legacy club session 200 pilot:null expiry also clears any lingering personal token
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
      });
      final prefs2 = await PreferencesStore.open();
      final secure2 = _TestSecureStore(
        sessionId: 'stale-club-sess',
        deviceToken: 'club_tok_keep_0123456789abcdef01234567',
        personalDeviceToken: 'pers_tok_nullpilot_0123456789abcdef01',
      );
      final client2 = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.clubMe) {
            return http.Response(jsonEncode({'pilot': null}), 200);
          }
          return http.Response('{}', 200);
        }),
      );
      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          key: const ValueKey('expiry-pilot-null-app'),
          repo: AppRepository(secure: secure2, prefs: prefs2, client: client2),
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _TestTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _TestPermissions(),
          localFlightStore: InMemoryLocalFlightStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
        ),
      );
      await tester.pumpAndSettle();

      expect(await secure2.readPersonalDeviceToken(), isNull);
      expect(client2.personalDeviceToken, isNull);
      // Club device token remains intact per F3/M-24 contract.
      expect(
        await secure2.readDeviceToken(),
        'club_tok_keep_0123456789abcdef01234567',
      );
    });

    testWidgets('account change on LoginScreen password login clears previous account fv_personal_device_token', (tester) async {
      SharedPreferences.setMockInitialValues({
        PreferencesStore.lastSignedInAccountIdKey: 'acct-prev',
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore(
        personalDeviceToken: 'pers_tok_prev_acct_0123456789abcdef01',
      );
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        personalDeviceToken: 'pers_tok_prev_acct_0123456789abcdef01',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.accountLogin) {
            // Account B has a club membership and does NOT return a personal device.
            return http.Response(
              jsonEncode({
                'ok': true,
                'account': {
                  'id': 'acct-new',
                  'email': 'new@example.cl',
                  'emailVerified': true,
                },
                'activeMembershipId': 'mem-1',
                'memberships': [
                  {
                    'id': 'mem-1',
                    'clubId': 'c1',
                    'slug': 'cas',
                    'name': 'CAS',
                    'role': 'pilot',
                    'status': 'active',
                  },
                ],
                'device': {
                  'id': 'dev-club-1',
                  'token': 'club_tok_new_0123456789abcdef012345678',
                  'label': 'Android',
                },
              }),
              200,
              headers: {'set-cookie': 'fv_account_session=sess-new; Path=/'},
            );
          }
          if (request.url.path == FlightVisApiPaths.accountMe) {
            return http.Response(
              jsonEncode({
                'account': {'id': 'acct-new', 'email': 'new@example.cl'},
                'email_verified': true,
                'activeMembershipId': 'mem-1',
                'memberships': [
                  {
                    'id': 'mem-1',
                    'clubId': 'c1',
                    'slug': 'cas',
                    'name': 'CAS',
                    'role': 'pilot',
                    'status': 'active',
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(
        secure: secure,
        prefs: prefs,
        client: client,
        installIdProvider: () async => 'install-switch',
        deviceModelProvider: () async => 'Pixel',
      );

      var loggedIn = false;
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: LoginScreen(
            repo: repo,
            onLoggedIn: () => loggedIn = true,
            signupAvailabilityProbe: (_) async => false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.widgetWithText(TextField, 'Correo'),
        'new@example.cl',
      );
      await tester.tap(find.text('Usar contraseña'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Contraseña'),
        'secret1234',
      );
      await tester.ensureVisible(find.text('Iniciar sesión'));
      await tester.tap(find.text('Iniciar sesión'));
      await tester.pumpAndSettle();

      expect(loggedIn, isTrue);
      // Old account's personal device token MUST be cleared!
      expect(await secure.readPersonalDeviceToken(), isNull);
      expect(client.personalDeviceToken, isNull);
      expect(prefs.lastSignedInAccountId(), 'acct-new');
    });

    test('clearPersonalDeviceTokenIfAccountChanged keeps token for same account and clears on different account id', () async {
      SharedPreferences.setMockInitialValues({
        PreferencesStore.lastSignedInAccountIdKey: 'acct-same',
      });
      final prefs = await PreferencesStore.open();
      final secure = _TestSecureStore(
        personalDeviceToken: 'pers_tok_same_0123456789abcdef0123456',
      );
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        personalDeviceToken: 'pers_tok_same_0123456789abcdef0123456',
      );
      final repo = AppRepository(secure: secure, prefs: prefs, client: client);

      expect(
        await repo.clearPersonalDeviceTokenIfAccountChanged('acct-same'),
        isFalse,
      );
      expect(
        await secure.readPersonalDeviceToken(),
        'pers_tok_same_0123456789abcdef0123456',
      );

      expect(
        await repo.clearPersonalDeviceTokenIfAccountChanged('acct-other'),
        isTrue,
      );
      expect(await secure.readPersonalDeviceToken(), isNull);
      expect(client.personalDeviceToken, isNull);
    });
  });

  // ---------------------------------------------------------------------------
  // L-89: Clamp Retry-After (numeric seconds & HTTP-date) to [0, 1 hour]
  // ---------------------------------------------------------------------------
  group('L-89: Retry-After clamped to [0, 1 hour]', () {
    test('clamps numeric seconds, past/future HTTP-dates, and huge values to [0, 1h]', () {
      final now = DateTime.utc(2026, 11, 27, 12, 0, 0);

      // Numeric seconds
      expect(FlightVisException.parseRetryAfterDuration('-15', now: now), Duration.zero);
      expect(FlightVisException.parseRetryAfterDuration('0', now: now), Duration.zero);
      expect(
        FlightVisException.parseRetryAfterDuration('45', now: now),
        const Duration(seconds: 45),
      );
      expect(
        FlightVisException.parseRetryAfterDuration('3600', now: now),
        const Duration(hours: 1),
      );
      expect(
        FlightVisException.parseRetryAfterDuration('86400', now: now),
        const Duration(hours: 1),
      );
      expect(
        FlightVisException.parseRetryAfterDuration(
          '99999999999999999999999999',
          now: now,
        ),
        const Duration(hours: 1),
      );
      expect(
        FlightVisException.parseRetryAfterSeconds('999999', now: now),
        3600,
      );

      // HTTP-date: past -> 0, normal -> delta, huge (>1h) -> 1h
      final pastDate = HttpDate.format(now.subtract(const Duration(minutes: 5)));
      expect(
        FlightVisException.parseRetryAfterDuration(pastDate, now: now),
        Duration.zero,
      );
      final nearDate = HttpDate.format(now.add(const Duration(seconds: 90)));
      expect(
        FlightVisException.parseRetryAfterDuration(nearDate, now: now),
        const Duration(seconds: 90),
      );
      final farDate = HttpDate.format(now.add(const Duration(hours: 6)));
      expect(
        FlightVisException.parseRetryAfterDuration(farDate, now: now),
        const Duration(hours: 1),
      );
      final hugeDate = HttpDate.format(now.add(const Duration(days: 365)));
      expect(
        FlightVisException.parseRetryAfterDuration(hugeDate, now: now),
        const Duration(hours: 1),
      );
      expect(
        FlightVisException.parseRetryAfterSeconds(hugeDate, now: now),
        3600,
      );

      // resolveRetryAfter also clamps direct retryAfterSeconds
      final ex = FlightVisException(
        'rate limited',
        statusCode: 429,
        retryAfterSeconds: 99999,
      );
      expect(ex.resolveRetryAfter(now: now), const Duration(hours: 1));
    });

    test('FixUploadWorker caps 429 sleep at 1 hour for huge numeric and HTTP-date Retry-After', () async {
      final now = DateTime.utc(2026, 11, 27, 12, 0, 0);
      final queue = InMemoryFixUploadQueueStore();
      await queue.enqueue(_fix(0, flightId: 'flt-r'));
      final slept = <Duration>[];
      var attempt = 0;

      final worker = FixUploadWorker(
        queue: queue,
        activeFlightId: 'flt-r',
        clock: () => now,
        randomDouble: () => 0.0,
        sleep: (d) async => slept.add(d),
        uploadBatch: (batch, {required String flightMode}) async {
          attempt++;
          if (attempt == 1) {
            throw FlightVisException(
              'rate limited',
              statusCode: 429,
              retryAfterRaw: '999999',
            );
          }
          if (attempt == 2) {
            throw FlightVisException(
              'rate limited',
              statusCode: 429,
              retryAfterRaw: HttpDate.format(now.add(const Duration(hours: 12))),
            );
          }
          return IngestBatchResult(ok: true, accepted: batch.length);
        },
      );

      await worker.drain();

      expect(slept, [const Duration(hours: 1), const Duration(hours: 1)]);
      expect(await queue.count(), 0);
    });
  });

  // ---------------------------------------------------------------------------
  // L-90: Gate debug logging behind kDebugMode / injectable flag
  // ---------------------------------------------------------------------------
  group('L-90: Debug logging gated when disabled (no flight ids / timestamps in release)', () {
    test('FixUploadWorker does not invoke logger when enableDebugLogging is false', () async {
      final queue = InMemoryFixUploadQueueStore();
      await queue.enqueueAll([
        _fix(0, flightId: 'secret-flt-99'),
        _fix(1, flightId: 'secret-flt-99'),
      ]);

      final releaseLogs = <String>[];
      var call = 0;
      final worker = FixUploadWorker(
        queue: queue,
        activeFlightId: 'secret-flt-99',
        enableDebugLogging: false,
        logger: releaseLogs.add,
        randomDouble: () => 0.0,
        sleep: (_) async {},
        uploadBatch: (batch, {required String flightMode}) async {
          call++;
          if (call == 1) {
            throw FlightVisException('oversized', statusCode: 413);
          }
          if (call == 2) {
            throw FlightVisException('oversized', statusCode: 413);
          }
          if (call == 3) {
            throw FlightVisException('rate limited', statusCode: 429, retryAfterRaw: '1');
          }
          if (call == 4) {
            throw TimeoutException('offline');
          }
          return IngestBatchResult(ok: true, accepted: batch.length);
        },
      );

      await worker.drain();

      expect(worker.droppedOversizedCount, 1);
      expect(releaseLogs, isEmpty);
    });

    test('NativeFixQueueBridge does not invoke logger when enableDebugLogging is false', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trackingChannel, (call) async {
        if (call.method == 'setActiveNativeFlight') {
          throw PlatformException(code: 'io_error', message: 'disk error');
        }
        if (call.method == 'readNativeFixQueue') {
          return [
            {
              'flightId': 'secret-flt-77',
              'flightMode': 'club',
              'tMs': 1_760_000_000_000,
              'lat': -33.45,
              'lon': -70.55,
            },
          ];
        }
        return null;
      });

      final releaseLogs = <String>[];
      final releaseBridge = NativeFixQueueBridge(
        enableDebugLogging: false,
        logger: releaseLogs.add,
      );
      await releaseBridge.setActiveFlight(flightId: 'secret-flt-77');
      await releaseBridge.importIntoStore(InMemoryFixUploadQueueStore());
      expect(releaseLogs, isEmpty);

      final debugLogs = <String>[];
      final debugBridge = NativeFixQueueBridge(
        enableDebugLogging: true,
        logger: debugLogs.add,
      );
      await debugBridge.setActiveFlight(flightId: 'secret-flt-77');
      await debugBridge.importIntoStore(InMemoryFixUploadQueueStore());
      expect(debugLogs, isNotEmpty);
      // Even debug logs never contain raw flightId or timestamps.
      expect(debugLogs.any((l) => l.contains('secret-flt-77')), isFalse);
      expect(debugLogs.any((l) => l.contains('1760000000000')), isFalse);
    });
  });
}
