import '../map/own_trail_buffer.dart';
import '../models/local_flight.dart';
import '../services/gpx_xml_scan.dart';
import '../services/off_ui.dart';

/// Points and labels read from an imported GPX document.
class ImportedGpxTrack {
  const ImportedGpxTrack({
    required this.fixes,
    required this.startedAtMs,
    required this.endedAtMs,
    this.tail,
  });

  final List<LocalFix> fixes;
  final int startedAtMs;
  final int endedAtMs;
  final String? tail;
}

/// Parses [xml] off the UI isolate. Null when the document is not an accepted
/// GPX track (DOCTYPE, oversize, too many points, or no in-range points).
Future<ImportedGpxTrack?> parseImportedGpxXml(String xml) {
  return runOffUi(() => importedTrackFromGpxXml(xml));
}

/// Parses [bytes] off the UI isolate without a second full copy of the file
/// as a [String]. Same result as [parseImportedGpxXml].
Future<ImportedGpxTrack?> parseImportedGpxBytes(List<int> bytes) {
  return runOffUi(() => importedTrackFromGpxBytes(bytes));
}

/// Top-level for [Isolate.run].
ImportedGpxTrack? importedTrackFromGpxXml(String xml) {
  return _trackFromScan(scanGpxXml(xml));
}

/// Top-level for [Isolate.run]. Reads [bytes] in chunks.
ImportedGpxTrack? importedTrackFromGpxBytes(List<int> bytes) {
  return _trackFromScan(scanGpxXmlBytes(bytes));
}

ImportedGpxTrack? _trackFromScan(GpxScan scan) {
  if (!scan.accepted || scan.points.isEmpty) return null;
  final timed = [
    for (final point in scan.points)
      if (point.timeMs != null) point.timeMs!,
  ];
  final started = timed.isNotEmpty ? timed.first : (scan.metadataTimeMs ?? 0);
  int? previous;
  final fixes = <LocalFix>[];
  for (final point in scan.points) {
    final time = point.timeMs ?? (previous == null ? started : previous + 1000);
    previous = time;
    final fix = LocalFix(
      timeMs: time,
      latitude: point.latitude,
      longitude: point.longitude,
      altitude: point.altitudeMeters,
    );
    if (fix.hasValidCoordinates) fixes.add(fix);
  }
  if (fixes.isEmpty) return null;
  final ended = timed.isNotEmpty ? timed.last : fixes.last.timeMs;
  final tail =
      LocalFlight.sanitizeTail(scan.aircraftId) ??
      LocalFlight.sanitizeTail(scan.trackName);
  return ImportedGpxTrack(
    fixes: List<LocalFix>.unmodifiable(fixes),
    startedAtMs: started,
    endedAtMs: ended < started ? started : ended,
    tail: tail,
  );
}
