import 'dart:convert';
import 'dart:io';

import 'package:flight_vis/api/flight_vis_api_paths.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/models/import_flight_result.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/services/gpx_flight_upload_worker.dart';
import 'package:flight_vis/storage/gpx_flight_upload_queue.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

import 'helpers/sample_local_flight.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('queue persists and idempotent import same UUID', () async {
    final tempDir = await Directory.systemTemp.createTemp('fv_gpx_q_');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    final store = FileLocalFlightStore(directoryProvider: () async => tempDir);
    final queue = FileGpxFlightUploadQueue(directoryProvider: () async => tempDir);
    const uuid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
    final flight = sampleLocalFlight('u1', 'CC-U1', 1000, flightUuid: uuid);
    await store.save(
      flight.copyWith(
        boundAccountBucket: 'acct_u',
        cloudSyncState: LocalFlightCloudSyncState.pending,
      ),
      bucket: 'acct_u',
    );
    var importCount = 0;
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 's',
      deviceToken: 'd',
      httpClient: http_testing.MockClient((request) async {
        expect(request.url.path, FlightVisApiPaths.meFlightsImport);
        expect(request.headers['X-Flight-Uuid'], uuid);
        expect(request.headers['X-Flight-Tail'], 'CC-U1');
        expect(request.headers.containsKey('Authorization'), isFalse);
        expect(request.headers['Cookie'], contains('fv_club_session=s'));
        expect(request.body, isNot(contains('Bearer')));
        expect(request.body, contains('<fv:aircraftId>CC-U1</fv:aircraftId>'));
        importCount++;
        return http.Response(
          jsonEncode({'flightId': 'remote_1', 'created': importCount == 1}),
          importCount == 1 ? 201 : 200,
        );
      }),
    );
    final worker = GpxFlightUploadWorker(
      queue: queue,
      flightStore: store,
      importFlight: ({
        required String gpxBody,
        required String flightUuid,
        String? clubId,
        String? tail,
      }) =>
          client.importMeFlight(
            gpxBody: gpxBody,
            flightUuid: flightUuid,
            clubId: clubId,
            tail: tail,
          ),
      currentAccountBucket: () => 'acct_u',
      hasAuth: () => true,
      enableDebugLogging: true,
      logger: (m) => expect(m, isNot(contains('Bearer d'))),
    );
    await worker.enqueueAfterLocalSave(
      flight.copyWith(
        boundAccountBucket: 'acct_u',
        cloudSyncState: LocalFlightCloudSyncState.pending,
      ),
      'acct_u',
    );
    final queue2 = FileGpxFlightUploadQueue(directoryProvider: () async => tempDir);
    expect((await queue2.listAll()), hasLength(1));
    await worker.drain();
    expect(importCount, 1);
    final saved = await store.getFlight('u1', bucket: 'acct_u');
    expect(saved?.cloudSyncState, LocalFlightCloudSyncState.cloudSaved);
    expect(saved?.remoteFlightId, 'remote_1');
  });

  test('omits X-Flight-Tail when tail unknown', () async {
    final client = FlightVisClient(
      baseUrl: 'https://example.test',
      sessionId: 's',
      deviceToken: 'd',
      httpClient: http_testing.MockClient((request) async {
        expect(request.headers.containsKey('X-Flight-Tail'), isFalse);
        return http.Response(jsonEncode({'flightId': 'r', 'created': true}), 201);
      }),
    );
    await client.importMeFlight(
      gpxBody: '<gpx/>',
      flightUuid: '11111111-1111-4111-8111-111111111111',
    );
  });

  test('400 invalid_tail is retryable failed', () async {
    final tempDir = await Directory.systemTemp.createTemp('fv_tail_');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    final store = FileLocalFlightStore(directoryProvider: () async => tempDir);
    final queue = FileGpxFlightUploadQueue(directoryProvider: () async => tempDir);
    final flight = sampleLocalFlight('t1', 'BAD', 1000);
    await store.save(
      flight.copyWith(
        boundAccountBucket: 'acct',
        cloudSyncState: LocalFlightCloudSyncState.pending,
      ),
      bucket: 'acct',
    );
    final worker = GpxFlightUploadWorker(
      queue: queue,
      flightStore: store,
      importFlight: ({
        required String gpxBody,
        required String flightUuid,
        String? clubId,
        String? tail,
      }) async {
        throw FlightVisException(
          'invalid_tail',
          statusCode: 400,
          body: {'reason': 'invalid_tail'},
        );
      },
      currentAccountBucket: () => 'acct',
      hasAuth: () => true,
    );
    await worker.enqueueAfterLocalSave(
      flight.copyWith(boundAccountBucket: 'acct'),
      'acct',
    );
    await worker.drain();
    final saved = await store.getFlight('t1', bucket: 'acct');
    expect(saved?.cloudSyncState, LocalFlightCloudSyncState.failed);
    expect(saved?.cloudUploadPermanentFailure, isFalse);
    expect(saved?.lastUploadRejectReason, 'invalid_tail');
    expect(await queue.listAll(), isEmpty);
  });

  test('400 invalid_gpx auto failure is retryable; manual is permanent', () async {
    final tempDir = await Directory.systemTemp.createTemp('fv_gpx_fail_');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    final store = FileLocalFlightStore(directoryProvider: () async => tempDir);
    final queue = FileGpxFlightUploadQueue(directoryProvider: () async => tempDir);
    final flight = sampleLocalFlight('g1', 'CC-G1', 1000);

    await store.save(
      flight.copyWith(
        boundAccountBucket: 'acct',
        cloudSyncState: LocalFlightCloudSyncState.pending,
      ),
      bucket: 'acct',
    );
  final autoWorker = GpxFlightUploadWorker(
      queue: queue,
      flightStore: store,
      importFlight: ({
        required String gpxBody,
        required String flightUuid,
        String? clubId,
        String? tail,
      }) async {
        throw FlightVisException(
          'invalid_gpx',
          statusCode: 400,
          body: {'reason': 'invalid_gpx'},
        );
      },
      currentAccountBucket: () => 'acct',
      hasAuth: () => true,
    );
    await autoWorker.enqueueAfterLocalSave(
      flight.copyWith(boundAccountBucket: 'acct'),
      'acct',
    );
    await autoWorker.drain();
    var saved = await store.getFlight('g1', bucket: 'acct');
    expect(saved?.cloudUploadPermanentFailure, isFalse);
    expect(saved?.lastUploadRejectReason, 'invalid_gpx');

    final worker = GpxFlightUploadWorker(
      queue: queue,
      flightStore: store,
      importFlight: ({
        required String gpxBody,
        required String flightUuid,
        String? clubId,
        String? tail,
      }) async {
        throw FlightVisException(
          'invalid_gpx',
          statusCode: 400,
          body: {'reason': 'invalid_gpx'},
        );
      },
      currentAccountBucket: () => 'acct',
      hasAuth: () => true,
    );
    await worker.retryFlight(saved!, 'acct');
    await worker.drain();
    saved = await store.getFlight('g1', bucket: 'acct');
    expect(saved?.cloudUploadPermanentFailure, isTrue);
    expect(saved?.lastUploadRejectReason, 'invalid_gpx');
  });

  test('503 and 429 honour Retry-After and keep the UUID', () async {
    for (final status in [503, 429]) {
      final tempDir = await Directory.systemTemp.createTemp('fv_busy_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final store = FileLocalFlightStore(directoryProvider: () async => tempDir);
      final queue = FileGpxFlightUploadQueue(
        directoryProvider: () async => tempDir,
      );
      const uuid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
      final flight = sampleLocalFlight(
        'busy-$status',
        'CC-BZ',
        1000,
        flightUuid: uuid,
      );
      await store.save(
        flight.copyWith(
          boundAccountBucket: 'acct',
          cloudSyncState: LocalFlightCloudSyncState.pending,
        ),
        bucket: 'acct',
      );
      var now = DateTime.utc(2026, 1, 1);
      Duration? waited;
      final sent = <String>[];
      final worker = GpxFlightUploadWorker(
        queue: queue,
        flightStore: store,
        importFlight: ({
          required String gpxBody,
          required String flightUuid,
          String? clubId,
          String? tail,
        }) async {
          sent.add(flightUuid);
          if (sent.length == 1) {
            throw FlightVisException(
              'busy',
              statusCode: status,
              body: {'error': 'busy'},
              retryAfterRaw: '9',
            );
          }
          return const ImportFlightResult(flightId: 'remote-busy', created: true);
        },
        currentAccountBucket: () => 'acct',
        hasAuth: () => true,
        clock: () => now,
        randomDouble: () => 0,
        sleep: (delay) async {
          waited ??= delay;
          now = now.add(delay);
        },
      );
      await worker.enqueueAfterLocalSave(
        flight.copyWith(
          boundAccountBucket: 'acct',
          cloudSyncState: LocalFlightCloudSyncState.pending,
        ),
        'acct',
      );
      await worker.drain();
      expect(waited, const Duration(seconds: 9));
      expect(sent, [uuid, uuid]);
      expect(await queue.listAll(), isEmpty);
      final saved = await store.getFlight('busy-$status', bucket: 'acct');
      expect(saved?.cloudSyncState, LocalFlightCloudSyncState.cloudSaved);
      expect(saved?.flightUuid, uuid);
      expect(saved?.remoteFlightId, 'remote-busy');
    }
  });

  test('socket and client exceptions retry without Retry-After', () async {
    for (final error in [
      const SocketException('reset'),
      http.ClientException('closed'),
    ]) {
      final tempDir = await Directory.systemTemp.createTemp('fv_sock_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final store = FileLocalFlightStore(directoryProvider: () async => tempDir);
      final queue = FileGpxFlightUploadQueue(
        directoryProvider: () async => tempDir,
      );
      const uuid = 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff';
      final flight = sampleLocalFlight('sock', 'CC-SK', 1000, flightUuid: uuid);
      await store.save(
        flight.copyWith(
          boundAccountBucket: 'acct',
          cloudSyncState: LocalFlightCloudSyncState.pending,
        ),
        bucket: 'acct',
      );
      var now = DateTime.utc(2026, 1, 1);
      Duration? waited;
      final sent = <String>[];
      final worker = GpxFlightUploadWorker(
        queue: queue,
        flightStore: store,
        importFlight: ({
          required String gpxBody,
          required String flightUuid,
          String? clubId,
          String? tail,
        }) async {
          sent.add(flightUuid);
          if (sent.length == 1) throw error;
          return const ImportFlightResult(flightId: 'remote-sock', created: true);
        },
        currentAccountBucket: () => 'acct',
        hasAuth: () => true,
        clock: () => now,
        randomDouble: () => 0,
        sleep: (delay) async {
          waited ??= delay;
          now = now.add(delay);
        },
      );
      await worker.enqueueAfterLocalSave(
        flight.copyWith(
          boundAccountBucket: 'acct',
          cloudSyncState: LocalFlightCloudSyncState.pending,
        ),
        'acct',
      );
      await worker.drain();
      expect(waited, Duration.zero);
      expect(sent, [uuid, uuid]);
      final saved = await store.getFlight('sock', bucket: 'acct');
      expect(saved?.flightUuid, uuid);
      expect(saved?.cloudSyncState, LocalFlightCloudSyncState.cloudSaved);
    }
  });
}