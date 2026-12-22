import '../map/own_trail_buffer.dart';
import '../models/local_flight.dart';
import 'imported_gpx_parse.dart';

/// List fields cached in `{id}.import.json` so listing a flight does not
/// parse its GPX. Duration is [endedAtMs] minus [startedAtMs].
class ImportedFlightSummary {
  const ImportedFlightSummary({
    required this.pointCount,
    required this.startedAtMs,
    required this.endedAtMs,
    required this.minLat,
    required this.maxLat,
    required this.minLon,
    required this.maxLon,
    this.tail,
  });

  final int pointCount;
  final int startedAtMs;
  final int endedAtMs;
  final double minLat;
  final double maxLat;
  final double minLon;
  final double maxLon;
  final String? tail;

  int get durationMs {
    final diff = endedAtMs - startedAtMs;
    return diff < 0 ? 0 : diff;
  }

  static ImportedFlightSummary? fromFixes({
    required List<LocalFix> fixes,
    required int startedAtMs,
    required int endedAtMs,
    String? tail,
  }) {
    if (fixes.isEmpty) return null;
    var minLat = fixes.first.latitude;
    var maxLat = minLat;
    var minLon = fixes.first.longitude;
    var maxLon = minLon;
    for (final fix in fixes) {
      if (fix.latitude < minLat) minLat = fix.latitude;
      if (fix.latitude > maxLat) maxLat = fix.latitude;
      if (fix.longitude < minLon) minLon = fix.longitude;
      if (fix.longitude > maxLon) maxLon = fix.longitude;
    }
    final ended = endedAtMs < startedAtMs ? startedAtMs : endedAtMs;
    return ImportedFlightSummary(
      pointCount: fixes.length,
      startedAtMs: startedAtMs,
      endedAtMs: ended,
      minLat: minLat,
      maxLat: maxLat,
      minLon: minLon,
      maxLon: maxLon,
      tail: LocalFlight.sanitizeTail(tail),
    );
  }

  static ImportedFlightSummary? fromTrack(ImportedGpxTrack track) {
    return fromFixes(
      fixes: track.fixes,
      startedAtMs: track.startedAtMs,
      endedAtMs: track.endedAtMs,
      tail: track.tail,
    );
  }

  Map<String, Object?> toJson() => {
    'pointCount': pointCount,
    'startedAtMs': startedAtMs,
    'endedAtMs': endedAtMs,
    'durationMs': durationMs,
    'minLat': minLat,
    'maxLat': maxLat,
    'minLon': minLon,
    'maxLon': maxLon,
    if (tail != null) 'tail': tail,
  };

  static ImportedFlightSummary? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final pointCount = _asInt(raw['pointCount']);
    final started = _asInt(raw['startedAtMs']);
    final ended = _asInt(raw['endedAtMs']);
    final minLat = _asDouble(raw['minLat']);
    final maxLat = _asDouble(raw['maxLat']);
    final minLon = _asDouble(raw['minLon']);
    final maxLon = _asDouble(raw['maxLon']);
    if (pointCount == null ||
        pointCount < 1 ||
        started == null ||
        ended == null ||
        !LocalFlight.epochMsFitsDateTime(started) ||
        !LocalFlight.epochMsFitsDateTime(ended) ||
        minLat == null ||
        maxLat == null ||
        minLon == null ||
        maxLon == null) {
      return null;
    }
    if (!_inLat(minLat) ||
        !_inLat(maxLat) ||
        !_inLon(minLon) ||
        !_inLon(maxLon) ||
        minLat > maxLat ||
        minLon > maxLon) {
      return null;
    }
    final tailRaw = raw['tail'];
    return ImportedFlightSummary(
      pointCount: pointCount,
      startedAtMs: started,
      endedAtMs: ended < started ? started : ended,
      minLat: minLat,
      maxLat: maxLat,
      minLon: minLon,
      maxLon: maxLon,
      tail: tailRaw is String ? LocalFlight.sanitizeTail(tailRaw) : null,
    );
  }

  /// True when a summary object carries a start or end time that
  /// [DateTime.fromMillisecondsSinceEpoch] would reject.
  ///
  /// Missing times are not this case: those sidecars are backfilled from the
  /// GPX. An out-of-range integer must not become the list row's clock.
  static bool timesOutOfRange(Object? raw) {
    if (raw is! Map) return false;
    final started = _asInt(raw['startedAtMs']);
    final ended = _asInt(raw['endedAtMs']);
    if (started == null || ended == null) return false;
    return !LocalFlight.epochMsFitsDateTime(started) ||
        !LocalFlight.epochMsFitsDateTime(ended);
  }
}

/// List/get shape of an imported copy: summary fields, no track points.
LocalFlight deferredImportedFlight({
  required LocalFlight flight,
  required ImportedFlightSummary summary,
}) {
  return LocalFlight(
    id: flight.id.trim(),
    flightUuid: flight.flightUuid.trim(),
    startedAtMs: summary.startedAtMs,
    endedAtMs: summary.endedAtMs,
    tail: summary.tail ?? LocalFlight.sanitizeTail(flight.tail),
    fixes: const [],
    summaryPointCount: summary.pointCount,
    trackDeferred: true,
    uploaded: flight.uploaded,
    cloudSyncState: flight.cloudSyncState,
    remoteFlightId: flight.remoteFlightId,
    boundAccountBucket: flight.boundAccountBucket,
    clubId: flight.clubId,
    serverFlightId: flight.serverFlightId,
    cloudUploadPermanentFailure: flight.cloudUploadPermanentFailure,
    lastUploadRejectReason: flight.lastUploadRejectReason,
  );
}

/// Parses [xml] off the UI isolate when the flight is opened.
Future<LocalFlight> flightWithImportedTrack(
  LocalFlight flight,
  String? xml,
) async {
  if (!flight.trackDeferred || xml == null) return flight;
  return _applyImportedTrack(flight, await parseImportedGpxXml(xml));
}

/// Parses [bytes] off the UI isolate when the flight is opened.
///
/// One UTF-8 decode, inside the isolate, with the same caps as import.
Future<LocalFlight> flightWithImportedBytes(
  LocalFlight flight,
  List<int>? bytes,
) async {
  if (!flight.trackDeferred || bytes == null) return flight;
  return _applyImportedTrack(flight, await parseImportedGpxBytes(bytes));
}

LocalFlight _applyImportedTrack(LocalFlight flight, ImportedGpxTrack? track) {
  if (track == null) return flight;
  return flight.copyWith(
    fixes: track.fixes,
    tail: flight.tail ?? track.tail,
    startedAtMs: track.startedAtMs,
    endedAtMs: track.endedAtMs,
    trackDeferred: false,
  );
}

int? _asInt(Object? value) {
  if (value is int) return value;
  if (value is num && value.isFinite) return value.toInt();
  return null;
}

double? _asDouble(Object? value) {
  if (value is! num) return null;
  final number = value.toDouble();
  if (!number.isFinite) return null;
  return number;
}

bool _inLat(double value) => value >= -90 && value <= 90;

bool _inLon(double value) => value >= -180 && value <= 180;
