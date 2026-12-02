import '../l10n/app_localizations.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';

extension LocalFlightSyncLabel on LocalFlight {
  String syncStatusLabel(AppLocalizations l10n) {
    switch (cloudSyncState) {
      case LocalFlightCloudSyncState.localOnly:
        return l10n.localFlightSyncLocalOnly;
      case LocalFlightCloudSyncState.pending:
        return l10n.localFlightSyncPending;
      case LocalFlightCloudSyncState.uploading:
        return l10n.localFlightSyncUploading;
      case LocalFlightCloudSyncState.cloudSaved:
        return l10n.localFlightSyncCloudSaved;
      case LocalFlightCloudSyncState.failed:
        return l10n.localFlightSyncFailed;
    }
  }
}