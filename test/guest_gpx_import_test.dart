// Synthetic coordinates only. No real flights.
import 'dart:convert';
import 'dart:io';

import 'package:flight_vis/api/flight_vis_api_paths.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/map/globe_bridge.dart';
import 'package:flight_vis/models/import_flight_result.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/screens/local_flights_list_screen.dart';
import 'package:flight_vis/services/app_repository.dart';
import 'package:flight_vis/services/gpx_document_picker.dart';
import 'package:flight_vis/services/gpx_import_limits.dart';
import 'package:flight_vis/services/imported_gpx_library.dart';
import 'package:flight_vis/services/local_gpx_export.dart';
import 'package:flight_vis/storage/gpx_flight_codec.dart';
import 'package:flight_vis/services/stored_track.dart';
import 'package:flight_vis/storage/gpx_import_idempotency_store.dart';
import 'package:flight_vis/storage/imported_gpx_quota.dart';
import 'package:flight_vis/storage/local_flight_migration.dart';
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

const _uuid = '11111111-1111-4111-8111-111111111111';
const _uuid2 = '22222222-2222-4222-8222-222222222222';

const _gpx = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-example">
  <metadata><time>2024-06-01T12:00:00Z</time></metadata>
  <trk><name>CC-DEMO</name><trkseg>
    <trkpt lat="1.5000" lon="2.5000"><ele>10</ele><time>2024-06-01T12:00:00Z</time></trkpt>
    <trkpt lat="1.5100" lon="2.5100"><ele>12</ele><time>2024-06-01T12:05:00Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final pilotA = PilotProfile(
    id: 'pilot-guest-a',
    name: 'Ana',
    email: 'ana@example.test',
    status: 'approved',
    role: 'pilot',
  );
  final pilotB = PilotProfile(
    id: 'pilot-guest-b',
    name: 'Beto',
    email: 'beto@example.test',
    status: 'approved',
    role: 'pilot',
  );

  test(
    'guest copy stays on device and an account bucket is rejected',
    () async {
      final temp = await Directory.systemTemp.createTemp('guest_gpx_');
      addTearDown(() => temp.delete(recursive: true));
      final store = FileLocalFlightStore(directoryProvider: () async => temp);
      final bytes = utf8.encode(_gpx);
      final bucketA = LocalFlightStore.bucketForPilot(pilotA);

      expect(
        await persistImportedGpx(
          store: store,
          flightId: _uuid,
          flightUuid: _uuid,
          bytes: bytes,
          bucket: bucketA,
          onDeviceOnly: true,
        ),
        ImportedGpxWrite.rejected,
      );
      expect(await store.listFlights(bucket: bucketA), isEmpty);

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
      final listed = await store.listFlights(
        bucket: LocalFlightStore.guestBucket,
      );
      expect(listed, hasLength(1));
      expect(listed.single.cloudSyncState, LocalFlightCloudSyncState.localOnly);
      expect(listed.single.uploaded, isFalse);
      expect(listed.single.boundAccountBucket, isNull);
      expect(listed.single.remoteFlightId, isNull);
      expect(listed.single.flightUuid, _uuid);
      expect(await store.readGpxXml(_uuid), _gpx);

      final reopened = FileLocalFlightStore(
        directoryProvider: () async => temp,
      );
      final again = await reopened.listFlights(
        bucket: LocalFlightStore.guestBucket,
      );
      expect(again.single.cloudSyncState, LocalFlightCloudSyncState.localOnly);
      expect(again.single.boundAccountBucket, isNull);

      await store.save(
        sampleLocalFlight(
          'rec1',
          'CC-REC',
          1000,
          fixes: const [LocalFix(timeMs: 1000, latitude: 1.5, longitude: 2.5)],
        ),
        bucket: bucketA,
      );
      await persistImportedGpx(
        store: store,
        flightId: 'acct-copy',
        flightUuid: _uuid2,
        bytes: bytes,
        bucket: bucketA,
      );
      await clearImportedGpxForBuckets(store, [
        LocalFlightStore.guestBucket,
        bucketA,
        LocalFlightStore.bucketForPilot(pilotB),
      ]);
      expect(
        await store.listFlights(bucket: LocalFlightStore.guestBucket),
        hasLength(1),
      );
      final accountLeft = await store.listFlights(bucket: bucketA);
      expect(accountLeft, hasLength(1));
      expect(accountLeft.single.id, 'rec1');
      expect(
        await store.listFlights(
          bucket: LocalFlightStore.bucketForPilot(pilotB),
        ),
        isEmpty,
      );
    },
  );

  test('guest bucket keeps the file cap, parser limits, and quota', () async {
    final store = InMemoryLocalFlightStore(importedQuotaCount: 1);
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
        flightId: _uuid2,
        flightUuid: _uuid2,
        bytes: bytes,
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.overQuota,
    );
    expect(
      await store.listFlights(bucket: LocalFlightStore.guestBucket),
      hasLength(1),
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: 'too-big',
        flightUuid: '33333333-3333-4333-8333-333333333333',
        bytes: List<int>.filled(GpxImportLimits.maxBytes + 1, 0x20),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.rejected,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: 'empty-track',
        flightUuid: '44444444-4444-4444-8444-444444444444',
        bytes: utf8.encode('<gpx version="1.1"></gpx>'),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.rejected,
    );
    expect(
      await store.listFlights(bucket: LocalFlightStore.guestBucket),
      hasLength(1),
    );
    expect(ImportedGpxQuota.maxFlightsPerBucket, 500);
    expect(ImportedGpxQuota.maxBytesPerBucket, 200 * 1024 * 1024);
  });

  test(
    'accept uploads the same UUID and a decline or the wrong account does not',
    () async {
      final store = InMemoryLocalFlightStore();
      final bytes = utf8.encode(_gpx);
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: bytes,
        onDeviceOnly: true,
      );
      final bucketA = LocalFlightStore.bucketForPilot(pilotA);
      final bucketB = LocalFlightStore.bucketForPilot(pilotB);
      final posts = <_Post>[];

      Future<ImportFlightResult> upload({
        required List<int> gpxBytes,
        required String flightUuid,
        String? tail,
      }) async {
        posts.add(_Post(flightUuid, gpxBytes, tail));
        if (posts.length == 1) {
          throw FlightVisException('down', statusCode: 500);
        }
        return const ImportFlightResult(flightId: 'remote-1', created: false);
      }

      expect(
        await LocalFlightMigration.moveGuestFlightsToAccount(
          store: store,
          accountBucket: LocalFlightStore.guestBucket,
          flightIds: {_uuid},
          uploadBytes: upload,
        ),
        0,
      );
      expect(posts, isEmpty);
      expect(
        await store.getFlight(_uuid, bucket: LocalFlightStore.guestBucket),
        isNotNull,
      );

      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: bucketA,
        flightIds: {_uuid},
        uploadBytes: upload,
      );
      expect(posts, hasLength(1));
      expect(posts.single.uuid, _uuid);
      expect(posts.single.bytes, bytes);
      expect(
        await store.getFlight(_uuid, bucket: LocalFlightStore.guestBucket),
        isNull,
      );
      final failed = await store.getFlight(_uuid, bucket: bucketA);
      expect(failed!.cloudSyncState, LocalFlightCloudSyncState.failed);
      expect(failed.cloudUploadPermanentFailure, isFalse);
      expect(failed.flightUuid, _uuid);
      expect(failed.boundAccountBucket, bucketA);
      expect(await store.readGpxXml(_uuid, bucket: bucketA), _gpx);

      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: bucketB,
        flightIds: {_uuid},
        uploadBytes: upload,
      );
      expect(posts, hasLength(1));
      expect(await store.getFlight(_uuid, bucket: bucketB), isNull);

      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: bucketA,
        flightIds: {_uuid},
        uploadBytes: upload,
      );
      expect(posts, hasLength(2));
      expect(posts[1].uuid, _uuid);
      expect(posts[1].bytes, bytes);
      final saved = await store.getFlight(_uuid, bucket: bucketA);
      expect(saved!.cloudSyncState, LocalFlightCloudSyncState.cloudSaved);
      expect(saved.uploaded, isTrue);
      expect(saved.remoteFlightId, 'remote-1');
      expect(await store.listFlights(bucket: bucketA), hasLength(1));
      expect(
        await store.listFlights(bucket: LocalFlightStore.guestBucket),
        isEmpty,
      );

      posts.clear();
      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: bucketA,
        flightIds: {_uuid},
        uploadBytes: upload,
      );
      expect(posts, isEmpty);
    },
  );

  test('a uuid conflict does not mint a new UUID or upload again', () async {
    final store = InMemoryLocalFlightStore();
    await persistImportedGpx(
      store: store,
      flightId: _uuid,
      flightUuid: _uuid,
      bytes: utf8.encode(_gpx),
      onDeviceOnly: true,
    );
    final bucketA = LocalFlightStore.bucketForPilot(pilotA);
    var posts = 0;
    Future<ImportFlightResult> upload({
      required List<int> gpxBytes,
      required String flightUuid,
      String? tail,
    }) async {
      posts++;
      expect(flightUuid, _uuid);
      throw FlightVisException(
        'conflict',
        statusCode: 409,
        body: {'error': 'uuid_conflict'},
      );
    }

    var enqueued = 0;
    await LocalFlightMigration.moveGuestFlightsToAccount(
      store: store,
      accountBucket: bucketA,
      flightIds: {_uuid},
      uploadBytes: upload,
      enqueuePendingUpload: (_, _) async {
        enqueued++;
      },
    );
    expect(posts, 1);
    expect(enqueued, 0);
    final failed = await store.getFlight(_uuid, bucket: bucketA);
    expect(failed!.flightUuid, _uuid);
    expect(failed.cloudUploadPermanentFailure, isTrue);
    await LocalFlightMigration.moveGuestFlightsToAccount(
      store: store,
      accountBucket: bucketA,
      flightIds: {_uuid},
      uploadBytes: upload,
    );
    expect(posts, 1);
    expect((await store.getFlight(_uuid, bucket: bucketA))!.flightUuid, _uuid);
  });

  test('a busy or dropped guest upload stays pending and is enqueued', () async {
    Future<void> expectPending(Object error) async {
      final store = InMemoryLocalFlightStore();
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpx),
        onDeviceOnly: true,
      );
      final bucket = LocalFlightStore.bucketForPilot(pilotA);
      final enqueued = <LocalFlight>[];
      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: bucket,
        flightIds: {_uuid},
        uploadBytes: ({
          required List<int> gpxBytes,
          required String flightUuid,
          String? tail,
        }) async {
          expect(flightUuid, _uuid);
          throw error;
        },
        enqueuePendingUpload: (flight, storageBucket) async {
          expect(storageBucket, bucket);
          enqueued.add(flight);
        },
      );
      expect(enqueued, hasLength(1));
      expect(enqueued.single.flightUuid, _uuid);
      expect(enqueued.single.cloudSyncState, LocalFlightCloudSyncState.pending);
      final saved = await store.getFlight(_uuid, bucket: bucket);
      expect(saved!.cloudSyncState, LocalFlightCloudSyncState.pending);
      expect(saved.cloudUploadPermanentFailure, isFalse);
      expect(saved.uploaded, isFalse);
      expect(saved.flightUuid, _uuid);
      expect(saved.remoteFlightId, isNull);
    }

    await expectPending(
      FlightVisException(
        'busy',
        statusCode: 429,
        body: {'error': 'busy'},
        retryAfterRaw: '3',
      ),
    );
    await expectPending(
      FlightVisException(
        'busy',
        statusCode: 503,
        body: {'error': 'busy'},
        retryAfterRaw: '3',
      ),
    );
    await expectPending(const SocketException('reset'));
    await expectPending(http.ClientException('closed'));
  });

  test(
    'a flight that is not a UUID v4 is not uploaded and gets no new id',
    () async {
      final store = InMemoryLocalFlightStore();
      await store.save(
        sampleLocalFlight(
          'guest-rec',
          'CC-DEMO',
          1000,
          flightUuid: 'not-a-uuid',
          fixes: const [LocalFix(timeMs: 1000, latitude: 1.5, longitude: 2.5)],
        ),
        bucket: LocalFlightStore.guestBucket,
      );
      var posts = 0;
      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: LocalFlightStore.bucketForPilot(pilotA),
        flightIds: {'guest-rec'},
        uploadBytes:
            ({
              required List<int> gpxBytes,
              required String flightUuid,
              String? tail,
            }) async {
              posts++;
              return const ImportFlightResult(flightId: 'x', created: true);
            },
      );
      expect(posts, 0);
      final moved = await store.getFlight(
        'guest-rec',
        bucket: LocalFlightStore.bucketForPilot(pilotA),
      );
      expect(moved!.flightUuid, 'not-a-uuid');
      expect(moved.cloudUploadPermanentFailure, isTrue);
      expect(
        await store.getFlight(
          'guest-rec',
          bucket: LocalFlightStore.guestBucket,
        ),
        isNull,
      );
    },
  );

  test('guest export redacts FlightVis ids and leaves the stored file', () async {
    final store = InMemoryLocalFlightStore();
    final source = sampleLocalFlight(
      'guest-fv',
      'CC-DEMO',
      1700000000000,
      flightUuid: _uuid,
      fixes: const [
        LocalFix(timeMs: 1700000000123, latitude: 1.5, longitude: 2.5),
      ],
    ).copyWith(boundAccountBucket: 'acct_should_not_leak');
    final xml = GpxFlightCodec.encode(
      source,
      accountBucket: 'acct_should_not_leak',
    );
    expect(xml, contains('flightUuid="$_uuid"'));
    expect(xml, contains('boundAccountBucket="acct_should_not_leak"'));
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(xml),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    final listed = await store.listFlights(
      bucket: LocalFlightStore.guestBucket,
    );
    final track = await LocalGpxExport().loadTrack(
      flight: listed.single,
      store: store,
      storageBucket: LocalFlightStore.guestBucket,
    );
    final exported = track.bytesForExport();
    expect(exported, GpxFlightCodec.redactForExport(xml));
    expect(exported, isNot(contains('flightUuid')));
    expect(exported, isNot(contains('acct_should_not_leak')));
    expect(exported, isNot(contains('boundAccountBucket')));
    expect(exported, contains('lat="1.5"'));
    expect(exported, contains('lon="2.5"'));
    expect(await store.readGpxXml(_uuid), xml);
  });

  test(
    'logout keeps the guest idempotency row and drops account rows',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await PreferencesStore.open();
      await prefs.setGpxImportIdempotencyJson(
        jsonEncode([
          {
            'a': GpxImportIdempotencyStore.guestAccountScope,
            'h': 'guest-hash',
            'u': _uuid,
            't': 1,
          },
          {'a': 'acct-1', 'h': 'account-hash', 'u': _uuid2, 't': 2},
        ]),
      );
      await prefs.clearAccountGpxImportIdempotency();
      final kept = prefs.gpxImportIdempotencyJson();
      expect(kept, contains(GpxImportIdempotencyStore.guestAccountScope));
      expect(kept, contains(_uuid));
      expect(kept, isNot(contains('acct-1')));
      expect(kept, isNot(contains(_uuid2)));
    },
  );

  testWidgets('signed-out import is listed, replayed, and exported', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final bytes = utf8.encode(_gpx);
    final store = InMemoryLocalFlightStore();
    final exported = _RecordingExporter();
    var requests = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      deviceToken: 'device-token-not-in-url',
      httpClient: MockClient((request) async {
        requests++;
        return http.Response('no', 500);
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
          accountBucket: LocalFlightStore.guestBucket,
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
    expect(find.text('Mis vuelos'), findsOneWidget);

    await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
    await _flushRealAsync(tester);
    await tester.pump();
    expect(requests, 0);
    expect(find.text('Vuelo guardado en este teléfono.'), findsOneWidget);
    expect(find.text('CC-DEMO'), findsOneWidget);
    expect(find.text('Subiendo GPX…'), findsNothing);

    await tester.tap(find.text('Aceptar'));
    await tester.pumpAndSettle();
    final listed = await store.listFlights(
      bucket: LocalFlightStore.guestBucket,
    );
    expect(listed, hasLength(1));
    expect(listed.single.flightUuid, _uuid);
    expect(await store.readGpxXml(_uuid), _gpx);

    await tester.tap(find.byKey(FlightVisTestKeys.localFlightItemMenu(_uuid)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Exportar GPX').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(FlightVisTestKeys.localFlightExportShare));
    await tester.pumpAndSettle();
    expect(utf8.encode(exported.shared!.bytesForExport()!), bytes);
    expect(exported.shared!.originalGpxXml, _gpx);

    await tester.tap(find.byKey(FlightVisTestKeys.localFlightReplay(_uuid)));
    await _flushRealAsync(tester);
    await tester.pumpAndSettle();
    expect(find.byKey(FlightVisTestKeys.replayScreen), findsOneWidget);
    expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsOneWidget);
    final opened = await tester.runAsync(
      () =>
          store.loadFlightForOpen(_uuid, bucket: LocalFlightStore.guestBucket),
    );
    final replay = FlightReplayTrack.fromLocalFlight(opened!);
    expect(replay!.samples, hasLength(2));
    expect(replay.samples.first.latitude, 1.5);
    expect(replay.samples.first.longitude, 2.5);

    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle2d));
    await tester.pumpAndSettle();
    expect(find.byKey(FlightVisTestKeys.trackingMap), findsOneWidget);
    await tester.tap(find.byKey(FlightVisTestKeys.mapViewToggle3d));
    await tester.pumpAndSettle();
    expect(find.byKey(FlightVisTestKeys.mapGlobeView), findsOneWidget);
    expect(requests, 0);
    expect(globeBridgeThrottleInterval, isNot(Duration.zero));
  });

  testWidgets('sign-in does not upload until the pilot accepts', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesStore.open();
    final store = InMemoryLocalFlightStore();
    final bytes = utf8.encode(_gpx);
    await persistImportedGpx(
      store: store,
      flightId: _uuid,
      flightUuid: _uuid,
      bytes: bytes,
      onDeviceOnly: true,
    );
    final bucketA = LocalFlightStore.bucketForPilot(pilotA);
    final bucketB = LocalFlightStore.bucketForPilot(pilotB);
    final posts = <_Post>[];
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      deviceToken: 'device-token-not-in-url',
      accountSessionId: 'account-session',
      httpClient: MockClient((request) async {
        expect(request.url.path, FlightVisApiPaths.meFlightsImport);
        expect(request.url.query, isEmpty);
        expect(request.url.toString(), isNot(contains('device-token')));
        final uuid =
            request.headers['x-flight-uuid'] ??
            request.headers['X-Flight-Uuid'];
        posts.add(_Post(uuid ?? '', request.bodyBytes, null));
        return http.Response(
          jsonEncode({'flightId': 'remote-1', 'created': true}),
          201,
        );
      }),
    );
    final repo = AppRepository(
      secure: _FakeSecure(),
      prefs: prefs,
      client: client,
    );

    Future<void> open(String bucket, String key) async {
      await tester.pumpWidget(
        PilotAppShell(
          locale: const Locale('es', 'CL'),
          home: LocalFlightsListScreen(
            key: ValueKey(key),
            repo: repo,
            store: store,
            accountBucket: bucket,
            tileProvider: FakeTileProvider(),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await open(bucketA, 'account-a');
    expect(find.text('Mis vuelos'), findsOneWidget);
    expect(
      find.byKey(FlightVisTestKeys.localFlightsGuestBanner),
      findsOneWidget,
    );
    expect(find.text('CC-DEMO'), findsNothing);
    expect(posts, isEmpty);
    expect(find.textContaining('se suben a esa cuenta'), findsOneWidget);

    await tester.tap(find.byKey(FlightVisTestKeys.localFlightsKeepOnPhone));
    await tester.pumpAndSettle();
    expect(posts, isEmpty);
    expect(
      await store.getFlight(_uuid, bucket: LocalFlightStore.guestBucket),
      isNotNull,
    );
    expect(await store.listFlights(bucket: bucketA), isEmpty);
    expect(find.byKey(FlightVisTestKeys.localFlightsGuestBanner), findsNothing);

    await open(bucketB, 'account-b');
    expect(
      find.byKey(FlightVisTestKeys.localFlightsGuestBanner),
      findsOneWidget,
    );
    expect(posts, isEmpty);
    expect(find.text('CC-DEMO'), findsNothing);

    await tester.tap(find.byKey(FlightVisTestKeys.localFlightsMoveToAccount));
    await tester.pumpAndSettle();
    expect(posts, hasLength(1));
    expect(posts.single.uuid, _uuid);
    expect(posts.single.bytes, bytes);
    expect(
      await store.getFlight(_uuid, bucket: LocalFlightStore.guestBucket),
      isNull,
    );
    expect(await store.getFlight(_uuid, bucket: bucketA), isNull);
    final moved = await store.getFlight(_uuid, bucket: bucketB);
    expect(moved!.boundAccountBucket, bucketB);
    expect(moved.uploaded, isTrue);
    expect(moved.remoteFlightId, 'remote-1');
    expect(find.text('CC-DEMO'), findsOneWidget);
  });
}

class _Post {
  _Post(this.uuid, this.bytes, this.tail);
  final String uuid;
  final List<int> bytes;
  final String? tail;
}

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

Future<void> _flushRealAsync(WidgetTester tester) {
  return tester.runAsync(
    () => Future<void>.delayed(const Duration(seconds: 2)),
  );
}
