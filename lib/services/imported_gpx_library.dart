import 'dart:convert';

import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../storage/imported_gpx_parse.dart';
import '../storage/local_flight_store.dart';
import 'gpx_import_limits.dart';

/// Writes [bytes] unchanged into the on-device library when they are a GPX
/// track at or under the import cap. The local id is [flightId] and the
/// idempotency key is [flightUuid]: a later save of the same UUID replaces
/// the previous entry. Returns false without writing when the bytes are too
/// large, not UTF-8, or have no track points.
Future<bool> persistImportedGpx({
  required LocalFlightStore store,
  required String flightId,
  required String flightUuid,
  required List<int> bytes,
  String? bucket,
}) async {
  if (bytes.length > GpxImportLimits.maxBytes) return false;
  final id = flightId.trim();
  final uuid = flightUuid.trim();
  if (id.isEmpty || uuid.isEmpty) return false;
  final String xml;
  try {
    xml = utf8.decode(bytes);
  } on FormatException {
    return false;
  }
  final track = await parseImportedGpxXml(xml);
  if (track == null) return false;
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
    boundAccountBucket:
        bucket == null ? null : LocalFlightStore.sanitizeBucket(bucket),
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
