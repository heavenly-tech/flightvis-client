/// When distress has pending network work, fix ingest uploads yield.
abstract final class DistressUploadGate {
  static bool Function()? hasPendingDistress;

  static bool get blocksFixUpload => hasPendingDistress?.call() ?? false;
}