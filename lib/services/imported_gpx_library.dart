import 'dart:convert';

import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../storage/imported_gpx_parse.dart';
import '../storage/imported_gpx_quota.dart';
import '../storage/local_flight_store.dart';
import 'gpx_import_limits.dart';

/// Writes [bytes] unchanged into the on-device library when they are a GPX
/// track at or under the import cap and the account bucket still has room.
/// The local id is [flightId] and the idempotency key is [flightUuid]: a
/// later save of the same UUID replaces the previous entry.
///
/// The list summary is stored in the sidecar at this point. Callers must not
/// use [flightId] as a file name until it passes [isSafeImportedFlightId].
Future<ImportedGpxWrite> persistImportedGpx({
  required LocalFlightStore store,
  required String flightId,
  required String flightUuid,
  required List<int> bytes,
  String? bucket,
}) async {
  if (bytes.length > GpxImportLimits.maxBytes) return ImportedGpxWrite.rejected;
  final id = flightId.trim();
  final uuid = flightUuid.trim();
  if (id.isEmpty || uuid.isEmpty) return ImportedGpxWrite.rejected;
  if (!isSafeImportedFlightId(id)) return ImportedGpxWrite.unsafeId;
  final String xml;
  try {
    xml = utf8.decode(bytes);
  } on FormatException {
    return ImportedGpxWrite.rejected;
  }
  final track = await parseImportedGpxXml(xml);
  if (track == null) return ImportedGpxWrite.rejected;
  final flight = LocalFlight(
    id: id,
    flightUuid: uuid,
    startedAtMs: track.startedAtMs,
    endedAtMs: track.endedAtMs,
    tail: track.tail,
    fixes: track.fixes,
    uploaded: true,
    cloudSyncState: LocalFlightCloudSyncState.cloudSaved,
    remoteFlightId: id,
    boundAccountBucket: bucket == null
        ? null
        : LocalFlightStore.sanitizeBucket(bucket),
  );
  return store.saveImportedGpx(flight: flight, gpxBytes: bytes, bucket: bucket);
}

/// Drops imported copies for [buckets]. Recordings in those buckets stay.
///
/// Called from the auth reset used by logout, session expiry, and account
/// switch, so the previous account's imported GPX does not remain on device.
Future<void> clearImportedGpxForBuckets(
  LocalFlightStore store,
  Iterable<String> buckets,
) async {
  final seen = <String>{};
  for (final raw in buckets) {
    final bucket = LocalFlightStore.sanitizeBucket(raw);
    if (!seen.add(bucket)) continue;
    await store.deleteImportedFlights(bucket: bucket);
  }
}
