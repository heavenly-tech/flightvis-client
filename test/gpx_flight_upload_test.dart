import 'dart:convert';
import 'dart:io';

import 'package:flight_vis/api/flight_vis_api_paths.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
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
        expect(request.headers.containsKey('Authorization'), isTrue);
        expect(request.body, isNot(contains('Bearer')));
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
      }) =>
          client.importMeFlight(
            gpxBody: gpxBody,
            flightUuid: flightUuid,
            clubId: clubId,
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
}