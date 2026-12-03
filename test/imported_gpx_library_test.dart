// Synthetic coordinates only. No real flights.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/l10n/app_localizations_es.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/map/globe_bridge.dart';
import 'package:flight_vis/screens/local_flights_list_screen.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/services/gpx_document_picker.dart';
import 'package:flight_vis/services/gpx_import_limits.dart';
import 'package:flight_vis/services/gpx_user_import.dart';
import 'package:flight_vis/services/imported_gpx_library.dart';
import 'package:flight_vis/storage/imported_gpx_quota.dart';
import 'package:flight_vis/services/local_gpx_export.dart';
import 'package:flight_vis/services/stored_track.dart';
import 'package:flight_vis/storage/gpx_import_idempotency_store.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/storage/secure_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/fake_globe_webview.dart';
import 'helpers/fake_tile_provider.dart';
import 'helpers/sample_local_flight.dart';

const _flightId = 'abc123';
const _otherId = 'def456';
const _uuid = '11111111-1111-4111-8111-111111111111';
const _bucket = 'acct_import_test';
const _otherBucket = 'acct_other_test';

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

  test('persists original bytes, loads points, and upserts the UUID', () async {
    final temp = await Directory.systemTemp.createTemp('gpx_import_');
    addTearDown(() => temp.delete(recursive: true));
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    final bytes = utf8.encode(_gpx);

    expect(
      await persistImportedGpx(
        store: store,
        flightId: _flightId,
        flightUuid: _uuid,
        bytes: bytes,
        bucket: _bucket,
      ),
      ImportedGpxWrite.saved,
    );
    final listed = await store.listFlights(bucket: _bucket);
    expect(listed, hasLength(1));
    expect(listed.single.tail, 'CC-DEMO');
    expect(listed.single.flightUuid, _uuid);
    expect(listed.single.fixes, isEmpty);
    expect(listed.single.trackDeferred, isTrue);
    expect(listed.single.pointCount, 2);
    expect(listed.single.duration, const Duration(minutes: 5));
    final opened = await store.loadFlightForOpen(_flightId, bucket: _bucket);
    expect(opened!.fixes, hasLength(2));
    expect(opened.fixes.first.latitude, -33.45);
    expect(await gpxFile(temp, _bucket, _flightId).readAsBytes(), bytes);

    final track = await LocalGpxExport().loadTrack(
      flight: listed.single,
      store: store,
      storageBucket: _bucket,
    );
    expect(track.originalGpxXml, _gpx);
    expect(utf8.encode(track.bytesForExport()!), bytes);

    final replay = FlightReplayTrack.fromLocalFlight(opened);
    expect(replay, isNotNull);
    expect(replay!.samples, hasLength(2));
    expect(replay.samples.first.latitude, -33.45);
    final fromBytes = await FlightReplayTrack.fromGpxXml(
      (await store.readGpxXml(_flightId, bucket: _bucket))!,
    );
    expect(fromBytes!.samples, hasLength(2));

    expect(
      await persistImportedGpx(
        store: store,
        flightId: _otherId,
        flightUuid: _uuid,
        bytes: bytes,
        bucket: _bucket,
      ),
      ImportedGpxWrite.saved,
    );
    expect(await store.listFlights(bucket: _bucket), hasLength(1));
    expect((await store.listFlights(bucket: _bucket)).single.id, _otherId);
    expect(await gpxFile(temp, _bucket, _flightId).exists(), isFalse);
  });

  test('buckets stay separate and logout clears only imports', () async {
    final temp = await Directory.systemTemp.createTemp('gpx_import_buckets_');
    addTearDown(() => temp.delete(recursive: true));
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    final bytes = utf8.encode(_gpx);
    await persistImportedGpx(
      store: store,
      flightId: _flightId,
      flightUuid: _uuid,
      bytes: bytes,
      bucket: _bucket,
    );
    await persistImportedGpx(
      store: store,
      flightId: _flightId,
      flightUuid: _uuid,
      bytes: bytes,
      bucket: _otherBucket,
    );
    await store.save(
      sampleLocalFlight('rec1', 'CC-REC', 1000),
      bucket: _bucket,
    );
    expect(await store.listFlights(bucket: _bucket), hasLength(2));
    expect(await store.listFlights(bucket: _otherBucket), hasLength(1));

    await clearImportedGpxForBuckets(store, [_bucket]);
    final left = await store.listFlights(bucket: _bucket);
    expect(left, hasLength(1));
    expect(left.single.id, 'rec1');
    expect(await store.listFlights(bucket: _otherBucket), hasLength(1));
    expect(await gpxFile(temp, _bucket, _flightId).exists(), isFalse);
  });

  test('oversize and error statuses persist nothing', () async {
    final store = InMemoryLocalFlightStore();
    final tooBig = Uint8List(GpxImportLimits.maxBytes + 1);
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _flightId,
        flightUuid: _uuid,
        bytes: tooBig,
        bucket: _bucket,
      ),
      ImportedGpxWrite.rejected,
    );
    expect(await store.listFlights(bucket: _bucket), isEmpty);

    final es = AppLocalizationsEs();
    for (final status in [409, 413, 429, 403, 400]) {
      final result = await GpxUserImporter(
        baseUrl: 'https://example.test',
        accountId: _bucket,
        store: GpxImportIdempotencyStore(
          readJson: () async => null,
          writeJson: (_) async {},
          newUuid: () => _uuid,
        ),
        upload: ({
          required List<int> gpxBytes,
          required String flightUuid,
          void Function(int sent, int total)? onUploadProgress,
        }) async {
          throw FlightVisException('no', statusCode: status);
        },
      ).importBytes(utf8.encode(_gpx), es);
      expect(result.keepLocalCopy, isFalse);
      expect(result.flightId, isNull);
    }
  });

  testWidgets('import shows the flight, exports the same bytes, and replays', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final bytes = utf8.encode(_gpx);
    final store = InMemoryLocalFlightStore();
    final exported = _RecordingExporter();
    var uploads = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      deviceToken: 'device-token-not-in-url',
      httpClient: MockClient((request) async {
        uploads++;
        return http.Response(
          jsonEncode({
            'flightId': _flightId,
            'created': uploads == 1,
            'duplicatesDropped': 0,
          }),
          uploads == 1 ? 201 : 200,
        );
      }),
    );
    final repo = AppRepository(
      secure: _FakeSecure(),
      prefs: prefs,
      client: client,
    );
    final globe = FakeGlobeWebViewController();

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: LocalFlightsListScreen(
          repo: repo,
          store: store,
          accountBucket: _bucket,
          tileProvider: FakeTileProvider(),
          gpxPicker: _ScriptedPicker(GpxPickReady(bytes)),
          gpxIdempotencyStore: GpxImportIdempotencyStore(
            readJson: () async => null,
            writeJson: (_) async {},
            newUuid: () => _uuid,
          ),
          gpxExporter: exported,
          replayGlobeControllerFactory: () => globe,
          replayIsOnline: () async => true,
          globeThrottleInterval: Duration.zero,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<LocalFlightsListScreen>(find.byType(LocalFlightsListScreen))
          .globeThrottleInterval,
      Duration.zero,
    );

    await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
    await _flushRealAsync(tester);
    await tester.pump();
    expect(find.text('Vuelo importado.'), findsOneWidget);
    expect(find.text('CC-DEMO'), findsOneWidget);
    expect(await store.readGpxXml(_flightId, bucket: _bucket), _gpx);

    await tester.tap(find.text('Aceptar'));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(FlightVisTestKeys.localFlightItemMenu(_flightId)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Exportar GPX').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(FlightVisTestKeys.localFlightExportShare));
    await tester.pumpAndSettle();
    expect(exported.shared, isNotNull);
    expect(utf8.encode(exported.shared!.bytesForExport()!), bytes);
    expect(exported.shared!.originalGpxXml, _gpx);

    await tester.tap(
      find.byKey(FlightVisTestKeys.localFlightReplay(_flightId)),
    );
    await _flushRealAsync(tester);
    await tester.pumpAndSettle();
    expect(find.byKey(FlightVisTestKeys.replayScreen), findsOneWidget);
    expect(find.text('CC-DEMO'), findsWidgets);
    final opened = await tester.runAsync(
      () => store.loadFlightForOpen(_flightId, bucket: _bucket),
    );
    final replay = FlightReplayTrack.fromLocalFlight(opened!);
    expect(replay!.samples, hasLength(2));
    expect(replay.samples.first.latitude, -33.45);

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
    await _flushRealAsync(tester);
    await tester.pump();
    expect(find.text('Este vuelo ya estaba importado'), findsOneWidget);
    await tester.tap(find.text('Aceptar'));
    await tester.pumpAndSettle();
    expect(await store.listFlights(bucket: _bucket), hasLength(1));

    await tester.tap(
      find.byKey(FlightVisTestKeys.localFlightDelete(_flightId)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(FlightVisTestKeys.localFlightDeleteConfirm));
    await tester.pumpAndSettle();
    expect(find.text('CC-DEMO'), findsNothing);
    expect(await store.getFlight(_flightId, bucket: _bucket), isNull);
    expect(globeBridgeThrottleInterval, isNot(Duration.zero));
  });

  testWidgets('409 uuid_conflict does not create a library entry', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final store = InMemoryLocalFlightStore();
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      deviceToken: 'device-token-not-in-url',
      httpClient: MockClient((request) async {
        return http.Response(jsonEncode({'error': 'uuid_conflict'}), 409);
      }),
    );
    final repo = AppRepository(
      secure: _FakeSecure(),
      prefs: prefs,
      client: client,
    );
    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: LocalFlightsListScreen(
          repo: repo,
          store: store,
          accountBucket: _bucket,
          tileProvider: FakeTileProvider(),
          gpxPicker: _ScriptedPicker(GpxPickReady(utf8.encode(_gpx))),
          gpxIdempotencyStore: GpxImportIdempotencyStore(
            readJson: () async => null,
            writeJson: (_) async {},
            newUuid: () => _uuid,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
    await _flushRealAsync(tester);
    await tester.pump();
    expect(find.textContaining('identificador ya está en uso'), findsOneWidget);
    expect(find.text('CC-DEMO'), findsNothing);
    expect(await store.listFlights(bucket: _bucket), isEmpty);
  });
}

/// Lets Isolate.run and other real async work finish. Widget tests otherwise
/// stay inside fake async, where an isolate completion never arrives.
Future<void> _flushRealAsync(WidgetTester tester) {
  return tester.runAsync(
    () => Future<void>.delayed(const Duration(seconds: 2)),
  );
}

File gpxFile(Directory temp, String bucket, String id) => File(
  '${temp.path}${Platform.pathSeparator}local_flights'
  '${Platform.pathSeparator}$bucket${Platform.pathSeparator}$id.gpx',
);

class _ScriptedPicker extends GpxDocumentPicker {
  _ScriptedPicker(this.outcome);
  final GpxPickOutcome outcome;

  @override
  Future<GpxPickOutcome> pick() async => outcome;
}

class _RecordingExporter implements GpxExporter {
  StoredTrack? shared;

  @override
  Future<StoredTrack> loadTrack({
    required LocalFlight flight,
    required LocalFlightStore store,
    required String storageBucket,
  }) {
    return LocalGpxExport().loadTrack(
      flight: flight,
      store: store,
      storageBucket: storageBucket,
    );
  }

  @override
  Future<void> share(StoredTrack track, {Rect? sharePositionOrigin}) async {
    shared = track;
  }

  @override
  Future<GpxSaveOutcome> saveToDownloads(
    StoredTrack track, {
    Rect? sharePositionOrigin,
  }) async {
    return const GpxSaveOutcome(GpxSaveKind.cancelled);
  }
}

class _FakeSecure extends SecureStore {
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
