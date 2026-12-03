import 'dart:async';

import '../api/distress_types.dart';
import '../api/flight_vis_client.dart';
import '../storage/distress_queue_store.dart';
import 'distress_retry_policy.dart';

typedef DistressPostCallback = Future<DistressResponse> Function(
  DistressRequestBody body, {
  String? deviceToken,
});

typedef DistressBackoffSleep = Future<void> Function(Duration delay);

typedef DistressPermanentFailureHandler = Future<void> Function(
  DistressQueuedRequest item,
  Object error,
);

typedef DistressServerResponseHandler = Future<void> Function(
  DistressResponse response,
  DistressQueuedRequest item,
);

typedef DistressCancelPermanentFailureHandler = Future<void> Function(
  DistressQueuedRequest item,
  Object error,
);

typedef DistressSessionAuthFailureHandler = Future<void> Function(
  DistressQueuedRequest item,
  FlightVisException error,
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

  DistressServerResponseHandler? onServerResponse;

  DistressPermanentFailureHandler? onPermanentFailure;

  DistressCancelPermanentFailureHandler? onCancelPermanentFailure;

  DistressSessionAuthFailureHandler? onSessionAuthFailure;

  int get pendingCount => _pending;

  void dispose() {
    _disposed = true;
    unawaited(refreshPending());
  }

  /// Waits until the current drain loop exits (tests / store handoff).
  Future<void> awaitIdle() async {
    for (var i = 0; i < 2000; i++) {
      if (!_running) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> refreshPending() async {
    _pending = await queue.pendingCount();
  }

  void kick() {
    if (_disposed || _running) return;
    unawaited(_drain());
  }

  Future<void> _dropItem(
    DistressQueuedRequest head, {
    required Object error,
    bool dropSiblings = false,
    bool notifyPermanentFailure = true,
  }) async {
    final stillQueued = await queue.containsId(head.id);
    if (!stillQueued) {
      await refreshPending();
      return;
    }
    await queue.remove(head.id);
    if (dropSiblings) {
      await queue.removeAllForAlert(head.alertUuid);
    }
    if (notifyPermanentFailure &&
        distressPermanentFailureShowsBanner(head)) {
      await onPermanentFailure?.call(head, error);
    }
    await refreshPending();
  }

  Future<void> _removeQuietly(DistressQueuedRequest head) async {
    if (!await queue.containsId(head.id)) {
      await refreshPending();
      return;
    }
    await queue.remove(head.id);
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
          if (!await queue.containsId(head.id)) continue;
          final token = await deviceTokenProvider?.call();
          if (!await queue.containsId(head.id)) continue;
          if (head.action == DistressAction.raise && head.raiseMustAck) {
            if (!await queue.tryMarkRaiseDispatchStarted(head.id)) continue;
          }
          final response = await postDistress(
            _bodyFromStored(head.bodyJson, head.action, head.alertUuid),
            deviceToken: token,
          );
          if (!await queue.containsId(head.id)) continue;
          await queue.remove(head.id);
          await onServerResponse?.call(response, head);
        } on FlightVisException catch (e) {
          if (!await queue.containsId(head.id)) continue;
          if (head.action == DistressAction.cancel &&
              distressCancelTreatsAsSuccess(e)) {
            await queue.remove(head.id);
            await onServerResponse?.call(
              DistressResponse(
                alertId: head.alertUuid,
                status: 'cancelled',
              ),
              head,
            );
            await refreshPending();
            continue;
          }
          if (head.action == DistressAction.cancel &&
              distressCancelPermanentFailure(e)) {
            await _dropItem(
              head,
              error: e,
              notifyPermanentFailure: false,
            );
            await onCancelPermanentFailure?.call(head, e);
            continue;
          }
          if (head.action == DistressAction.update) {
            final capped = distressItemAllowsMaxAttemptDrop(head) &&
                head.attempt >= distressMaxSendAttempts;
            if (distressExceptionIsPermanent(e) || capped) {
              if (distressExceptionIsSessionAuth(e)) {
                await onSessionAuthFailure?.call(head, e);
              }
              await _removeQuietly(head);
              continue;
            }
          } else if (head.action == DistressAction.cancel) {
            if (distressExceptionIsSessionAuth(e)) {
              await onSessionAuthFailure?.call(head, e);
            }
          } else if (head.action == DistressAction.raise) {
            if (await queue.hasCancelForAlert(head.alertUuid) &&
                !distressExceptionIsPermanent(e)) {
              await _removeQuietly(head);
              continue;
            }
            final permanent = distressExceptionIsPermanent(e);
            final capped = distressItemAllowsMaxAttemptDrop(head) &&
                head.attempt >= distressMaxSendAttempts;
            if (permanent || capped) {
              await _dropItem(
                head,
                error: e,
                dropSiblings: head.action == DistressAction.raise,
              );
              continue;
            }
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
          final delay = head.action == DistressAction.cancel
              ? distressBackoffForCancelAttempt(attempt, retryAfter: retryAfter)
              : distressBackoffForAttempt(attempt, retryAfter: retryAfter);
          final nextMs = _clock().millisecondsSinceEpoch + delay.inMilliseconds;
          await queue.update(
            head.copyWith(attempt: attempt, nextAttemptMs: nextMs),
          );
          await _sleep(delay);
        } catch (e) {
          if (!await queue.containsId(head.id)) continue;
          if (head.action == DistressAction.raise &&
              await queue.hasCancelForAlert(head.alertUuid)) {
            await _removeQuietly(head);
            continue;
          }
          if (head.action == DistressAction.update) {
            final capped = distressItemAllowsMaxAttemptDrop(head) &&
                head.attempt >= distressMaxSendAttempts;
            if (capped) {
              await _removeQuietly(head);
              continue;
            }
          } else if (head.action != DistressAction.cancel) {
            final capped = distressItemAllowsMaxAttemptDrop(head) &&
                head.attempt >= distressMaxSendAttempts;
            if (capped) {
              await _dropItem(
                head,
                error: e,
                dropSiblings: head.action == DistressAction.raise,
              );
              continue;
            }
          }
          final attempt = head.attempt + 1;
          final delay = head.action == DistressAction.cancel
              ? distressBackoffForCancelAttempt(attempt)
              : distressBackoffForAttempt(attempt);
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