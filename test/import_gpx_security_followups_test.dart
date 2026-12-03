// Synthetic coordinates only. No real flights.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/l10n/app_localizations_es.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/services/gpx_document_picker.dart';
import 'package:flight_vis/services/imported_gpx_library.dart';
import 'package:flight_vis/storage/gpx_import_idempotency_store.dart';
import 'package:flight_vis/storage/imported_gpx_quota.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/widgets/import_gpx_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/sample_local_flight.dart';

const _uuid = '11111111-1111-4111-8111-111111111111';
const _uuid2 = '22222222-2222-4222-8222-222222222222';
const _bucket = 'acct_followup';

const _gpx = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-example">
  <metadata><time>2024-06-01T12:00:00Z</time></metadata>
  <trk><name>CC-DEMO</name><trkseg>
    <trkpt lat="-33.4500" lon="-70.6600"><ele>500</ele><time>2024-06-01T12:00:00Z</time></trkpt>
    <trkpt lat="-33.4600" lon="-70.6700"><ele>520</ele><time>2024-06-01T12:05:00Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('flight id is capped at 128 safe characters', () {
    expect(importedFlightIdMaxLength, 128);
    expect(isSafeImportedFlightId('abc_123-DEF'), isTrue);
    expect(isSafeImportedFlightId('a' * 128), isTrue);
    expect(isSafeImportedFlightId('a' * 129), isFalse);
    expect(isSafeImportedFlightId('../etc'), isFalse);
    expect(isSafeImportedFlightId('a/b'), isFalse);
    expect(isSafeImportedFlightId('abc.gpx'), isFalse);
    expect(isSafeImportedFlightId(''), isFalse);
  });

  test('bucket quota constant is 200 MiB and 500 copies', () {
    expect(ImportedGpxQuota.maxBytesPerBucket, 200 * 1024 * 1024);
    expect(ImportedGpxQuota.maxMegabytes, 200);
    expect(ImportedGpxQuota.maxFlightsPerBucket, 500);
    expect(
      importedCopyWithinQuota(
        existingBytes: 0,
        existingCount: 0,
        replacingBytes: 0,
        replacingCount: 0,
        incomingBytes: 10,
        maxBytes: 10,
        maxCount: 1,
      ),
      isTrue,
    );
    expect(
      importedCopyWithinQuota(
        existingBytes: 0,
        existingCount: 0,
        replacingBytes: 0,
        replacingCount: 0,
        incomingBytes: 11,
        maxBytes: 10,
        maxCount: 1,
      ),
      isFalse,
    );
    expect(
      importedCopyWithinQuota(
        existingBytes: 10,
        existingCount: 1,
        replacingBytes: 0,
        replacingCount: 0,
        incomingBytes: 1,
        maxBytes: 100,
        maxCount: 1,
      ),
      isFalse,
    );
    expect(
      importedCopyWithinQuota(
        existingBytes: 10,
        existingCount: 1,
        replacingBytes: 10,
        replacingCount: 1,
        incomingBytes: 40,
        maxBytes: 40,
        maxCount: 1,
      ),
      isTrue,
    );
  });

  test('refuses an unsafe id and a bucket that is over quota', () async {
    final store = InMemoryLocalFlightStore(
      importedQuotaBytes: _gpx.length + 8,
      importedQuotaCount: 1,
    );
    final bytes = utf8.encode(_gpx);
    expect(
      await persistImportedGpx(
        store: store,
        flightId: 'not/safe',
        flightUuid: _uuid,
        bytes: bytes,
        bucket: _bucket,
      ),
      ImportedGpxWrite.unsafeId,
    );
    expect(await store.listFlights(bucket: _bucket), isEmpty);

    expect(
      await persistImportedGpx(
        store: store,
        flightId: 'flight-a',
        flightUuid: _uuid,
        bytes: bytes,
        bucket: _bucket,
      ),
      ImportedGpxWrite.saved,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: 'flight-b',
        flightUuid: _uuid2,
        bytes: bytes,
        bucket: _bucket,
      ),
      ImportedGpxWrite.overQuota,
    );
    expect(await store.listFlights(bucket: _bucket), hasLength(1));
    expect(
      await persistImportedGpx(
        store: store,
        flightId: 'flight-c',
        flightUuid: _uuid,
        bytes: bytes,
        bucket: _bucket,
      ),
      ImportedGpxWrite.saved,
    );
    final listed = await store.listFlights(bucket: _bucket);
    expect(listed, hasLength(1));
    expect(listed.single.id, 'flight-c');
    expect(listed.single.fixes, isEmpty);
    expect(listed.single.pointCount, 2);
  });

  test(
    '1.7.1 sidecar is backfilled once and later lists skip the GPX',
    () async {
      final temp = await Directory.systemTemp.createTemp('gpx_backfill_');
      addTearDown(() => temp.delete(recursive: true));
      final store = FileLocalFlightStore(directoryProvider: () async => temp);
      final dir = await _bucketDir(temp);
      await dir.create(recursive: true);
      final gpx = File('${dir.path}${Platform.pathSeparator}abc123.gpx');
      final meta = File(
        '${dir.path}${Platform.pathSeparator}abc123.import.json',
      );
      await gpx.writeAsString(_gpx, flush: true);
      await meta.writeAsString(jsonEncode({'flightUuid': _uuid}), flush: true);

      final listed = await store.listFlights(bucket: _bucket);
      expect(listed, hasLength(1));
      expect(listed.single.fixes, isEmpty);
      expect(listed.single.pointCount, 2);
      expect(listed.single.tail, 'CC-DEMO');
      expect(listed.single.duration, const Duration(minutes: 5));
      final side =
          jsonDecode(await meta.readAsString()) as Map<String, dynamic>;
      final summary = side['summary'] as Map<String, dynamic>;
      expect(summary['pointCount'], 2);
      expect(summary['minLat'], closeTo(-33.46, 1e-6));
      expect(summary['maxLat'], closeTo(-33.45, 1e-6));
      expect(summary['minLon'], closeTo(-70.67, 1e-6));
      expect(summary['maxLon'], closeTo(-70.66, 1e-6));
      expect(summary['durationMs'], 5 * 60 * 1000);

      final opened = await store.loadFlightForOpen('abc123', bucket: _bucket);
      expect(opened!.fixes, hasLength(2));

      await gpx.writeAsString('not gpx', flush: true);
      final again = await store.listFlights(bucket: _bucket);
      expect(again, hasLength(1));
      expect(again.single.pointCount, 2);
      expect(again.single.fixes, isEmpty);
      final summaryOnly = await store.getFlight('abc123', bucket: _bucket);
      expect(summaryOnly!.fixes, isEmpty);
      expect(summaryOnly.pointCount, 2);
    },
  );

  test(
    'startup sweep removes tmp files and orphan GPX, keeps recordings',
    () async {
      final temp = await Directory.systemTemp.createTemp('gpx_sweep_');
      addTearDown(() => temp.delete(recursive: true));
      final first = FileLocalFlightStore(directoryProvider: () async => temp);
      await first.save(
        sampleLocalFlight('rec1', 'CC-REC', 1000),
        bucket: _bucket,
      );
      final dir = await _bucketDir(temp);
      final staleTmp = File('${dir.path}${Platform.pathSeparator}rec1.gpx.tmp')
        ..writeAsStringSync('partial', flush: true);
      staleTmp.setLastModifiedSync(
        DateTime.now().subtract(
          localFlightLeftoverTmpMinAge + const Duration(minutes: 1),
        ),
      );
      await File('${dir.path}${Platform.pathSeparator}orphan.gpx')
          .writeAsString(_gpx, flush: true);
      await File('${dir.path}${Platform.pathSeparator}half.import.pending')
          .writeAsString('1', flush: true);
      await File('${dir.path}${Platform.pathSeparator}half.gpx')
          .writeAsString(_gpx, flush: true);
      await File('${dir.path}${Platform.pathSeparator}ghost.import.json')
          .writeAsString('{"flightUuid":"$_uuid"}', flush: true);

      final second = FileLocalFlightStore(directoryProvider: () async => temp);
      final listed = await second.listFlights(bucket: _bucket);
      expect(listed.map((flight) => flight.id).toList(), ['rec1']);
      expect(
        await File('${dir.path}${Platform.pathSeparator}rec1.gpx').exists(),
        isTrue,
      );
      expect(
        await File('${dir.path}${Platform.pathSeparator}rec1.gpx.tmp').exists(),
        isFalse,
      );
      expect(
        await File('${dir.path}${Platform.pathSeparator}orphan.gpx').exists(),
        isFalse,
      );
      expect(
        await File('${dir.path}${Platform.pathSeparator}half.gpx').exists(),
        isFalse,
      );
      expect(
        await File('${dir.path}${Platform.pathSeparator}half.import.pending')
            .exists(),
        isFalse,
      );
      expect(
        await File('${dir.path}${Platform.pathSeparator}ghost.import.json')
            .exists(),
        isFalse,
      );
    },
  );

  test('idempotency rows clear on demand', () async {
    String? json;
    var n = 0;
    final store = GpxImportIdempotencyStore(
      readJson: () async => json,
      writeJson: (value) async => json = value,
      newUuid: () {
        n++;
        return n == 1 ? _uuid : _uuid2;
      },
    );
    expect(await store.uuidFor(accountId: 'acct', bytes: [1, 2, 3]), _uuid);
    await store.clear();
    expect(await store.uuidFor(accountId: 'acct', bytes: [1, 2, 3]), _uuid2);

    SharedPreferences.setMockInitialValues({
      PreferencesStore.gpxImportIdempotencyKey:
          '[{"a":"acct","h":"ab","u":"$_uuid","t":1}]',
    });
    final prefs = await PreferencesStore.open();
    expect(prefs.gpxImportIdempotencyJson(), isNotNull);
    await prefs.clearGpxImportIdempotency();
    expect(prefs.gpxImportIdempotencyJson(), isNull);
  });

  test('picker cache is attached to too-large and unreadable results', () {
    final cache = File('cache.gpx');
    expect(
      gpxPickCacheFile(gpxPickWithCache(const GpxPickTooLarge(), cache))?.path,
      cache.path,
    );
    expect(
      gpxPickCacheFile(gpxPickWithCache(const GpxPickUnreadable(), cache))
          ?.path,
      cache.path,
    );
    expect(gpxPickCacheFile(const GpxPickCancelled()), isNull);
  });

  testWidgets('upload still counts when the local copy cannot be saved', (
    tester,
  ) async {
    final es = AppLocalizationsEs();
    final quotaStore = InMemoryLocalFlightStore(importedQuotaBytes: 8);
    final throwing = _ThrowingImportStore();
    Future<void> attempt(LocalFlightStore store, String needle) async {
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: Scaffold(
            body: ImportGpxButton(
              signedIn: true,
              accountId: 'acct-1',
              client: FlightVisClient(
                baseUrl: 'https://example.test',
                httpClient: MockClient(
                  (request) async => http.Response(
                    jsonEncode({
                      'flightId': 'abc123',
                      'created': true,
                      'duplicatesDropped': 0,
                    }),
                    201,
                  ),
                ),
              ),
              baseUrl: 'https://example.test',
              store: GpxImportIdempotencyStore(
                readJson: () async => null,
                writeJson: (_) async {},
                newUuid: () => _uuid,
              ),
              picker: _ReadyPicker(utf8.encode(_gpx)),
              localFlights: store,
              localFlightBucket: _bucket,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 2)),
      );
      await tester.pump();
      expect(find.textContaining('Vuelo importado.'), findsOneWidget);
      expect(find.textContaining(needle), findsOneWidget);
      await tester.tap(find.text('Aceptar'));
      await tester.pumpAndSettle();
    }

    await attempt(
      quotaStore,
      es.importGpxLocalQuota(ImportedGpxQuota.maxMegabytes),
    );
    await attempt(throwing, es.importGpxLocalSaveFailed);
    expect(await quotaStore.listFlights(bucket: _bucket), isEmpty);
    expect(await throwing.listFlights(bucket: _bucket), isEmpty);
  });
}

Future<Directory> _bucketDir(Directory temp) async {
  return Directory(
    '${temp.path}${Platform.pathSeparator}local_flights'
    '${Platform.pathSeparator}$_bucket',
  );
}

class _ReadyPicker extends GpxDocumentPicker {
  _ReadyPicker(this.bytes);
  final List<int> bytes;

  @override
  Future<GpxPickOutcome> pick() async {
    final data = bytes is Uint8List
        ? bytes as Uint8List
        : Uint8List.fromList(bytes);
    return GpxPickReady(data);
  }
}

class _ThrowingImportStore extends InMemoryLocalFlightStore {
  @override
  Future<ImportedGpxWrite> saveImportedGpx({
    required LocalFlight flight,
    required List<int> gpxBytes,
    String? bucket,
  }) async {
    throw StateError('disk full');
  }
}
