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
import 'distress_persist_scope.dart';
import 'distress_fix_buffer.dart';
import 'distress_id.dart';
import 'distress_payload.dart';
import 'distress_app_state.dart';
import 'distress_service.dart';
import 'distress_worker.dart';
import 'distress_upload_gate.dart';

enum DistressSendStatus { idle, sent, queued, retrying, failed }

enum DistressRaiseStatus { raised, existingAlert, failed }

class DistressRaiseResult {
  const DistressRaiseResult._(this.status, this.failureCode);

  const DistressRaiseResult.raised() : this._(DistressRaiseStatus.raised, null);
  const DistressRaiseResult.existingAlert()
      : this._(DistressRaiseStatus.existingAlert, null);
  const DistressRaiseResult.failed(String code)
      : this._(DistressRaiseStatus.failed, code);

  final DistressRaiseStatus status;
  final String? failureCode;

  bool get raised => status == DistressRaiseStatus.raised;
  bool get ok => raised;
}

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
    this.distressService,
    DistressFixBuffer? fixBuffer,
    EmergencyNumbersConfig emergencyNumbers = EmergencyNumbersConfig.chileDefault,
  })  : _fixBuffer = fixBuffer ?? DistressFixBuffer(),
        _emergencyNumbers = emergencyNumbers {
    if (ownsWorker) {
      worker.onServerResponse = _onServerResponse;
      worker.onPermanentFailure = _onPermanentFailure;
      worker.onCancelPermanentFailure = _onCancelPermanentFailure;
      worker.onSessionAuthFailure = _onSessionAuthFailure;
    }
    unawaited(_bootstrapFromAppState());
    unawaited(refreshClubBinding());
  }

  final DistressService? distressService;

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
  bool _sessionWarning = false;
  bool _cancelling = false;
  DistressSendStatus _sendStatus = DistressSendStatus.idle;

  bool get isActive => _active && !_cancelling;
  bool get isCancelling => _cancelling;
  String? get alertUuid => _alertUuid;
  String? get resolvedBy => _resolvedBy;
  String? get failureReasonCode => _failureReasonCode;
  bool get showFailureBanner => _failureReasonCode != null;
  bool get showSessionWarning => _sessionWarning;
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
    unawaited(prefs.clearDistressSavedFailure());
    _safeNotify();
  }

  void dismissSessionWarning() {
    _sessionWarning = false;
    unawaited(
      prefs.setDistressSessionWarning(
        accountId: accountId ?? '',
        value: false,
      ),
    );
    _safeNotify();
  }

  Future<void> _bootstrapFromAppState() async {
    await applyAppState(
      loadDistressAppState(
        prefs: prefs,
        queue: queue,
        accountId: accountId,
      ),
    );
  }

  Future<void> applyAppState(Future<DistressAppState> stateFuture) async {
    final state = await stateFuture;
    if (_disposed) return;
    _failureReasonCode = state.savedFailureCode;
    _sessionWarning = state.sessionWarning;
    _cancelling = state.cancelling;
    if (state.cancelling && state.alertUuid != null) {
      _alertUuid = state.alertUuid;
      _active = false;
      _sendStatus = DistressSendStatus.queued;
    } else if (state.isActive && state.alertUuid != null) {
      _alertUuid = state.alertUuid;
      _active = true;
      _sendStatus = state.pendingRaise && !state.activeOnServer
          ? DistressSendStatus.queued
          : DistressSendStatus.sent;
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
      if (state.activeOnServer) {
        _startUpdateTimer();
      }
      worker.kick();
    } else if (!state.showFailureBanner) {
      _active = false;
      _alertUuid = null;
      _sendStatus = DistressSendStatus.idle;
    }
    _safeNotify();
  }

  Future<void> reloadAppState() async {
    await _bootstrapFromAppState();
  }

  @visibleForTesting
  Future<void> flushBootstrap() async => _bootstrapFromAppState();

  @visibleForTesting
  void showFailureForTest(String code) => _showFailure(code);

  @visibleForTesting
  void setCancellingForTest(bool value) {
    _cancelling = value;
    _active = false;
    _sendStatus = DistressSendStatus.queued;
    _safeNotify();
  }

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

  Future<void> _clearStaleSavedAlertIfNeeded() async {
    final savedUuid = prefs.distressActiveAlertUuid();
    if (savedUuid == null || savedUuid.isEmpty) return;
    final acct = accountId?.trim();
    final owner = prefs.distressAlertAccountId();
    if (owner != null &&
        acct != null &&
        owner.isNotEmpty &&
        owner != acct) {
      return;
    }
    final hasQueue = await queue.hasAnyForAlert(savedUuid);
    final acked =
        acct != null && prefs.distressAlertAcknowledgedFor(acct, savedUuid);
    final pendingRaise = await queue.hasUnackedRaiseFor(
      savedUuid,
      accountId: acct,
    );
    final cancelling =
        acct != null && prefs.distressCancellingForAccount(acct);
    if (!hasQueue && !acked && !pendingRaise && !cancelling) {
      await prefs.setDistressActiveAlert(uuid: null, accountId: null);
    }
  }

  Future<bool> _hasExistingAlertBlockingNewRaise() async {
    if (_active) return true;
    final acct = accountId?.trim();
    final savedUuid = prefs.distressActiveAlertUuid();
    if (savedUuid == null || savedUuid.isEmpty || acct == null) {
      return false;
    }
    final owner = prefs.distressAlertAccountId();
    if (owner != null && owner.isNotEmpty && owner != acct) {
      return false;
    }
    if (_cancelling) {
      if (await queue.hasUnackedRaiseFor(savedUuid, accountId: acct)) {
        return true;
      }
      return await queue.hasNonCancelWorkForAccount(acct);
    }
    if (await queue.hasUnackedRaiseFor(savedUuid, accountId: acct)) {
      return true;
    }
    if (prefs.distressAlertAcknowledgedFor(acct, savedUuid)) {
      return true;
    }
    if (await queue.hasNonCancelWorkForAccount(acct)) {
      return true;
    }
    return false;
  }

  Future<void> _reassertExistingAlertUi() async {
    await reloadAppState();
    _safeNotify();
  }

  Future<DistressRaiseResult> raiseAlert({
    required Future<String?> Function() deviceTokenProvider,
  }) async {
    _failureReasonCode = null;
    unawaited(prefs.clearDistressSavedFailure());
    if (!_context.signedIn || !client.hasAnySession) {
      _showFailure(DistressFailureReason.sessionExpired);
      return const DistressRaiseResult.failed(DistressFailureReason.sessionExpired);
    }
    final acct = accountId?.trim();
    await _clearStaleSavedAlertIfNeeded();
    if (await _hasExistingAlertBlockingNewRaise()) {
      await _reassertExistingAlertUi();
      return const DistressRaiseResult.existingAlert();
    }
    await refreshClubBinding();
    if (!canNotifyClub) {
      _showFailure(DistressFailureReason.raiseNoClub);
      return const DistressRaiseResult.failed(DistressFailureReason.raiseNoClub);
    }
    final fixPayload = _fixForDistressAction();
    if (fixPayload == null) {
      _showFailure(DistressFailureReason.raiseNoFix);
      return const DistressRaiseResult.failed(DistressFailureReason.raiseNoFix);
    }
    await _persistLastKnownFix(fixPayload);
    final uuid = newDistressAlertUuid();
    _alertUuid = uuid;
    _active = true;
    _cancelling = false;
    _resolvedBy = null;
    _sendStatus = DistressSendStatus.queued;
    if (acct != null && acct.isNotEmpty) {
      await prefs.setDistressCancelling(
        accountId: acct,
        alertUuid: '',
        value: false,
      );
    }
    await prefs.setDistressActiveAlert(uuid: uuid, accountId: accountId);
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
    return const DistressRaiseResult.raised();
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
    final uuid = _alertUuid ?? prefs.distressActiveAlertUuid();
    if (uuid == null) return;
    if (await queue.cancelUnattemptedRaiseBeforeAck(uuid)) {
      _stopActiveAlert(clearPersisted: true);
      _safeNotify();
      return;
    }
    final outstanding = await queue.hasUnackedRaiseFor(uuid);
    if (outstanding) {
      _active = false;
      _updateTimer?.cancel();
      _updateTimer = null;
    } else if (!_active &&
        !prefs.distressCancellingForAccount(accountId)) {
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
    final acct = accountId?.trim();
    if (acct != null && acct.isNotEmpty) {
      await prefs.setDistressCancelling(
        accountId: acct,
        alertUuid: uuid,
        value: true,
      );
      _cancelling = true;
      _active = false;
      _updateTimer?.cancel();
      _updateTimer = null;
    }
    worker.deviceTokenProvider = deviceTokenProvider;
    worker.kick();
    _safeNotify();
  }

  Future<void> _onServerResponse(
    DistressResponse response,
    DistressQueuedRequest item,
  ) async {
    if (_disposed) return;
    if (response.emergencyNumbers != null) {
      _emergencyNumbers = response.emergencyNumbers!;
    }
    if (response.isTerminal) {
      unawaited(queue.removeAllForAlert(item.alertUuid));
      if (!distressResponseTargetsSavedAlert(prefs, item.alertUuid) &&
          _alertUuid != item.alertUuid) {
        final acct = accountId?.trim();
        if (acct != null && acct.isNotEmpty) {
          final cancellingUuid = prefs.distressCancellingAlertUuid(acct);
          if (cancellingUuid == item.alertUuid) {
            unawaited(
              prefs.setDistressCancelling(
                accountId: acct,
                alertUuid: '',
                value: false,
              ),
            );
            if (_cancelling && _alertUuid != item.alertUuid) {
              _cancelling = false;
            }
          }
        }
        _safeNotify();
        return;
      }
      _cancelling = false;
      final clearPersisted =
          distressResponseTargetsSavedAlert(prefs, item.alertUuid);
      _stopActiveAlert(
        clearPersisted: clearPersisted,
        resolvedBy: response.resolvedBy,
      );
      if (clearPersisted) {
        unawaited(prefs.clearDistressSavedFailure());
      }
      return;
    }
    if (item.action == DistressAction.raise) {
      if (!distressResponseTargetsSavedAlert(prefs, item.alertUuid) &&
          _alertUuid != item.alertUuid) {
        _safeNotify();
        return;
      }
      _cancelling = false;
      final acct = item.accountId ?? accountId;
      if (acct != null && acct.isNotEmpty) {
        unawaited(
          prefs.setDistressAlertAcknowledged(
            accountId: acct,
            alertUuid: item.alertUuid,
          ),
        );
        unawaited(
          prefs.setDistressCancelling(
            accountId: acct,
            alertUuid: item.alertUuid,
            value: false,
          ),
        );
      }
    }
    _sendStatus = worker.pendingCount > 0
        ? DistressSendStatus.retrying
        : DistressSendStatus.sent;
    _safeNotify();
  }

  Future<void> _onPermanentFailure(
    DistressQueuedRequest item,
    Object error,
  ) async {
    if (_disposed) return;
    if (item.action != DistressAction.raise || !item.raiseMustAck) return;
    await queue.removeAllForAlert(item.alertUuid);
    if (!distressResponseTargetsSavedAlert(prefs, item.alertUuid) &&
        _alertUuid != item.alertUuid) {
      return;
    }
    _stopActiveAlert(clearPersisted: true);
    final code = DistressFailureReason.fromPermanentError(error);
    await prefs.setDistressSavedFailure(
      accountId: accountId ?? '',
      code: code,
    );
    _showFailure(code);
  }

  Future<void> _onCancelPermanentFailure(
    DistressQueuedRequest item,
    Object error,
  ) async {
    if (_disposed) return;
    if (!distressResponseTargetsSavedAlert(prefs, item.alertUuid) &&
        _alertUuid != item.alertUuid) {
      final acct = accountId?.trim();
      if (acct != null && acct.isNotEmpty) {
        final cancellingUuid = prefs.distressCancellingAlertUuid(acct);
        if (cancellingUuid == item.alertUuid) {
          unawaited(
            prefs.setDistressCancelling(
              accountId: acct,
              alertUuid: item.alertUuid,
              value: false,
            ),
          );
          _cancelling = false;
          _safeNotify();
        }
      }
      return;
    }
    _cancelling = false;
    _showFailure(DistressFailureReason.cancelFailed);
    unawaited(
      prefs.setDistressSavedFailure(
        accountId: accountId ?? '',
        code: DistressFailureReason.cancelFailed,
      ),
    );
  }

  Future<void> _onSessionAuthFailure(
    DistressQueuedRequest item,
    FlightVisException error,
  ) async {
    if (_disposed) return;
    _sessionWarning = true;
    await prefs.setDistressSessionWarning(
      accountId: accountId ?? '',
      value: true,
    );
    _safeNotify();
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
      unawaited(
        prefs.setDistressCancelling(
          accountId: accountId ?? '',
          alertUuid: '',
          value: false,
        ),
      );
      unawaited(
        prefs.setDistressAlertAcknowledged(
          accountId: null,
          alertUuid: null,
        ),
      );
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
    distressService?.detachController(this);
    _updateTimer?.cancel();
    unawaited(_fixSub?.cancel());
    if (ownsWorker) {
      worker.dispose();
    }
    super.dispose();
  }
}