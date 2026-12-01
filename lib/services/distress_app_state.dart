import '../storage/distress_queue_store.dart';
import '../storage/preferences_store.dart';

/// Resume rules when no server GET exists (#59): queue work plus ack/cancelling flags.
class DistressAppState {
  const DistressAppState({
    this.savedFailureCode,
    this.sessionWarning = false,
    this.alertUuid,
    this.activeOnServer = false,
    this.cancelling = false,
  });

  final String? savedFailureCode;
  final bool sessionWarning;
  final String? alertUuid;
  final bool activeOnServer;
  final bool cancelling;

  bool get showFailureBanner => savedFailureCode != null;
  bool get showSessionWarning => sessionWarning;
  bool get isActive => activeOnServer && !cancelling;
}

Future<DistressAppState> loadDistressAppState({
  required PreferencesStore prefs,
  required DistressQueueStore queue,
  String? accountId,
}) async {
  final savedFailure = prefs.distressSavedFailureForAccount(accountId);
  final sessionWarning = prefs.distressSessionWarningForAccount(accountId);
  final uuid = prefs.distressActiveAlertUuid();
  final cancelling = prefs.distressCancellingForAccount(accountId);
  if (uuid == null || uuid.isEmpty) {
    return DistressAppState(
      savedFailureCode: savedFailure,
      sessionWarning: sessionWarning,
    );
  }
  final hasQueue = await queue.hasAnyForAlert(uuid);
  final acked = prefs.distressAlertAcknowledgedFor(accountId, uuid);
  if (!hasQueue && !acked && !cancelling) {
    await prefs.setDistressActiveAlertUuid(null);
    await prefs.clearDistressLastFix();
    await prefs.setDistressAlertAcknowledged(accountId: null, alertUuid: null);
    return DistressAppState(
      savedFailureCode: savedFailure,
      sessionWarning: sessionWarning,
    );
  }
  return DistressAppState(
    savedFailureCode: savedFailure,
    sessionWarning: sessionWarning,
    alertUuid: uuid,
    activeOnServer: acked && !cancelling,
    cancelling: cancelling,
  );
}