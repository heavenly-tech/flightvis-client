import 'dart:async';

import '../api/distress_types.dart';
import '../api/flight_vis_client.dart';
import '../storage/distress_queue_store.dart';
import 'distress_retry_policy.dart';
import 'distress_upload_gate.dart';

typedef DistressPostCallback = Future<DistressResponse> Function(
  DistressRequestBody body, {
  String? deviceToken,
});

typedef DistressBackoffSleep = Future<void> Function(Duration delay);

typedef DistressPermanentFailureHandler = void Function(
  DistressQueuedRequest item,
  Object error,
);

Duration distressBackoffForAttempt(int attempt, {Duration? retryAfter}) {
  final base = switch (attempt) {
    <= 1 => const Duration(seconds: 1),
    2 => const Duration(seconds: 2),
    3 => const Duration(seconds: 5),
    _ => const Duration(seconds: 5),
  };
  if (retryAfter == null) return base;
  return retryAfter.inMilliseconds > base.inMilliseconds ? retryAfter : base;
}

class DistressWorker {
  DistressWorker({
    required this.queue,
    required this.postDistress,
    this.deviceTokenProvider,
    this.accountIdProvider,
    DistressBackoffSleep? sleep,
    DateTime Function()? clock,
  })  : _sleep = sleep ?? ((d) => Future<void>.delayed(d)),
        _clock = clock ?? DateTime.now;

  final DistressQueueStore queue;
  final DistressPostCallback postDistress;
  Future<String?> Function()? deviceTokenProvider;
  String? Function()? accountIdProvider;
  final DistressBackoffSleep _sleep;
  final DateTime Function() _clock;

  bool _running = false;
  bool _disposed = false;
  int _pending = 0;

  void Function(DistressResponse response)? onServerResponse;

  int get pendingCount => _pending;

  void dispose() {
    _disposed = true;
    _refreshGate();
  }

  void _refreshGate() {
    unawaited(refreshPending());
  }

  DistressPermanentFailureHandler? onPermanentFailure;

  Future<void> refreshPending() async {
    _pending = await queue.pendingCount();
    final accountId = accountIdProvider?.call();
    await _syncUploadGate(accountId);
  }

  Future<void> _syncUploadGate(String? accountId) async {
    final items = await queue.allItems();
    final scoped = accountId == null
        ? items
        : items
            .where((i) => i.accountId == null || i.accountId == accountId)
            .toList();
    final unackedRaise = scoped.any(
      (i) => i.action == DistressAction.raise && i.raiseMustAck,
    );
    if (unackedRaise) {
      DistressUploadGate.hasUnackedRaise = () => true;
    } else if (_pending == 0) {
      DistressUploadGate.hasUnackedRaise = null;
      DistressUploadGate.blockUntilMs = null;
    } else {
      DistressUploadGate.hasUnackedRaise = null;
    }
  }

  void kick() {
    if (_disposed || _running) return;
    unawaited(_drain());
  }

  Future<void> _dropItem(
    DistressQueuedRequest head, {
    required Object error,
  }) async {
    await queue.remove(head.id);
    onPermanentFailure?.call(head, error);
    await refreshPending();
  }

  Future<void> _drain() async {
    _running = true;
    try {
      while (!_disposed) {
        await refreshPending();
        if (_pending == 0) break;
        final now = _clock().millisecondsSinceEpoch;
        final accountId = accountIdProvider?.call();
        final head = await queue.peekReady(nowMs: now, accountId: accountId);
        if (head == null) {
          await _sleep(const Duration(milliseconds: 200));
          continue;
        }
        if (accountId != null &&
            head.accountId != null &&
            head.accountId != accountId) {
          await _dropItem(head, error: StateError('stale_account'));
          continue;
        }
        try {
          final token = await deviceTokenProvider?.call();
          final response = await postDistress(
            _bodyFromStored(head.bodyJson, head.action, head.alertUuid),
            deviceToken: token,
          );
          await queue.remove(head.id);
          onServerResponse?.call(response);
          if (head.action == DistressAction.raise) {
            DistressUploadGate.hasUnackedRaise = null;
            DistressUploadGate.blockUntilMs = null;
          }
        } on FlightVisException catch (e) {
          if (distressExceptionIsPermanent(e) ||
              head.attempt >= distressMaxSendAttempts) {
            await _dropItem(head, error: e);
            continue;
          }
          Duration? retryAfter;
          if (e.retryAfterSeconds != null) {
            retryAfter = Duration(seconds: e.retryAfterSeconds!);
          } else if (e.retryAfterRaw != null) {
            retryAfter = FlightVisException.parseRetryAfterDuration(
              e.retryAfterRaw,
              now: _clock(),
            );
          }
          final attempt = head.attempt + 1;
          final delay = distressBackoffForAttempt(attempt, retryAfter: retryAfter);
          final nextMs = _clock().millisecondsSinceEpoch + delay.inMilliseconds;
          await queue.update(
            head.copyWith(attempt: attempt, nextAttemptMs: nextMs),
          );
          if (head.action != DistressAction.cancel) {
            DistressUploadGate.armBoundedBlock(
              nowMs: _clock().millisecondsSinceEpoch,
            );
          }
          await _sleep(delay);
        } catch (e) {
          if (head.attempt >= distressMaxSendAttempts) {
            await _dropItem(head, error: e);
            continue;
          }
          final attempt = head.attempt + 1;
          final delay = distressBackoffForAttempt(attempt);
          final nextMs = _clock().millisecondsSinceEpoch + delay.inMilliseconds;
          await queue.update(
            head.copyWith(attempt: attempt, nextAttemptMs: nextMs),
          );
          await _sleep(delay);
        }
      }
    } finally {
      _running = false;
      await refreshPending();
    }
  }

  DistressRequestBody _bodyFromStored(
    Map<String, dynamic> json,
    DistressAction action,
    String alertUuid,
  ) {
    final rawFix = json['fix'];
    if (rawFix is! Map<String, dynamic>) {
      throw StateError('distress queue item missing required fix');
    }
    final fix = DistressFixPayload(
      t: (rawFix['t'] as num).toInt(),
      lat: (rawFix['lat'] as num).toDouble(),
      lon: (rawFix['lon'] as num).toDouble(),
      altM: (rawFix['altM'] as num?)?.toDouble(),
      speedKt: (rawFix['speedKt'] as num?)?.toDouble(),
      courseDeg: (rawFix['courseDeg'] as num?)?.toDouble(),
    );
    final trackRaw = json['track'] as List<dynamic>? ?? const [];
    final track = <List<Object?>>[];
    for (final row in trackRaw) {
      if (row is! List) continue;
      if (row.length < 3) continue;
      track.add([
        row[0],
        row[1] as num,
        row[2] as num,
        row.length > 3 ? row[3] : null,
      ]);
    }
    return DistressRequestBody(
      action: action,
      alertUuid: alertUuid,
      clubId: json['clubId'] as String?,
      flightId: json['flightId'] as String?,
      aircraft: (json['aircraft'] as Map<String, dynamic>?)
          ?.map((k, v) => MapEntry(k, v.toString())),
      fix: fix,
      track: track,
      batteryPct: (json['batteryPct'] as num?)?.toInt(),
      appVersion: json['appVersion'] as String? ?? '',
      message: json['message'] as String?,
    );
  }
}