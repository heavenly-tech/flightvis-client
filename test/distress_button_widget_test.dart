import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/services/distress_club_resolver.dart';
import 'package:flight_vis/services/distress_controller.dart';
import 'package:flight_vis/services/distress_worker.dart';
import 'package:flight_vis/storage/distress_queue_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/widgets/distress_button.dart';

Directory _tempQueueDir() {
  final d = Directory.systemTemp.createTempSync('distress_q_');
  return d;
}

Future<FileDistressQueueStore> _fileStore() async {
  final dir = _tempQueueDir();
  return FileDistressQueueStore(directoryProvider: () async => dir);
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

DistressController _buildController({
  required FlightVisClient client,
  required PreferencesStore prefs,
  required DistressQueueStore queue,
}) {
  final worker = DistressWorker(
    queue: queue,
    sleep: (_) async {},
    accountIdProvider: () =>
        prefs.cachedAccountProfile()?.id ?? 'acct-test',
    postDistress: (body, {deviceToken}) async =>
        client.postMeDistress(body, deviceToken: deviceToken),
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

Future<void> _settleWithoutAnimation(WidgetTester tester) async {
  await tester.pumpAndSettle();
  for (var i = 0; i < 50; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    if (!tester.binding.hasScheduledFrame) break;
  }
  expect(tester.binding.hasScheduledFrame, isFalse);
}

void main() {
  testWidgets('idle SOS has no progress animation and tap target >= 48dp',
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
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f1'),
    );
    await controller.refreshClubBinding();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: DistressButton(
            controller: controller,
            signedIn: true,
            layout: DistressButtonLayout.mapOverlay,
            onConfirmRaise: () async => const DistressRaiseResult.raised(),
          ),
        ),
      ),
    );
    await _settleWithoutAnimation(tester);

    expect(find.byKey(FlightVisTestKeys.distressHoldProgress), findsNothing);
    expect(find.byKey(FlightVisTestKeys.distressSosLabel), findsOneWidget);
    expect(find.text('SOS'), findsOneWidget);

    final box = tester.getSize(find.byKey(FlightVisTestKeys.distressButton));
    expect(box.width, greaterThanOrEqualTo(48));
    expect(box.height, greaterThanOrEqualTo(48));

    final handle = tester.ensureSemantics();
    final semantics = tester.getSemantics(
      find.byKey(FlightVisTestKeys.distressButton),
    );
    expect(
      semantics.label,
      'SOS de emergencia. Mantén presionado 3 s para alertar a tu club.',
    );
    handle.dispose();
  });

  testWidgets('hold shows progress ring without pumpAndSettle timeout',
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
    );
    controller.setContext(
      const DistressFlightContext(signedIn: true, flightId: 'f1'),
    );
    await controller.refreshClubBinding();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: DistressButton(
            controller: controller,
            signedIn: true,
            layout: DistressButtonLayout.mapOverlay,
            onConfirmRaise: () async => const DistressRaiseResult.raised(),
          ),
        ),
      ),
    );
    await tester.pump();

    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(FlightVisTestKeys.distressButton)),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(FlightVisTestKeys.distressHoldProgress), findsOneWidget);
    final progress = tester.widget<CircularProgressIndicator>(
      find.byKey(FlightVisTestKeys.distressHoldProgress),
    );
    expect(progress.value, isNotNull);
    await gesture.up();
    await tester.pump();
    expect(find.byKey(FlightVisTestKeys.distressHoldProgress), findsNothing);
  });
}