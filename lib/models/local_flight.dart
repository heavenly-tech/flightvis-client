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
    this.cloudUploadPermanentFailure = false,
    this.lastUploadRejectReason,
    this.summaryPointCount,
    this.trackDeferred = false,
    this.summaryTimeKnown = true,
  });

  static const int maxTailLength = 16;

  /// Inclusive range of [DateTime.fromMillisecondsSinceEpoch].
  ///
  /// A sidecar integer outside this range throws while a list row formats
  /// the date and takes the whole Mis vuelos list down with it.
  static const int minDateTimeEpochMs = -8640000000000000;
  static const int maxDateTimeEpochMs = 8640000000000000;

  static bool epochMsFitsDateTime(int epochMs) =>
      epochMs >= minDateTimeEpochMs && epochMs <= maxDateTimeEpochMs;

  /// Cap applied only when building a cloud-import GPX payload (not on-disk GPX).
  ///
  /// [GpxFlightCodec.encode] uses [decimateFixes] with this limit when
  /// `maxTrackPoints` is set. Local `.gpx` files always store every fix.
  static const int maxCloudImportTrackPoints = 20000;

  @Deprecated('Use maxCloudImportTrackPoints for import decimation only')
  static const int maxFixesPerFlight = maxCloudImportTrackPoints;

  final String id;

  /// Stable server idempotency key (`X-Flight-Uuid`), generated once at recording start.
  final String flightUuid;

  final int startedAtMs;
  final int endedAtMs;

  /// Optional sanitized uppercase tail label (`[A-Z0-9-]`, max 16 chars).
  final String? tail;

  /// Chronological fixes for persistence (no count cap on recorded flights).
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

  /// After a manual cloud import retry still fails (e.g. `400 invalid_gpx`).
  final bool cloudUploadPermanentFailure;

  /// Machine reason from the last rejected import (`invalid_gpx`, `invalid_tail`, …).
  final String? lastUploadRejectReason;

  /// Point count from an import sidecar. Null on recordings, which use [fixes].
  final int? summaryPointCount;

  /// True when the track stays in the GPX file and [fixes] were not loaded.
  ///
  /// List and get of an imported copy set this. Opening the flight parses the
  /// GPX off the UI isolate and returns a copy with [trackDeferred] false.
  final bool trackDeferred;

  /// False when the import sidecar's start or end time is outside
  /// [epochMsFitsDateTime]. The row stays in the list; the date is a fallback.
  final bool summaryTimeKnown;

  /// Points to show in a list row. Imported copies use the sidecar count.
  int get pointCount => summaryPointCount ?? fixes.length;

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

  /// Filters invalid coordinates. Recorded flights keep every fix (no cap).
  static List<LocalFix> capFixes(List<LocalFix> fixes) {
    return List<LocalFix>.unmodifiable(
      fixes.where((f) => f.hasValidCoordinates),
    );
  }

  /// Even decimation for oversized cloud-import GPX (keeps first and last fix).
  static List<LocalFix> decimateFixes(
    List<LocalFix> fixes, {
    int maxPoints = maxCloudImportTrackPoints,
  }) {
    final valid = fixes.where((f) => f.hasValidCoordinates).toList();
    if (valid.length <= maxPoints) {
      return List<LocalFix>.unmodifiable(valid);
    }
    if (maxPoints < 2) {
      return List<LocalFix>.unmodifiable([valid.first]);
    }
    final out = <LocalFix>[valid.first];
    final middleBudget = maxPoints - 2;
    final middleCount = valid.length - 2;
    for (var i = 1; i <= middleBudget; i++) {
      final src = ((i * (middleCount + 1)) / (middleBudget + 1)).floor().clamp(
        1,
        valid.length - 2,
      );
      out.add(valid[src]);
    }
    out.add(valid.last);
    return List<LocalFix>.unmodifiable(out);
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
    bool? cloudUploadPermanentFailure,
    String? lastUploadRejectReason,
    bool clearLastUploadRejectReason = false,
    int? summaryPointCount,
    bool? trackDeferred,
    bool? summaryTimeKnown,
  }) => LocalFlight(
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
    boundAccountBucket:
        clearBoundAccountBucket
            ? null
            : (boundAccountBucket ?? this.boundAccountBucket),
    clubId: clearClubId ? null : (clubId ?? this.clubId),
    serverFlightId:
        clearServerFlightId ? null : (serverFlightId ?? this.serverFlightId),
    cloudUploadPermanentFailure:
        cloudUploadPermanentFailure ?? this.cloudUploadPermanentFailure,
    lastUploadRejectReason:
        clearLastUploadRejectReason
            ? null
            : (lastUploadRejectReason ?? this.lastUploadRejectReason),
    summaryPointCount: summaryPointCount ?? this.summaryPointCount,
    trackDeferred: trackDeferred ?? this.trackDeferred,
    summaryTimeKnown: summaryTimeKnown ?? this.summaryTimeKnown,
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
    'cloudUploadPermanentFailure': cloudUploadPermanentFailure,
    if (lastUploadRejectReason != null)
      'lastUploadRejectReason': lastUploadRejectReason,
    if (summaryPointCount != null) 'summaryPointCount': summaryPointCount,
    if (trackDeferred) 'trackDeferred': true,
    if (!summaryTimeKnown) 'summaryTimeKnown': false,
    'fixes': [
      for (final f in fixes)
        [f.timeMs, f.latitude, f.longitude, f.altitude, f.speed, f.bearing],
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
              altRaw is num && altRaw.toDouble().isFinite
                  ? altRaw.toDouble()
                  : null;
          final speedRaw = item.length >= 5 ? item[4] : null;
          final bearingRaw = item.length >= 6 ? item[5] : null;
          final speed =
              speedRaw is num && speedRaw.toDouble().isFinite
                  ? speedRaw.toDouble()
                  : null;
          final bearing =
              bearingRaw is num && bearingRaw.toDouble().isFinite
                  ? bearingRaw.toDouble()
                  : null;
          final fix = LocalFix(
            timeMs: t.toInt(),
            latitude: lat.toDouble(),
            longitude: lon.toDouble(),
            altitude: alt,
            speed: speed,
            bearing: bearing,
          );
          if (fix.hasValidCoordinates) parsedFixes.add(fix);
        }
      }
    }
    final sync = cloudSyncStateFromStorage(json['cloudSyncState'] as String?);
    final uploaded =
        json['uploaded'] == true ||
        sync == LocalFlightCloudSyncState.cloudSaved;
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
      cloudUploadPermanentFailure: json['cloudUploadPermanentFailure'] == true,
      lastUploadRejectReason:
          (json['lastUploadRejectReason'] as String?)?.trim(),
      summaryPointCount: (json['summaryPointCount'] as num?)?.toInt(),
      trackDeferred: json['trackDeferred'] == true,
      summaryTimeKnown: json['summaryTimeKnown'] != false,
    );
  }
}
