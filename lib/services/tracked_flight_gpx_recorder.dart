import 'dart:async';

import '../map/own_trail_buffer.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../storage/local_flight_store.dart';
import '../util/flight_uuid.dart';

/// Persists live [TrackingScreen] fixes to the same GPX store as local flights.
///
/// Independent of the ingest upload queue: fixes are recorded even when uploads
/// fail.
class TrackedFlightGpxRecorder {
  TrackedFlightGpxRecorder({
    required this.store,
  });

  final LocalFlightStore store;

  String? _localId;
  String? _flightUuid;
  String? _serverFlightId;
  String? _storageBucket;
  String? _tail;
  String? _boundBucket;
  String? _clubId;
  int? _startedAtMs;
  final List<LocalFix> _fixes = [];
  Future<void> _saveChain = Future<void>.value();
  bool _active = false;

  bool get isActive => _active;

  Future<void> start({
    required String serverFlightId,
    required String tail,
    required String storageBucket,
    required int startedAtMs,
    String? boundAccountBucket,
    String? clubId,
    String? flightUuid,
  }) async {
    final trimmedServer = serverFlightId.trim();
    _serverFlightId = trimmedServer.isEmpty ? null : trimmedServer;
    _flightUuid = flightUuid ?? newFlightUuidV4();
    _localId = _serverFlightId == null
        ? 'track_local_${_flightUuid!.substring(0, 8)}'
        : 'track_${_safeId(_serverFlightId!)}';
    _storageBucket = LocalFlightStore.sanitizeBucket(storageBucket);
    _tail = LocalFlight.sanitizeTail(tail);
    _boundBucket = boundAccountBucket;
    _clubId = clubId;
    _startedAtMs = startedAtMs;
    _fixes.clear();
    _active = true;
    await _persist(endedAtMs: startedAtMs);
  }

  Future<void> appendFix(LocalFix fix) {
    if (!_active || !fix.hasValidCoordinates) return Future.value();
    return _serialized(() async {
      _appendFixUnlocked(fix);
      final ended = fix.timeMs > (_startedAtMs ?? fix.timeMs)
          ? fix.timeMs
          : DateTime.now().millisecondsSinceEpoch;
      await _persist(endedAtMs: ended);
    });
  }

  Future<void> appendFixes(Iterable<LocalFix> fixes) {
    if (!_active) return Future.value();
    return _serialized(() async {
      for (final fix in fixes) {
        _appendFixUnlocked(fix);
      }
      if (_fixes.isEmpty) return;
      await _persist(endedAtMs: _fixes.last.timeMs);
    });
  }

  Future<void> finish({int? endedAtMs}) => _serialized(() async {
        if (!_active) return;
        _active = false;
        final end = endedAtMs ?? DateTime.now().millisecondsSinceEpoch;
        await _persist(endedAtMs: end, finalSave: true);
      });

  void _appendFixUnlocked(LocalFix fix) {
    if (!fix.hasValidCoordinates) return;
    final key =
        '${fix.timeMs}|${fix.latitude.toStringAsFixed(6)}|${fix.longitude.toStringAsFixed(6)}';
    final dup = _fixes.any(
      (f) =>
          '${f.timeMs}|${f.latitude.toStringAsFixed(6)}|${f.longitude.toStringAsFixed(6)}' ==
          key,
    );
    if (dup) return;
    _fixes.add(fix);
    _fixes.sort((a, b) => a.timeMs.compareTo(b.timeMs));
  }

  Future<void> _persist({required int endedAtMs, bool finalSave = false}) async {
    final localId = _localId;
    final uuid = _flightUuid;
    final bucket = _storageBucket;
    final started = _startedAtMs;
    if (localId == null || uuid == null || bucket == null || started == null) {
      return;
    }
    final bound = _boundBucket;
    final hasServer = _serverFlightId != null && _serverFlightId!.isNotEmpty;
    final flight = LocalFlight(
      id: localId,
      flightUuid: uuid,
      startedAtMs: started,
      endedAtMs: endedAtMs < started ? started : endedAtMs,
      tail: _tail,
      fixes: LocalFlight.capFixes(List<LocalFix>.from(_fixes)),
      boundAccountBucket: bound,
      clubId: _clubId,
      serverFlightId: _serverFlightId,
      remoteFlightId: hasServer ? _serverFlightId : null,
      uploaded: hasServer,
      cloudSyncState: hasServer
          ? LocalFlightCloudSyncState.cloudSaved
          : (bound == null
              ? LocalFlightCloudSyncState.localOnly
              : LocalFlightCloudSyncState.pending),
    );
    await store.save(flight, bucket: bucket);
    if (finalSave && !hasServer && bound != null) {
      // Caller may enqueue cloud import; tracked flights with server id skip.
    }
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final next = _saveChain.then((_) => action());
    _saveChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  static String _safeId(String serverFlightId) =>
      serverFlightId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
}