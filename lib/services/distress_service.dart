import 'package:flutter/foundation.dart';

import '../api/flight_vis_client.dart';
import '../app_config.dart';
import 'app_repository.dart';
import 'distress_club_resolver.dart';
import 'distress_controller.dart';
import 'distress_upload_gate.dart';
import 'distress_worker.dart';
import '../storage/distress_queue_store.dart';

/// App-scoped distress queue + worker (L-116).
class DistressService {
  DistressService({
    required this.repo,
    FileDistressQueueStore? queue,
  }) : queue = queue ?? FileDistressQueueStore();

  final AppRepository repo;
  final FileDistressQueueStore queue;

  DistressWorker? _worker;
  bool _started = false;

  @visibleForTesting
  DistressWorker get worker {
    _worker ??= DistressWorker(
      queue: queue,
      postDistress: (body, {deviceToken}) =>
          repo.client.postMeDistress(body, deviceToken: deviceToken),
      deviceTokenProvider: _deviceTokenForActiveMode,
      accountIdProvider: _currentAccountId,
    );
    return _worker!;
  }

  Future<String?> _deviceTokenForActiveMode() async {
    final mode = repo.prefs.activeFlightMode();
    return repo.readDeviceTokenForMode(mode);
  }

  String? _currentAccountId() {
    final cached = repo.prefs.cachedAccountProfile()?.id.trim();
    if (cached != null && cached.isNotEmpty) return cached;
    return repo.prefs.lastSignedInAccountId();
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
    return DistressController(
      client: repo.client,
      prefs: repo.prefs,
      queue: queue,
      worker: worker,
      accountId: _currentAccountId(),
      clubIdResolver: clubResolver,
      ownsWorker: false,
    );
  }

  Future<void> clearOnAuthReset() async {
    await repo.prefs.setDistressActiveAlertUuid(null);
    await repo.prefs.clearDistressLastFix();
    _started = false;
    DistressUploadGate.clear();
  }

  /// Purges the on-disk distress queue after auth reset (M-42).
  Future<void> purgeDistressQueueOnAuthReset() async {
    try {
      await queue.purgeAll();
      if (_worker != null) {
        await worker.refreshPending();
      }
    } catch (_) {}
  }
}