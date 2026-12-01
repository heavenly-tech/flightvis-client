import '../storage/fix_upload_queue.dart';
import 'fix_upload_worker.dart';

/// Clears [queue] while coordinating with a live [worker] (L-101): pause
/// uploads, wait for an in-flight drain to finish, clear, then resume.
Future<void> clearFixUploadQueueCoordinated({
  required FixUploadQueueStore queue,
  FixUploadWorker? worker,
  String? flightId,
}) async {
  if (worker == null) {
    await queue.clear(flightId: flightId);
    return;
  }
  worker.pause();
  try {
    await worker.awaitIdleDrain();
    await queue.clear(flightId: flightId);
    await worker.refreshPendingCount();
  } finally {
    await worker.resume();
  }
}