import '../l10n/app_localizations.dart';
import 'gpx_document_check.dart';
import 'gpx_import_limits.dart';

/// Guest gate for GPX import. Signed-out pilots must sign in first.
bool gpxImportRequiresSignIn({required bool signedIn}) => !signedIn;

/// Maps an HTTP status from `POST /api/me/flights/import` to a pilot message.
///
/// [network] covers connection failures (no HTTP status). 409 is the server's
/// `uuid_conflict` response; the copy treats it as "already imported".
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
    case 409:
      return l10n.importGpxAlreadyImported;
    case 413:
      return l10n.importGpxTooLarge(GpxImportLimits.maxMegabytes);
    default:
      return l10n.importGpxFailed;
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
