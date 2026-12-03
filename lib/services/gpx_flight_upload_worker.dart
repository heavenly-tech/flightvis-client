import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../api/flight_vis_client.dart';
import '../models/import_flight_result.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../storage/gpx_flight_upload_queue.dart';
import '../storage/local_flight_store.dart';
import 'fix_upload_worker.dart';
import 'imported_gpx_library.dart';

typedef GpxImportCallback = Future<ImportFlightResult> Function({
  required String gpxBody,
  required String flightUuid,
  String? clubId,
  String? tail,
});

typedef GpxBytesImportCallback = Future<ImportFlightResult> Function({
  required List<int> gpxBytes,
  required String flightUuid,
  String? clubId,
  String? tail,
});

/// Uploads completed local GPX flights to `POST /api/me/flights/import`.
class GpxFlightUploadWorker {
  GpxFlightUploadWorker({
    required this.queue,
    required this.flightStore,
    required this.importFlight,
    this.importFlightBytes,
    required this.currentAccountBucket,
    required this.hasAuth,
    BackoffClock? clock,
    BackoffRandom? randomDouble,
    BackoffSleep? sleep,
    this.onFlightUpdated,
    this.enableDebugLogging = kDebugMode,
    this.logger,
  })  : _clock = clock ?? DateTime.now,
        _random = randomDouble ?? math.Random().nextDouble,
        _customSleep = sleep;

  final GpxFlightUploadQueue queue;
  final LocalFlightStore flightStore;
  final GpxImportCallback importFlight;

  /// Uploads an imported copy from its stored bytes.
  ///
  /// Recordings still use [importFlight], which sends the decimated GPX text.
  /// When this is null, imported copies use [importFlight] too.
  final GpxBytesImportCallback? importFlightBytes;
  final String? Function() currentAccountBucket;
  final bool Function() hasAuth;
  final BackoffClock _clock;
  final BackoffRandom _random;
  final BackoffSleep? _customSleep;
  final void Function(LocalFlight flight, String storageBucket)? onFlightUpdated;
  final bool enableDebugLogging;
  final void Function(String message)? logger;

  bool _pausedForAuth = false;
  bool _draining = false;
  Future<void>? _drainFuture;

  bool get pausedForAuth => _pausedForAuth;

  void _log(String message) {
    if (!enableDebugLogging) return;
    final sanitized = message.replaceAll(
      RegExp(r'Bearer\s+\S+', caseSensitive: false),
      'Bearer [redacted]',
    );
    logger?.call(sanitized);
    if (kDebugMode && logger == null) {
      debugPrint('GpxFlightUploadWorker: $sanitized');
    }
  }

  Future<void> _sleep(Duration delay) {
    final sleep = _customSleep;
    if (sleep != null) return sleep(delay);
    return Future<void>.delayed(delay);
  }

  Future<void> enqueueAfterLocalSave(LocalFlight flight, String storageBucket) async {
    if (flight.skipCloudImport) return;
    if (flight.boundAccountBucket == null) return;
    await queue.enqueue(
      GpxFlightUploadItem(
        localFlightId: flight.id,
        flightUuid: flight.flightUuid,
        storageBucket: storageBucket,
        boundAccountBucket: flight.boundAccountBucket!,
        clubId: flight.clubId,
      ),
    );
    unawaited(drain());
  }

  Future<void> enqueueManual(LocalFlight flight, String storageBucket) async {
    final bound = currentAccountBucket()?.trim();
    if (bound == null || bound.isEmpty) return;
    final updated = flight.copyWith(
      boundAccountBucket: bound,
      cloudSyncState: LocalFlightCloudSyncState.pending,
      cloudUploadPermanentFailure: false,
      clearLastUploadRejectReason: true,
    );
    await flightStore.updateFlightStatus(updated, bucket: storageBucket);
    onFlightUpdated?.call(updated, storageBucket);
    await queue.enqueue(
      GpxFlightUploadItem(
        localFlightId: flight.id,
        flightUuid: flight.flightUuid,
        storageBucket: storageBucket,
        boundAccountBucket: bound,
        clubId: flight.clubId,
        manual: true,
      ),
    );
    unawaited(drain());
  }

  Future<void> retryFlight(LocalFlight flight, String storageBucket) async {
    if (flight.cloudSyncState != LocalFlightCloudSyncState.failed) return;
    if (flight.cloudUploadPermanentFailure) return;
    final bound = flight.boundAccountBucket ?? currentAccountBucket();
    if (bound == null || bound.isEmpty) return;
    final updated = flight.copyWith(
      cloudSyncState: LocalFlightCloudSyncState.pending,
      cloudUploadPermanentFailure: false,
    );
    await flightStore.updateFlightStatus(updated, bucket: storageBucket);
    onFlightUpdated?.call(updated, storageBucket);
    await queue.enqueue(
      GpxFlightUploadItem(
        localFlightId: flight.id,
        flightUuid: flight.flightUuid,
        storageBucket: storageBucket,
        boundAccountBucket: bound,
        clubId: flight.clubId,
        manual: true,
      ),
    );
    unawaited(drain());
  }

  void onSignedIn() {
    _pausedForAuth = false;
    unawaited(drain());
  }

  void onSignedOut() {
    _pausedForAuth = true;
  }

  Future<void> onConnectivityRestored() => drain();
  Future<void> onAppResume() => drain();

  Future<void> drain() {
    if (_draining) return _drainFuture ?? Future.value();
    _draining = true;
    _drainFuture = _drainLoop().whenComplete(() {
      _draining = false;
      _drainFuture = null;
    });
    return _drainFuture!;
  }

  static String? _rejectReason(FlightVisException e) {
    final fromBody = e.body?['reason']?.toString().trim();
    if (fromBody != null && fromBody.isNotEmpty) return fromBody;
    return e.reason?.trim();
  }

  static bool _isInvalidGpx(FlightVisException e) =>
      e.statusCode == 400 && _rejectReason(e) == 'invalid_gpx';

  static bool _isInvalidTail(FlightVisException e) =>
      e.statusCode == 400 && _rejectReason(e) == 'invalid_tail';

  Future<void> _drainLoop() async {
    while (true) {
      if (_pausedForAuth || !hasAuth()) {
        _pausedForAuth = true;
        return;
      }
      final nowMs = _clock().millisecondsSinceEpoch;
      final items = await queue.listAll();
      GpxFlightUploadItem? next;
      for (final item in items) {
        if (item.nextAttemptAtMs > nowMs) continue;
        next = item;
        break;
      }
      if (next == null) return;

      final activeBucket = currentAccountBucket()?.trim();
      if (activeBucket == null || activeBucket.isEmpty) {
        _pausedForAuth = true;
        return;
      }
      if (activeBucket != next.boundAccountBucket) {
        _log(
          'Skipping upload for ${next.localFlightId}: bound to another account',
        );
        await queue.remove(next.localFlightId, next.storageBucket);
        continue;
      }

      final flight = await flightStore.getFlight(
        next.localFlightId,
        bucket: next.storageBucket,
      );
      if (flight == null) {
        await queue.remove(next.localFlightId, next.storageBucket);
        continue;
      }
      if (flight.cloudSyncState == LocalFlightCloudSyncState.cloudSaved) {
        await queue.remove(next.localFlightId, next.storageBucket);
        continue;
      }
      if (flight.cloudUploadPermanentFailure) {
        await queue.remove(next.localFlightId, next.storageBucket);
        continue;
      }

      final uploading = flight.copyWith(
        cloudSyncState: LocalFlightCloudSyncState.uploading,
      );
      await flightStore.updateFlightStatus(uploading, bucket: next.storageBucket);
      onFlightUpdated?.call(uploading, next.storageBucket);

      final bytesUpload = importFlightBytes;
      final imported = bytesUpload != null &&
          await flightStore.isImportedCopy(
            next.localFlightId,
            bucket: next.storageBucket,
          );
      final List<int>? gpxBytes;
      final String? gpx;
      if (imported) {
        gpx = null;
        gpxBytes = await flightStore.readGpxBytes(
          next.localFlightId,
          bucket: next.storageBucket,
        );
        if (gpxBytes == null || gpxBytes.isEmpty) {
          await _markRetryableFailed(
            flight,
            next.storageBucket,
            reason: 'invalid_gpx',
          );
          await queue.remove(next.localFlightId, next.storageBucket);
          continue;
        }
      } else {
        gpxBytes = null;
        gpx = await gpxXmlForAccountUpload(
          store: flightStore,
          flight: flight,
          bucket: next.storageBucket,
        );
        if (gpx == null || gpx.isEmpty) {
          await _markRetryableFailed(
            flight,
            next.storageBucket,
            reason: 'invalid_gpx',
          );
          await queue.remove(next.localFlightId, next.storageBucket);
          continue;
        }
      }

      try {
        final result = imported
            ? await bytesUpload(
                gpxBytes: gpxBytes!,
                flightUuid: next.flightUuid,
                clubId: next.clubId,
                tail: flight.tail,
              )
            : await importFlight(
                gpxBody: gpx!,
                flightUuid: next.flightUuid,
                clubId: next.clubId,
                tail: flight.tail,
              );
        final saved = flight.copyWith(
          cloudSyncState: LocalFlightCloudSyncState.cloudSaved,
          uploaded: true,
          remoteFlightId: result.flightId,
          cloudUploadPermanentFailure: false,
          clearLastUploadRejectReason: true,
        );
        await flightStore.updateFlightStatus(saved, bucket: next.storageBucket);
        onFlightUpdated?.call(saved, next.storageBucket);
        await queue.remove(next.localFlightId, next.storageBucket);
      } on FlightVisException catch (e) {
        final status = e.statusCode;
        final reason = _rejectReason(e);
        if (status == 401) {
          _pausedForAuth = true;
          final pending = flight.copyWith(
            cloudSyncState: LocalFlightCloudSyncState.pending,
          );
          await flightStore.updateFlightStatus(pending, bucket: next.storageBucket);
          onFlightUpdated?.call(pending, next.storageBucket);
          return;
        }
        if (status == 409 && reason == 'uuid_conflict') {
          await _markPermanentFailed(
            flight,
            next.storageBucket,
            reason: reason,
          );
          await queue.remove(next.localFlightId, next.storageBucket);
          continue;
        }
        if (_isInvalidTail(e)) {
          await _markRetryableFailed(
            flight,
            next.storageBucket,
            reason: 'invalid_tail',
          );
          await queue.remove(next.localFlightId, next.storageBucket);
          continue;
        }
        if (_isInvalidGpx(e)) {
          if (next.manual) {
            await _markPermanentFailed(
              flight,
              next.storageBucket,
              reason: 'invalid_gpx',
            );
          } else {
            await _markRetryableFailed(
              flight,
              next.storageBucket,
              reason: 'invalid_gpx',
            );
          }
          await queue.remove(next.localFlightId, next.storageBucket);
          continue;
        }
        if (status == 403 || status == 413) {
          await _markPermanentFailed(
            flight,
            next.storageBucket,
            reason: reason,
          );
          await queue.remove(next.localFlightId, next.storageBucket);
          continue;
        }
        if (status == 429) {
          final delay = computeUploadBackoff(
            attempt: next.attemptCount + 1,
            randomDouble: _random,
            retryAfter: e.resolveRetryAfter(now: _clock()),
          );
          final bumped = next.copyWith(
            attemptCount: next.attemptCount + 1,
            nextAttemptAtMs:
                _clock().millisecondsSinceEpoch + delay.inMilliseconds,
          );
          await queue.enqueue(bumped);
          final pending = flight.copyWith(
            cloudSyncState: LocalFlightCloudSyncState.pending,
          );
          await flightStore.updateFlightStatus(pending, bucket: next.storageBucket);
          onFlightUpdated?.call(pending, next.storageBucket);
          await _sleep(delay);
          continue;
        }
        final delay = computeUploadBackoff(
          attempt: next.attemptCount + 1,
          randomDouble: _random,
        );
        final bumped = next.copyWith(
          attemptCount: next.attemptCount + 1,
          nextAttemptAtMs:
              _clock().millisecondsSinceEpoch + delay.inMilliseconds,
        );
        await queue.enqueue(bumped);
        final pending = flight.copyWith(
          cloudSyncState: LocalFlightCloudSyncState.pending,
        );
        await flightStore.updateFlightStatus(pending, bucket: next.storageBucket);
        onFlightUpdated?.call(pending, next.storageBucket);
        await _sleep(delay);
      } catch (_) {
        final delay = computeUploadBackoff(
          attempt: next.attemptCount + 1,
          randomDouble: _random,
        );
        final bumped = next.copyWith(
          attemptCount: next.attemptCount + 1,
          nextAttemptAtMs:
              _clock().millisecondsSinceEpoch + delay.inMilliseconds,
        );
        await queue.enqueue(bumped);
        final pending = flight.copyWith(
          cloudSyncState: LocalFlightCloudSyncState.pending,
        );
        await flightStore.updateFlightStatus(pending, bucket: next.storageBucket);
        onFlightUpdated?.call(pending, next.storageBucket);
        await _sleep(delay);
      }
    }
  }

  Future<void> _markRetryableFailed(
    LocalFlight flight,
    String bucket, {
    required String reason,
  }) async {
    final failed = flight.copyWith(
      cloudSyncState: LocalFlightCloudSyncState.failed,
      cloudUploadPermanentFailure: false,
      lastUploadRejectReason: reason,
    );
    await flightStore.updateFlightStatus(failed, bucket: bucket);
    onFlightUpdated?.call(failed, bucket);
  }

  Future<void> _markPermanentFailed(
    LocalFlight flight,
    String bucket, {
    String? reason,
  }) async {
    final failed = flight.copyWith(
      cloudSyncState: LocalFlightCloudSyncState.failed,
      cloudUploadPermanentFailure: true,
      lastUploadRejectReason: reason,
    );
    await flightStore.updateFlightStatus(failed, bucket: bucket);
    onFlightUpdated?.call(failed, bucket);
  }
}