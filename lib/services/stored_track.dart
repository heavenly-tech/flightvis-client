import '../map/own_trail_buffer.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../storage/gpx_flight_codec.dart';
import 'off_ui.dart';

/// A flight track kept on the device, whatever put it there.
///
/// Recordings, live flights mirrored into the local library, and a future
/// GPX import all export through this type. [LocalFlight] is today's stored
/// flight; [originalGpxXml] is the verbatim imported document when the caller
/// still has it.
///
/// Export bytes, in order:
/// 1. [originalGpxXml] when that document contains track points. A foreign
///    file is copied unchanged. A FlightVis document loses internal ids
///    ([GpxFlightCodec.redactForExport]) and keeps every track byte.
/// 2. Otherwise [storedGpxXml] when that on-disk file contains points, with
///    the same redaction. The library file itself is not rewritten.
/// 3. Otherwise a GPX 1.1 re-serialization of [fixes] in
///    [GpxEncodeMode.export] when the file is missing but the track remains.
///
/// There is no authenticated download of a finished flight's track on the
/// API client: `myFlights` is metadata only, and live-trail polling is a
/// short window. A synced flight with no local points therefore cannot be
/// exported. Callers disable the action and say so.
class StoredTrack {
  const StoredTrack({
    required this.id,
    required this.startedAtMs,
    required this.endedAtMs,
    this.callsignOrRegistration,
    this.fixes = const [],
    this.originalGpxXml,
    this.storedGpxXml,
    this.serverSynced = false,
    this.flight,
  });

  factory StoredTrack.fromFlight(
    LocalFlight flight, {
    String? originalGpxXml,
    String? storedGpxXml,
  }) {
    return StoredTrack(
      id: flight.id,
      startedAtMs: flight.startedAtMs,
      endedAtMs: flight.endedAtMs,
      callsignOrRegistration: flight.tail,
      fixes: flight.fixes,
      originalGpxXml: originalGpxXml,
      storedGpxXml: storedGpxXml,
      serverSynced: flightIsServerSynced(flight),
      flight: flight,
    );
  }

  final String id;
  final int startedAtMs;
  final int endedAtMs;

  /// Matrícula / registration, or a callsign when that is all the flight has.
  final String? callsignOrRegistration;
  final List<LocalFix> fixes;

  /// Imported GPX kept verbatim. Exported unchanged when it has points.
  final String? originalGpxXml;

  /// On-disk library GPX (`LocalFlightStore.readGpxXml`). Exported with
  /// internal ids removed when it has points and no [originalGpxXml] is set.
  final String? storedGpxXml;

  /// True when this flight is known on the server (live id, remote id, or a
  /// completed cloud save). Does not by itself mean a track is available.
  final bool serverSynced;

  /// Metadata used when export has to re-serialize [fixes].
  final LocalFlight? flight;

  /// GPX to write, or null when there is no local track.
  ///
  /// Internal account, club, server, and upload fields are not included.
  /// After [prepareExport], this returns that single redacted document.
  String? bytesForExport() {
    final prepared = _preparedExports[this];
    if (prepared != null) return prepared.xml;
    return _exportXmlUncached();
  }

  /// True when [bytesForExport] has a document.
  ///
  /// After [prepareExport], this reads the cached document and does not redact
  /// again.
  bool get hasLocalTrack {
    final prepared = _preparedExports[this];
    if (prepared != null) return prepared.xml != null;
    return _exportXmlUncached() != null;
  }

  /// Redacts the export document once, off the UI isolate.
  ///
  /// [hasLocalTrack] and [bytesForExport] reuse that result. A second call
  /// does not redact again.
  Future<void> prepareExport() {
    final existing = _exportPrepare[this];
    if (existing != null) return existing;
    final run = _prepareExportBody();
    _exportPrepare[this] = run;
    return run;
  }

  Future<void> _prepareExportBody() async {
    final original = originalGpxXml;
    if (original != null && gpxDocumentHasPoints(original)) {
      final xml = await runOffUi(() => GpxFlightCodec.redactForExport(original));
      _rememberExport(xml);
      return;
    }
    final stored = storedGpxXml;
    if (stored != null && gpxDocumentHasPoints(stored)) {
      final xml = await runOffUi(() => GpxFlightCodec.redactForExport(stored));
      _rememberExport(xml);
      return;
    }
    if (fixes.isEmpty) {
      _rememberExport(null);
      return;
    }
    final flight = _sourceFlight();
    final xml = await runOffUi(
      () => GpxFlightCodec.encode(flight, mode: GpxEncodeMode.export),
    );
    _rememberExport(xml);
  }

  void _rememberExport(String? xml) {
    _preparedExports[this] = _PreparedExport(xml);
  }

  String? _exportXmlUncached() {
    final original = originalGpxXml;
    if (original != null && gpxDocumentHasPoints(original)) {
      return GpxFlightCodec.redactForExport(original);
    }
    final stored = storedGpxXml;
    if (stored != null && gpxDocumentHasPoints(stored)) {
      return GpxFlightCodec.redactForExport(stored);
    }
    if (fixes.isNotEmpty) {
      return GpxFlightCodec.encode(_sourceFlight(), mode: GpxEncodeMode.export);
    }
    return null;
  }

  LocalFlight _sourceFlight() {
    final base = flight;
    if (base != null) {
      if (fixes.isEmpty || identical(fixes, base.fixes)) return base;
      return base.copyWith(fixes: fixes);
    }
    final end = endedAtMs < startedAtMs ? startedAtMs : endedAtMs;
    return LocalFlight(
      id: id,
      flightUuid: '00000000-0000-4000-8000-000000000000',
      startedAtMs: startedAtMs,
      endedAtMs: end,
      tail: LocalFlight.sanitizeTail(callsignOrRegistration),
      fixes: fixes,
    );
  }
}

/// Server already knows this flight (live track, import id, or cloud save).
bool flightIsServerSynced(LocalFlight flight) {
  if (flight.cloudSyncState == LocalFlightCloudSyncState.cloudSaved) {
    return true;
  }
  final server = flight.serverFlightId?.trim();
  if (server != null && server.isNotEmpty) return true;
  final remote = flight.remoteFlightId?.trim();
  return remote != null && remote.isNotEmpty;
}

final Expando<Future<void>> _exportPrepare = Expando<Future<void>>();
final Expando<_PreparedExport> _preparedExports = Expando<_PreparedExport>();

class _PreparedExport {
  const _PreparedExport(this.xml);

  final String? xml;
}

/// True when [xml] contains at least one GPX point element.
///
/// Accepts a namespace prefix (`gpx:trkpt`) and route/waypoint points so an
/// imported file that is not a FlightVis track is still a track.
bool gpxDocumentHasPoints(String xml) {
  return RegExp(
    r'<(?:[\w.-]+:)?(?:trkpt|rtept|wpt)\b',
    caseSensitive: false,
  ).hasMatch(xml);
}
