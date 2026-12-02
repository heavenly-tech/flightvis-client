/// Cloud sync state for a locally recorded GPX flight (library list UI).
enum LocalFlightCloudSyncState {
  /// Recorded signed out or never queued for cloud; no automatic upload.
  localOnly,

  /// Waiting to upload or scheduled for retry.
  pending,

  /// Upload HTTP request in flight.
  uploading,

  /// Server acknowledged import (`200` / `201`).
  cloudSaved,

  /// Permanent failure (`409`, `400`, `413`, `403`, etc.) or exhausted policy.
  failed,
}

LocalFlightCloudSyncState cloudSyncStateFromStorage(String? raw) {
  switch (raw?.trim().toLowerCase()) {
    case 'pending':
      return LocalFlightCloudSyncState.pending;
    case 'uploading':
      return LocalFlightCloudSyncState.uploading;
    case 'cloud_saved':
    case 'saved':
      return LocalFlightCloudSyncState.cloudSaved;
    case 'failed':
    case 'error':
      return LocalFlightCloudSyncState.failed;
    case 'local_only':
    default:
      return LocalFlightCloudSyncState.localOnly;
  }
}

String cloudSyncStateToStorage(LocalFlightCloudSyncState state) {
  switch (state) {
    case LocalFlightCloudSyncState.localOnly:
      return 'local_only';
    case LocalFlightCloudSyncState.pending:
      return 'pending';
    case LocalFlightCloudSyncState.uploading:
      return 'uploading';
    case LocalFlightCloudSyncState.cloudSaved:
      return 'cloud_saved';
    case LocalFlightCloudSyncState.failed:
      return 'failed';
  }
}