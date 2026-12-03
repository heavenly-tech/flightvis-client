import 'dart:io';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/screens/local_flights_list_screen.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/services/local_gpx_export.dart';
import 'package:flight_vis/services/stored_track.dart';
import 'package:flight_vis/storage/gpx_flight_codec.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/fake_tile_provider.dart';
import 'helpers/sample_local_flight.dart';

/// Synthetic only. Not a recorded flight.
const int _startMs = 1700000000000;
const int _pointMs = 1700000000123;

LocalFix _point() => const LocalFix(
  timeMs: _pointMs,
  latitude: 1.25,
  longitude: 2.5,
  altitude: 320.5,
  speed: 12.25,
  bearing: 90.5,
);

LocalFlight _flight({
  String id = 'synthetic-1',
  String? tail = 'CC-TST',
  List<LocalFix>? fixes,
  String? serverFlightId,
  LocalFlightCloudSyncState sync = LocalFlightCloudSyncState.localOnly,
}) {
  return LocalFlight(
    id: id,
    flightUuid: '11111111-1111-4111-8111-111111111111',
    startedAtMs: _startMs,
    endedAtMs: _startMs + 60000,
    tail: tail,
    fixes: fixes ?? [_point()],
    serverFlightId: serverFlightId,
    uploaded: sync == LocalFlightCloudSyncState.cloudSaved,
    cloudSyncState: sync,
  );
}

/// Foreign GPX, not produced by [GpxFlightCodec]. Timestamps stay as written.
const String _importedGpx = '''<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="synthetic-import" xmlns="http://www.topografix.com/GPX/1/1">
  <trk><name>importado</name><trkseg>
    <trkpt lat="1.25" lon="2.5"><ele>320.5</ele><time>2020-01-02T03:04:05.006Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';

class _FixedXmlStore extends InMemoryLocalFlightStore {
  _FixedXmlStore(this.xml, {super.initial});

  final String? xml;

  @override
  Future<String?> readGpxXml(String id, {String? bucket}) async => xml;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GPX 1.1 export serialization', () {
    test('round-trip keeps UTC timestamps, elevation, speed, and bearing', () {
      final flight = _flight();
      final xml = GpxFlightCodec.encode(flight);
      expect(xml, contains('version="1.1"'));
      expect(xml, contains('xmlns="${GpxFlightCodec.gpxNs}"'));
      expect(xml, contains('xmlns:xsi="${GpxFlightCodec.xsiNs}"'));
      expect(
        xml,
        contains(
          'xsi:schemaLocation="${GpxFlightCodec.gpxNs} ${GpxFlightCodec.gpxSchema}"',
        ),
      );
      expect(xml, contains('<time>2023-11-14T22:13:20.000Z</time>'));
      expect(xml, contains('<time>2023-11-14T22:13:20.123Z</time>'));
      expect(xml, contains('<ele>320.5</ele>'));
      expect(xml, isNot(contains('e+')));
      expect(xml, isNot(contains('e-')));

      final decoded = GpxFlightCodec.decode(xml).flight!;
      final fix = decoded.fixes.single;
      expect(fix.timeMs, _pointMs);
      expect(fix.latitude, 1.25);
      expect(fix.longitude, 2.5);
      expect(fix.altitude, 320.5);
      expect(fix.speed, 12.25);
      expect(fix.bearing, 90.5);
      expect(decoded.startedAtMs, _startMs);

      final again = GpxFlightCodec.encode(decoded);
      final twice = GpxFlightCodec.decode(again).flight!;
      expect(twice.fixes.single.timeMs, _pointMs);
      expect(twice.fixes.single.altitude, 320.5);
    });

    test(
      'validates against the GPX 1.1 schema when xmllint is installed',
      () async {
        final which = await Process.run('which', ['xmllint']);
        if (which.exitCode != 0) {
          markTestSkipped('xmllint not installed');
          return;
        }
        final xsd = File('test/fixtures/gpx.xsd');
        expect(xsd.existsSync(), isTrue);
        final dir = await Directory.systemTemp.createTemp('gpx-xsd');
        addTearDown(() => dir.delete(recursive: true));
        final sample = File('${dir.path}/synthetic.gpx');
        await sample.writeAsString(GpxFlightCodec.encode(_flight()));
        final result = await Process.run('xmllint', [
          '--nonet',
          '--noout',
          '--schema',
          xsd.path,
          sample.path,
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
    );
  });

  group('export file name', () {
    test(
      'uses local civil time, keeps a safe registration, and falls back',
      () {
        final shifted = GpxFlightCodec.exportFileNameFor(
          startedAtMs: _startMs,
          callsignOrRegistration: 'CC-TST',
          localTime: (_) => DateTime.utc(2023, 11, 14, 19, 13),
        );
        expect(shifted, '2023-11-14_1913_CC-TST.gpx');

        final local = DateTime.fromMillisecondsSinceEpoch(_startMs);
        String two(int v) => v.toString().padLeft(2, '0');
        expect(
          GpxFlightCodec.exportFileName(_flight()),
          '${local.year}-${two(local.month)}-${two(local.day)}_'
          '${two(local.hour)}${two(local.minute)}_CC-TST.gpx',
        );

        expect(
          GpxFlightCodec.exportFileNameFor(
            startedAtMs: _startMs,
            callsignOrRegistration: null,
            localTime: (_) => DateTime.utc(2024, 1, 2, 3, 4),
          ),
          '2024-01-02_0304_vuelo.gpx',
        );
        expect(GpxFlightCodec.sanitizeExportLabel(''), 'vuelo');
        expect(GpxFlightCodec.sanitizeExportLabel('***'), 'vuelo');
        expect(GpxFlightCodec.sanitizeExportLabel('CC ABC/..'), 'CC_ABC');
        expect(GpxFlightCodec.sanitizeExportLabel('CC-ABC'), 'CC-ABC');
        expect(GpxFlightCodec.sanitizeExportLabel('A' * 60), 'A' * 48);
      },
    );

    test('appends (1) and (2) for collisions, ignoring case', () {
      const desired = '2024-06-15_0905_CC-TST.gpx';
      expect(GpxFlightCodec.uniqueExportFileName(desired, const []), desired);
      expect(
        GpxFlightCodec.uniqueExportFileName(desired, [desired.toLowerCase()]),
        '2024-06-15_0905_CC-TST (1).gpx',
      );
      expect(
        GpxFlightCodec.uniqueExportFileName(desired, [
          desired,
          '2024-06-15_0905_CC-TST (1).gpx',
        ]),
        '2024-06-15_0905_CC-TST (2).gpx',
      );
    });
  });

  group('stored track bytes', () {
    test('imported GPX is exported as-is, not re-serialized', () async {
      final flight = _flight();
      final direct = StoredTrack.fromFlight(
        flight,
        originalGpxXml: _importedGpx,
      );
      expect(direct.bytesForExport(), _importedGpx);
      expect(direct.bytesForExport(), isNot(contains('fv:flight')));
      expect(direct.bytesForExport(), contains('2020-01-02T03:04:05.006Z'));

      final store = _FixedXmlStore(_importedGpx, initial: [flight]);
      final loaded = await LocalGpxExport().loadTrack(
        flight: flight,
        store: store,
        storageBucket: LocalFlightStore.guestBucket,
      );
      expect(loaded.bytesForExport(), _importedGpx);
    });

    test('missing file is re-serialized without dropping points', () async {
      final flight = _flight();
      final store = _FixedXmlStore(null, initial: [flight]);
      final loaded = await LocalGpxExport().loadTrack(
        flight: flight,
        store: store,
        storageBucket: LocalFlightStore.guestBucket,
      );
      final xml = loaded.bytesForExport()!;
      expect(xml, contains('<time>2023-11-14T22:13:20.123Z</time>'));
      final decoded = GpxFlightCodec.decode(xml).flight!;
      expect(decoded.fixes.single.timeMs, _pointMs);
      expect(decoded.fixes.single.altitude, 320.5);
      expect(decoded.fixes.single.speed, 12.25);
      expect(decoded.fixes.single.bearing, 90.5);
    });

    test('synced flight with no points has nothing to export', () async {
      final flight = _flight(
        id: 'synced-empty',
        fixes: const [],
        serverFlightId: 'srv-synthetic',
        sync: LocalFlightCloudSyncState.cloudSaved,
      );
      final store = InMemoryLocalFlightStore(initial: [flight]);
      final loaded = await LocalGpxExport().loadTrack(
        flight: flight,
        store: store,
        storageBucket: LocalFlightStore.guestBucket,
      );
      expect(loaded.serverSynced, isTrue);
      expect(loaded.hasLocalTrack, isFalse);
      expect(loaded.bytesForExport(), isNull);
    });
  });

  group('share and Downloads save', () {
    test(
      'share writes the GPX to a temp file and deletes it afterwards',
      () async {
        final dir = await Directory.systemTemp.createTemp('gpx-share');
        addTearDown(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
        String? written;
        String? pathDuringShare;
        final exporter = LocalGpxExport(
          tempDirectory: () async => dir,
          localTime: (_) => DateTime.utc(2024, 6, 15, 9, 5),
          shareFile: (file, {required String subject}) async {
            pathDuringShare = file.path;
            written = await File(file.path).readAsString();
            expect(subject, '2024-06-15_0905_CC-TST.gpx');
            expect(file.name, '2024-06-15_0905_CC-TST.gpx');
            expect(file.mimeType, 'application/gpx+xml');
          },
        );
        final track = StoredTrack.fromFlight(
          _flight(),
          originalGpxXml: _importedGpx,
        );
        await exporter.share(track);
        expect(written, _importedGpx);
        expect(File(pathDuringShare!).existsSync(), isFalse);
      },
    );

    test(
      'save asks for Download/FlightVis and skips names already there',
      () async {
        const channel = MethodChannel(gpxExportChannelName);
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              if (call.method == 'listDownloadFileNames') {
                return const [
                  '2024-06-15_0905_CC-TST.gpx',
                  '2024-06-15_0905_CC-TST (1).gpx',
                ];
              }
              if (call.method == 'saveGpxToDownloads') {
                return call.arguments['fileName'];
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        final exporter = LocalGpxExport(
          localTime: (_) => DateTime.utc(2024, 6, 15, 9, 5),
        );
        final saved = await exporter.saveToDownloads(
          StoredTrack.fromFlight(_flight(), originalGpxXml: _importedGpx),
        );
        expect(saved, '2024-06-15_0905_CC-TST (2).gpx');
        expect(calls, hasLength(2));
        expect(calls[0].method, 'listDownloadFileNames');
        expect(calls[0].arguments['relativePath'], gpxDownloadsRelativePath);
        expect(calls[1].method, 'saveGpxToDownloads');
        final saveArgs = calls[1].arguments as Map;
        expect(saveArgs['relativePath'], 'Download/FlightVis');
        expect(saveArgs['fileName'], '2024-06-15_0905_CC-TST (2).gpx');
        expect(saveArgs['gpxXml'], _importedGpx);
      },
    );

    test('a cancelled document picker does not throw', () async {
      const channel = MethodChannel(gpxExportChannelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'listDownloadFileNames') return const <String>[];
            throw PlatformException(
              code: 'cancelled',
              message: 'Save cancelled',
            );
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });
      final saved = await LocalGpxExport().saveToDownloads(
        StoredTrack.fromFlight(_flight()),
      );
      expect(saved, isNull);
    });
  });

  test('source manifest does not request storage permissions', () {
    final xml =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    _expectNoStorageGrant(xml);

    const removalOnly = '''
<uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" tools:node="remove"/>
<uses-permission tools:node="remove" android:name="android.permission.WRITE_EXTERNAL_STORAGE"/>
<uses-permission
    android:name="android.permission.MANAGE_EXTERNAL_STORAGE"
    tools:node="remove"/>
''';
    _expectNoStorageGrant(removalOnly);

    const realGrant = '''
<uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" tools:node="remove"/>
<uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE"/>
<uses-permission android:name="android.permission.READ_MEDIA_IMAGES" android:maxSdkVersion="32"/>
''';
    final granted = _manifestWithoutRemovedPermissions(realGrant);
    expect(granted, contains('READ_EXTERNAL_STORAGE'));
    expect(granted, contains('READ_MEDIA_IMAGES'));
    expect(granted, isNot(contains('tools:node="remove"')));
  });

  group('Exportar GPX in the library', () {
    Future<AppRepository> repo() async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await PreferencesStore.open();
      return AppRepository(
        secure: SecureStore(),
        prefs: prefs,
        client: FlightVisClient(baseUrl: 'https://example.test'),
      );
    }

    testWidgets(
      'menu and detail both offer Compartir and Guardar en Descargas',
      (tester) async {
        final flight = sampleLocalFlight(
          't1',
          'CC-TST',
          _startMs,
          fixes: [_point()],
        );
        final store = InMemoryLocalFlightStore(initial: [flight]);
        await tester.pumpWidget(
          PilotAppShell(
            locale: const Locale('es', 'CL'),
            home: LocalFlightsListScreen(
              repo: await repo(),
              store: store,
              tileProvider: FakeTileProvider(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(FlightVisTestKeys.localFlightItemMenu('t1')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Exportar GPX'), findsOneWidget);

        await tester.tap(find.text('Exportar GPX'));
        await tester.pumpAndSettle();
        expect(find.text('Compartir'), findsOneWidget);
        expect(find.text('Guardar en Descargas'), findsOneWidget);
        expect(
          find.byKey(FlightVisTestKeys.localFlightExportShare),
          findsOneWidget,
        );
        expect(
          find.byKey(FlightVisTestKeys.localFlightExportSave),
          findsOneWidget,
        );

        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        navigator.pop();
        await tester.pumpAndSettle();

        await tester.tap(find.text('CC-TST'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(FlightVisTestKeys.localFlightExportGpx),
        );
        expect(
          find.byKey(FlightVisTestKeys.localFlightExportGpx),
          findsOneWidget,
        );
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(FlightVisTestKeys.localFlightExportGpx),
              )
              .onPressed,
          isNotNull,
        );

        await tester.tap(find.byKey(FlightVisTestKeys.localFlightExportGpx));
        await tester.pumpAndSettle();
        expect(find.text('Compartir'), findsOneWidget);
        expect(find.text('Guardar en Descargas'), findsOneWidget);
      },
    );

    testWidgets('synced flight with no track disables export and explains why', (
      tester,
    ) async {
      final flight = _flight(
        id: 'synced-empty',
        fixes: const [],
        serverFlightId: 'srv-synthetic',
        sync: LocalFlightCloudSyncState.cloudSaved,
      );
      final store = InMemoryLocalFlightStore(initial: [flight]);
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: LocalFlightsListScreen(
            repo: await repo(),
            store: store,
            tileProvider: FakeTileProvider(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(FlightVisTestKeys.localFlightItemMenu('synced-empty')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Exportar GPX'));
      await tester.pumpAndSettle();

      expect(find.text('Compartir'), findsNothing);
      expect(find.text('Guardar en Descargas'), findsNothing);
      expect(
        find.text(
          'Este vuelo está en la nube, pero no tiene un recorrido guardado en tu teléfono.',
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('CC-TST'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(FlightVisTestKeys.localFlightExportGpx),
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(FlightVisTestKeys.localFlightExportGpx),
            )
            .onPressed,
        isNull,
      );
      expect(
        find.text(
          'Este vuelo está en la nube, pero no tiene un recorrido guardado en tu teléfono.',
        ),
        findsWidgets,
      );
    });

    testWidgets('Guardar en Descargas shows the Downloads snackbar', (
      tester,
    ) async {
      final flight = sampleLocalFlight(
        't1',
        'CC-TST',
        _startMs,
        fixes: [_point()],
      );
      final store = InMemoryLocalFlightStore(initial: [flight]);
      final exporter = _RecordingExporter();
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: LocalFlightsListScreen(
            repo: await repo(),
            store: store,
            tileProvider: FakeTileProvider(),
            gpxExporter: exporter,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(FlightVisTestKeys.localFlightItemMenu('t1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Exportar GPX'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(FlightVisTestKeys.localFlightExportSave));
      await tester.pumpAndSettle();

      expect(exporter.saved, isTrue);
      expect(find.text('Guardado en Descargas/FlightVis'), findsOneWidget);
    });
  });
}

// Drops uses-permission tags that are only tools:node="remove". A grant
// without that attribute stays, including one beside a removal.
String _manifestWithoutRemovedPermissions(String xml) {
  return xml.replaceAll(
    RegExp(r'<uses-permission\b[^>]*\btools:node="remove"[^>]*/>'),
    '',
  );
}

void _expectNoStorageGrant(String xml) {
  final granted = _manifestWithoutRemovedPermissions(xml);
  for (final forbidden in const [
    'READ_EXTERNAL_STORAGE',
    'WRITE_EXTERNAL_STORAGE',
    'MANAGE_EXTERNAL_STORAGE',
    'READ_MEDIA_IMAGES',
    'READ_MEDIA_VIDEO',
    'READ_MEDIA_AUDIO',
  ]) {
    expect(granted, isNot(contains(forbidden)), reason: forbidden);
  }
}

class _RecordingExporter implements GpxExporter {
  bool saved = false;

  @override
  Future<StoredTrack> loadTrack({
    required LocalFlight flight,
    required LocalFlightStore store,
    required String storageBucket,
  }) async {
    return StoredTrack.fromFlight(
      flight,
      storedGpxXml: GpxFlightCodec.encode(flight),
    );
  }

  @override
  Future<String?> saveToDownloads(StoredTrack track) async {
    saved = true;
    expect(track.bytesForExport(), contains('<trkpt'));
    return '2024-06-15_0905_CC-TST.gpx';
  }

  @override
  Future<void> share(StoredTrack track) async {}
}
