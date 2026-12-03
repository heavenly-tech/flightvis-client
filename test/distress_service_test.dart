import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/api/distress_types.dart';
import 'package:flight_vis/services/distress_controller.dart';
import 'package:flight_vis/services/distress_payload.dart';
import 'package:flight_vis/services/distress_failure_reason.dart';
import 'package:flight_vis/services/distress_service.dart';
import 'package:flight_vis/storage/distress_queue_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';

class _MemSecure extends SecureStore {
  @override
  Future<String?> readDeviceToken() async => 'd' * 32;
  @override
  Future<String?> readSessionId() async => 'sess';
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

Future<void> _seedClub(PreferencesStore prefs) async {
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
  final dir = Directory.systemTemp.createTempSync('distress_svc_');
  return FileDistressQueueStore(directoryProvider: () async => dir);
}

Future<void> _drainService(DistressService service, {int rounds = 80}) async {
  for (var i = 0; i < rounds; i++) {
    service.worker.kick();
    await service.worker.awaitIdle();
    if (await service.queue.pendingCount() == 0) return;
  }
}

Future<void> _awaitPersistedRaiseFailure({
  required DistressService service,
  required PreferencesStore prefs,
  required String accountId,
  required String failureCode,
}) async {
  for (var i = 0; i < 80; i++) {
    service.worker.kick();
    await service.worker.awaitIdle();
    if (prefs.distressSavedFailureForAccount(accountId) == failureCode &&
        prefs.distressActiveAlertUuid() == null) {
      return;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('permanent raise failure without UI shows banner later (H-14)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        return http.Response(jsonEncode({'error': 'raise_no_membership'}), 403);
      }),
    );
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    final service = DistressService(
      repo: repo,
      queue: queue,
      workerSleep: (_) async {},
    );
    final c1 = service.createController();
    c1.setContext(const DistressFlightContext(signedIn: true, flightId: 'f'));
    await c1.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    c1.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await c1.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    c1.dispose();
    await _awaitPersistedRaiseFailure(
      service: service,
      prefs: prefs,
      accountId: 'acct-test',
      failureCode: DistressFailureReason.raiseNoMembership,
    );
    expect(prefs.distressActiveAlertUuid(), isNull);
    expect(
      prefs.distressSavedFailureForAccount('acct-test'),
      DistressFailureReason.raiseNoMembership,
    );
    final c2 = service.createController();
    await c2.reloadAppState();
    expect(c2.showFailureBanner, isTrue);
    expect(c2.isActive, isFalse);
    c2.dispose();
  });

  test('cancel ack without screen clears persisted alert (H-14)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['action'] == 'raise') {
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
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    final service = DistressService(repo: repo, queue: queue);
    final c1 = service.createController();
    c1.setContext(const DistressFlightContext(signedIn: true, flightId: 'f'));
    await c1.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    c1.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await c1.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    for (var i = 0; i < 60; i++) {
      service.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (prefs.distressAlertAcknowledgedFor('acct-test', c1.alertUuid!)) break;
    }
    await c1.cancelAlert(deviceTokenProvider: () async => 'd' * 32);
    c1.dispose();
    for (var i = 0; i < 80; i++) {
      service.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (prefs.distressActiveAlertUuid() == null) break;
    }
    expect(prefs.distressActiveAlertUuid(), isNull);
    final c2 = service.createController();
    await c2.reloadAppState();
    expect(c2.isActive, isFalse);
    expect(c2.isCancelling, isFalse);
    c2.dispose();
  });

  test('401 on update sets session warning, alert stays active (M-45)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['action'] == 'raise') {
          return http.Response(
            jsonEncode({'alertId': 'a1', 'status': 'active', 'created': true}),
            201,
          );
        }
        if (body['action'] == 'update') {
          return http.Response(jsonEncode({'error': 'session'}), 401);
        }
        return http.Response('ok', 200);
      }),
    );
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    final service = DistressService(repo: repo, queue: queue);
    final controller = service.createController();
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
    for (var i = 0; i < 60; i++) {
      service.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (prefs.distressAlertAcknowledgedFor('acct-test', controller.alertUuid!)) {
        break;
      }
    }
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
    await queue.enqueue(updateItem);
    for (var i = 0; i < 80; i++) {
      service.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await service.worker.awaitIdle();
      if (controller.showSessionWarning) break;
    }
    expect(controller.isActive, isTrue);
    expect(controller.showSessionWarning, isTrue);
    expect(calls, greaterThanOrEqualTo(2));
    controller.dispose();
  });

  test('without signed-in account worker sends nothing (M-46)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        calls++;
        return http.Response('ok', 200);
      }),
    );
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    final service = DistressService(repo: repo, queue: queue);
    const uuid = '650e8400-e29b-41d4-a716-4466554400ac';
    final item = await queue.allocate(
      alertUuid: uuid,
      action: DistressAction.raise,
      bodyJson: {'action': 'raise', 'alertUuid': uuid},
      raiseMustAck: true,
      accountId: 'acct-test',
    );
    await queue.enqueue(item);
    await prefs.setCachedAccountProfile(null);
    service.ensureStarted();
    for (var i = 0; i < 30; i++) {
      service.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(calls, 0);
    expect(await queue.pendingCount(), 1);
  });

  test('account B login does not show or send account A distress (M-46)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        return http.Response('offline', 503);
      }),
    );
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    final service = DistressService(repo: repo, queue: queue);
    final c1 = service.createController();
    c1.setContext(const DistressFlightContext(signedIn: true, flightId: 'f'));
    await c1.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    c1.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await c1.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    expect(await queue.pendingCount(), greaterThan(0));
    c1.dispose();
    await prefs.setCachedAccountProfile(null);
    await prefs.setLastSignedInAccountId('acct-test');
    await prefs.setCachedAccountProfile(
      AccountProfile(
        id: 'acct-b',
        email: 'b@test.com',
        emailVerified: true,
        activeMembershipId: 'mem-b',
        memberships: const [
          AccountMembership(
            id: 'mem-b',
            clubId: 'club-uuid-1',
            slug: 'demo',
            name: 'Demo',
            role: 'pilot',
            status: 'active',
          ),
        ],
      ),
    );
    await prefs.setLastSignedInAccountId('acct-b');
    await service.onDifferentAccountSignedIn('acct-b');
    expect(await queue.pendingCount(), 0);
    expect(prefs.distressActiveAlertUuid(), isNull);
    final c2 = service.createController();
    await c2.reloadAppState();
    expect(c2.isActive, isFalse);
    c2.dispose();
  });

  test('same account relogin resumes queued raise (M-45)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        return http.Response('offline', 503);
      }),
    );
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    final service = DistressService(repo: repo, queue: queue);
    final c1 = service.createController();
    c1.setContext(const DistressFlightContext(signedIn: true, flightId: 'f'));
    await c1.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    c1.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await c1.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    final uuid = c1.alertUuid!;
    c1.dispose();
    await prefs.setCachedAccountProfile(null);
    await _seedClub(prefs);
    final c2 = service.createController();
    await c2.reloadAppState();
    expect(c2.isActive, isTrue);
    expect(c2.alertUuid, uuid);
    expect(c2.sendStatus, DistressSendStatus.queued);
    c2.dispose();
  });

  test('stale cancel terminal ack keeps newer SOS active (H-17 cancel first)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['action'] == 'cancel') {
          return http.Response(
            jsonEncode({
              'alertId': body['alertUuid'],
              'status': 'cancelled',
            }),
            200,
          );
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
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    final service = DistressService(repo: repo, queue: queue);
    final c = service.createController();
    c.setContext(const DistressFlightContext(signedIn: true, flightId: 'f'));
    await c.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    c.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await c.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    final oldUuid = c.alertUuid!;
    await _drainService(service);
    await c.cancelAlert(deviceTokenProvider: () async => 'd' * 32);
    expect(c.isCancelling, isTrue);
    final second = await c.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    expect(second.raised, isTrue);
    final newUuid = c.alertUuid!;
    expect(newUuid, isNot(oldUuid));
    expect(prefs.distressActiveAlertUuid(), newUuid);
    await _drainService(service);
    await c.reloadAppState();
    expect(c.isActive, isTrue);
    expect(c.alertUuid, newUuid);
    expect(prefs.distressActiveAlertUuid(), newUuid);
    await c.cancelAlert(deviceTokenProvider: () async => 'd' * 32);
    expect(c.isCancelling, isTrue);
    c.dispose();
  });

  test('new raise 201 before stale cancel ack keeps new SOS (H-17 raise first)',
      () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    var delayStaleCancel = true;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
      httpClient: http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['action'] == 'cancel' && delayStaleCancel) {
          return http.Response('offline', 503);
        }
        if (body['action'] == 'cancel') {
          return http.Response(
            jsonEncode({
              'alertId': body['alertUuid'],
              'status': 'cancelled',
            }),
            200,
          );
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
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    final service = DistressService(
      repo: repo,
      queue: queue,
      workerSleep: (_) async {},
    );
    final c = service.createController();
    c.setContext(const DistressFlightContext(signedIn: true, flightId: 'f'));
    await c.refreshClubBinding();
    final t0 = DateTime.now().millisecondsSinceEpoch;
    c.onFix(LocalFix(timeMs: t0, latitude: -33, longitude: -70));
    await c.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    final oldUuid = c.alertUuid!;
    await _drainService(service);
    await c.cancelAlert(deviceTokenProvider: () async => 'd' * 32);
    await c.raiseAlert(deviceTokenProvider: () async => 'd' * 32);
    final newUuid = c.alertUuid!;
    expect(newUuid, isNot(oldUuid));
    for (var i = 0; i < 80; i++) {
      service.worker.kick();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (prefs.distressAlertAcknowledgedFor('acct-test', newUuid)) break;
    }
    expect(
      prefs.distressAlertAcknowledgedFor('acct-test', newUuid),
      isTrue,
    );
    expect(c.isActive, isTrue);
    delayStaleCancel = false;
    await _drainService(service);
    expect(prefs.distressActiveAlertUuid(), newUuid);
    await c.reloadAppState();
    expect(c.isActive, isTrue);
    expect(c.alertUuid, newUuid);
    c.dispose();
  });

  test('club pilot id does not purge account distress queue (M-47)', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await _seedClub(prefs);
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 'sess',
      deviceToken: 'd' * 32,
    );
    final repo = AppRepository(
      secure: _MemSecure(),
      prefs: prefs,
      client: client,
    );
    final queue = await _fileStore();
    const uuid = '650e8400-e29b-41d4-a716-4466554400ad';
    final item = await queue.allocate(
      alertUuid: uuid,
      action: DistressAction.raise,
      bodyJson: {'action': 'raise', 'alertUuid': uuid},
      raiseMustAck: true,
      accountId: 'acct-test',
    );
    await queue.enqueue(item);
    await prefs.setDistressActiveAlert(uuid: uuid, accountId: 'acct-test');
    await prefs.setCachedPilotProfile(
      PilotProfile(
        id: 'pilot-club-1',
        name: 'Club Pilot',
        email: 'p@club.test',
        status: 'active',
        role: 'pilot',
      ),
    );
    await repo.clearPersonalDeviceTokenIfAccountChanged('pilot-club-1');
    expect(await queue.pendingCount(), 1);
    expect(prefs.distressActiveAlertUuid(), uuid);
  });
}