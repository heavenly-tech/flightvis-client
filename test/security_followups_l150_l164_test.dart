// Synthetic coordinates only. No real flights.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/screens/local_flights_list_screen.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/services/imported_gpx_library.dart';
import 'package:flight_vis/services/local_gpx_export.dart';
import 'package:flight_vis/services/saf_save_uri.dart';
import 'package:flight_vis/services/stored_track.dart';
import 'package:flight_vis/storage/gpx_flight_codec.dart';
import 'package:flight_vis/storage/gpx_import_idempotency_store.dart';
import 'package:flight_vis/storage/imported_gpx_quota.dart';
import 'package:flight_vis/storage/imported_gpx_summary.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/fake_tile_provider.dart';
import 'helpers/sample_local_flight.dart';

const _uuid = '11111111-1111-4111-8111-111111111111';
const _uuid2 = '22222222-2222-4222-8222-222222222222';
const _secret = 'secret-flight-uuid-not-for-export';

const _gpx = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-example">
  <trk><name>CC-DEMO</name><trkseg>
    <trkpt lat="1.5000" lon="2.5000"><ele>10</ele><time>2024-06-01T12:00:00Z</time></trkpt>
    <trkpt lat="1.5100" lon="2.5100"><ele>12</ele><time>2024-06-01T12:05:00Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';

const _gpxOther = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-example">
  <trk><name>CC-KEEP</name><trkseg>
    <trkpt lat="1.6000" lon="2.6000"><ele>20</ele><time>2024-06-02T12:00:00Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('L-150 shared GPX stays until it is stale', () {
    test('the next share removes an old copy and keeps the new one', () async {
      final dir = await Directory.systemTemp.createTemp('gpx-keep');
      addTearDown(() => dir.delete(recursive: true));
      final cache = Directory('${dir.path}/share_plus')..createSync();
      final stale = File('${cache.path}/old.gpx')..writeAsStringSync('old');
      stale.setLastModifiedSync(
        DateTime.now().subtract(
          gpxSharedFileSafeAge + const Duration(minutes: 1),
        ),
      );
      final exporter = LocalGpxExport(
        tempDirectory: () async => dir,
        shareFile: (
          file, {
          required String subject,
          Rect? sharePositionOrigin,
        }) async {},
      );
      await exporter.share(
        StoredTrack.fromFlight(
          sampleLocalFlight('s1', 'CC-TST', 1700000000000),
          originalGpxXml: _gpx,
        ),
      );
      expect(stale.existsSync(), isFalse);
      final kept = Directory('${dir.path}/flightvis-gpx-export')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.gpx'))
          .toList();
      expect(kept, isNotEmpty);
    });
  });

  group('L-151 SAF result URI', () {
    const appId = 'cl.heavenly.flightvis';

    test('accepts a foreign content URI and rejects the rest', () {
      expect(
        safSaveUriRejection(
          Uri.parse(
            'content://com.android.externalstorage.documents/document/primary:Download',
          ),
          applicationId: appId,
        ),
        isNull,
      );
      expect(
        safSaveUriRejection(
          Uri.parse('file:///data/data/$appId/files/flightvis-gpx-saf/pending.gpx'),
          applicationId: appId,
        ),
        'unsupported_scheme',
      );
      expect(
        safSaveUriRejection(
          Uri.parse('https://flight.heavenly.cl/track.gpx'),
          applicationId: appId,
        ),
        'unsupported_scheme',
      );
      expect(
        safSaveUriRejection(
          Uri.parse('content://$appId.fileprovider/cache/share.gpx'),
          applicationId: appId,
        ),
        'own_authority',
      );
      expect(
        safSaveUriRejection(
          Uri.parse('content://$appId/files/pending.gpx'),
          applicationId: appId,
        ),
        'own_authority',
      );
      expect(
        safSaveUriRejection(Uri.parse('content:///no-host'), applicationId: appId),
        'missing_authority',
      );
    });

    test('MainActivity checks the URI before openOutputStream', () {
      final source = File(
        'android/app/src/main/kotlin/cl/heavenly/flightvis/MainActivity.kt',
      ).readAsStringSync();
      final check = source.indexOf('safSaveUriRejection(uri, applicationContext.packageName)');
      final open = source.indexOf('contentResolver.openOutputStream(uri)');
      expect(check, greaterThan(0));
      expect(open, greaterThan(check));
      expect(source, contains('errorCode = "rejected_uri"'));
    });

    test('a rejected save clears the pending payload and stays a platform error', () async {
      const channel = MethodChannel(gpxExportChannelName);
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            if (call.method == 'listDownloadFileNames') return const <String>[];
            if (call.method == 'clearPendingGpxSave') return null;
            throw PlatformException(code: gpxSaveRejectedUriCode, message: 'own_authority');
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });
      await expectLater(
        LocalGpxExport(channel: channel).saveToDownloads(
          StoredTrack.fromFlight(sampleLocalFlight('s1', 'CC-TST', 1700000000000)),
        ),
        throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            gpxSaveRejectedUriCode,
          ),
        ),
      );
      expect(calls, contains('clearPendingGpxSave'));
    });
  });

  test('L-154 a fresh temp file survives another store opening', () async {
    final temp = await Directory.systemTemp.createTemp('l154_');
    addTearDown(() => temp.delete(recursive: true));
    final first = FileLocalFlightStore(directoryProvider: () async => temp);
    await first.save(
      sampleLocalFlight('rec1', 'CC-REC', 1700000000000),
      bucket: LocalFlightStore.guestBucket,
    );
    final dir = Directory(
      '${temp.path}${Platform.pathSeparator}local_flights${Platform.pathSeparator}guest',
    );
    final fresh = File('${dir.path}${Platform.pathSeparator}rec1.gpx.tmp')
      ..writeAsStringSync('in-flight');
    final stale = File('${dir.path}${Platform.pathSeparator}old.gpx.tmp')
      ..writeAsStringSync('leftover');
    stale.setLastModifiedSync(
      DateTime.now().subtract(
        localFlightLeftoverTmpMinAge + const Duration(minutes: 1),
      ),
    );
    final second = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      (await second.listFlights(bucket: LocalFlightStore.guestBucket))
          .map((flight) => flight.id),
      ['rec1'],
    );
    expect(fresh.existsSync(), isTrue);
    expect(stale.existsSync(), isFalse);
    expect(
      File('${dir.path}${Platform.pathSeparator}rec1.gpx').existsSync(),
      isTrue,
    );
  });

  test('L-155 a corrupt sidecar stays in the list with a fallback date', () async {
    final temp = await Directory.systemTemp.createTemp('l155_');
    addTearDown(() => temp.delete(recursive: true));
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    await store.save(
      sampleLocalFlight('ok', 'CC-OK', 1700000000000),
      bucket: LocalFlightStore.guestBucket,
    );
    final dir = Directory(
      '${temp.path}${Platform.pathSeparator}local_flights${Platform.pathSeparator}guest',
    );
    const huge = LocalFlight.maxDateTimeEpochMs + 1;
    await File('${dir.path}${Platform.pathSeparator}bad.gpx').writeAsString(
      _gpx,
      flush: true,
    );
    final sidecar = File('${dir.path}${Platform.pathSeparator}bad.import.json');
    await sidecar.writeAsString(
      jsonEncode({
        'flightUuid': _uuid,
        'summary': {
          'pointCount': 2,
          'startedAtMs': huge,
          'endedAtMs': huge,
          'durationMs': 0,
          'minLat': 1.5,
          'maxLat': 1.51,
          'minLon': 2.5,
          'maxLon': 2.51,
          'tail': 'CC-BAD',
        },
      }),
      flush: true,
    );
    expect(ImportedFlightSummary.fromJson({
      'pointCount': 2,
      'startedAtMs': huge,
      'endedAtMs': huge,
      'minLat': 1.5,
      'maxLat': 1.51,
      'minLon': 2.5,
      'maxLon': 2.51,
    }), isNull);

    final opened = FileLocalFlightStore(directoryProvider: () async => temp);
    final listed = await opened.listFlights(bucket: LocalFlightStore.guestBucket);
    expect(listed.map((flight) => flight.id), containsAll(['ok', 'bad']));
    final bad = listed.singleWhere((flight) => flight.id == 'bad');
    expect(bad.summaryTimeKnown, isFalse);
    expect(bad.pointCount, 2);
    expect(bad.tail, 'CC-BAD');
    expect(LocalFlight.epochMsFitsDateTime(bad.startedAtMs), isTrue);
    expect(jsonDecode(await sidecar.readAsString()), contains('summary'));
    expect(
      (jsonDecode(await sidecar.readAsString()) as Map)['summary']['startedAtMs'],
      huge,
    );
  });

  testWidgets('L-155 the list shows a fallback date instead of throwing', (
    tester,
  ) async {
    const huge = LocalFlight.maxDateTimeEpochMs + 1;
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final repo = AppRepository(
      secure: _MemorySecure(),
      prefs: prefs,
      client: FlightVisClient(baseUrl: 'https://example.test'),
    );
    final memory = InMemoryLocalFlightStore(
      initial: [
        sampleLocalFlight('ok', 'CC-OK', 1700000000000),
        LocalFlight(
          id: 'bad',
          flightUuid: _uuid,
          startedAtMs: huge,
          endedAtMs: huge + 10,
          tail: 'CC-BAD',
          fixes: const [],
          summaryPointCount: 2,
        ),
      ],
    );
    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: LocalFlightsListScreen(
          repo: repo,
          store: memory,
          tileProvider: FakeTileProvider(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('CC-OK'), findsOneWidget);
    expect(find.text('CC-BAD'), findsOneWidget);
    expect(find.textContaining('Fecha no disponible'), findsOneWidget);
    expect(find.textContaining('2023-'), findsWidgets);
  });

  test('L-156 save refuses an imported flight', () async {
    final temp = await Directory.systemTemp.createTemp('l156_');
    addTearDown(() => temp.delete(recursive: true));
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
    final before = await store.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket);
    await expectLater(
      store.save(
        sampleLocalFlight(_uuid, 'CC-NEW', 1700000000000),
        bucket: LocalFlightStore.guestBucket,
      ),
      throwsA(isA<ImportedFlightSaveRefused>()),
    );
    expect(
      await store.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
      before,
    );
    expect(
      await store.isImportedCopy(_uuid, bucket: LocalFlightStore.guestBucket),
      isTrue,
    );

    final memory = InMemoryLocalFlightStore();
    expect(
      await persistImportedGpx(
        store: memory,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: bytes,
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    await expectLater(
      memory.save(
        sampleLocalFlight(_uuid, 'CC-NEW', 1700000000000),
        bucket: LocalFlightStore.guestBucket,
      ),
      throwsA(isA<ImportedFlightSaveRefused>()),
    );
    expect(await memory.readGpxXml(_uuid), utf8.decode(bytes));
  });

  testWidgets('L-156 a second tap does not open the flight twice', (tester) async {
    final gate = Completer<void>();
    final slow = _SlowOpenStore(
      initial: [sampleLocalFlight('t1', 'CC-TAP', 1700000000000)],
      gate: gate,
    );
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: LocalFlightsListScreen(
          repo: AppRepository(
            secure: _MemorySecure(),
            prefs: prefs,
            client: FlightVisClient(baseUrl: 'https://example.test'),
          ),
          store: slow,
          tileProvider: FakeTileProvider(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('CC-TAP'));
    await tester.pump();
    await tester.tap(find.text('CC-TAP'));
    await tester.pump();
    expect(slow.opens, 1);
    gate.complete();
    await tester.pump();
    await tester.pump();
    expect(slow.opens, 1);
    expect(find.text('CC-TAP'), findsWidgets);
  });

  test('L-157 a truncated GPX is never returned unredacted', () {
    final whole = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="synthetic" xmlns="http://www.topografix.com/GPX/1/1" xmlns:fv="https://flight.heavenly.cl/xmlns/gpx/1">
  <metadata><extensions>
    <fv:flight id="local-secret" flightUuid="$_secret" storageBucket="acct_secret" tail="CC-TST" startedAtMs="1700000000000" endedAtMs="1700000060000"/>
  </extensions></metadata>
  <trk><trkseg>
    <trkpt lat="1.25" lon="2.5"><ele>10</ele><time>2023-11-14T22:13:20.000Z</time></trkpt>
    <trkpt lat="1.26" lon="2.6"><ele>11</ele><time>2023-11-14T22:14:20.000Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';
    final truncated = whole.substring(0, whole.indexOf('<trkpt lat="1.26"') + 12);
    expect(truncated, contains(_secret));
    expect(truncated.trimRight().endsWith('</gpx>'), isFalse);
    final exported = GpxFlightCodec.redactForExport(truncated);
    expect(exported, isNot(truncated));
    if (exported != null) {
      expect(exported, isNot(contains(_secret)));
      expect(exported, isNot(contains('local-secret')));
      expect(exported, isNot(contains('acct_secret')));
      expect(exported, isNot(contains('storageBucket')));
    }
    final viaTrack = StoredTrack.fromFlight(
      sampleLocalFlight('t', 'CC-TST', 1700000000000, fixes: const []),
      originalGpxXml: truncated,
    ).bytesForExport();
    expect(viaTrack, isNot(truncated));
    if (viaTrack != null) {
      expect(viaTrack, isNot(contains(_secret)));
    }
  });

  test('L-161 different same-id bytes are both kept', () async {
    final temp = await Directory.systemTemp.createTemp('l161_');
    addTearDown(() => temp.delete(recursive: true));
    final bucket = 'acct_examplebucket';
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpx),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpxOther),
        bucket: bucket,
      ),
      ImportedGpxWrite.saved,
    );
    final moved = await store.moveFlights(
      fromBucket: LocalFlightStore.guestBucket,
      toBucket: bucket,
      flightIds: {_uuid},
    );
    expect(moved.moved, 0);
    expect(moved.skipped.single.reason, LocalFlightMoveSkipReason.differentCopy);
    expect(await store.readGpxXml(_uuid, bucket: bucket), _gpxOther);
    expect(
      await store.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
      _gpx,
    );

    final same = FileLocalFlightStore(directoryProvider: () async => temp);
    await File(
      '${temp.path}${Platform.pathSeparator}local_flights${Platform.pathSeparator}guest${Platform.pathSeparator}$_uuid.gpx',
    ).writeAsString(_gpxOther, flush: true);
    final duplicate = await same.moveFlights(
      fromBucket: LocalFlightStore.guestBucket,
      toBucket: bucket,
      flightIds: {_uuid},
    );
    expect(duplicate.moved, 1);
    expect(duplicate.skipped, isEmpty);
    expect(await same.readGpxXml(_uuid, bucket: bucket), _gpxOther);
    expect(
      await same.getFlight(_uuid, bucket: LocalFlightStore.guestBucket),
      isNull,
    );
  });

  test('L-162 recovery ignores a cross-account marker and a missing sidecar', () async {
    final temp = await Directory.systemTemp.createTemp('l162_');
    addTearDown(() => temp.delete(recursive: true));
    final acctA = 'acct_aaaa';
    final acctB = 'acct_bbbb';
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpx),
        bucket: acctB,
      ),
      ImportedGpxWrite.saved,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid2,
        flightUuid: _uuid2,
        bytes: utf8.encode(_gpxOther),
        bucket: acctA,
      ),
      ImportedGpxWrite.saved,
    );
    final root = Directory(
      '${temp.path}${Platform.pathSeparator}local_flights',
    );
    final dirA = Directory('${root.path}${Platform.pathSeparator}$acctA');
    final victim = utf8.encode(_gpx);
    final marker = File('${dirA.path}${Platform.pathSeparator}$_uuid.move.pending');
    await marker.writeAsString(
      jsonEncode({
        'v': 1,
        'sourceBucket': acctB,
        'bytes': victim.length,
        'sha256': sha256.convert(victim).toString(),
        'sidecar': true,
        'collision': true,
      }),
      flush: true,
    );
    await File('${dirA.path}${Platform.pathSeparator}$_uuid.gpx').writeAsBytes(
      victim,
      flush: true,
    );

    final next = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(await next.readGpxXml(_uuid, bucket: acctB), _gpx);
    expect(
      await next.isImportedCopy(_uuid, bucket: acctB),
      isTrue,
    );
    expect(marker.existsSync(), isFalse);

    final guestDir = Directory(
      '${root.path}${Platform.pathSeparator}${LocalFlightStore.guestBucket}',
    );
    await guestDir.create(recursive: true);
    await File('${guestDir.path}${Platform.pathSeparator}$_uuid2.gpx')
        .writeAsString(_gpxOther, flush: true);
    await File('${guestDir.path}${Platform.pathSeparator}$_uuid2.import.json')
        .writeAsString(
          jsonEncode({
            'flightUuid': _uuid2,
            'summary': {
              'pointCount': 1,
              'startedAtMs': 1700000000000,
              'endedAtMs': 1700000300000,
              'minLat': 1.6,
              'maxLat': 1.6,
              'minLon': 2.6,
              'maxLon': 2.6,
            },
          }),
          flush: true,
        );
    final destGpx = File('${dirA.path}${Platform.pathSeparator}$_uuid2.gpx');
    final destBytes = await destGpx.readAsBytes();
    await File('${dirA.path}${Platform.pathSeparator}$_uuid2.import.json').delete();
    await File('${dirA.path}${Platform.pathSeparator}$_uuid2.move.pending')
        .writeAsString(
          jsonEncode({
            'v': 1,
            'sourceBucket': LocalFlightStore.guestBucket,
            'bytes': destBytes.length,
            'sha256': sha256.convert(destBytes).toString(),
            'sidecar': true,
            'collision': false,
          }),
          flush: true,
        );
    final after = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      await after.readGpxXml(_uuid2, bucket: LocalFlightStore.guestBucket),
      _gpxOther,
    );
    expect(
      File('${guestDir.path}${Platform.pathSeparator}$_uuid2.import.json')
          .existsSync(),
      isTrue,
    );
  });

  test('L-163 a 1e999 marker does not break the store', () async {
    final temp = await Directory.systemTemp.createTemp('l163_');
    addTearDown(() => temp.delete(recursive: true));
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    await store.save(
      sampleLocalFlight('kept', 'CC-OK', 1700000000000),
      bucket: LocalFlightStore.guestBucket,
    );
    final dir = Directory(
      '${temp.path}${Platform.pathSeparator}local_flights${Platform.pathSeparator}guest',
    );
    final marker = File('${dir.path}${Platform.pathSeparator}kept.move.pending');
    await marker.writeAsString(
      '{"v":1,"sourceBucket":"guest","bytes":1e999,"sha256":"${'ab' * 32}","sidecar":false}',
      flush: true,
    );
    final gpx = File('${dir.path}${Platform.pathSeparator}kept.gpx');
    final before = await gpx.readAsString();
    final next = FileLocalFlightStore(directoryProvider: () async => temp);
    final listed = await next.listFlights(bucket: LocalFlightStore.guestBucket);
    expect(listed.map((flight) => flight.id), ['kept']);
    expect(await gpx.readAsString(), before);
    expect(marker.existsSync(), isFalse);
    expect(
      File('${marker.path}.bad').existsSync() || !marker.existsSync(),
      isTrue,
    );
    final again = await next.listFlights(bucket: LocalFlightStore.guestBucket);
    expect(again, hasLength(1));
  });

  test('L-164 destination quota leaves the guest copy in place', () async {
    final temp = await Directory.systemTemp.createTemp('l164_');
    addTearDown(() => temp.delete(recursive: true));
    const bucket = 'acct_quota';
    final store = FileLocalFlightStore(
      directoryProvider: () async => temp,
      importedQuotaCount: 1,
      importedQuotaBytes: ImportedGpxQuota.maxBytesPerBucket,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpx),
        bucket: bucket,
      ),
      ImportedGpxWrite.saved,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid2,
        flightUuid: _uuid2,
        bytes: utf8.encode(_gpxOther),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    await store.save(
      sampleLocalFlight('rec', 'CC-REC', 1700000000000),
      bucket: LocalFlightStore.guestBucket,
    );
    final result = await store.moveFlights(
      fromBucket: LocalFlightStore.guestBucket,
      toBucket: bucket,
    );
    expect(result.moved, 1);
    expect(
      result.skipped.single,
      isA<LocalFlightMoveSkip>()
          .having((skip) => skip.id, 'id', _uuid2)
          .having(
            (skip) => skip.reason,
            'reason',
            LocalFlightMoveSkipReason.overQuota,
          ),
    );
    expect(
      await store.getFlight(_uuid2, bucket: LocalFlightStore.guestBucket),
      isNotNull,
    );
    expect(await store.getFlight(_uuid2, bucket: bucket), isNull);
    expect(await store.getFlight('rec', bucket: bucket), isNotNull);
    expect(
      await store.getFlight('rec', bucket: LocalFlightStore.guestBucket),
      isNull,
    );
  });

  test('a disposed adoption closure does not read the pilot', () {
    final pilot = PilotProfile(
      id: 'pilot-1',
      name: 'Ana',
      email: 'ana@example.test',
      status: 'approved',
      role: 'pilot',
    );
    expect(
      accountBucketWhileMounted(mounted: true, pilot: pilot),
      LocalFlightStore.bucketForPilot(pilot),
    );
    expect(accountBucketWhileMounted(mounted: false, pilot: pilot), isNull);
  });

  test('a BOM-prefixed GPX hashes like the same file without the BOM', () async {
    String? json;
    final store = GpxImportIdempotencyStore(
      readJson: () async => json,
      writeJson: (value) async => json = value,
      newUuid: () => _uuid,
    );
    final body = utf8.encode(_gpx);
    final withBom = <int>[0xEF, 0xBB, 0xBF, ...body];
    final first = await store.uuidFor(
      accountId: GpxImportIdempotencyStore.guestAccountScope,
      bytes: withBom,
    );
    final second = await store.uuidFor(
      accountId: GpxImportIdempotencyStore.guestAccountScope,
      bytes: body,
    );
    expect(second, first);
    await store.drop(
      accountId: GpxImportIdempotencyStore.guestAccountScope,
      bytes: body,
    );
    expect(json == null || !json!.contains(first), isTrue);
  });
}

class _SlowOpenStore extends InMemoryLocalFlightStore {
  _SlowOpenStore({required super.initial, required this.gate});

  final Completer<void> gate;
  int opens = 0;

  @override
  Future<LocalFlight?> loadFlightForOpen(String id, {String? bucket}) async {
    opens++;
    await gate.future;
    return super.loadFlightForOpen(id, bucket: bucket);
  }
}

class _MemorySecure extends SecureStore {
  String? sessionId;

  @override
  Future<String?> readDeviceToken() async => null;

  @override
  Future<String?> readSessionId() async => sessionId;

  @override
  Future<void> writeDeviceToken(String token) async {}

  @override
  Future<void> writeSessionId(String id) async => sessionId = id;

  @override
  Future<void> clearDeviceToken() async {}

  @override
  Future<void> clearSessionId() async => sessionId = null;

  @override
  Future<void> clearAll() async => sessionId = null;
}
