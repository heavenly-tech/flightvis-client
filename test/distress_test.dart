import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flight_vis/api/distress_types.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/services/distress_club_resolver.dart';
import 'package:flight_vis/services/distress_failure_reason.dart';
import 'package:flight_vis/services/distress_worker.dart';
import 'package:flight_vis/widgets/distress_failure_banner.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/models/emergency_numbers.dart';
import 'package:flight_vis/services/distress_controller.dart';
import 'package:flight_vis/services/distress_retry_policy.dart';
import 'package:flight_vis/storage/distress_queue_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/widgets/distress_button.dart';
import 'package:flight_vis/widgets/distress_cancelling_banner.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/services/distress_fix_buffer.dart';
import 'package:flight_vis/services/distress_payload.dart';

Directory _tempQueueDir() {
  final d = Directory.systemTemp.createTempSync('distress_q_');
  return d;
}

DistressController _buildController({
  required FlightVisClient client,
  required PreferencesStore prefs,
  required DistressQueueStore queue,
  required List<http.Request> seen,
  DistressBackoffSleep? sleep,
  DateTime Function()? clock,
}) {
  final worker = DistressWorker(
    queue: queue,
    sleep: sleep ?? ((_) async {}),
    clock: clock,
    accountIdProvider: () =>
        prefs.cachedAccountProfile()?.id ?? 'acct-test',
    postDistress: (body, {deviceToken}) async {
      final response = await client.postMeDistress(body, deviceToken: deviceToken);
      seen.add(http.Request('POST', Uri.parse('https://x/api/me/distress'))
        ..body = jsonEncode(body.toJson()));
      return response;
    },
  );
  return DistressController(
    client: client,
    prefs: prefs,
    queue: queue as FileDistressQueueStore,
    worker: worker,
    accountId: 'acct-test',
    clubIdResolver: () async => resolveDistressClubId(
      prefs: prefs,
      account: prefs.cachedAccountProfile(),
      flightClubId: null,
    ),
    ownsWorker: true,
  );
}

Future<void> _seedActiveClub(PreferencesStore prefs) async {
  await prefs.setActiveClub(slug: 'demo', name: 'Demo', clubId: 'club-uuid-1');
  await prefs.setCachedAccountProfile(
    AccountProfile(
      id: 'acct-test',
      email: 'pilot@test.com',
      emailVerified: true,
      activeMembershipId: 'mem-1',
      memberships: const [
        AccountMembership(
          id: 'mem-1',
          clubId: 'club-uuid-1',
          slug: 'demo',
          name: 'Demo',
          role: 'pilot',
          status: 'active',
        ),
      ],
    ),
  );
}

Future<FileDistressQueueStore> _fileStore() async {
  final dir = _tempQueueDir();
  return FileDistressQueueStore(directoryProvider: () async => dir);
}

Future<void> _drainWorker(DistressController controller) async {
  controller.worker.kick();
  for (var i = 0; i < 300; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    if (await controller.worker.queue.pendingCount() == 0) return;
  }
}

/// Kicks the worker until [done] or the try budget is spent.
///
/// A short fixed delay is not enough when the suite runs under CI load:
/// each attempt is async, so the H-12 loops were exiting before the
/// permanent failure or the 15th retry had landed.
Future<void> _kickUntil(
  DistressController controller,
  bool Function() done, {
  int maxTries = 400,
}) async {
  for (var i = 0; i < maxTries && !done(); i++) {
    controller.worker.kick();
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

void main() {
  test('applyCheckinClub persists clubId from check-in', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await prefs.setActiveClub(slug: 'demo', name: 'Demo', clubId: 'club-uuid-1');
    expect(prefs.activeClubId(), 'club-uuid-1');
  });

  group('EmergencyNumbersConfig', () {
    test('default Chile numbers in disclaimer without 112', () {
      const cfg = EmergencyNumbersConfig.chileDefault;
      final text = cfg.distressDisclaimerSentence();
      expect(text, contains('133 Carabineros'));
      expect(text, contains('131 ambulancia'));
      expect(text, contains('121.5 MHz'));
      expect(text, isNot(contains('112')));
    });

    test('server override adds numbers but keeps Chile defaults', () {
      final cfg = EmergencyNumbersConfig.mergeFromServer({
        'emergencyNumbers': [
          {'number': '911', 'label': 'emergencias'},
        ],
      });
      final text = cfg.distressDisclaimerSentence();
      expect(text, contains('911 emergencias'));
      expect(text, contains('133 Carabineros'));
      expect(text, contains('FlightVis no llama a servicios de emergencia'));
    });
  });

  group('Distress hold', () {
    testWidgets('2.9s hold does not open confirm; 3.0s does', (tester) async {
      SharedPreferences.setMockInitialValues({
        PreferencesStore.distressDisclaimerAckKey: true,
      });
      final prefs = await PreferencesStore.open();
      final client = FlightVisClient(
        baseUrl: 'https://example.test',
        sessionId: 's',
        deviceToken: '0' * 32,
      );
      final seen = <http.Request>[];
      final queue = await _fileStore();
      final controller = _buildController(
        client: client,
        prefs: prefs,
        queue: queue,
        seen: seen,
      );
      await _seedActiveClub(prefs);
      controller.setContext(
        const DistressFlightContext(signedIn: true, flightId: 'f1'),
      );
      await controller.refreshClubBinding();

      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: Scaffold(
            body: DistressButton(
              controller: controller,
              signedIn: true,
              onConfirmRaise: () async => const DistressRaiseResult.raised(),
            ),
          ),
        ),
      );

      final widget = tester.widget<DistressButton>(find.byType(DistressButton));
      expect(widget.holdDuration.inMilliseconds, 3000);

      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(FlightVisTestKeys.distressButton)),
      );
      await tester.pump(const Duration(milliseconds: 2900));
      expect(find.byKey(FlightVisTestKeys.distressConfirmRaise), findsNothing);
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(FlightVisTestKeys.distressConfirmRaise), findsNothing);

      final gesture2 = await tester.startGesture(
        tester.getCenter(find.byKey(FlightVisTestKeys.distressButton)),
      );
      await tester.pump(const Duration(milliseconds: 3100));
      await gesture2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(FlightVisTestKeys.distressConfirmDisclaimer), findsOneWidget);
      controller.dispose();
    });

    testWidgets('failure SnackBar uses scaffold messenger after sheet pop (L-129)',
        (tester) async {
      SharedPreferences.setMockInitialValues({
        PreferencesStore.distressDisclaimerAckKey: true,
      });
      final prefs = await PreferencesStore.open();
      await _seedActiveClub(prefs);
      final client = FlightVisClient(
        baseUrl: 'https://example.test',
        sessionId: 's',
        deviceToken: '0' * 32,
      );
      final queue = await _fileStore();
      final controller = _buildController(
        client: client,
        prefs: prefs,
        queue: queue,
        seen: [],
      );
      controller.setContext(
        const DistressFlightContext(signedIn: true, flightId: 'f1'),
      );
      await controller.refreshClubBinding();

      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: Scaffold(
            body: DistressButton(
              controller: controller,
              signedIn: true,
              onConfirmRaise: () async => const DistressRaiseResult.failed(
                DistressFailureReason.raiseNoClub,
              ),
            ),
          ),
        ),
      );

      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(FlightVisTestKeys.distressButton)),
      );
      await tester.pump(const Duration(milliseconds: 3100));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(FlightVisTestKeys.distressConfirmRaise));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.textContaining('No hay un club activo'),
        findsOneWidget,
      );
      controller.dispose();
    });
  });

  testWidgets('signed out shows reminder without 112 and posts nothing', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final client = FlightVisClient(baseUrl: 'https://example.test');
    final seen = <http.Request>[];
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: seen,
    );
    controller.setContext(const DistressFlightContext(signedIn: false));

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: DistressButton(
            controller: controller,
            signedIn: false,
            onConfirmRaise: () async => const DistressRaiseResult.raised(),
          ),
        ),
      ),
    );

    final disclaimer = tester.widget<Text>(
      find.byKey(FlightVisTestKeys.distressDisclaimerText),
    );
    expect(disclaimer.data, contains('133 Carabineros'));
    expect(disclaimer.data, isNot(contains('112')));
    expect(
      find.textContaining('No puedes avisar a tu club sin iniciar sesión.'),
      findsOneWidget,
    );

    await controller.raiseAlert(deviceTokenProvider: () async => null);
    expect(seen, isEmpty);
    controller.dispose();
  });

  test('raise payload includes fix, bounded track, appVersion', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    Map<String, dynamic>? postedBody;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '1' * 32,
      httpClient: http_testing.MockClient((request) async {
        postedBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    await _seedActiveClub(prefs);
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'fid'),
    );
    await controller.refreshClubBinding();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var i = 0; i < 650; i++) {
      controller.onFix(
        LocalFix(
          timeMs: now - (650 - i) * 1000,
          latitude: -33.0,
          longitude: -70.0,
          altitude: 1000,
        ),
      );
    }
    await controller.raiseAlert(deviceTokenProvider: () async => '1' * 32);
    await _drainWorker(controller);

    expect(postedBody, isNotNull);
    expect(postedBody!['action'], 'raise');
    expect(postedBody!['fix'], isMap);
    expect(postedBody!['clubId'], 'club-uuid-1');
    expect(postedBody!['appVersion'], isNotEmpty);
    final track = postedBody!['track'] as List<dynamic>;
    expect(track.length, lessThanOrEqualTo(600));
    expect(track.length, greaterThan(10));
    for (final row in track) {
      expect((row as List).length, 4);
    }
    controller.dispose();
  });

  test('cancel payload includes required fix and four-value track rows', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final posted = <Map<String, dynamic>>[];
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '7' * 32,
      httpClient: http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        posted.add(body);
        final action = body['action'];
        if (action == 'cancel') {
          return http.Response(
            jsonEncode({'alertId': 'a1', 'status': 'cancelled'}),
            200,
          );
        }
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    var ms = 3_000_000;
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
      sleep: (_) async {},
      clock: () {
        ms += 5_000;
        return DateTime.fromMillisecondsSinceEpoch(ms);
      },
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(
      LocalFix(timeMs: t0, latitude: -33, longitude: -70),
    );
    await controller.raiseAlert(deviceTokenProvider: () async => '7' * 32);
    await _drainWorker(controller);
    await controller.confirmCancelAlert(
      deviceTokenProvider: () async => '7' * 32,
    );
    for (var i = 0; i < 30; i++) {
      controller.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (posted.any((b) => b['action'] == 'cancel')) break;
    }
    final cancelBody = posted.cast<Map<String, dynamic>?>().firstWhere(
      (b) => b?['action'] == 'cancel',
      orElse: () => null,
    );
    expect(cancelBody, isNotNull);
    final cancelPayload = cancelBody!;
    expect(cancelPayload['fix'], isMap);
    expect(cancelPayload['clubId'], 'club-uuid-1');
    final track = cancelPayload['track'] as List<dynamic>? ?? const [];
    if (track.isNotEmpty) {
      expect((track.first as List).length, 4);
    }
    controller.dispose();
  });

  test('raise without any fix shows failure banner', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'e' * 32,
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final ok = await controller.raiseAlert(
      deviceTokenProvider: () async => 'e' * 32,
    );
    expect(ok.status, DistressRaiseStatus.failed);
    expect(controller.failureReasonCode, DistressFailureReason.raiseNoFix);
    controller.dispose();
  });

  test('raise blocked without active club membership', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '8' * 32,
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(
        signedIn: true,
        flightMode: 'personal',
        flightId: 'f',
      ),
    );
    controller.onFix(
      LocalFix(
        timeMs: DateTime.now().millisecondsSinceEpoch,
        latitude: -33,
        longitude: -70,
      ),
    );
    final ok = await controller.raiseAlert(
      deviceTokenProvider: () async => '8' * 32,
    );
    expect(ok.status, DistressRaiseStatus.failed);
    expect(controller.isActive, isFalse);
    expect(controller.showFailureBanner, isTrue);
    expect(controller.failureReasonCode, DistressFailureReason.raiseNoClub);
    controller.dispose();
  });

  test('400 permanent error shows failure banner with reason (H-12)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '9' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['action'] == 'raise') {
          return http.Response(jsonEncode({'error': 'invalid'}), 400);
        }
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'cancelled'}),
          200,
        );
      }),
    );
    final queue = await _fileStore();
    var ms = 2_000_000;
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
      sleep: (_) async {},
      clock: () {
        ms += 5_000;
        return DateTime.fromMillisecondsSinceEpoch(ms);
      },
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(
      LocalFix(timeMs: t0, latitude: -33, longitude: -70),
    );
    await controller.raiseAlert(deviceTokenProvider: () async => '9' * 32);
    await _kickUntil(controller, () => controller.showFailureBanner);
    expect(calls, 1);
    expect(controller.isActive, isFalse);
    expect(controller.showFailureBanner, isTrue);
    expect(controller.failureReasonCode, DistressFailureReason.raiseRejected);
    controller.dispose();
  });

  test('raise retries past 12 transient network failures (H-12)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'a' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        if (calls < 15) {
          return http.Response('offline', 503);
        }
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    final queue = await _fileStore();
    var ms = 1_000_000;
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
      sleep: (_) async {},
      clock: () {
        ms += 10_000;
        return DateTime.fromMillisecondsSinceEpoch(ms);
      },
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(
      LocalFix(timeMs: t0, latitude: -33, longitude: -70),
    );
    await controller.raiseAlert(deviceTokenProvider: () async => 'a' * 32);
    await _kickUntil(controller, () => calls >= 15);
    expect(calls, greaterThanOrEqualTo(15));
    expect(controller.isActive, isTrue);
    controller.dispose();
  });

  test('stale last-known fix still used for raise', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    Map<String, dynamic>? posted;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'b' * 32,
      httpClient: http_testing.MockClient((request) async {
        posted = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    final queue = await _fileStore();
    final oldMs = DateTime.now().millisecondsSinceEpoch - 10 * 60 * 1000;
    final buffer = DistressFixBuffer();
    buffer.addFix(
      LocalFix(timeMs: oldMs, latitude: -33.5, longitude: -70.5, altitude: 500),
    );
    final worker = DistressWorker(
      queue: queue,
      sleep: (_) async {},
      postDistress: (body, {deviceToken}) async {
        final response = await client.postMeDistress(body, deviceToken: deviceToken);
        return response;
      },
    );
    final controller = DistressController(
      client: client,
      prefs: prefs,
      queue: queue,
      worker: worker,
      accountId: 'acct-test',
      clubIdResolver: () async => 'club-uuid-1',
      fixBuffer: buffer,
      ownsWorker: true,
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final ok = await controller.raiseAlert(
      deviceTokenProvider: () async => 'b' * 32,
    );
    expect(ok.raised, isTrue);
    await _drainWorker(controller);
    expect(posted?['fix'], isMap);
    expect((posted!['fix'] as Map)['lat'], -33.5);
    controller.dispose();
  });

  test('peekReady prefers raise over cancel for same alert (M-43)', () async {
    final dir = _tempQueueDir();
    final q = FileDistressQueueStore(directoryProvider: () async => dir);
    const uuid = '550e8400-e29b-41d4-a716-446655440099';
    final fix = {
      'fix': {'t': 1, 'lat': -33.0, 'lon': -70.0, 'altM': null},
      'track': [],
      'appVersion': '1.7.0+10',
    };
    final raise = await q.allocate(
      alertUuid: uuid,
      action: DistressAction.raise,
      bodyJson: {...fix, 'action': 'raise', 'alertUuid': uuid},
      raiseMustAck: true,
      accountId: 'acct-test',
    );
    final cancel = await q.allocate(
      alertUuid: uuid,
      action: DistressAction.cancel,
      bodyJson: {...fix, 'action': 'cancel', 'alertUuid': uuid},
      accountId: 'acct-test',
    );
    await q.enqueue(raise);
    await q.enqueue(cancel);
    final head = await q.peekReady(
      nowMs: DateTime.now().millisecondsSinceEpoch,
      accountId: 'acct-test',
    );
    expect(head?.action, DistressAction.raise);
  });

  test('cancel before raise ack clears queue without sending (M-43)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final seen = <http.Request>[];
    var httpCalls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'c' * 32,
      httpClient: http_testing.MockClient((request) async {
        httpCalls++;
        return http.Response('unexpected', 500);
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: seen,
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(
      LocalFix(timeMs: t0, latitude: -33, longitude: -70),
    );
    await controller.raiseAlert(deviceTokenProvider: () async => 'c' * 32);
    expect(await queue.hasUnackedRaiseFor(controller.alertUuid!), isTrue);
    await controller.cancelAlert(
      deviceTokenProvider: () async => 'c' * 32,
    );
    expect(await queue.pendingCount(), 0);
    expect(controller.isActive, isFalse);
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (seen.isEmpty && httpCalls == 0) break;
    }
    expect(seen, isEmpty);
    expect(httpCalls, 0);
    controller.dispose();
  });

  testWidgets('failure banner visible after permanent raise error', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final client = FlightVisClient(baseUrl: 'https://example.test');
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    await controller.flushBootstrap();
    controller.showFailureForTest(DistressFailureReason.raiseRejected);

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: DistressFailureBanner(
            controller: controller,
            onDismiss: controller.dismissFailureBanner,
          ),
        ),
      ),
    );
    expect(find.byKey(FlightVisTestKeys.distressFailureBanner), findsOneWidget);
    expect(
      find.byKey(FlightVisTestKeys.distressFailureEmergencyLine),
      findsOneWidget,
    );
    expect(find.textContaining('133 Carabineros'), findsOneWidget);
    controller.dispose();
  });

  test('offline queue persists and sends when client succeeds', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '2' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        if (calls == 1) {
          return http.Response('offline', 503);
        }
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    final dir = _tempQueueDir();
    final queue1 = FileDistressQueueStore(directoryProvider: () async => dir);
    final sleeps = <Duration>[];
    final blockDrain = Completer<void>();
    final controller1 = _buildController(
      client: client,
      prefs: prefs,
      queue: queue1,
      seen: [],
      sleep: (d) async {
        sleeps.add(d);
        if (!blockDrain.isCompleted) {
          await blockDrain.future;
        }
      },
    );
    controller1.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller1.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller1.onFix(
      LocalFix(timeMs: t0, latitude: -33, longitude: -70),
    );
    await controller1.raiseAlert(deviceTokenProvider: () async => '2' * 32);
    for (var i = 0; i < 200; i++) {
      controller1.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (calls >= 1) break;
    }
    expect(calls, 1);
    expect(await queue1.pendingCount(), greaterThan(0));
    blockDrain.complete();
    controller1.dispose();

    final queue2 = FileDistressQueueStore(directoryProvider: () async => dir);
    expect(await queue2.pendingCount(), greaterThan(0));
    final controller2 = _buildController(
      client: client,
      prefs: prefs,
      queue: queue2,
      seen: [],
      sleep: (d) async => sleeps.add(d),
    );
    await _drainWorker(controller2);
    expect(calls, greaterThanOrEqualTo(2));
    expect(await queue2.pendingCount(), 0);
    controller2.dispose();
  });

  test('429 Retry-After delays retry', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '3' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        if (calls == 1) {
          return http.Response(
            'rate limited',
            429,
            headers: {'retry-after': '2'},
          );
        }
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active'}),
          200,
        );
      }),
    );
    final sleeps = <Duration>[];
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
      sleep: (d) async {
        sleeps.add(d);
        await Future<void>.delayed(Duration.zero);
      },
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(
      LocalFix(timeMs: t0, latitude: -33, longitude: -70),
    );
    await controller.raiseAlert(deviceTokenProvider: () async => '3' * 32);
    await _drainWorker(controller);
    expect(sleeps.any((d) => d.inSeconds >= 2), isTrue);
    controller.dispose();
  });

  test('server resolved status clears active alert', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '4' * 32,
      httpClient: http_testing.MockClient((request) async {
        return http.Response(
          jsonEncode({
            'alertId': 'a1',
            'status': 'resolved',
            'resolvedBy': 'Diego',
          }),
          200,
        );
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(
      LocalFix(timeMs: t0, latitude: -33, longitude: -70),
    );
    await controller.raiseAlert(deviceTokenProvider: () async => '4' * 32);
    await _drainWorker(controller);
    expect(controller.isActive, isFalse);
    expect(controller.resolvedBy, 'Diego');
    controller.dispose();
  });

  test('distress fix tap does not mutate unrelated counters', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final buffer = DistressFixBuffer();
    var recorderCount = 0;
    void onRecorderFix(LocalFix fix) {
      if (fix.hasValidCoordinates) recorderCount++;
    }

    final fix = LocalFix(timeMs: now, latitude: -33, longitude: -70);
    onRecorderFix(fix);
    buffer.addFix(fix);
    expect(recorderCount, 1);
    expect(buffer.fixCount, 1);
    buffer.addFix(
      LocalFix(timeMs: now + 1000, latitude: -33.1, longitude: -70.1),
    );
    expect(recorderCount, 1);
    expect(buffer.fixCount, 2);
  });

  test('cancel enqueues cancel action', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '6' * 32,
      httpClient: http_testing.MockClient((request) async {
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(
      LocalFix(timeMs: t0, latitude: -33, longitude: -70),
    );
    await controller.raiseAlert(deviceTokenProvider: () async => '6' * 32);
    await _drainWorker(controller);
    await controller.confirmCancelAlert(
      deviceTokenProvider: () async => '6' * 32,
    );
    final items = await queue.allItems();
    expect(items.any((i) => i.action == DistressAction.cancel), isTrue);
    controller.dispose();
  });

  test('403 body.error maps to specific failure codes (L-122)', () {
    expect(
      DistressFailureReason.fromPermanentError(
        FlightVisException(
          'no club',
          statusCode: 403,
          body: {'error': 'raise_no_club'},
        ),
      ),
      DistressFailureReason.raiseNoClub,
    );
    expect(
      DistressFailureReason.fromPermanentError(
        FlightVisException(
          'no membership',
          statusCode: 403,
          body: {'error': 'raise_no_membership'},
        ),
      ),
      DistressFailureReason.raiseNoMembership,
    );
    expect(
      DistressFailureReason.fromPermanentError(
        FlightVisException(
          'no recipients',
          statusCode: 403,
          body: {'error': 'raise_no_recipients'},
        ),
      ),
      DistressFailureReason.raiseNoRecipients,
    );
  });

  test('failed update does not stop active alert (H-13)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        final action =
            (jsonDecode(request.body) as Map<String, dynamic>)['action'];
        if (action == 'raise') {
          return http.Response(
            jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
            201,
          );
        }
        if (action == 'update') {
          return http.Response(jsonEncode({'error': 'invalid'}), 400);
        }
        return http.Response('ok', 200);
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
      sleep: (_) async {},
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    controller.onFix(
      LocalFix(timeMs: t0 + 1000, latitude: -33.1, longitude: -70.1),
    );
    await controller.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    await _drainWorker(controller);
    expect(controller.isActive, isTrue);
    final fixPayload = distressFixFromBuffer(controller.fixBufferForTest)!;
    final updateItem = await queue.allocate(
      alertUuid: controller.alertUuid!,
      action: DistressAction.update,
      bodyJson: {
        'action': 'update',
        'alertUuid': controller.alertUuid,
        'fix': fixPayload.toJson(),
        'track': [],
        'appVersion': '1.7.0+10',
      },
      accountId: 'acct-test',
    );
    await queue.enqueue(
      updateItem.copyWith(attempt: distressMaxSendAttempts),
    );
    controller.worker.kick();
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (!(await queue.allItems()).any((e) => e.action == DistressAction.update)) {
        break;
      }
    }
    expect(controller.isActive, isTrue);
    expect(controller.showFailureBanner, isFalse);
    expect(calls, greaterThanOrEqualTo(2));
    controller.dispose();
  });

  test('cancel retries past 12 transient failures (H-13)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'e' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        final action =
            (jsonDecode(request.body) as Map<String, dynamic>)['action'];
        if (action == 'raise') {
          return http.Response(
            jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
            201,
          );
        }
        if (action == 'cancel' && calls < 16) {
          return http.Response('offline', 503);
        }
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'cancelled'}),
          200,
        );
      }),
    );
    var ms = 1_000_000;
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
      sleep: (_) async {},
      clock: () {
        ms += 8_000;
        return DateTime.fromMillisecondsSinceEpoch(ms);
      },
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await controller.raiseAlert(deviceTokenProvider: () async => 'e' * 32);
    await _drainWorker(controller);
    await controller.cancelAlert(deviceTokenProvider: () async => 'e' * 32);
    for (var i = 0; i < 80; i++) {
      controller.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (!controller.isActive && await queue.pendingCount() == 0) break;
    }
    expect(calls, greaterThan(15));
    expect(controller.isActive, isFalse);
    controller.dispose();
  });

  test('cancel 404 counts as success (H-13)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'f' * 32,
      httpClient: http_testing.MockClient((request) async {
        final action =
            (jsonDecode(request.body) as Map<String, dynamic>)['action'];
        if (action == 'raise') {
          return http.Response(
            jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
            201,
          );
        }
        return http.Response(jsonEncode({'error': 'missing'}), 404);
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await controller.raiseAlert(deviceTokenProvider: () async => 'f' * 32);
    await _drainWorker(controller);
    await controller.cancelAlert(deviceTokenProvider: () async => 'f' * 32);
    await _drainWorker(controller);
    expect(controller.isActive, isFalse);
    expect(await queue.pendingCount(), 0);
    controller.dispose();
  });

  test('cancel during in-flight raise queues cancel (M-44)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final raiseGate = Completer<http.Response>();
    final posted = <String>[];
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'g' * 32,
      httpClient: http_testing.MockClient((request) async {
        final action =
            (jsonDecode(request.body) as Map<String, dynamic>)['action']
                as String;
        posted.add(action);
        if (action == 'raise') return raiseGate.future;
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'cancelled'}),
          200,
        );
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await controller.raiseAlert(deviceTokenProvider: () async => 'g' * 32);
    for (var i = 0; i < 200; i++) {
      if (await queue.raiseWasAttemptedFor(controller.alertUuid!)) break;
      controller.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(await queue.raiseWasAttemptedFor(controller.alertUuid!), isTrue);
    await controller.cancelAlert(deviceTokenProvider: () async => 'g' * 32);
    expect(
      (await queue.allItems()).any((i) => i.action == DistressAction.cancel),
      isTrue,
    );
    raiseGate.complete(
      http.Response(
        jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
        201,
      ),
    );
    await _drainWorker(controller);
    expect(posted, contains('cancel'));
    expect(controller.isActive, isFalse);
    controller.dispose();
  });

  test('cancel after raise timeout queues cancel (M-44)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'h' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        final action =
            (jsonDecode(request.body) as Map<String, dynamic>)['action'];
        if (action == 'raise' && calls == 1) {
          return http.Response('timeout', 503);
        }
        if (action == 'raise') {
          return http.Response(
            jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
            201,
          );
        }
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'cancelled'}),
          200,
        );
      }),
    );
    var ms = 5_000_000;
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
      sleep: (_) async {},
      clock: () {
        ms += 6_000;
        return DateTime.fromMillisecondsSinceEpoch(ms);
      },
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await controller.raiseAlert(deviceTokenProvider: () async => 'h' * 32);
    for (var i = 0; i < 300; i++) {
      if (calls >= 1 ||
          await queue.raiseWasAttemptedFor(controller.alertUuid!)) {
        break;
      }
      controller.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      calls >= 1 || await queue.raiseWasAttemptedFor(controller.alertUuid!),
      isTrue,
    );
    await controller.cancelAlert(deviceTokenProvider: () async => 'h' * 32);
    final items = await queue.allItems();
    expect(items.any((i) => i.action == DistressAction.cancel), isTrue);
    await _drainWorker(controller);
    expect(calls, greaterThanOrEqualTo(2));
    controller.dispose();
  });

  test('L-125 drops transient raise when cancel already queued', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    var calls = 0;
    final posted = <String>[];
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'j' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        final action =
            (jsonDecode(request.body) as Map<String, dynamic>)['action'];
        posted.add(action);
        if (action == 'raise' && calls <= 2) {
          return http.Response('offline', 503);
        }
        if (action == 'raise') {
          return http.Response(
            jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
            201,
          );
        }
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'cancelled'}),
          200,
        );
      }),
    );
    var ms = 2_000_000;
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
      sleep: (_) async {},
      clock: () {
        ms += 8_000;
        return DateTime.fromMillisecondsSinceEpoch(ms);
      },
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    final raised = await controller.raiseAlert(
      deviceTokenProvider: () async => 'j' * 32,
    );
    expect(raised.raised, isTrue);
    final uuid = controller.alertUuid;
    expect(uuid, isNotNull);
    for (var i = 0; i < 600; i++) {
      controller.worker.kick();
      if (calls >= 1 || await queue.raiseWasAttemptedFor(uuid!)) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      calls >= 1 || await queue.raiseWasAttemptedFor(uuid!),
      isTrue,
    );
    await controller.cancelAlert(deviceTokenProvider: () async => 'j' * 32);
    await _drainWorker(controller);
    final cancelIdx = posted.indexOf('cancel');
    expect(cancelIdx, greaterThanOrEqualTo(0));
    expect(
      posted.sublist(cancelIdx + 1).where((a) => a == 'raise'),
      isEmpty,
    );
    expect(posted, contains('cancel'));
    controller.dispose();
  });

  test('resumed alert cancel uses persisted last fix (L-123)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    const uuid = '650e8400-e29b-41d4-a716-446655440099';
    const fixT = 1_600_000_000_000;
    await prefs.setDistressActiveAlert(uuid: uuid, accountId: 'acct-test');
    await prefs.setDistressAlertAcknowledged(
      accountId: 'acct-test',
      alertUuid: uuid,
    );
    await prefs.setDistressLastFix(
      accountId: 'acct-test',
      fixJson: {'t': fixT, 'lat': -33.0, 'lon': -70.0, 'altM': 900},
    );
    Map<String, dynamic>? cancelBody;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'i' * 32,
      httpClient: http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['action'] == 'cancel') cancelBody = body;
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'cancelled'}),
          200,
        );
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.isActive, isTrue);
    await controller.cancelAlert(deviceTokenProvider: () async => 'i' * 32);
    await _drainWorker(controller);
    expect(cancelBody, isNotNull);
    final fixMap = cancelBody!['fix'] as Map<String, dynamic>;
    expect(fixMap['t'], fixT);
    expect(controller.isActive, isFalse);
    controller.dispose();
  });

  testWidgets('first-use disclaimer only once; confirm always shows it',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: '5' * 32,
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: DistressButton(
            controller: controller,
            signedIn: true,
            onConfirmRaise: () async => const DistressRaiseResult.raised(),
          ),
        ),
      ),
    );

    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(FlightVisTestKeys.distressButton)),
    );
    await tester.pump(const Duration(milliseconds: 3100));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(FlightVisTestKeys.distressFirstUseDisclaimer), findsOneWidget);
    await tester.tap(find.byKey(FlightVisTestKeys.distressFirstUseAck));
    await tester.pump(const Duration(milliseconds: 300));
    expect(prefs.distressDisclaimerAcknowledged(), isTrue);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(FlightVisTestKeys.distressConfirmDisclaimer), findsOneWidget);
    final confirm = tester.widget<Text>(
      find.byKey(FlightVisTestKeys.distressConfirmDisclaimer),
    );
    expect(confirm.data, isNot(contains('112')));
    controller.dispose();
  });

  test('queued raise survives controller restart; second SOS blocked (H-15)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final seen = <http.Request>[];
    var allowNetworkRaise = false;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'h' * 32,
      httpClient: http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['action'] == 'cancel') {
          return http.Response(
            jsonEncode({'alertId': body['alertUuid'], 'status': 'cancelled'}),
            200,
          );
        }
        if (!allowNetworkRaise) {
          return http.Response('offline', 503);
        }
        return http.Response(
          jsonEncode({
            'alertId': body['alertUuid'],
            'status': 'active',
            'created': true,
          }),
          201,
        );
      }),
    );
    final dir = _tempQueueDir();
    final queue1 = FileDistressQueueStore(directoryProvider: () async => dir);
    final c1 = _buildController(
      client: client,
      prefs: prefs,
      queue: queue1,
      seen: seen,
    );
    c1.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await c1.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    c1.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    expect(
      (await c1.raiseAlert(deviceTokenProvider: () async => 'h' * 32)).raised,
      isTrue,
    );
    final uuid = c1.alertUuid!;
    expect(c1.isActive, isTrue);
    expect(c1.sendStatus, DistressSendStatus.queued);
    await queue1.flushPendingWrites();
    expect(await queue1.pendingCount(), greaterThan(0));
    c1.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final queue2 = FileDistressQueueStore(directoryProvider: () async => dir);
    expect(await queue2.pendingCount(), greaterThan(0));
    final c2 = _buildController(
      client: client,
      prefs: prefs,
      queue: queue2,
      seen: seen,
    );
    c2.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await c2.flushBootstrap();
    for (var i = 0; i < 20 && !c2.isActive; i++) {
      await c2.reloadAppState();
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(c2.isActive, isTrue);
    expect(c2.alertUuid, uuid);
    expect(c2.sendStatus, DistressSendStatus.queued);
    expect(
      (await c2.raiseAlert(deviceTokenProvider: () async => 'h' * 32)).status,
      DistressRaiseStatus.existingAlert,
    );
    expect(prefs.distressActiveAlertUuid(), uuid);
    allowNetworkRaise = true;
    await c2.cancelAlert(deviceTokenProvider: () async => 'h' * 32);
    await _drainWorker(c2);
    expect(await queue2.pendingCount(), 0);
    expect(c2.isActive, isFalse);
    c2.dispose();
  });

  test('tryMarkRaiseDispatchStarted false when item removed (L-127)', () async {
    SharedPreferences.setMockInitialValues({});
    final queue = await _fileStore();
    const uuid = '650e8400-e29b-41d4-a716-4466554400aa';
    final item = await queue.allocate(
      alertUuid: uuid,
      action: DistressAction.raise,
      bodyJson: {'action': 'raise', 'alertUuid': uuid},
      raiseMustAck: true,
      accountId: 'acct-test',
    );
    await queue.enqueue(item);
    await queue.remove(item.id);
    expect(await queue.tryMarkRaiseDispatchStarted(item.id), isFalse);
  });

  test('worker skips POST when raise removed before dispatch (L-127)', () async {
    SharedPreferences.setMockInitialValues({});
    final queue = await _fileStore();
    var calls = 0;
    final worker = DistressWorker(
      queue: queue,
      sleep: (_) async {},
      accountIdProvider: () => 'acct-test',
      postDistress: (_, {deviceToken}) async {
        calls++;
        return DistressResponse(alertId: 'x', status: 'active');
      },
    );
    const uuid = '650e8400-e29b-41d4-a716-4466554400ab';
    final item = await queue.allocate(
      alertUuid: uuid,
      action: DistressAction.raise,
      bodyJson: {'action': 'raise', 'alertUuid': uuid},
      raiseMustAck: true,
      accountId: 'acct-test',
    );
    await queue.enqueue(item);
    await queue.remove(item.id);
    worker.kick();
    await worker.awaitIdle();
    expect(calls, 0);
  });

  test('stale saved alert uuid cleared before new raise (H-16)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    const staleUuid = '650e8400-e29b-41d4-a716-4466554400ff';
    await prefs.setDistressActiveAlert(uuid: staleUuid, accountId: 'acct-test');
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 's' * 32,
      httpClient: http_testing.MockClient((request) async {
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    final result = await controller.raiseAlert(
      deviceTokenProvider: () async => 's' * 32,
    );
    expect(result.raised, isTrue);
    expect(controller.alertUuid, isNot(staleUuid));
    expect(prefs.distressActiveAlertUuid(), controller.alertUuid);
    await controller.worker.awaitIdle();
    controller.dispose();
  });

  test('raise during pending cancel keeps old cancel queued (H-16)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'z' * 32,
      httpClient: http_testing.MockClient((request) async {
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    await controller.flushBootstrap();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    controller.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await controller.raiseAlert(deviceTokenProvider: () async => 'z' * 32);
    final oldUuid = controller.alertUuid!;
    await _drainWorker(controller);
    await prefs.setDistressAlertAcknowledged(
      accountId: 'acct-test',
      alertUuid: oldUuid,
    );
    await controller.reloadAppState();
    await controller.cancelAlert(deviceTokenProvider: () async => 'z' * 32);
    expect(controller.isCancelling, isTrue);
    expect(controller.isActive, isFalse);
    final second = await controller.raiseAlert(
      deviceTokenProvider: () async => 'z' * 32,
    );
    expect(second.raised, isTrue);
    expect(controller.isActive, isTrue);
    expect(controller.isCancelling, isFalse);
    expect(controller.alertUuid, isNot(oldUuid));
    final items = await queue.allItems();
    expect(
      items.any(
        (i) => i.alertUuid == oldUuid && i.action == DistressAction.cancel,
      ),
      isTrue,
    );
    expect(
      items.any(
        (i) =>
            i.alertUuid == controller.alertUuid &&
            i.action == DistressAction.raise,
      ),
      isTrue,
    );
    await controller.worker.awaitIdle();
    controller.dispose();
  });

  testWidgets('cancelling banner shows Cancelando while cancel queued (H-16)',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final client = FlightVisClient(baseUrl: 'https://example.test');
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    await controller.flushBootstrap();
    controller.setCancellingForTest(true);

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: controller,
            builder: (context, _) =>
                DistressCancellingBanner(controller: controller),
          ),
        ),
      ),
    );
    expect(find.byKey(FlightVisTestKeys.distressCancellingBanner), findsOneWidget);
    expect(find.text('Cancelando…'), findsOneWidget);
    controller.dispose();
  });

  test('second SOS returns existingAlert while alert queued (H-16)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedActiveClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'z' * 32,
      httpClient: http_testing.MockClient((request) async {
        return http.Response(
          jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
          201,
        );
      }),
    );
    final queue = await _fileStore();
    final controller = _buildController(
      client: client,
      prefs: prefs,
      queue: queue,
      seen: [],
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f'),
    );
    await controller.refreshClubBinding();
    await controller.flushBootstrap();
    controller.onFix(
      LocalFix(
        timeMs: DateTime.now().millisecondsSinceEpoch,
        latitude: -33,
        longitude: -70,
      ),
    );
    expect(
      (await controller.raiseAlert(deviceTokenProvider: () async => 'z' * 32))
          .raised,
      isTrue,
    );
    await controller.worker.awaitIdle();
    final again = await controller.raiseAlert(
      deviceTokenProvider: () async => 'z' * 32,
    );
    expect(again.status, DistressRaiseStatus.existingAlert);
    expect(controller.isActive, isTrue);
    await controller.worker.awaitIdle();
    controller.dispose();
  });
}