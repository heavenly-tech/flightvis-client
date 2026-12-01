import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/services/fix_upload_clear.dart';
import 'package:flight_vis/services/fix_upload_worker.dart';
import 'package:flight_vis/storage/fix_upload_queue.dart';

QueuedFixInput _fix(int i, {required String flightId}) => QueuedFixInput(
      flightId: flightId,
      flightMode: 'club',
      tMs: 1_700_000_000_000 + i,
      lat: -33.4,
      lon: -70.6,
    );

void main() {
  test('clearFixUploadQueueCoordinated clears while worker is active (L-101)', () async {
    final queue = InMemoryFixUploadQueueStore();
    await queue.enqueueAll([
      _fix(0, flightId: 'flt-1'),
      _fix(1, flightId: 'flt-1'),
    ]);

    var uploadCalls = 0;
    final worker = FixUploadWorker(
      queue: queue,
      activeFlightId: 'flt-1',
      sleep: (_) async {},
      uploadBatch: (batch, {required String flightMode}) async {
        uploadCalls++;
        return IngestBatchResult(ok: true, accepted: batch.length);
      },
    );

    unawaited(worker.drain());
    await clearFixUploadQueueCoordinated(queue: queue, worker: worker);

    expect(await queue.count(flightId: 'flt-1'), 0);
    expect(worker.pendingCount, 0);
    await worker.drain();
    expect(uploadCalls, 0);
  });
}