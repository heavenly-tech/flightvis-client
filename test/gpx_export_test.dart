import 'dart:convert';
import 'dart:io';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/screens/local_flights_list_screen.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/services/gpx_document_check.dart';
import 'package:flight_vis/services/imported_gpx_library.dart';
import 'package:flight_vis/services/local_gpx_export.dart';
import 'package:flight_vis/services/stored_track.dart';
import 'package:flight_vis/widgets/gpx_export_sheet.dart';
import 'package:flight_vis/storage/gpx_flight_codec.dart';
import 'package:flight_vis/storage/imported_gpx_quota.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';
import 'package:flutter/material.dart';
import 'package:xml/xml.dart';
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

  @override
  Future<List<int>?> readGpxBytes(String id, {String? bucket}) async {
    final fixed = xml;
    if (fixed != null) return utf8.encode(fixed);
    return super.readGpxBytes(id, bucket: bucket);
  }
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
      expect(xml, contains('<ele>320.5</ele>'));
      expect(xml, contains('speed="12.25"'));
      expect(xml, contains('course="90.5"'));
      expect(xml, contains('CC-TST'));
      expect(xml, isNot(contains('flightUuid')));
      expect(xml, isNot(contains('11111111-1111-4111-8111-111111111111')));
      expect(xml, isNot(contains('syncState')));
      expect(xml, isNot(contains('uploaded=')));
    });

    test('stored FlightVis GPX drops internal ids and keeps the track', () {
      final flight = _flight().copyWith(
        clubId: 'club-secret',
        serverFlightId: 'srv-1',
        remoteFlightId: 'rem-1',
        boundAccountBucket: 'acct_secret',
        lastUploadRejectReason: 'not_owner',
        cloudUploadPermanentFailure: true,
      );
      final stored = GpxFlightCodec.encode(
        flight,
        accountBucket: 'acct_secret',
      );
      expect(stored, contains('flightUuid='));
      expect(stored, contains('club-secret'));
      expect(GpxFlightCodec.decode(stored).flight!.clubId, 'club-secret');
      final exported =
          StoredTrack.fromFlight(
            flight,
            storedGpxXml: stored,
          ).bytesForExport()!;
      expect(exported, contains('<trkpt'));
      expect(exported, contains('<ele>320.5</ele>'));
      expect(exported, contains('2023-11-14T22:13:20.123Z'));
      expect(exported, contains('tail="CC-TST"'));
      for (final secret in const [
        'flightUuid',
        '11111111-1111-4111-8111-111111111111',
        'club-secret',
        'srv-1',
        'rem-1',
        'acct_secret',
        'not_owner',
        'synthetic-1',
        'uploadRejectReason',
        'boundAccountBucket',
        'storageBucket',
        'serverFlightId',
        'remoteFlightId',
        'uploadPermanentFailure',
        'syncState',
      ]) {
        expect(exported, isNot(contains(secret)), reason: secret);
      }
      expect(exported, isNot(contains('//>')));
      expect(GpxDocumentCheck.validate(utf8.encode(exported)), isNull);
    });

    test('self-closing fv:flight stays importable after redaction', () {
      final stored = GpxFlightCodec.encode(_flight());
      expect(stored, contains('<fv:flight'));
      expect(stored.trimRight(), contains('/>'));
      final exported = StoredTrack.fromFlight(
        _flight(),
        storedGpxXml: stored,
      ).bytesForExport()!;
      expect(exported, isNot(contains('//>')));
      expect(exported, contains('<trkpt'));
      expect(GpxDocumentCheck.validate(utf8.encode(exported)), isNull);
      final flight = XmlDocument.parse(
        exported,
      ).findAllElements('fv:flight').single;
      expect(flight.getAttribute('tail'), 'CC-TST');
      expect(flight.getAttribute('flightUuid'), isNull);
      expect(flight.getAttribute('id'), isNull);
    });

    test('redacts single-quoted attributes and values that contain >', () {
      const xml = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="synthetic" xmlns="http://www.topografix.com/GPX/1/1" xmlns:fv="https://flight.heavenly.cl/xmlns/gpx/1">
  <metadata><extensions>
    <fv:flight id='secret-id' flightUuid='11111111-1111-4111-8111-111111111111' clubId='club>secret' tail='CC>TST' startedAtMs='1700000000000'/>
  </extensions></metadata>
  <trk><trkseg>
    <trkpt lat="1.25" lon="2.5"><ele>10</ele><time>2023-11-14T22:13:20.123Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';
      final exported = GpxFlightCodec.redactForExport(xml);
      expect(exported, isNotNull);
      final redacted = exported!;
      expect(redacted, contains('<trkpt lat="1.25" lon="2.5">'));
      expect(redacted, isNot(contains('secret-id')));
      expect(redacted, isNot(contains('flightUuid')));
      expect(redacted, isNot(contains('club>secret')));
      expect(redacted, isNot(contains('//>')));
      expect(GpxDocumentCheck.validate(utf8.encode(redacted)), isNull);
      final flight = XmlDocument.parse(
        redacted,
      ).findAllElements('fv:flight').single;
      expect(flight.getAttribute('tail'), 'CC>TST');
      expect(flight.getAttribute('startedAtMs'), '1700000000000');
      expect(flight.getAttribute('clubId'), isNull);
    });

    test('exported GPX imports through the library importer', () async {
      final stored = GpxFlightCodec.encode(
        _flight().copyWith(clubId: 'club-secret', serverFlightId: 'srv-1'),
      );
      final exported = StoredTrack.fromFlight(
        _flight(),
        storedGpxXml: stored,
      ).bytesForExport()!;
      expect(GpxDocumentCheck.validate(utf8.encode(exported)), isNull);
      final temp = await Directory.systemTemp.createTemp('gpx_reimport_');
      addTearDown(() => temp.delete(recursive: true));
      final store = FileLocalFlightStore(directoryProvider: () async => temp);
      const bucket = 'acct_example';
      expect(
        await persistImportedGpx(
          store: store,
          flightId: 'reimport-1',
          flightUuid: '22222222-2222-4222-8222-222222222222',
          bytes: utf8.encode(exported),
          bucket: bucket,
        ),
        ImportedGpxWrite.saved,
      );
      final flight = await store.loadFlightForOpen('reimport-1', bucket: bucket);
      expect(flight, isNotNull);
      expect(flight!.fixes, hasLength(1));
      expect(flight.fixes.single.latitude, 1.25);
      expect(flight.fixes.single.longitude, 2.5);
      expect(flight.tail, 'CC-TST');
      final saved = await store.readGpxXml('reimport-1', bucket: bucket);
      expect(saved, isNot(contains('flightUuid')));
      expect(saved, isNot(contains('club-secret')));
      expect(saved, isNot(contains('//>')));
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
          shareFile: (
            file, {
            required String subject,
            Rect? sharePositionOrigin,
          }) async {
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
        expect(File(pathDuringShare!).existsSync(), isTrue);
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
        expect(saved.kind, GpxSaveKind.downloads);
        expect(saved.fileName, '2024-06-15_0905_CC-TST (2).gpx');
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
      expect(saved.kind, GpxSaveKind.cancelled);
    });

    test('a picked folder is not reported as Downloads', () async {
      const channel = MethodChannel(gpxExportChannelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'listDownloadFileNames') return const <String>[];
            return const {
              'location': 'picked',
              'fileName': 'en-otra-carpeta.gpx',
            };
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });
      final saved = await LocalGpxExport().saveToDownloads(
        StoredTrack.fromFlight(_flight(), originalGpxXml: _importedGpx),
      );
      expect(saved.kind, GpxSaveKind.pickedFolder);
      expect(saved.fileName, 'en-otra-carpeta.gpx');
    });

    test('share keeps the temp file and the share_plus cache copy', () async {
      final dir = await Directory.systemTemp.createTemp('gpx-share-cache');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final exporter = LocalGpxExport(
        tempDirectory: () async => dir,
        localTime: (_) => DateTime.utc(2024, 6, 15, 9, 5),
        shareFile: (
          file, {
          required String subject,
          Rect? sharePositionOrigin,
        }) async {
          final cache = Directory('${dir.path}/share_plus');
          await cache.create();
          await File(
            '${cache.path}/2024-06-15_0905_CC-TST.gpx',
          ).writeAsString('cached');
        },
      );
      await exporter.share(
        StoredTrack.fromFlight(_flight(), originalGpxXml: _importedGpx),
      );
      final exportDir = Directory('${dir.path}/flightvis-gpx-export');
      final shared =
          exportDir
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => file.path.endsWith('.gpx'))
              .toList();
      expect(shared, isNotEmpty);
      expect(
        File('${dir.path}/share_plus/2024-06-15_0905_CC-TST.gpx').existsSync(),
        isTrue,
      );
    });

    test('startup sweep removes stale export and share cache files', () async {
      final dir = await Directory.systemTemp.createTemp('gpx-sweep');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final exportDir = Directory('${dir.path}/flightvis-gpx-export')
        ..createSync();
      final oldExport = File('${exportDir.path}/old.gpx')
        ..writeAsStringSync('<gpx/>');
      final freshExport = File('${exportDir.path}/fresh.gpx')
        ..writeAsStringSync('<gpx/>');
      final cache = Directory('${dir.path}/share_plus')..createSync();
      final stale = File('${cache.path}/stale.gpx')..writeAsStringSync('stale');
      final fresh = File('${cache.path}/fresh.gpx')..writeAsStringSync('fresh');
      File('${cache.path}/notes.txt').writeAsStringSync('keep');
      final aged = DateTime.now().subtract(
        gpxSharedFileSafeAge + const Duration(minutes: 1),
      );
      oldExport.setLastModifiedSync(aged);
      stale.setLastModifiedSync(aged);
      await LocalGpxExport.sweepStaleExportFiles(
        tempDirectory: () async => dir,
      );
      expect(oldExport.existsSync(), isFalse);
      expect(freshExport.existsSync(), isTrue);
      expect(stale.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
      expect(File('${cache.path}/notes.txt').existsSync(), isTrue);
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

    testWidgets('save snackbar matches Downloads, SAF, cancel, and share', (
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

      Future<void> openSave() async {
        await tester.pumpWidget(
          KeyedSubtree(
            key: UniqueKey(),
            child: PilotAppShell(
              locale: const Locale('es', 'CL'),
              home: LocalFlightsListScreen(
                repo: await repo(),
                store: store,
                tileProvider: FakeTileProvider(),
                gpxExporter: exporter,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(FlightVisTestKeys.localFlightItemMenu('t1')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Exportar GPX'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(FlightVisTestKeys.localFlightExportSave));
        await tester.pumpAndSettle();
      }

      exporter.kind = GpxSaveKind.pickedFolder;
      await openSave();
      expect(
        find.text('Guardaste el GPX en la carpeta que elegiste.'),
        findsOneWidget,
      );

      exporter.kind = GpxSaveKind.cancelled;
      await openSave();
      expect(
        find.text('Cancelaste el guardado. El archivo no quedó guardado.'),
        findsOneWidget,
      );

      exporter.kind = GpxSaveKind.shareSheet;
      await openSave();
      expect(
        find.text(
          'Se abrió la hoja para compartir. Elige ahí dónde dejar el archivo.',
        ),
        findsOneWidget,
      );

      exporter.kind = GpxSaveKind.interrupted;
      await openSave();
      expect(
        find.text(
          'Se cerró el diálogo de guardado antes de escribir el archivo. Vuelve a intentarlo.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('Compartir passes the tapped tile as sharePositionOrigin', (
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
      await tester.tap(find.byKey(FlightVisTestKeys.localFlightExportShare));
      await tester.pumpAndSettle();
      final origin = exporter.shareOrigin;
      expect(origin, isNotNull);
      expect(origin!.width, greaterThan(0));
      expect(origin.height, greaterThan(0));
    });
  });

  testWidgets('share and save redact an imported flight once', (tester) async {
    const exportId = '33333333-3333-4333-8333-333333333333';
    final sourceFlight = sampleLocalFlight(
      exportId,
      'CC-TST',
      _startMs,
      flightUuid: exportId,
      fixes: [_point()],
    ).copyWith(clubId: 'club-secret');
    final stored = GpxFlightCodec.encode(sourceFlight);
    final expected = GpxFlightCodec.redactForExport(stored);
    expect(expected, isNotNull);
    expect(expected, isNot(contains('club-secret')));
    expect(expected, isNot(contains('flightUuid')));
    expect(expected, contains('<trkpt'));

    final store = InMemoryLocalFlightStore();
    expect(
      await persistImportedGpx(
        store: store,
        flightId: exportId,
        flightUuid: exportId,
        bytes: utf8.encode(stored),
        bucket: 'acct_export',
      ),
      ImportedGpxWrite.saved,
    );
    final flight = await store.getFlight(exportId, bucket: 'acct_export');
    expect(flight, isNotNull);
    final shareDir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('gpx_once_share_'),
    );
    addTearDown(() async {
      if (shareDir != null && await shareDir.exists()) {
        await shareDir.delete(recursive: true);
      }
    });
    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () {
                promptLocalFlightGpxExport(
                  context: context,
                  flight: flight!,
                  store: store,
                  storageBucket: 'acct_export',
                  exporter: LocalGpxExport(
                    tempDirectory: () async => shareDir!,
                    shareFile: (
                      file, {
                      required String subject,
                      Rect? sharePositionOrigin,
                    }) async {},
                  ),
                );
              },
              child: const Text('export'),
            ),
          ),
        ),
      ),
    );
    GpxFlightCodec.redactForExportCalls = 0;
    await tester.tap(find.text('export'));
    await tester.pumpAndSettle();
    expect(find.byKey(FlightVisTestKeys.localFlightExportShare), findsOneWidget);
    expect(find.byKey(FlightVisTestKeys.localFlightExportSave), findsOneWidget);
    expect(GpxFlightCodec.redactForExportCalls, 1);

    String? shared;
    Map<dynamic, dynamic>? saveArgs;
    const channel = MethodChannel(gpxExportChannelName);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'listDownloadFileNames') return const <String>[];
          if (call.method == 'saveGpxToDownloads') {
            saveArgs = Map<dynamic, dynamic>.from(call.arguments as Map);
            return call.arguments['fileName'];
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
    final track = StoredTrack.fromFlight(
      sourceFlight,
      originalGpxXml: stored,
      storedGpxXml: stored,
    );
    await tester.runAsync(() async {
      GpxFlightCodec.redactForExportCalls = 0;
      await track.prepareExport();
      expect(track.hasLocalTrack, isTrue);
      expect(track.bytesForExport(), expected);
      expect(GpxFlightCodec.redactForExportCalls, 1);
      await LocalGpxExport(
        tempDirectory: () async => shareDir!,
        localTime: (_) => DateTime.utc(2024, 6, 15, 9, 5),
        shareFile: (
          file, {
          required String subject,
          Rect? sharePositionOrigin,
        }) async {
          shared = await File(file.path).readAsString();
        },
      ).share(track);
      expect(GpxFlightCodec.redactForExportCalls, 1);
      expect(shared, expected);
      await LocalGpxExport(
        localTime: (_) => DateTime.utc(2024, 6, 15, 9, 5),
        channel: channel,
      ).saveToDownloads(track);
      expect(GpxFlightCodec.redactForExportCalls, 1);
      expect(saveArgs?['gpxXml'], expected);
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

  GpxSaveKind kind = GpxSaveKind.downloads;
  Rect? shareOrigin;

  @override
  Future<GpxSaveOutcome> saveToDownloads(
    StoredTrack track, {
    Rect? sharePositionOrigin,
  }) async {
    saved = true;
    shareOrigin = sharePositionOrigin;
    final xml = track.bytesForExport()!;
    expect(xml, contains('<trkpt'));
    expect(xml, isNot(contains('flightUuid')));
    return GpxSaveOutcome(kind, fileName: '2024-06-15_0905_CC-TST.gpx');
  }

  @override
  Future<void> share(StoredTrack track, {Rect? sharePositionOrigin}) async {
    shareOrigin = sharePositionOrigin;
  }
}
