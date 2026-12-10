import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flight_vis/l10n/app_localizations.dart';
import 'package:flight_vis/screens/update_screen.dart';
import 'package:flight_vis/services/app_update.dart';
import 'package:flight_vis/services/apk_installer.dart';

class _FakeService implements AppUpdateService {
  _FakeService({
    required this.origin,
    required this.metadataUrl,
    this.release,
    this.downloadFile,
    this.fetchError,
    this.downloadError,
  });

  @override
  final Uri origin;
  @override
  final Uri metadataUrl;
  @override
  final Duration requestTimeout = const Duration(seconds: 20);
  @override
  final int maxApkBytes = 300 * 1024 * 1024;
  final AppRelease? release;
  final File? downloadFile;
  final AppUpdateException? fetchError;
  final AppUpdateException? downloadError;

  @override
  Future<AppRelease> fetchRelease() async {
    if (fetchError != null) {
      throw fetchError!;
    }
    return release!;
  }

  @override
  Future<File> downloadAndVerify(
    AppRelease release, {
    void Function(int received, int? total)? onProgress,
    UpdateCancelToken? cancelToken,
  }) async {
    if (downloadError != null) {
      throw downloadError!;
    }
    return downloadFile!;
  }

  @override
  void close() {}
}

class _FakeInstaller implements ApkInstaller {
  _FakeInstaller({
    this.canInstall = true,
  });

  bool canInstall;
  bool installCalled = false;
  bool openSettingsCalled = false;

  @override
  Future<bool> canRequestPackageInstalls() async => canInstall;

  @override
  Future<void> openUnknownSourcesSettings() async {
    openSettingsCalled = true;
  }

  @override
  Future<void> installApk(String path, {required int expectedVersionCode}) async {
    installCalled = true;
  }
}

void main() {
  testWidgets('UpdateScreen shows installed version', (tester) async {
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
    );
    final installer = _FakeInstaller();
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.textContaining('1.7.2'), findsOneWidget);
    expect(find.textContaining('12'), findsOneWidget);
  });

  testWidgets('UpdateScreen shows up-to-date message when version is same', (tester) async {
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
      release: AppRelease(
        available: true,
        version: '1.7.2',
        versionCode: 12,
        apkUrl: Uri.parse('https://flight.heavenly.cl/releases/1.7.2.apk'),
        sha256: 'abc123',
      ),
    );
    final installer = _FakeInstaller();
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.check));
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(tester.element(find.byType(UpdateScreen)))!;
    expect(find.text(l10n.updateUpToDate), findsOneWidget);
    expect(find.byKey(UpdateScreenKeys.updateNow), findsNothing);
  });

  testWidgets('UpdateScreen shows update card when version is newer', (tester) async {
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
      release: AppRelease(
        available: true,
        version: '1.7.3',
        versionCode: 13,
        apkUrl: Uri.parse('https://flight.heavenly.cl/releases/1.7.3.apk'),
        sha256: 'abc123',
      ),
    );
    final installer = _FakeInstaller();
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.check));
    await tester.pumpAndSettle();

    expect(find.byKey(UpdateScreenKeys.downloadApk), findsOneWidget);
    expect(find.byKey(UpdateScreenKeys.updateNow), findsOneWidget);
  });

  testWidgets('UpdateScreen calls openUrl when downloadApk is tapped', (tester) async {
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
      release: AppRelease(
        available: true,
        version: '1.7.3',
        versionCode: 13,
        apkUrl: Uri.parse('https://flight.heavenly.cl/releases/1.7.3.apk'),
        sha256: 'abc123',
      ),
    );
    final installer = _FakeInstaller();
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.check));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.downloadApk));
    await tester.pumpAndSettle();

    expect(opened, [Uri.parse('https://flight.heavenly.cl/releases/1.7.3.apk')]);
  });

  testWidgets('UpdateScreen calls downloadAndVerify and installApk when updateNow is tapped', (tester) async {
    final file = File('${Directory.systemTemp.path}/test.apk');
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
      release: AppRelease(
        available: true,
        version: '1.7.3',
        versionCode: 13,
        apkUrl: Uri.parse('https://flight.heavenly.cl/releases/1.7.3.apk'),
        sha256: 'abc123',
      ),
      downloadFile: file,
    );
    final installer = _FakeInstaller();
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.check));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.updateNow));
    await tester.pumpAndSettle();

    expect(installer.installCalled, true);
  });

  testWidgets('UpdateScreen shows checksum failure when downloadAndVerify throws sha256Mismatch', (tester) async {
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
      release: AppRelease(
        available: true,
        version: '1.7.3',
        versionCode: 13,
        apkUrl: Uri.parse('https://flight.heavenly.cl/releases/1.7.3.apk'),
        sha256: 'abc123',
      ),
      downloadError: const AppUpdateException(AppUpdateFailure.sha256Mismatch),
    );
    final installer = _FakeInstaller();
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.check));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.updateNow));
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(tester.element(find.byType(UpdateScreen)))!;
    expect(find.text(l10n.updateErrorChecksum), findsOneWidget);
  });

  testWidgets('UpdateScreen shows dialog when canInstall is false', (tester) async {
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
      release: AppRelease(
        available: true,
        version: '1.7.3',
        versionCode: 13,
        apkUrl: Uri.parse('https://flight.heavenly.cl/releases/1.7.3.apk'),
        sha256: 'abc123',
      ),
    );
    final installer = _FakeInstaller(canInstall: false);
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.check));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.updateNow));
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(tester.element(find.byType(UpdateScreen)))!;
    expect(find.text(l10n.updatePermissionDialogTitle), findsOneWidget);
    expect(find.text(l10n.updatePermissionDialogBody), findsOneWidget);

    await tester.tap(find.text(l10n.updatePermissionOpenSettings));
    await tester.pumpAndSettle();

    expect(installer.openSettingsCalled, true);
  });

  testWidgets('UpdateScreen disables updateNow when sha256 is null', (tester) async {
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
      release: AppRelease(
        available: true,
        version: '1.7.3',
        versionCode: 13,
        apkUrl: Uri.parse('https://flight.heavenly.cl/releases/1.7.3.apk'),
      ),
    );
    final installer = _FakeInstaller();
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.check));
    await tester.pumpAndSettle();

    final updateNowButton = tester.widget<FilledButton>(find.byKey(UpdateScreenKeys.updateNow));
    expect(updateNowButton.onPressed, isNull);

    final l10n = AppLocalizations.of(tester.element(find.byType(UpdateScreen)))!;
    expect(find.text(l10n.updateNoChecksumHelper), findsOneWidget);
  });

  testWidgets('UpdateScreen shows offline error when fetchRelease throws offline', (tester) async {
    final service = _FakeService(
      origin: Uri.parse('https://flight.heavenly.cl'),
      metadataUrl: Uri.parse('https://flight.heavenly.cl/releases.json'),
      fetchError: const AppUpdateException(AppUpdateFailure.offline),
    );
    final installer = _FakeInstaller();
    final opened = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: UpdateScreen(
          baseUrl: 'https://flight.heavenly.cl',
          service: service,
          installer: installer,
          installedVersionLoader: () async => (version: '1.7.2', buildNumber: '12'),
          openUrl: (u) async {
            opened.add(u);
            return true;
          },
        ),
      ),
    );

    await tester.pumpAndSettle();

    await tester.tap(find.byKey(UpdateScreenKeys.check));
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(tester.element(find.byType(UpdateScreen)))!;
    expect(find.text(l10n.updateErrorOffline), findsOneWidget);
  });
}
