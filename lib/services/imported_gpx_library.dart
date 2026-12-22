import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../storage/gpx_flight_codec.dart';
import '../storage/imported_gpx_parse.dart';
import '../storage/imported_gpx_quota.dart';
import '../storage/local_flight_store.dart';
import 'gpx_import_limits.dart';

/// Writes [bytes] unchanged into the on-device library when they are a GPX
/// track at or under the import cap and the bucket still has room.
/// The local id is [flightId] and the idempotency key is [flightUuid]: a
/// later save of the same UUID replaces the previous entry.
///
/// [onDeviceOnly] stores the copy in the guest bucket and does not mark it
/// uploaded. Any other bucket is rejected. Signed-in imports leave
/// [onDeviceOnly] false and keep the cloud-saved account record.
/// [awaitingUpload] is a signed-in copy the server has not accepted yet: it
/// stays pending, with [flightUuid] as the idempotency key, until the upload
/// worker sends it.
///
/// The list summary is stored in the sidecar at this point. Callers must not
/// use [flightId] as a file name until it passes [isSafeImportedFlightId].
Future<ImportedGpxWrite> persistImportedGpx({
  required LocalFlightStore store,
  required String flightId,
  required String flightUuid,
  required List<int> bytes,
  String? bucket,
  bool onDeviceOnly = false,
  bool awaitingUpload = false,
}) async {
  if (bytes.length > GpxImportLimits.maxBytes) return ImportedGpxWrite.rejected;
  final id = flightId.trim();
  final uuid = flightUuid.trim();
  if (id.isEmpty || uuid.isEmpty) return ImportedGpxWrite.rejected;
  if (!isSafeImportedFlightId(id)) return ImportedGpxWrite.unsafeId;
  final String? targetBucket;
  if (onDeviceOnly) {
    final requested = bucket == null
        ? LocalFlightStore.guestBucket
        : LocalFlightStore.sanitizeBucket(bucket);
    if (requested != LocalFlightStore.guestBucket) {
      return ImportedGpxWrite.rejected;
    }
    targetBucket = LocalFlightStore.guestBucket;
  } else {
    targetBucket = bucket;
  }
  final track = await parseImportedGpxBytes(bytes);
  if (track == null) return ImportedGpxWrite.rejected;
  final waiting = awaitingUpload && !onDeviceOnly;
  final flight = LocalFlight(
    id: id,
    flightUuid: uuid,
    startedAtMs: track.startedAtMs,
    endedAtMs: track.endedAtMs,
    tail: track.tail,
    fixes: track.fixes,
    uploaded: !onDeviceOnly && !waiting,
    cloudSyncState: onDeviceOnly
        ? LocalFlightCloudSyncState.localOnly
        : waiting
        ? LocalFlightCloudSyncState.pending
        : LocalFlightCloudSyncState.cloudSaved,
    remoteFlightId: onDeviceOnly || waiting ? null : id,
    boundAccountBucket: onDeviceOnly || targetBucket == null
        ? null
        : LocalFlightStore.sanitizeBucket(targetBucket),
  );
  return store.saveImportedGpx(
    flight: flight,
    gpxBytes: bytes,
    bucket: targetBucket,
  );
}

/// GPX text for an upload the pilot already accepted.
///
/// An imported copy sends the original file so a retry hashes the same bytes
/// and keeps the same `X-Flight-Uuid`. A recording is encoded and decimated.
Future<String?> gpxXmlForAccountUpload({
  required LocalFlightStore store,
  required LocalFlight flight,
  required String bucket,
}) async {
  if (await store.isImportedCopy(flight.id, bucket: bucket)) {
    final stored = await store.readGpxXml(flight.id, bucket: bucket);
    if (stored == null || stored.trim().isEmpty) return null;
    return stored;
  }
  final encoded = GpxFlightCodec.encode(
    flight,
    accountBucket: bucket,
    maxTrackPoints: LocalFlight.maxCloudImportTrackPoints,
  );
  if (encoded.isEmpty) return null;
  return encoded;
}

/// Drops cloud-saved imported copies for account [buckets].
///
/// The guest bucket is skipped, and an import that is still local or waiting
/// on a retry stays. Recordings stay. Logout, session expiry, and account
/// switch use this so a guest GPX is not wiped and is not left inside an
/// account the pilot did not choose.
Future<void> clearImportedGpxForBuckets(
  LocalFlightStore store,
  Iterable<String> buckets,
) async {
  final seen = <String>{};
  for (final raw in buckets) {
    final bucket = LocalFlightStore.sanitizeBucket(raw);
    if (bucket == LocalFlightStore.guestBucket) continue;
    if (LocalFlightStore.isReservedBucket(bucket)) continue;
    if (!seen.add(bucket)) continue;
    final flights = await store.listFlights(bucket: bucket);
    for (final flight in flights) {
      if (flight.cloudSyncState != LocalFlightCloudSyncState.cloudSaved) {
        continue;
      }
      if (!await store.isImportedCopy(flight.id, bucket: bucket)) continue;
      await store.deleteFlight(flight.id, bucket: bucket);
    }
  }
}
