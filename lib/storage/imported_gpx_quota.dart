/// On-device limits for imported GPX copies in one bucket.
///
/// The guest bucket uses the same byte and count limits as an account
/// bucket. Recorded flights are not counted. Refusing a signed-in copy does
/// not undo the server import: the account already has the flight. A guest
/// copy that is over quota is not stored and is not uploaded.
abstract final class ImportedGpxQuota {
  /// 200 MiB of original GPX bytes per account bucket.
  static const int maxBytesPerBucket = 200 * 1024 * 1024;

  /// Maximum number of imported copies in one account bucket.
  static const int maxFlightsPerBucket = 500;

  static int get maxMegabytes => maxBytesPerBucket ~/ (1024 * 1024);
}

/// Server flight id used as an on-disk file name for an imported copy.
///
/// Capped at [importedFlightIdMaxLength] and limited to a filename-safe
/// charset so the id cannot escape the account bucket.
const int importedFlightIdMaxLength = 128;

final RegExp _importedFlightId = RegExp(
  '^[A-Za-z0-9_-]{1,$importedFlightIdMaxLength}\$',
);

bool isSafeImportedFlightId(String id) => _importedFlightId.hasMatch(id);

/// Result of writing an imported GPX into an account bucket.
enum ImportedGpxWrite { saved, rejected, overQuota, unsafeId }

/// True when keeping [incomingBytes] stays inside the bucket quota after
/// replacing [replacingCount] existing copies that occupy [replacingBytes].
bool importedCopyWithinQuota({
  required int existingBytes,
  required int existingCount,
  required int replacingBytes,
  required int replacingCount,
  required int incomingBytes,
  int maxBytes = ImportedGpxQuota.maxBytesPerBucket,
  int maxCount = ImportedGpxQuota.maxFlightsPerBucket,
}) {
  if (incomingBytes < 0 ||
      existingBytes < 0 ||
      existingCount < 0 ||
      replacingBytes < 0 ||
      replacingCount < 0 ||
      replacingBytes > existingBytes ||
      replacingCount > existingCount) {
    return false;
  }
  final nextBytes = existingBytes - replacingBytes + incomingBytes;
  final nextCount = existingCount - replacingCount + 1;
  return nextBytes <= maxBytes && nextCount <= maxCount;
}
