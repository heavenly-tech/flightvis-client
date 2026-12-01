import 'dart:convert';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/services/tracked_flight_gpx_recorder.dart';
import 'package:flight_vis/storage/gpx_flight_upload_queue.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flight_vis/services/gpx_flight_upload_worker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

void main() {
  group('TrackedFlightGpxRecorder', () {
    test('records all fixes while uploads fail and skips cloud import', () async {
      final store = InMemoryLocalFlightStore();
      final recorder = TrackedFlightGpxRecorder(store: store);
      final fixes = <LocalFix>[
        const LocalFix(timeMs: 1000, latitude: -33.0, longitude: -70.0),
        const LocalFix(timeMs: 2000, latitude: -33.1, longitude: -70.1),
        const LocalFix(timeMs: 3000, latitude: -33.2, longitude: -70.2),
      ];
      await recorder.start(
        serverFlightId: 'srv_flight_1',
        tail: 'CC-LIVE',
        storageBucket: 'acct_live',
        boundAccountBucket: 'acct_live',
        startedAtMs: 900,
      );
      for (final f in fixes) {
        await recorder.appendFix(f);
      }
      await recorder.finish(endedAtMs: 4000);
      final listed = await store.listFlights(bucket: 'acct_live');
      expect(listed, hasLength(1));
      expect(listed.single.fixes, hasLength(3));
      expect(listed.single.serverFlightId, 'srv_flight_1');
      expect(listed.single.cloudSyncState, LocalFlightCloudSyncState.cloudSaved);
      expect(listed.single.skipCloudImport, isTrue);

      final queue = InMemoryGpxFlightUploadQueue();
      final httpCalls = <http.Request>[];
      final client = FlightVisClient(
        baseUrl: 'https://example.test',
        sessionId: 'sess',
        deviceToken: 'dev',
        httpClient: http_testing.MockClient((request) async {
          httpCalls.add(request);
          return http.Response(jsonEncode({'flightId': 'x', 'created': true}), 201);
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
        currentAccountBucket: () => 'acct_live',
        hasAuth: () => true,
        enableDebugLogging: true,
        logger: (_) {},
      );
      await worker.enqueueAfterLocalSave(listed.single, 'acct_live');
      expect(await queue.listAll(), isEmpty);
      await worker.drain();
      expect(httpCalls, isEmpty);
    });

    test('without server flight id stays pending and can import', () async {
      final store = InMemoryLocalFlightStore();
      final recorder = TrackedFlightGpxRecorder(store: store);
      await recorder.start(
        serverFlightId: ' ',
        tail: 'CC-OFF',
        storageBucket: 'acct_x',
        boundAccountBucket: 'acct_x',
        startedAtMs: 1000,
      );
      await recorder.appendFix(
        const LocalFix(timeMs: 1100, latitude: -33.0, longitude: -70.0),
      );
      await recorder.finish(endedAtMs: 2000);
      final listed = await store.listFlights(bucket: 'acct_x');
      expect(listed.single.cloudSyncState, LocalFlightCloudSyncState.pending);
    });
  });
}