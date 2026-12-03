import 'dart:convert';
import 'dart:io';

import 'package:flight_vis/api/flight_vis_api_paths.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/app_shell.dart';
import 'package:flight_vis/ci_test_keys.dart';
import 'package:flight_vis/services/gpx_document_picker.dart';
import 'package:flight_vis/services/gpx_flight_upload_worker.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/storage/gpx_flight_upload_queue.dart';
import 'package:flight_vis/storage/gpx_import_idempotency_store.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/widgets/import_gpx_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _token = 'device-token-not-in-url';

const _gpx = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-test">
  <trk><trkseg>
    <trkpt lat="-33.4500" lon="-70.6600"></trkpt>
  </trkseg></trk>
</gpx>
''';

class _ScriptedPicker extends GpxDocumentPicker {
  _ScriptedPicker(this.outcome);
  final GpxPickOutcome outcome;
  int calls = 0;

  @override
  Future<GpxPickOutcome> pick() async {
    calls++;
    return outcome;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  GpxImportIdempotencyStore memoryStore({String Function()? newUuid}) {
    String? json;
    return GpxImportIdempotencyStore(
      readJson: () async => json,
      writeJson: (value) async {
        json = value;
      },
      newUuid: newUuid,
    );
  }

  testWidgets('signed-out import saves on this phone and does not upload', (
    tester,
  ) async {
    const guestGpx = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-test">
  <trk><trkseg>
    <trkpt lat="1.5000" lon="2.5000"></trkpt>
  </trkseg></trk>
</gpx>
''';
    var requests = 0;
    final picker = _ScriptedPicker(GpxPickReady(utf8.encode(guestGpx)));
    final flights = InMemoryLocalFlightStore();
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      httpClient: MockClient((request) async {
        requests++;
        return http.Response('no', 500);
      }),
    );
    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: ImportGpxButton(
            signedIn: false,
            accountId: 'acct-should-not-be-used',
            client: client,
            baseUrl: 'https://example.test',
            store: memoryStore(),
            picker: picker,
            localFlights: flights,
            localFlightBucket: 'acct_should_not_be_used',
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 2)),
    );
    await tester.pump();
    expect(requests, 0);
    expect(picker.calls, 1);
    expect(find.text('Vuelo guardado en este teléfono.'), findsOneWidget);
    final saved = await flights.listFlights(
      bucket: LocalFlightStore.guestBucket,
    );
    expect(saved, hasLength(1));
    expect(saved.single.cloudSyncState, LocalFlightCloudSyncState.localOnly);
    expect(saved.single.uploaded, isFalse);
    expect(saved.single.boundAccountBucket, isNull);
    expect(saved.single.remoteFlightId, isNull);
    expect(
      await flights.listFlights(bucket: 'acct_should_not_be_used'),
      isEmpty,
    );
  });

  testWidgets('signed-in import uses the account session and no club bearer', (
    tester,
  ) async {
    Uri? opened;
    String? seenAuth;
    String? seenCookie;
    String? seenUrl;
    String? seenUuid;
    final picker = _ScriptedPicker(GpxPickReady(utf8.encode(_gpx)));
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      deviceToken: _token,
      accountSessionId: 'account-session',
      sessionId: 'club-session',
      httpClient: MockClient((request) async {
        seenAuth =
            request.headers['authorization'] ??
            request.headers['Authorization'];
        seenCookie = request.headers['cookie'] ?? request.headers['Cookie'];
        seenUrl = request.url.toString();
        seenUuid =
            request.headers['x-flight-uuid'] ??
            request.headers['X-Flight-Uuid'];
        expect(request.url.path, FlightVisApiPaths.meFlightsImport);
        expect(request.url.query, isEmpty);
        expect(request.url.toString(), isNot(contains(_token)));
        expect(request.body, isNot(contains(_token)));
        expect(seenAuth, isNull);
        expect(seenCookie, contains('fv_account_session=account-session'));
        expect(
          request.headers['content-type'] ?? request.headers['Content-Type'],
          'application/gpx+xml',
        );
        expect(request.body, contains('<gpx'));
        return http.Response(
          jsonEncode({
            'flightId': 'abc123',
            'created': true,
            'duplicatesDropped': 0,
          }),
          201,
        );
      }),
    );

    await tester.pumpWidget(
      PilotAppShell(
        locale: const Locale('es', 'CL'),
        home: Scaffold(
          body: ImportGpxButton(
            signedIn: true,
            accountId: 'acct-1',
            client: client,
            baseUrl: 'https://example.test',
            store: memoryStore(),
            picker: picker,
            openLibrary: (uri) async {
              opened = uri;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 2)),
    );
    await tester.pump();
    expect(find.text('Vuelo importado.'), findsOneWidget);
    expect(seenAuth, isNull);
    expect(seenCookie, contains('fv_account_session=account-session'));
    expect(seenUrl, 'https://example.test/api/me/flights/import');
    expect(seenUrl, isNot(contains(_token)));
    expect(seenUuid, isNotNull);
    expect(seenUuid![14], '4');

    await tester.tap(find.byKey(FlightVisTestKeys.importGpxOpenLibrary));
    await tester.pumpAndSettle();
    expect(opened, Uri.parse('https://example.test/abc123'));
    expect(opened.toString(), isNot(contains(_token)));
    expect(picker.calls, 1);
  });

  testWidgets('picker cache is deleted for too-large, unreadable, and ready', (
    tester,
  ) async {
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('gpx_cache_'),
    );
    addTearDown(() {
      if (dir!.existsSync()) dir.deleteSync(recursive: true);
    });
    Future<void> expectDeleted(GpxPickOutcome outcome) async {
      final cache = File(
        '${dir!.path}${Platform.pathSeparator}${outcome.runtimeType}.gpx',
      );
      await tester.runAsync(() => cache.writeAsString('cached', flush: true));
      final withCache = switch (outcome) {
        GpxPickTooLarge() => GpxPickTooLarge(cacheFile: cache),
        GpxPickUnreadable() => GpxPickUnreadable(cacheFile: cache),
        GpxPickReady() => GpxPickReady(utf8.encode(_gpx), cacheFile: cache),
        GpxPickCancelled() => outcome,
      };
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
              store: memoryStore(),
              picker: _ScriptedPicker(withCache),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
      await tester.pump();
      await tester.pump();
      expect(find.text('Aceptar'), findsOneWidget);
      expect(cache.existsSync(), isTrue);
      await tester.tap(find.text('Aceptar'));
      await tester.pump();
      expect(cache.existsSync(), isFalse);
    }

    await expectDeleted(const GpxPickTooLarge());
    await expectDeleted(const GpxPickUnreadable());
    await expectDeleted(GpxPickReady(utf8.encode(_gpx)));
  });

  testWidgets('429, 503, and a dropped connection stay pending and enqueued', (
    tester,
  ) async {
    const uuid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
    const bucket = 'acct_1';
    Future<void> expectQueued(Future<http.Response> Function() respond) async {
      String? seenUuid;
      final flights = InMemoryLocalFlightStore();
      final queue = InMemoryGpxFlightUploadQueue();
      var auth = true;
      final worker = GpxFlightUploadWorker(
        queue: queue,
        flightStore: flights,
        importFlight: ({
          required String gpxBody,
          required String flightUuid,
          String? clubId,
          String? tail,
        }) async {
          throw const SocketException('worker');
        },
        currentAccountBucket: () => bucket,
        hasAuth: () => auth,
        randomDouble: () => 0,
        sleep: (_) async {
          auth = false;
        },
      );
      final client = FlightVisClient(
        baseUrl: 'https://example.test',
        accountSessionId: 'account-session',
        httpClient: MockClient((request) async {
          seenUuid =
              request.headers['x-flight-uuid'] ??
              request.headers['X-Flight-Uuid'];
          return respond();
        }),
      );
      await tester.pumpWidget(
        PilotAppShell(
          key: UniqueKey(),
          locale: const Locale('es', 'CL'),
          home: Scaffold(
            body: ImportGpxButton(
              signedIn: true,
              accountId: 'acct-1',
              client: client,
              baseUrl: 'https://example.test',
              store: memoryStore(newUuid: () => uuid),
              picker: _ScriptedPicker(GpxPickReady(utf8.encode(_gpx))),
              localFlights: flights,
              localFlightBucket: bucket,
              uploadWorker: worker,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 2)),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Servidor ocupado. El vuelo se subirá automáticamente.'),
        findsOneWidget,
      );
      expect(find.byKey(FlightVisTestKeys.importGpxOpenLibrary), findsNothing);
      expect(seenUuid, uuid);
      final saved = await flights.getFlight(uuid, bucket: bucket);
      expect(saved, isNotNull);
      expect(saved!.flightUuid, uuid);
      expect(saved.cloudSyncState, LocalFlightCloudSyncState.pending);
      expect(saved.uploaded, isFalse);
      expect(saved.remoteFlightId, isNull);
      expect(saved.boundAccountBucket, bucket);
      expect(saved.cloudUploadPermanentFailure, isFalse);
      final queued = await queue.listAll();
      expect(queued, hasLength(1));
      expect(queued.single.flightUuid, uuid);
      expect(queued.single.localFlightId, uuid);
    }

    await expectQueued(
      () async => http.Response('{"error":"busy"}', 429, headers: {
        'retry-after': '4',
      }),
    );
    await expectQueued(
      () async => http.Response('{"error":"busy"}', 503, headers: {
        'retry-after': '4',
      }),
    );
    await expectQueued(() async => throw const SocketException('reset'));
    await expectQueued(() async => throw http.ClientException('closed'));
  });

  testWidgets('409 still drops the UUID and saves nothing', (tester) async {
    const first = '11111111-1111-4111-8111-111111111111';
    const second = '22222222-2222-4222-8222-222222222222';
    final issued = <String>[first, second];
    final flights = InMemoryLocalFlightStore();
    final queue = InMemoryGpxFlightUploadQueue();
    final store = memoryStore(newUuid: () => issued.removeAt(0));
    final worker = GpxFlightUploadWorker(
      queue: queue,
      flightStore: flights,
      importFlight: ({
        required String gpxBody,
        required String flightUuid,
        String? clubId,
        String? tail,
      }) async {
        throw StateError('409 must not be queued');
      },
      currentAccountBucket: () => 'acct_1',
      hasAuth: () => false,
    );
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
                  '{"error":"uuid_conflict","reason":"uuid_conflict"}',
                  409,
                ),
              ),
            ),
            baseUrl: 'https://example.test',
            store: store,
            picker: _ScriptedPicker(GpxPickReady(utf8.encode(_gpx))),
            localFlights: flights,
            localFlightBucket: 'acct_1',
            uploadWorker: worker,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(FlightVisTestKeys.importGpxButton));
    await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await tester.pump();
    expect(
      find.text(
        'No se pudo importar el archivo: ese identificador ya está en uso. Inténtalo de nuevo.',
      ),
      findsOneWidget,
    );
    expect(await flights.listFlights(bucket: 'acct_1'), isEmpty);
    expect(await queue.listAll(), isEmpty);
    expect(
      await store.uuidFor(accountId: 'acct-1', bytes: utf8.encode(_gpx)),
      second,
    );
  });
}
