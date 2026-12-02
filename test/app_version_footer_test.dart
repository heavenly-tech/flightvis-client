import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/screens/home_hub_screen.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';

class _MemorySecure extends SecureStore {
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

  testWidgets('home screen footer shows runtime version once it loads', (
    tester,
  ) async {
    PackageInfo.setMockInitialValues(
      appName: 'flight_vis',
      packageName: 'cl.heavenly.flightvis',
      version: '1.7.0',
      buildNumber: '10',
      buildSignature: '',
    );
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final repo = AppRepository(
      secure: _MemorySecure(),
      prefs: prefs,
      client: FlightVisClient(baseUrl: prefs.baseUrl()),
    );

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: HomeHubScreen(
          autoStartDistress: false,
          repo: repo,
          onStartFlight: (_, _) {},
          onRequestLogin: () {},
          onLogout: () {},
          localFlightStore: InMemoryLocalFlightStore(),
        ),
      ),
    );

    expect(find.text('v1.7.0 (10)'), findsNothing);
    expect(find.byKey(FlightVisTestKeys.hubVersionFooter), findsNothing);

    await tester.pump();

    expect(find.text('v1.7.0 (10)'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(FlightVisTestKeys.hub),
        matching: find.byKey(FlightVisTestKeys.hubVersionFooter),
      ),
      findsOneWidget,
    );

    final listBottom = tester.getBottomLeft(find.byType(ListView)).dy;
    final footerTop =
        tester.getTopLeft(find.byKey(FlightVisTestKeys.hubVersionFooter)).dy;
    expect(footerTop, greaterThanOrEqualTo(listBottom));
    expect(find.text('Mis vuelos'), findsOneWidget);
  });
}
