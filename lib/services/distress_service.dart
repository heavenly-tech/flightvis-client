import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/distress_types.dart';
import '../api/flight_vis_client.dart';
import '../app_config.dart';
import 'app_repository.dart';
import 'distress_app_state.dart';
import 'distress_club_resolver.dart';
import 'distress_controller.dart';
import 'distress_failure_reason.dart';
import 'distress_persist_scope.dart';
import 'distress_retry_policy.dart';
import 'distress_upload_gate.dart';
import 'distress_worker.dart';
import '../storage/distress_queue_store.dart';

/// App-scoped distress queue + worker (L-116, H-14).
class DistressService {
  DistressService({
    required this.repo,
    FileDistressQueueStore? queue,
    DistressBackoffSleep? workerSleep,
    DateTime Function()? workerClock,
  })  : queue = queue ?? FileDistressQueueStore(),
        _workerSleep = workerSleep,
        _workerClock = workerClock;

  final AppRepository repo;
  final FileDistressQueueStore queue;
  final DistressBackoffSleep? _workerSleep;
  final DateTime Function()? _workerClock;

  DistressWorker? _worker;
  bool _started = false;
  bool _handlersWired = false;
  final Set<DistressController> _attachedControllers = {};

  @visibleForTesting
  DistressWorker get worker {
    _worker ??= DistressWorker(
      queue: queue,
      postDistress: (body, {deviceToken}) =>
          repo.client.postMeDistress(body, deviceToken: deviceToken),
      deviceTokenProvider: _deviceTokenForActiveMode,
      accountIdProvider: _currentAccountId,
      sleep: _workerSleep,
      clock: _workerClock,
    );
    _wireWorkerHandlersOnce();
    return _worker!;
  }

  void _wireWorkerHandlersOnce() {
    if (_handlersWired || _worker == null) return;
    _handlersWired = true;
    final w = _worker!;
    w.onServerResponse = _handleServerResponse;
    w.onPermanentFailure = _handlePermanentFailure;
    w.onCancelPermanentFailure = _handleCancelPermanentFailure;
    w.onSessionAuthFailure = _handleSessionAuthFailure;
  }

  Future<String?> _deviceTokenForActiveMode() async {
    final mode = repo.prefs.activeFlightMode();
    return repo.readDeviceTokenForMode(mode);
  }

  String? _currentAccountId() {
    final cached = repo.prefs.cachedAccountProfile()?.id.trim();
    if (cached != null && cached.isNotEmpty) return cached;
    return null;
  }

  void ensureStarted() {
    if (_started || AppConfig.screenshotTest) return;
    _started = true;
    worker.kick();
  }

  Future<String?> resolveClubId({String? flightClubId}) async {
    AccountProfile? account = repo.prefs.cachedAccountProfile();
    if (repo.client.hasAnySession) {
      try {
        final fresh = await repo.client.accountMe();
        if (fresh != null) {
          account = fresh;
          await repo.prefs.setCachedAccountProfile(fresh);
          await repo.prefs.setDistressSessionWarning(
            accountId: fresh.id,
            value: false,
          );
          worker.kick();
        }
      } catch (_) {}
    }
    return resolveDistressClubId(
      prefs: repo.prefs,
      account: account,
      flightClubId: flightClubId,
    );
  }

  DistressController createController({String? flightClubId}) {
    ensureStarted();
    Future<String?> clubResolver() => resolveClubId(flightClubId: flightClubId);
    final controller = DistressController(
      client: repo.client,
      prefs: repo.prefs,
      queue: queue,
      worker: worker,
      accountId: _currentAccountId(),
      clubIdResolver: clubResolver,
      ownsWorker: false,
      distressService: this,
    );
    attachController(controller);
    return controller;
  }

  void attachController(DistressController controller) {
    _attachedControllers.add(controller);
    unawaited(controller.applyAppState(
      loadDistressAppState(
        prefs: repo.prefs,
        queue: queue,
        accountId: controller.accountId,
      ),
    ));
  }

  void detachController(DistressController controller) {
    _attachedControllers.remove(controller);
  }

  void _notifyControllers() {
    for (final c in _attachedControllers.toList()) {
      unawaited(c.reloadAppState());
    }
  }

  void _handleServerResponse(
    DistressResponse response,
    DistressQueuedRequest item,
  ) {
    final accountId = item.accountId ?? _currentAccountId();
    if (response.isTerminal) {
      unawaited(_handleTerminalServerResponse(item, accountId));
    } else if (item.action == DistressAction.raise) {
      if (!distressResponseTargetsSavedAlert(repo.prefs, item.alertUuid)) {
        _notifyControllers();
        return;
      }
      if (accountId != null && accountId.isNotEmpty) {
        unawaited(repo.prefs.setDistressAlertAcknowledged(
          accountId: accountId,
          alertUuid: item.alertUuid,
        ));
        unawaited(repo.prefs.setDistressCancelling(
          accountId: accountId,
          alertUuid: item.alertUuid,
          value: false,
        ));
      }
    }
    _notifyControllers();
  }

  Future<void> _handleTerminalServerResponse(
    DistressQueuedRequest item,
    String? accountId,
  ) async {
    try {
      await queue.removeAllForAlert(item.alertUuid);
    } catch (_) {}
    if (!distressResponseTargetsSavedAlert(repo.prefs, item.alertUuid)) {
      final acct = accountId?.trim();
      if (acct != null && acct.isNotEmpty) {
        final cancellingUuid =
            repo.prefs.distressCancellingAlertUuid(acct)?.trim();
        if (cancellingUuid != null &&
            cancellingUuid == item.alertUuid.trim()) {
          await repo.prefs.setDistressCancelling(
            accountId: acct,
            alertUuid: '',
            value: false,
          );
        }
      }
      return;
    }
    await _clearDistressPersisted(accountId: accountId);
  }

  Future<void> _handlePermanentFailure(
    DistressQueuedRequest item,
    Object error,
  ) async {
    if (!distressPermanentFailureShowsBanner(item)) return;
    final accountId = item.accountId ?? _currentAccountId();
    try {
      await queue.removeAllForAlert(item.alertUuid);
    } catch (_) {}
    if (!distressResponseTargetsSavedAlert(repo.prefs, item.alertUuid)) {
      _notifyControllers();
      return;
    }
    final code = DistressFailureReason.fromPermanentError(error);
    await _clearDistressPersisted(accountId: accountId);
    if (accountId != null && accountId.isNotEmpty) {
      await repo.prefs.setDistressSavedFailure(accountId: accountId, code: code);
    }
    _notifyControllers();
  }

  Future<void> _handleCancelPermanentFailure(
    DistressQueuedRequest item,
    Object error,
  ) async {
    final accountId = item.accountId ?? _currentAccountId();
    final acct = accountId?.trim() ?? '';
    if (acct.isNotEmpty) {
      final cancellingUuid = repo.prefs.distressCancellingAlertUuid(acct);
      if (cancellingUuid != null && cancellingUuid == item.alertUuid) {
        await repo.prefs.setDistressCancelling(
          accountId: acct,
          alertUuid: item.alertUuid,
          value: false,
        );
      }
    }
    if (!distressResponseTargetsSavedAlert(repo.prefs, item.alertUuid)) {
      _notifyControllers();
      return;
    }
    if (accountId != null && accountId.isNotEmpty) {
      await repo.prefs.setDistressSavedFailure(
        accountId: accountId,
        code: DistressFailureReason.cancelFailed,
      );
    }
    _notifyControllers();
  }

  Future<void> _handleSessionAuthFailure(
    DistressQueuedRequest item,
    FlightVisException error,
  ) async {
    if (!distressExceptionIsSessionAuth(error)) return;
    final accountId = item.accountId ?? _currentAccountId();
    if (accountId != null && accountId.isNotEmpty) {
      await repo.prefs.setDistressSessionWarning(
        accountId: accountId,
        value: true,
      );
    }
    _notifyControllers();
  }

  Future<void> _clearDistressPersisted({String? accountId}) async {
    await repo.prefs.setDistressActiveAlert(uuid: null, accountId: null);
    await repo.prefs.clearDistressLastFix();
    await repo.prefs.clearDistressSavedFailure();
    await repo.prefs.setDistressAlertAcknowledged(
      accountId: null,
      alertUuid: null,
    );
    await repo.prefs.setDistressCancelling(
      accountId: accountId ?? '',
      alertUuid: '',
      value: false,
    );
    await repo.prefs.setDistressSessionWarning(
      accountId: accountId ?? '',
      value: false,
    );
  }

  /// Session expiry: keep queue and active alert for the same account (M-45).
  Future<void> onSessionExpired() async {
    ensureStarted();
    worker.kick();
  }

  Future<bool> needsLogoutWarning() async {
    final uuid = repo.prefs.distressActiveAlertUuid();
    if (uuid == null || uuid.isEmpty) return false;
    final current = _currentAccountId();
    final owner = repo.prefs.distressAlertAccountId();
    if (current == null) return false;
    if (owner != null && owner.isNotEmpty && owner != current) return false;
    if (await queue.hasAnyForAlert(uuid)) return true;
    return repo.prefs.distressAlertAcknowledgedFor(current, uuid);
  }

  /// Different account signed in: drop prior account queue and persisted alert (M-46).
  Future<void> onDifferentAccountSignedIn(String newAccountId) async {
    try {
      final normalized = newAccountId.trim();
      if (normalized.isEmpty) return;
      final owner = repo.prefs.distressAlertAccountId();
      if (owner != null && owner.isNotEmpty && owner != normalized) {
        await _clearDistressPersisted(accountId: owner);
      }
      await purgeDistressQueueExceptAccount(normalized);
      _notifyControllers();
    } catch (_) {}
  }

  /// Explicit wipe (account switch after confirmation, full reset).
  Future<void> clearOnAuthReset() async {
    await repo.prefs.setDistressActiveAlert(uuid: null, accountId: null);
    await repo.prefs.clearDistressLastFix();
    await repo.prefs.clearDistressSavedFailure();
    await repo.prefs.setDistressAlertAcknowledged(
      accountId: null,
      alertUuid: null,
    );
    await repo.prefs.setDistressSessionWarning(
      accountId: _currentAccountId() ?? '',
      value: false,
    );
    await repo.prefs.setDistressCancelling(
      accountId: _currentAccountId() ?? '',
      alertUuid: '',
      value: false,
    );
    _started = false;
    DistressUploadGate.clear();
    _notifyControllers();
  }

  Future<void> purgeDistressQueueOnAuthReset() async {
    try {
      await queue.purgeAll();
      if (_worker != null) {
        await worker.refreshPending();
      }
    } catch (_) {}
  }

  Future<void> purgeDistressQueueExceptAccount(String accountId) async {
    try {
      await queue.purgeExceptAccount(accountId);
      if (_worker != null) {
        await worker.refreshPending();
      }
      ensureStarted();
      worker.kick();
    } catch (_) {}
  }
}