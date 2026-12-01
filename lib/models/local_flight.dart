import '../map/own_trail_buffer.dart';
import 'local_flight_cloud_sync.dart';

/// On-device recorded flight persisted as GPX and optionally synced to the
/// pilot library on flight.heavenly.cl.
class LocalFlight {
  const LocalFlight({
    required this.id,
    required this.flightUuid,
    required this.startedAtMs,
    required this.endedAtMs,
    this.tail,
    required this.fixes,
    this.uploaded = false,
    this.cloudSyncState = LocalFlightCloudSyncState.localOnly,
    this.remoteFlightId,
    this.boundAccountBucket,
    this.clubId,
    this.serverFlightId,
  });

  static const int maxTailLength = 16;
  static const int maxFixesPerFlight = 20000;

  final String id;

  /// Stable server idempotency key (`X-Flight-Uuid`), generated once at recording start.
  final String flightUuid;

  final int startedAtMs;
  final int endedAtMs;

  /// Optional sanitized uppercase tail label (`[A-Z0-9-]`, max 16 chars).
  final String? tail;

  /// Chronological fixes `[t_ms, lat, lon, alt|null]`, capped at
  /// [maxFixesPerFlight].
  final List<LocalFix> fixes;

  /// True when [cloudSyncState] is [LocalFlightCloudSyncState.cloudSaved].
  final bool uploaded;

  final LocalFlightCloudSyncState cloudSyncState;

  /// Server flight id after successful `POST /api/me/flights/import`.
  final String? remoteFlightId;

  /// Account bucket the flight was recorded under; `null` when signed out.
  final String? boundAccountBucket;

  /// Optional club context for `X-Club-Id` on import.
  final String? clubId;

  /// Live-tracked flight id from `POST /api/flights` (skip GPX cloud import).
  final String? serverFlightId;

  Duration get duration {
    final diff = endedAtMs - startedAtMs;
    return Duration(milliseconds: diff < 0 ? 0 : diff);
  }

  /// Normalizes free-text tail input to uppercase `[A-Z0-9-]`, max 16 chars.
  /// Returns `null` when empty.
  static String? sanitizeTail(String? raw) {
    if (raw == null) return null;
    final upper = raw.trim().toUpperCase();
    final filtered = upper.replaceAll(RegExp(r'[^A-Z0-9-]'), '');
    if (filtered.isEmpty) return null;
    if (filtered.length <= maxTailLength) return filtered;
    return filtered.substring(0, maxTailLength);
  }

  /// Trims [fixes] to at most [maxFixesPerFlight], keeping the most recent
  /// fixes in chronological order.
  static List<LocalFix> capFixes(List<LocalFix> fixes) {
    final valid = fixes.where((f) => f.hasValidCoordinates).toList();
    if (valid.length <= maxFixesPerFlight) {
      return List<LocalFix>.unmodifiable(valid);
    }
    return List<LocalFix>.unmodifiable(
      valid.sublist(valid.length - maxFixesPerFlight),
    );
  }

  LocalFlight copyWith({
    String? id,
    String? flightUuid,
    int? startedAtMs,
    int? endedAtMs,
    String? tail,
    List<LocalFix>? fixes,
    bool? uploaded,
    LocalFlightCloudSyncState? cloudSyncState,
    String? remoteFlightId,
    String? boundAccountBucket,
    String? clubId,
    bool clearRemoteFlightId = false,
    bool clearBoundAccountBucket = false,
    bool clearClubId = false,
    String? serverFlightId,
    bool clearServerFlightId = false,
  }) =>
      LocalFlight(
        id: id ?? this.id,
        flightUuid: flightUuid ?? this.flightUuid,
        startedAtMs: startedAtMs ?? this.startedAtMs,
        endedAtMs: endedAtMs ?? this.endedAtMs,
        tail: tail ?? this.tail,
        fixes: fixes ?? this.fixes,
        uploaded: uploaded ?? this.uploaded,
        cloudSyncState: cloudSyncState ?? this.cloudSyncState,
        remoteFlightId:
            clearRemoteFlightId ? null : (remoteFlightId ?? this.remoteFlightId),
        boundAccountBucket: clearBoundAccountBucket
            ? null
            : (boundAccountBucket ?? this.boundAccountBucket),
        clubId: clearClubId ? null : (clubId ?? this.clubId),
        serverFlightId: clearServerFlightId
            ? null
            : (serverFlightId ?? this.serverFlightId),
      );

  bool get skipCloudImport =>
      serverFlightId != null &&
      serverFlightId!.isNotEmpty &&
      cloudSyncState == LocalFlightCloudSyncState.cloudSaved;

  Map<String, dynamic> toJson() => {
        'id': id,
        'flightUuid': flightUuid,
        'startedAtMs': startedAtMs,
        'endedAtMs': endedAtMs,
        if (tail != null) 'tail': tail,
        'uploaded': uploaded,
        'cloudSyncState': cloudSyncStateToStorage(cloudSyncState),
        if (remoteFlightId != null) 'remoteFlightId': remoteFlightId,
        if (boundAccountBucket != null) 'boundAccountBucket': boundAccountBucket,
        if (clubId != null) 'clubId': clubId,
        if (serverFlightId != null) 'serverFlightId': serverFlightId,
        'fixes': [
          for (final f in fixes)
            [
              f.timeMs,
              f.latitude,
              f.longitude,
              f.altitude,
              if (f.speed != null) f.speed,
              if (f.bearing != null) f.bearing,
            ],
        ],
      };

  static LocalFlight? fromJson(Map<String, dynamic> json) {
    final id = (json['id'] as String?)?.trim();
    final flightUuid = (json['flightUuid'] as String?)?.trim();
    final startedAt = (json['startedAtMs'] as num?)?.toInt();
    final endedAt = (json['endedAtMs'] as num?)?.toInt();
    if (id == null ||
        id.isEmpty ||
        flightUuid == null ||
        flightUuid.isEmpty ||
        startedAt == null ||
        endedAt == null) {
      return null;
    }
    final rawFixes = json['fixes'] as List<dynamic>? ?? const [];
    final parsedFixes = <LocalFix>[];
    for (final item in rawFixes) {
      if (item is List && item.length >= 3) {
        final t = item[0];
        final lat = item[1];
        final lon = item[2];
        if (t is num && lat is num && lon is num) {
          final altRaw = item.length >= 4 ? item[3] : null;
          final alt =
              altRaw is num && altRaw.toDouble().isFinite ? altRaw.toDouble() : null;
          final fix = LocalFix(
            timeMs: t.toInt(),
            latitude: lat.toDouble(),
            longitude: lon.toDouble(),
            altitude: alt,
          );
          if (fix.hasValidCoordinates) parsedFixes.add(fix);
        }
      }
    }
    final sync =
        cloudSyncStateFromStorage(json['cloudSyncState'] as String?);
    final uploaded =
        json['uploaded'] == true || sync == LocalFlightCloudSyncState.cloudSaved;
    return LocalFlight(
      id: id,
      flightUuid: flightUuid,
      startedAtMs: startedAt,
      endedAtMs: endedAt,
      tail: sanitizeTail(json['tail'] as String?),
      fixes: capFixes(parsedFixes),
      uploaded: uploaded,
      cloudSyncState: sync,
      remoteFlightId: (json['remoteFlightId'] as String?)?.trim(),
      boundAccountBucket: (json['boundAccountBucket'] as String?)?.trim(),
      clubId: (json['clubId'] as String?)?.trim(),
      serverFlightId: (json['serverFlightId'] as String?)?.trim(),
    );
  }
}
