import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/distress_types.dart';
import '../api/flight_vis_client.dart';
import '../app_version.dart';
import '../map/own_trail_buffer.dart';
import '../models/emergency_numbers.dart';
import '../storage/distress_queue_store.dart';
import '../storage/preferences_store.dart';
import 'distress_failure_reason.dart';
import 'distress_fix_buffer.dart';
import 'distress_id.dart';
import 'distress_payload.dart';
import 'distress_worker.dart';
import 'distress_upload_gate.dart';

enum DistressSendStatus { idle, sent, queued, retrying, failed }

typedef DistressClubIdResolver = Future<String?> Function();

class DistressFlightContext {
  const DistressFlightContext({
    required this.signedIn,
    this.clubId,
    this.flightId,
    this.registration,
    this.aircraftType,
    this.flightMode = 'club',
  });

  final bool signedIn;
  final String? clubId;
  final String? flightId;
  final String? registration;
  final String? aircraftType;
  final String flightMode;
}

class DistressController extends ChangeNotifier {
  DistressController({
    required this.client,
    required this.prefs,
    required this.queue,
    required this.worker,
    this.clubIdResolver,
    this.accountId,
    this.ownsWorker = true,
    DistressFixBuffer? fixBuffer,
    EmergencyNumbersConfig emergencyNumbers = EmergencyNumbersConfig.chileDefault,
  })  : _fixBuffer = fixBuffer ?? DistressFixBuffer(),
        _emergencyNumbers = emergencyNumbers {
    worker.onServerResponse = _onServerResponse;
    worker.onPermanentFailure = _onPermanentFailure;
    unawaited(_resumeFromPrefs());
    unawaited(refreshClubBinding());
  }

  final FlightVisClient client;
  final PreferencesStore prefs;
  final FileDistressQueueStore queue;
  final DistressClubIdResolver? clubIdResolver;
  final String? accountId;
  final bool ownsWorker;
  @visibleForTesting
  final DistressWorker worker;
  final DistressFixBuffer _fixBuffer;

  EmergencyNumbersConfig _emergencyNumbers;
  DistressFlightContext _context = const DistressFlightContext(signedIn: false);

  StreamSubscription<LocalFix>? _fixSub;
  Timer? _updateTimer;

  bool _disposed = false;
  bool _active = false;
  String? _alertUuid;
  String? _resolvedBy;
  String? _resolvedClubId;
  String? _failureReasonCode;
  DistressSendStatus _sendStatus = DistressSendStatus.idle;

  bool get isActive => _active;
  String? get alertUuid => _alertUuid;
  String? get resolvedBy => _resolvedBy;
  String? get failureReasonCode => _failureReasonCode;
  bool get showFailureBanner => _failureReasonCode != null;
  DistressSendStatus get sendStatus => _sendStatus;
  EmergencyNumbersConfig get emergencyNumbers => _emergencyNumbers;
  DistressFixBuffer get fixBufferForTest => _fixBuffer;

  bool get canNotifyClub =>
      _context.signedIn &&
      client.hasAnySession &&
      _resolvedClubId != null &&
      _resolvedClubId!.isNotEmpty;

  void _safeNotify() {
    if (_disposed) return;
    notifyListeners();
  }

  String get disclaimerSentence => _emergencyNumbers.distressDisclaimerSentence();

  bool needsFirstUseDisclaimer() => !prefs.distressDisclaimerAcknowledged();

  Future<void> acknowledgeDisclaimer() async {
    await prefs.setDistressDisclaimerAcknowledged(true);
    _safeNotify();
  }

  void dismissFailureBanner() {
    _failureReasonCode = null;
    _sendStatus = DistressSendStatus.idle;
    _safeNotify();
  }

  @visibleForTesting
  void showFailureForTest(String code) => _showFailure(code);

  void setEmergencyNumbers(EmergencyNumbersConfig config) {
    _emergencyNumbers = config;
    _safeNotify();
  }

  void applyServerEmergencyNumbers(Map<String, dynamic>? json) {
    if (json == null) return;
    _emergencyNumbers = EmergencyNumbersConfig.mergeFromServer(
      json,
      fallback: _emergencyNumbers,
    );
    _safeNotify();
  }

  void setContext(DistressFlightContext context) {
    _context = context;
    unawaited(refreshClubBinding());
  }

  Future<void> refreshClubBinding() async {
    final resolved = await clubIdResolver?.call() ??
        _context.clubId ??
        prefs.activeClubId();
    _resolvedClubId = (resolved != null && resolved.isNotEmpty) ? resolved : null;
    _safeNotify();
  }

  void attachFixStream(Stream<LocalFix> stream) {
    _fixSub?.cancel();
    _fixSub = stream.listen(onFix);
  }

  void onFix(LocalFix fix) {
    _fixBuffer.addFix(fix);
    if (_active) {
      unawaited(_persistLastKnownFix(distressFixFromLocal(fix)));
    }
  }

  Future<void> _persistLastKnownFix(DistressFixPayload fix) async {
    final acct = accountId?.trim();
    if (acct == null || acct.isEmpty) return;
    await prefs.setDistressLastFix(
      accountId: acct,
      fixJson: fix.toJson(),
    );
  }

  DistressFixPayload? _fixForDistressAction() {
    final live = distressFixFromBuffer(_fixBuffer);
    if (live != null) return live;
    final persisted = DistressFixPayload.fromJsonMap(
      prefs.distressLastFixForAccount(accountId),
    );
    if (persisted != null) {
      _fixBuffer.seedLastKnownFix(
        LocalFix(
          timeMs: persisted.t,
          latitude: persisted.lat,
          longitude: persisted.lon,
          altitude: persisted.altM,
          speed: persisted.speedKt,
          bearing: persisted.courseDeg,
        ),
      );
    }
    return persisted;
  }

  void _showFailure(String code) {
    _failureReasonCode = code;
    _sendStatus = DistressSendStatus.failed;
    _safeNotify();
  }

  Future<void> _resumeFromPrefs() async {
    final saved = prefs.distressActiveAlertUuid();
    if (saved == null || saved.isEmpty) return;
    _alertUuid = saved;
    _active = true;
    _sendStatus = DistressSendStatus.queued;
    final persistedFix = DistressFixPayload.fromJsonMap(
      prefs.distressLastFixForAccount(accountId),
    );
    if (persistedFix != null) {
      _fixBuffer.seedLastKnownFix(
        LocalFix(
          timeMs: persistedFix.t,
          latitude: persistedFix.lat,
          longitude: persistedFix.lon,
          altitude: persistedFix.altM,
          speed: persistedFix.speedKt,
          bearing: persistedFix.courseDeg,
        ),
      );
    }
    _startUpdateTimer();
    worker.kick();
    _safeNotify();
  }

  DistressRequestBody _buildBody({
    required DistressAction action,
    required String alertUuid,
    required DistressFixPayload fix,
    List<LocalFix> trackFixes = const [],
  }) {
    return DistressRequestBody(
      action: action,
      alertUuid: alertUuid,
      clubId: _resolvedClubId,
      flightId: _context.flightId,
      aircraft: distressAircraftMap(
        registration: _context.registration,
        aircraftType: _context.aircraftType,
      ),
      fix: fix,
      track: distressTrackRowsFromFixes(trackFixes),
      appVersion: AppVersion.label,
    );
  }

  Future<bool> raiseAlert({
    required Future<String?> Function() deviceTokenProvider,
  }) async {
    _failureReasonCode = null;
    if (!_context.signedIn || !client.hasAnySession) {
      _showFailure(DistressFailureReason.sessionExpired);
      return false;
    }
    if (_active) return false;
    await refreshClubBinding();
    if (!canNotifyClub) {
      _showFailure(DistressFailureReason.raiseNoClub);
      return false;
    }
    final fixPayload = _fixForDistressAction();
    if (fixPayload == null) {
      _showFailure(DistressFailureReason.raiseNoFix);
      return false;
    }
    await _persistLastKnownFix(fixPayload);
    final uuid = newDistressAlertUuid();
    _alertUuid = uuid;
    _active = true;
    _resolvedBy = null;
    _sendStatus = DistressSendStatus.queued;
    await prefs.setDistressActiveAlertUuid(uuid);
    final fixes = _fixBuffer.fixesForRaise();
    final body = _buildBody(
      action: DistressAction.raise,
      alertUuid: uuid,
      fix: fixPayload,
      trackFixes: fixes,
    );
    final item = await queue.allocate(
      alertUuid: uuid,
      action: DistressAction.raise,
      bodyJson: body.toJson(),
      raiseMustAck: true,
      accountId: accountId,
    );
    await queue.enqueue(item);
    DistressUploadGate.armRaiseUploadBlock(
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    worker.deviceTokenProvider = deviceTokenProvider;
    worker.accountIdProvider = () => accountId;
    worker.kick();
    _startUpdateTimer();
    _safeNotify();
    return true;
  }

  void _startUpdateTimer() {
    _updateTimer?.cancel();
    _updateTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_sendUpdateIfNeeded());
    });
  }

  Future<void> _sendUpdateIfNeeded() async {
    if (_disposed || !_active || _alertUuid == null) return;
    if (await queue.hasUnackedRaiseFor(_alertUuid!)) return;
    final delta = _fixBuffer.fixesSinceLastSend();
    if (delta.isEmpty) return;
    final fixPayload = _fixForDistressAction();
    if (fixPayload == null) return;
    await _persistLastKnownFix(fixPayload);
    final body = _buildBody(
      action: DistressAction.update,
      alertUuid: _alertUuid!,
      fix: fixPayload,
      trackFixes: delta,
    );
    final item = await queue.allocate(
      alertUuid: _alertUuid!,
      action: DistressAction.update,
      bodyJson: body.toJson(),
      accountId: accountId,
    );
    await queue.enqueue(item);
    _fixBuffer.markSent(delta);
    _sendStatus = DistressSendStatus.queued;
    worker.kick();
    _safeNotify();
  }

  Future<void> cancelAlert({
    required Future<String?> Function() deviceTokenProvider,
  }) async {
    final uuid = _alertUuid;
    if (uuid == null) return;
    final outstanding = await queue.hasUnackedRaiseFor(uuid);
  if (outstanding && !await queue.raiseWasAttemptedFor(uuid)) {
      await queue.removeAllForAlert(uuid);
      _stopActiveAlert(clearPersisted: true);
      _safeNotify();
      return;
    }
    if (outstanding) {
      _active = false;
      _updateTimer?.cancel();
      _updateTimer = null;
    } else if (!_active) {
      return;
    }
    final fixPayload = _fixForDistressAction();
    if (fixPayload == null) {
      _showFailure(DistressFailureReason.cancelNoFix);
      return;
    }
    await _persistLastKnownFix(fixPayload);
    final body = _buildBody(
      action: DistressAction.cancel,
      alertUuid: uuid,
      fix: fixPayload,
    );
    final item = await queue.allocate(
      alertUuid: uuid,
      action: DistressAction.cancel,
      bodyJson: body.toJson(),
      accountId: accountId,
    );
    await queue.enqueue(item);
    worker.deviceTokenProvider = deviceTokenProvider;
    worker.kick();
    _safeNotify();
  }

  void _onServerResponse(DistressResponse response) {
    if (_disposed) return;
    if (response.emergencyNumbers != null) {
      _emergencyNumbers = response.emergencyNumbers!;
    }
    if (response.isTerminal) {
      _stopActiveAlert(clearPersisted: true, resolvedBy: response.resolvedBy);
      return;
    }
    _sendStatus = worker.pendingCount > 0
        ? DistressSendStatus.retrying
        : DistressSendStatus.sent;
    _safeNotify();
  }

  void _onPermanentFailure(DistressQueuedRequest item, Object error) {
    if (_disposed) return;
    if (item.action != DistressAction.raise || !item.raiseMustAck) return;
    _stopActiveAlert(clearPersisted: true);
    _showFailure(DistressFailureReason.fromPermanentError(error));
  }

  void _stopActiveAlert({required bool clearPersisted, String? resolvedBy}) {
    _active = false;
    _alertUuid = null;
    _resolvedBy = resolvedBy;
    _updateTimer?.cancel();
    _updateTimer = null;
    if (clearPersisted) {
      unawaited(prefs.setDistressActiveAlertUuid(null));
      unawaited(prefs.clearDistressLastFix());
    }
    if (resolvedBy == null && _sendStatus != DistressSendStatus.failed) {
      _sendStatus = DistressSendStatus.idle;
    }
  }

  void onWorkerPendingChanged(int pending) {
    if (!_active) return;
    if (pending > 0) {
      _sendStatus = DistressSendStatus.retrying;
    } else if (_sendStatus != DistressSendStatus.sent) {
      _sendStatus = DistressSendStatus.sent;
    }
    _safeNotify();
  }

  Future<void> confirmCancelAlert({
    required Future<String?> Function() deviceTokenProvider,
  }) async {
    await cancelAlert(deviceTokenProvider: deviceTokenProvider);
  }

  @override
  void dispose() {
    _disposed = true;
    _updateTimer?.cancel();
    unawaited(_fixSub?.cancel());
    if (ownsWorker) {
      worker.dispose();
    }
    super.dispose();
  }
}