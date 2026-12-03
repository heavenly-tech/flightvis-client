import '../l10n/app_localizations.dart';
import '../storage/imported_gpx_quota.dart';
import 'gpx_document_check.dart';
import 'gpx_import_limits.dart';

/// Guest gate for GPX import. Signed-out pilots must sign in first.
bool gpxImportRequiresSignIn({required bool signedIn}) => !signedIn;

/// Maps an HTTP status from `POST /api/me/flights/import` to a pilot message.
///
/// [network] covers connection failures (no HTTP status). 409 is the server's
/// `uuid_conflict` response and is an error: the stale idempotency UUID is
/// dropped so the next attempt sends a new one. A `200` with `created: false`
/// is the successful "already imported" case and does not use this mapper.
String gpxImportMessageForStatus(
  AppLocalizations l10n,
  int? statusCode, {
  bool network = false,
}) {
  if (network) return l10n.importGpxNetwork;
  switch (statusCode) {
    case 400:
      return l10n.importGpxInvalid;
    case 401:
      return l10n.importGpxSessionExpired;
    case 403:
      return l10n.importGpxForbidden;
    case 409:
      return l10n.importGpxUuidConflict;
    case 413:
      return l10n.importGpxTooLarge(GpxImportLimits.maxMegabytes);
    case 429:
      return l10n.importGpxRateLimited;
    default:
      return l10n.importGpxFailed;
  }
}

/// Sentence appended when the server import succeeded and the on-device copy
/// did not. Empty when [write] is [ImportedGpxWrite.saved].
String importLocalCopyMessage(AppLocalizations l10n, ImportedGpxWrite write) {
  switch (write) {
    case ImportedGpxWrite.saved:
      return '';
    case ImportedGpxWrite.overQuota:
      return l10n.importGpxLocalQuota(ImportedGpxQuota.maxMegabytes);
    case ImportedGpxWrite.rejected:
    case ImportedGpxWrite.unsafeId:
      return l10n.importGpxLocalSaveFailed;
  }
}

String gpxImportMessageForCheck(
  AppLocalizations l10n,
  GpxCheckFailure failure,
) {
  switch (failure) {
    case GpxCheckFailure.oversize:
      return l10n.importGpxTooLarge(GpxImportLimits.maxMegabytes);
    case GpxCheckFailure.notXml:
    case GpxCheckFailure.wrongRoot:
    case GpxCheckFailure.noPoints:
      return l10n.importGpxInvalid;
  }
}
