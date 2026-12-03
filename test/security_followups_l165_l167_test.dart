// Synthetic coordinates only. No real flights.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flight_vis/api/flight_vis_api_paths.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/main.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/services/flight_permissions.dart';
import 'package:flight_vis/services/imported_gpx_library.dart';
import 'package:flight_vis/services/local_fix_source.dart';
import 'package:flight_vis/services/local_gpx_export.dart';
import 'package:flight_vis/services/native_fix_queue.dart';
import 'package:flight_vis/services/tracking_service.dart';
import 'package:flight_vis/storage/fix_upload_queue.dart';
import 'package:flight_vis/storage/imported_gpx_quota.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';
import 'package:flight_vis/util/checkin_expiry_format.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:traccar_client_sdk/traccar_client_sdk.dart';

import 'helpers/fake_tile_provider.dart';
import 'helpers/sample_local_flight.dart';

const _uuid = '11111111-1111-4111-8111-111111111111';

const _fixes = <LocalFix>[
  LocalFix(timeMs: 1000, latitude: 1.5, longitude: 2.5),
  LocalFix(timeMs: 2000, latitude: 1.51, longitude: 2.51),
];

const _gpx = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-example">
  <trk><name>CC-DEMO</name><trkseg>
    <trkpt lat="1.5000" lon="2.5000"><ele>10</ele><time>2024-06-01T12:00:00Z</time></trkpt>
    <trkpt lat="1.5100" lon="2.5100"><ele>12</ele><time>2024-06-01T12:05:00Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  CheckinExpiryFormat.ensureInitialized();

  const trackingChannel = MethodChannel('cl.heavenly.flightvis/tracking');
  const gpxExportChannel = MethodChannel('cl.heavenly.flightvis/gpx_export');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(trackingChannel, (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(gpxExportChannel, (_) async => null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(trackingChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(gpxExportChannel, null);
  });

  test(
    'L-165 identical imported bytes stay when the destination has no sidecar',
    () async {
      final temp = await Directory.systemTemp.createTemp('l165_keep_');
      addTearDown(() => temp.delete(recursive: true));
      const bucket = 'acct_example';
      final store = FileLocalFlightStore(directoryProvider: () async => temp);
      final bytes = utf8.encode(_gpx);
      expect(
        await persistImportedGpx(
          store: store,
          flightId: _uuid,
          flightUuid: _uuid,
          bytes: bytes,
          onDeviceOnly: true,
        ),
        ImportedGpxWrite.saved,
      );
      final destDir = Directory(_bucketPath(temp, bucket));
      await destDir.create(recursive: true);
      final destGpx = File(
        '${destDir.path}${Platform.pathSeparator}$_uuid.gpx',
      );
      await destGpx.writeAsBytes(bytes, flush: true);

      final moved = await store.moveFlights(
        fromBucket: LocalFlightStore.guestBucket,
        toBucket: bucket,
        flightIds: {_uuid},
      );
      expect(moved.moved, 0);
      expect(moved.skipped, isEmpty);
      expect(
        await store.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
        _gpx,
      );
      expect(
        await store.isImportedCopy(_uuid, bucket: LocalFlightStore.guestBucket),
        isTrue,
      );
      expect(destGpx.existsSync(), isTrue);

      final swept = FileLocalFlightStore(directoryProvider: () async => temp);
      expect(
        await swept.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
        _gpx,
      );
      expect(
        await swept.isImportedCopy(_uuid, bucket: LocalFlightStore.guestBucket),
        isTrue,
      );
      expect(destGpx.existsSync(), isFalse);
      expect(await swept.getFlight(_uuid, bucket: bucket), isNull);
    },
  );

  test('L-165 a collision marker does not drop the imported source', () async {
    final temp = await Directory.systemTemp.createTemp('l165_marker_');
    addTearDown(() => temp.delete(recursive: true));
    const bucket = 'acct_example';
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    final bytes = utf8.encode(_gpx);
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: bytes,
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    final destDir = Directory(_bucketPath(temp, bucket));
    await destDir.create(recursive: true);
    await File(
      '${destDir.path}${Platform.pathSeparator}$_uuid.gpx',
    ).writeAsBytes(bytes, flush: true);
    final marker = File(
      '${destDir.path}${Platform.pathSeparator}$_uuid.move.pending',
    );
    await marker.writeAsString(
      jsonEncode({
        'v': 1,
        'sourceBucket': LocalFlightStore.guestBucket,
        'bytes': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
        'sidecar': false,
        'collision': true,
      }),
      flush: true,
    );

    final next = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      await next.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
      _gpx,
    );
    expect(
      File(
        '${_bucketPath(temp, LocalFlightStore.guestBucket)}${Platform.pathSeparator}$_uuid.import.json',
      ).existsSync(),
      isTrue,
    );
    expect(marker.existsSync(), isFalse);
    expect(
      File('${destDir.path}${Platform.pathSeparator}$_uuid.gpx').existsSync(),
      isFalse,
    );
  });

  test(
    'L-168 a crafted non-collision marker does not drop the imported source',
    () async {
      final temp = await Directory.systemTemp.createTemp('l168_crafted_');
      addTearDown(() => temp.delete(recursive: true));
      const bucket = 'acct_example';
      final store = FileLocalFlightStore(directoryProvider: () async => temp);
      final bytes = utf8.encode(_gpx);
      expect(
        await persistImportedGpx(
          store: store,
          flightId: _uuid,
          flightUuid: _uuid,
          bytes: bytes,
          onDeviceOnly: true,
        ),
        ImportedGpxWrite.saved,
      );
      final destDir = Directory(_bucketPath(temp, bucket));
      await destDir.create(recursive: true);
      await File(
        '${destDir.path}${Platform.pathSeparator}$_uuid.gpx',
      ).writeAsBytes(bytes, flush: true);
      final marker = File(
        '${destDir.path}${Platform.pathSeparator}$_uuid.move.pending',
      );
      await marker.writeAsString(
        jsonEncode({
          'v': 1,
          'sourceBucket': LocalFlightStore.guestBucket,
          'bytes': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
          'sidecar': false,
        }),
        flush: true,
      );

      final next = FileLocalFlightStore(directoryProvider: () async => temp);
      expect(
        await next.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
        _gpx,
      );
      expect(
        await next.isImportedCopy(_uuid, bucket: LocalFlightStore.guestBucket),
        isTrue,
      );
      expect(marker.existsSync(), isFalse);
      expect(
        File('${destDir.path}${Platform.pathSeparator}$_uuid.gpx').existsSync(),
        isFalse,
      );
    },
  );

  test(
    'L-165 identical bytes with a destination sidecar still leave the source',
    () async {
      final temp = await Directory.systemTemp.createTemp('l165_sidecar_');
      addTearDown(() => temp.delete(recursive: true));
      const bucket = 'acct_example';
      final store = FileLocalFlightStore(directoryProvider: () async => temp);
      final bytes = utf8.encode(_gpx);
      expect(
        await persistImportedGpx(
          store: store,
          flightId: _uuid,
          flightUuid: _uuid,
          bytes: bytes,
          onDeviceOnly: true,
        ),
        ImportedGpxWrite.saved,
      );
      expect(
        await persistImportedGpx(
          store: store,
          flightId: _uuid,
          flightUuid: _uuid,
          bytes: bytes,
          bucket: bucket,
        ),
        ImportedGpxWrite.saved,
      );
      final moved = await store.moveFlights(
        fromBucket: LocalFlightStore.guestBucket,
        toBucket: bucket,
        flightIds: {_uuid},
      );
      expect(moved.moved, 1);
      expect(
        await store.getFlight(_uuid, bucket: LocalFlightStore.guestBucket),
        isNull,
      );
      expect(await store.readGpxXml(_uuid, bucket: bucket), _gpx);
      expect(await store.isImportedCopy(_uuid, bucket: bucket), isTrue);
    },
  );

  test(
    'L-165 a matching recording still moves when the destination has no sidecar',
    () async {
      final temp = await Directory.systemTemp.createTemp('l165_rec_');
      addTearDown(() => temp.delete(recursive: true));
      const bucket = 'acct_example';
      final store = FileLocalFlightStore(directoryProvider: () async => temp);
      const id = 'rec-same';
      await store.save(
        sampleLocalFlight(id, 'CC-REC', 1700000000000, fixes: _fixes),
        bucket: LocalFlightStore.guestBucket,
      );
      final guestGpx = File(
        '${_bucketPath(temp, LocalFlightStore.guestBucket)}${Platform.pathSeparator}$id.gpx',
      );
      final destDir = Directory(_bucketPath(temp, bucket));
      await destDir.create(recursive: true);
      await File(
        '${destDir.path}${Platform.pathSeparator}$id.gpx',
      ).writeAsBytes(await guestGpx.readAsBytes(), flush: true);
      final moved = await store.moveFlights(
        fromBucket: LocalFlightStore.guestBucket,
        toBucket: bucket,
        flightIds: {id},
      );
      expect(moved.moved, 1);
      expect(
        await store.getFlight(id, bucket: LocalFlightStore.guestBucket),
        isNull,
      );
      expect(await store.getFlight(id, bucket: bucket), isNotNull);
    },
  );

  test(
    'L-166 deleteImportedFlights removes a pending-crash marker and a stray moving file',
    () async {
      final temp = await Directory.systemTemp.createTemp('l166_delete_');
      addTearDown(() => temp.delete(recursive: true));
      const bucket = 'acct_example';
      final crashing = FileLocalFlightStore(
        directoryProvider: () async => temp,
        moveFault: (step) {
          if (step == LocalFlightMoveStep.destinationPending) {
            throw const LocalFlightMoveCrash();
          }
        },
      );
      expect(
        await persistImportedGpx(
          store: crashing,
          flightId: _uuid,
          flightUuid: _uuid,
          bytes: utf8.encode(_gpx),
          onDeviceOnly: true,
        ),
        ImportedGpxWrite.saved,
      );
      await expectLater(
        crashing.moveFlights(
          fromBucket: LocalFlightStore.guestBucket,
          toBucket: bucket,
          flightIds: {_uuid},
        ),
        throwsA(isA<LocalFlightMoveCrash>()),
      );

      final next = FileLocalFlightStore(directoryProvider: () async => temp);
      expect(
        await next.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
        _gpx,
      );
      final destDir = Directory(_bucketPath(temp, bucket));
      final bad = File(
        '${destDir.path}${Platform.pathSeparator}$_uuid.move.pending.bad',
      );
      expect(bad.existsSync(), isTrue);
      final moving = File(
        '${destDir.path}${Platform.pathSeparator}$_uuid.gpx.moving',
      )..writeAsStringSync('stray-moving');
      await next.save(
        sampleLocalFlight('keep-rec', 'CC-OK', 1700000000000, fixes: _fixes),
        bucket: bucket,
      );

      await next.deleteImportedFlights(bucket: bucket);

      expect(bad.existsSync(), isFalse);
      expect(moving.existsSync(), isFalse);
      expect(await next.getFlight('keep-rec', bucket: bucket), isNotNull);
      expect(
        await next.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
        _gpx,
      );
    },
  );

  test(
    'L-166 quarantine drops a stray moving file and logout cleanup drops the bad marker',
    () async {
      final temp = await Directory.systemTemp.createTemp('l166_bad_');
      addTearDown(() => temp.delete(recursive: true));
      const bucket = 'acct_example';
      final store = FileLocalFlightStore(directoryProvider: () async => temp);
      await store.save(
        sampleLocalFlight('keep-rec', 'CC-OK', 1700000000000, fixes: _fixes),
        bucket: bucket,
      );
      final dir = Directory(_bucketPath(temp, bucket));
      final marker = File(
        '${dir.path}${Platform.pathSeparator}keep-rec.move.pending',
      );
      await marker.writeAsString('not-json', flush: true);
      final moving = File(
        '${dir.path}${Platform.pathSeparator}keep-rec.gpx.moving',
      )..writeAsStringSync('stray');

      final next = FileLocalFlightStore(directoryProvider: () async => temp);
      expect(
        (await next.listFlights(bucket: bucket)).map((flight) => flight.id),
        ['keep-rec'],
      );
      expect(moving.existsSync(), isFalse);
      expect(File('${marker.path}.bad').existsSync(), isTrue);
      expect(
        File('${dir.path}${Platform.pathSeparator}keep-rec.gpx').existsSync(),
        isTrue,
      );

      await next.deleteMoveCrashLeftovers(bucket: bucket);
      expect(File('${marker.path}.bad').existsSync(), isFalse);
      expect(
        File('${dir.path}${Platform.pathSeparator}keep-rec.gpx').existsSync(),
        isTrue,
      );
    },
  );

  test(
    'L-169 a tmp a few seconds ahead survives and one past the skew limit does not',
    () async {
      final temp = await Directory.systemTemp.createTemp('l169_skew_');
      addTearDown(() => temp.delete(recursive: true));
      final first = FileLocalFlightStore(directoryProvider: () async => temp);
      await first.save(
        sampleLocalFlight('rec1', 'CC-REC', 1700000000000, fixes: _fixes),
        bucket: LocalFlightStore.guestBucket,
      );
      final dir = Directory(_bucketPath(temp, LocalFlightStore.guestBucket));
      final near = File('${dir.path}${Platform.pathSeparator}near.gpx.tmp')
        ..writeAsStringSync('in-flight');
      near.setLastModifiedSync(DateTime.now().add(const Duration(seconds: 5)));
      final far = File('${dir.path}${Platform.pathSeparator}far.gpx.tmp')
        ..writeAsStringSync('bogus');
      far.setLastModifiedSync(
        DateTime.now().add(
          localFlightTmpFutureSkew + const Duration(minutes: 1),
        ),
      );
      final fresh = File('${dir.path}${Platform.pathSeparator}fresh.gpx.tmp')
        ..writeAsStringSync('now');

      final second = FileLocalFlightStore(directoryProvider: () async => temp);
      expect(
        (await second.listFlights(
          bucket: LocalFlightStore.guestBucket,
        )).map((flight) => flight.id),
        ['rec1'],
      );
      expect(near.existsSync(), isTrue);
      expect(fresh.existsSync(), isTrue);
      expect(far.existsSync(), isFalse);
      expect(
        File('${dir.path}${Platform.pathSeparator}rec1.gpx').existsSync(),
        isTrue,
      );
    },
  );

  test(
    'L-169 overlapping sweeps keep tmp files written a few seconds ahead',
    () async {
      final temp = await Directory.systemTemp.createTemp('l169_race_');
      addTearDown(() => temp.delete(recursive: true));
      final first = FileLocalFlightStore(directoryProvider: () async => temp);
      await first.save(
        sampleLocalFlight('rec1', 'CC-REC', 1700000000000, fixes: _fixes),
        bucket: LocalFlightStore.guestBucket,
      );
      final dir = Directory(_bucketPath(temp, LocalFlightStore.guestBucket));
      final ahead = DateTime.now().add(const Duration(seconds: 5));
      final names = <String>[];
      for (var i = 0; i < 40; i++) {
        final name = 'w$i.gpx.tmp';
        names.add(name);
        final file = File('${dir.path}${Platform.pathSeparator}$name')
          ..writeAsStringSync('byte-$i');
        file.setLastModifiedSync(ahead);
      }
      final bogus = File('${dir.path}${Platform.pathSeparator}bogus.gpx.tmp')
        ..writeAsStringSync('later');
      bogus.setLastModifiedSync(
        DateTime.now().add(localFlightTmpFutureSkew + const Duration(hours: 1)),
      );
      final stale = File('${dir.path}${Platform.pathSeparator}stale.gpx.tmp')
        ..writeAsStringSync('old');
      stale.setLastModifiedSync(
        DateTime.now().subtract(const Duration(minutes: 10)),
      );

      final left = FileLocalFlightStore(directoryProvider: () async => temp);
      final right = FileLocalFlightStore(directoryProvider: () async => temp);
      await Future.wait([
        left.listFlights(bucket: LocalFlightStore.guestBucket),
        right.listFlights(bucket: LocalFlightStore.guestBucket),
      ]);

      for (final name in names) {
        expect(
          File('${dir.path}${Platform.pathSeparator}$name').existsSync(),
          isTrue,
          reason: name,
        );
      }
      expect(bogus.existsSync(), isFalse);
      expect(stale.existsSync(), isFalse);
      expect(
        File('${dir.path}${Platform.pathSeparator}rec1.gpx').existsSync(),
        isTrue,
      );
    },
  );

  test(
    'L-166 a future tmp mtime is not treated as an in-flight writer',
    () async {
      final temp = await Directory.systemTemp.createTemp('l166_tmp_');
      addTearDown(() => temp.delete(recursive: true));
      final first = FileLocalFlightStore(directoryProvider: () async => temp);
      await first.save(
        sampleLocalFlight('rec1', 'CC-REC', 1700000000000, fixes: _fixes),
        bucket: LocalFlightStore.guestBucket,
      );
      final dir = Directory(_bucketPath(temp, LocalFlightStore.guestBucket));
      final future = File('${dir.path}${Platform.pathSeparator}future.gpx.tmp')
        ..writeAsStringSync('ahead');
      future.setLastModifiedSync(DateTime.now().add(const Duration(days: 2)));
      final fresh = File('${dir.path}${Platform.pathSeparator}fresh.gpx.tmp')
        ..writeAsStringSync('in-flight');

      final second = FileLocalFlightStore(directoryProvider: () async => temp);
      expect(
        (await second.listFlights(
          bucket: LocalFlightStore.guestBucket,
        )).map((flight) => flight.id),
        ['rec1'],
      );
      expect(future.existsSync(), isFalse);
      expect(fresh.existsSync(), isTrue);
      expect(
        File('${dir.path}${Platform.pathSeparator}rec1.gpx').existsSync(),
        isTrue,
      );
    },
  );

  test(
    'L-167 Duration.zero removes a fresh share-cache file and a future one',
    () async {
      final dir = await Directory.systemTemp.createTemp('l167_sweep_');
      addTearDown(() => dir.delete(recursive: true));
      final cache = Directory('${dir.path}${Platform.pathSeparator}share_plus')
        ..createSync();
      final fresh = File('${cache.path}${Platform.pathSeparator}fresh.gpx')
        ..writeAsStringSync('<gpx/>');
      final future = File('${cache.path}${Platform.pathSeparator}future.gpx')
        ..writeAsStringSync('<gpx/>');
      future.setLastModifiedSync(DateTime.now().add(const Duration(days: 1)));
      final notes = File('${cache.path}${Platform.pathSeparator}notes.txt')
        ..writeAsStringSync('keep');
      final export = Directory(
        '${dir.path}${Platform.pathSeparator}flightvis-gpx-export',
      )..createSync();
      final recent = File('${export.path}${Platform.pathSeparator}recent.gpx')
        ..writeAsStringSync('<gpx/>');

      await LocalGpxExport.sweepStaleExportFiles(
        tempDirectory: () async => dir,
        olderThan: Duration.zero,
      );

      expect(fresh.existsSync(), isFalse);
      expect(future.existsSync(), isFalse);
      expect(recent.existsSync(), isFalse);
      expect(notes.existsSync(), isTrue);
    },
  );

  testWidgets(
    'L-166 and L-167 logout clears move leftovers and the share cache',
    (tester) async {
      tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
      addTearDown(tester.platformDispatcher.clearLocaleTestValue);
      final futureMs = DateTime.now().millisecondsSinceEpoch + 3600 * 1000;
      SharedPreferences.setMockInitialValues({
        PreferencesStore.permissionsOnboardingKey: true,
        PreferencesStore.checkinExpiresAtKey: futureMs,
        PreferencesStore.activeClubSlugKey: 'demo-club',
        PreferencesStore.activeClubNameKey: 'Club Demo',
      });
      final prefs = await PreferencesStore.open();
      final secure = _MemorySecure(
        sessionId: 'active-sess',
        deviceToken: 'tok_keep_me_0123456789abcdef0123456789',
      );
      final client = FlightVisClient(
        baseUrl: 'https://example.test',
        httpClient: http_testing.MockClient((request) async {
          if (request.url.path == FlightVisApiPaths.clubMe) {
            return http.Response(
              jsonEncode({
                'email_verified': true,
                'pilot': {
                  'id': 'p1',
                  'name': 'Pablo',
                  'email': 'pablo@example.test',
                  'status': 'approved',
                  'role': 'pilot',
                },
              }),
              200,
            );
          }
          if (request.url.path == FlightVisApiPaths.clubLogout) {
            return http.Response(jsonEncode({'ok': true}), 200);
          }
          return http.Response('{}', 200);
        }),
      );
      final repo = AppRepository(secure: secure, prefs: prefs, client: client);
      final docs = Directory.systemTemp.createTempSync('l166_logout_');
      final shareRoot = Directory.systemTemp.createTempSync('l167_logout_');
      addTearDown(() {
        if (docs.existsSync()) docs.deleteSync(recursive: true);
        if (shareRoot.existsSync()) shareRoot.deleteSync(recursive: true);
      });
      final store = FileLocalFlightStore(directoryProvider: () async => docs);
      final bucket = LocalFlightStore.bucketForPilotId('p1');
      await tester.runAsync(
        () => store.save(
          sampleLocalFlight('keep-rec', 'CC-OK', 1700000000000, fixes: _fixes),
          bucket: bucket,
        ),
      );

      await tester.pumpWidget(
        FlightVisApp(
          autoStartDistress: false,
          repo: repo,
          bindPlatformDeepLinks: false,
          stopStickyTrackerOnRestore: false,
          trackingService: TrackingService(
            tracker: _FakeTracker(),
            fixSource: InMemoryLocalFixSource(),
          ),
          permissions: _GrantedPermissions(),
          localFlightStore: store,
          uploadQueue: InMemoryFixUploadQueueStore(),
          tileProvider: FakeTileProvider(),
          enableMapPolling: false,
          gpxExportTempDirectory: () async => shareRoot,
        ),
      );
      await _pumpUntil(
        tester,
        () => find.byKey(FlightVisTestKeys.hub).evaluate().isNotEmpty,
        yieldRealIo: true,
      );

      final accountDir = Directory(_bucketPath(docs, bucket));
      final guestDir = Directory(
        _bucketPath(docs, LocalFlightStore.guestBucket),
      )..createSync(recursive: true);
      final accountBad = File(
        '${accountDir.path}${Platform.pathSeparator}keep-rec.move.pending.bad',
      )..writeAsStringSync('{}');
      final accountMoving = File(
        '${accountDir.path}${Platform.pathSeparator}orphan.gpx.moving',
      )..writeAsStringSync('stray');
      final guestBad = File(
        '${guestDir.path}${Platform.pathSeparator}guest.move.pending.bad',
      )..writeAsStringSync('{}');
      final guestMoving = File(
        '${guestDir.path}${Platform.pathSeparator}guest.gpx.moving',
      )..writeAsStringSync('stray');
      final cache = Directory(
        '${shareRoot.path}${Platform.pathSeparator}share_plus',
      )..createSync();
      final freshShare = File('${cache.path}${Platform.pathSeparator}fresh.gpx')
        ..writeAsStringSync('<gpx version="1.1"/>');
      final futureShare = File(
        '${cache.path}${Platform.pathSeparator}future.gpx',
      )..writeAsStringSync('<gpx version="1.1"/>');
      futureShare.setLastModifiedSync(
        DateTime.now().add(const Duration(days: 1)),
      );
      final exportDir = Directory(
        '${shareRoot.path}${Platform.pathSeparator}flightvis-gpx-export',
      )..createSync();
      final exportFile = File(
        '${exportDir.path}${Platform.pathSeparator}recent.gpx',
      )..writeAsStringSync('<gpx version="1.1"/>');

      await tester.tap(find.byIcon(Icons.logout));
      await _pumpUntil(
        tester,
        () =>
            !accountBad.existsSync() &&
            !accountMoving.existsSync() &&
            !guestBad.existsSync() &&
            !guestMoving.existsSync() &&
            !freshShare.existsSync() &&
            !futureShare.existsSync() &&
            !exportFile.existsSync(),
        yieldRealIo: true,
      );

      expect(accountBad.existsSync(), isFalse);
      expect(accountMoving.existsSync(), isFalse);
      expect(guestBad.existsSync(), isFalse);
      expect(guestMoving.existsSync(), isFalse);
      expect(
        File(
          '${accountDir.path}${Platform.pathSeparator}keep-rec.gpx',
        ).existsSync(),
        isTrue,
      );
      expect(freshShare.existsSync(), isFalse);
      expect(futureShare.existsSync(), isFalse);
      expect(exportFile.existsSync(), isFalse);
      expect(find.byKey(FlightVisTestKeys.hub), findsOneWidget);
    },
  );

  testWidgets('logout still sweeps when the native queue clear throws', (
    tester,
  ) async {
    tester.platformDispatcher.localeTestValue = const Locale('es', 'CL');
    addTearDown(tester.platformDispatcher.clearLocaleTestValue);
    final futureMs = DateTime.now().millisecondsSinceEpoch + 3600 * 1000;
    SharedPreferences.setMockInitialValues({
      PreferencesStore.permissionsOnboardingKey: true,
      PreferencesStore.checkinExpiresAtKey: futureMs,
      PreferencesStore.activeClubSlugKey: 'demo-club',
      PreferencesStore.activeClubNameKey: 'Club Demo',
    });
    final prefs = await PreferencesStore.open();
    final secure = _MemorySecure(
      sessionId: 'active-sess',
      deviceToken: 'tok_keep_me_0123456789abcdef0123456789',
    );
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      httpClient: http_testing.MockClient((request) async {
        if (request.url.path == FlightVisApiPaths.clubMe) {
          return http.Response(
            jsonEncode({
              'email_verified': true,
              'pilot': {
                'id': 'p1',
                'name': 'Pablo',
                'email': 'pablo@example.test',
                'status': 'approved',
                'role': 'pilot',
              },
            }),
            200,
          );
        }
        if (request.url.path == FlightVisApiPaths.clubLogout) {
          return http.Response(jsonEncode({'ok': true}), 200);
        }
        return http.Response('{}', 200);
      }),
    );
    final repo = AppRepository(secure: secure, prefs: prefs, client: client);
    final docs = Directory.systemTemp.createTempSync('l168_throw_');
    final shareRoot = Directory.systemTemp.createTempSync('l168_share_');
    addTearDown(() {
      if (docs.existsSync()) docs.deleteSync(recursive: true);
      if (shareRoot.existsSync()) shareRoot.deleteSync(recursive: true);
    });
    final store = FileLocalFlightStore(directoryProvider: () async => docs);
    final bucket = LocalFlightStore.bucketForPilotId('p1');
    await tester.runAsync(
      () => store.save(
        sampleLocalFlight('keep-rec', 'CC-OK', 1700000000000, fixes: _fixes),
        bucket: bucket,
      ),
    );

    await tester.pumpWidget(
      FlightVisApp(
        autoStartDistress: false,
        repo: repo,
        bindPlatformDeepLinks: false,
        stopStickyTrackerOnRestore: false,
        trackingService: TrackingService(
          tracker: _FakeTracker(),
          fixSource: InMemoryLocalFixSource(),
          nativeFixQueue: _ThrowingFixQueue(),
        ),
        permissions: _GrantedPermissions(),
        localFlightStore: store,
        uploadQueue: InMemoryFixUploadQueueStore(),
        tileProvider: FakeTileProvider(),
        enableMapPolling: false,
        gpxExportTempDirectory: () async => shareRoot,
      ),
    );
    await _pumpUntil(
      tester,
      () => find.byKey(FlightVisTestKeys.hub).evaluate().isNotEmpty,
      yieldRealIo: true,
    );

    final accountDir = Directory(_bucketPath(docs, bucket));
    final accountBad = File(
      '${accountDir.path}${Platform.pathSeparator}keep-rec.move.pending.bad',
    )..writeAsStringSync('{}');
    final cache = Directory(
      '${shareRoot.path}${Platform.pathSeparator}share_plus',
    )..createSync();
    final freshShare = File('${cache.path}${Platform.pathSeparator}fresh.gpx')
      ..writeAsStringSync('<gpx version="1.1"/>');

    await tester.tap(find.byIcon(Icons.logout));
    await _pumpUntil(
      tester,
      () => !accountBad.existsSync() && !freshShare.existsSync(),
      yieldRealIo: true,
    );

    expect(accountBad.existsSync(), isFalse);
    expect(freshShare.existsSync(), isFalse);
    expect(
      File(
        '${accountDir.path}${Platform.pathSeparator}keep-rec.gpx',
      ).existsSync(),
      isTrue,
    );
    expect(find.byKey(FlightVisTestKeys.hub), findsOneWidget);
  });

  test('CREATE_DOCUMENT does not grant a write URI permission', () {
    final source =
        File(
          'android/app/src/main/kotlin/cl/heavenly/flightvis/MainActivity.kt',
        ).readAsStringSync();
    expect(source, isNot(contains('FLAG_GRANT_WRITE_URI_PERMISSION')));
    final write = source.indexOf('fun writeBytesAtomically');
    final rename = source.indexOf('tmp.renameTo(target)');
    expect(write, greaterThan(0));
    expect(rename, greaterThan(write));
    final onCreate = source.indexOf('override fun onCreate');
    final dropTemps = source.indexOf('deletePendingTemps()');
    expect(onCreate, greaterThan(0));
    expect(dropTemps, greaterThan(onCreate));
    expect(source, contains('pending.gpx.tmp'));
  });
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  bool yieldRealIo = false,
}) async {
  for (var i = 0; i < 80; i++) {
    if (condition()) return;
    if (yieldRealIo) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
  final error = tester.takeException();
  fail('timed out waiting for logout cleanup; exception=$error');
}

String _bucketPath(Directory root, String bucket) =>
    '${root.path}${Platform.pathSeparator}local_flights${Platform.pathSeparator}$bucket';

class _ThrowingFixQueue extends NativeFixQueueBridge {
  @override
  Future<void> clearAll() async {
    throw StateError('native queue unavailable');
  }
}

class _FakeTracker extends Fake implements TraccarClientSdk {
  @override
  Future<void> init(Config config) async {}

  @override
  Future<void> setConfig(Config config) async {}

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<bool> isTracking() async => false;

  @override
  Future<List<LogEntry>> getLogs() async => const [];
}

class _GrantedPermissions extends FlightPermissionsClient {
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

class _MemorySecure extends SecureStore {
  _MemorySecure({this.sessionId, this.deviceToken});

  String? sessionId;
  String? deviceToken;

  @override
  Future<String?> readDeviceToken() async => deviceToken;

  @override
  Future<String?> readSessionId() async => sessionId;

  @override
  Future<void> writeDeviceToken(String token) async =>
      deviceToken = token.trim();

  @override
  Future<void> writeSessionId(String id) async => sessionId = id.trim();

  @override
  Future<void> clearDeviceToken() async => deviceToken = null;

  @override
  Future<void> clearSessionId() async => sessionId = null;

  @override
  Future<void> clearAll() async {
    deviceToken = null;
    sessionId = null;
  }
}
