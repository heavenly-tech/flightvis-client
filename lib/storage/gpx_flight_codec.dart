import 'dart:io';

import '../map/own_trail_buffer.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';

/// GPX 1.1 XML namespace and FlightVis extension namespace.
abstract final class GpxFlightCodec {
  static const gpxNs = 'http://www.topografix.com/GPX/1/1';
  static const fvNs = 'https://flight.heavenly.cl/xmlns/gpx/1';
  static const creator = 'FlightVis 1.5.0+7';

  static String encode(LocalFlight flight, {String? accountBucket}) {
    final started = _utcIso(flight.startedAtMs);
    final name = _xmlText(flight.tail ?? flight.id);
  final metaTime = started;
    final buf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln(
        '<gpx version="1.1" creator="${_xmlAttr(creator)}" '
        'xmlns="$gpxNs" xmlns:fv="$fvNs">',
      )
      ..writeln('  <metadata>')
      ..writeln('    <time>$metaTime</time>')
      ..writeln('    <extensions>')
      ..writeln('      <fv:flight')
      ..write('        id="${_xmlAttr(flight.id)}"')
      ..write(' flightUuid="${_xmlAttr(flight.flightUuid)}"')
      ..write(' startedAtMs="${flight.startedAtMs}"')
      ..write(' endedAtMs="${flight.endedAtMs}"')
      ..write(' syncState="${_xmlAttr(cloudSyncStateToStorage(flight.cloudSyncState))}"');
    if (flight.tail != null) {
      buf.write(' tail="${_xmlAttr(flight.tail!)}"');
    }
    if (flight.remoteFlightId != null) {
      buf.write(' remoteFlightId="${_xmlAttr(flight.remoteFlightId!)}"');
    }
    if (flight.serverFlightId != null) {
      buf.write(' serverFlightId="${_xmlAttr(flight.serverFlightId!)}"');
    }
    if (flight.boundAccountBucket != null) {
      buf.write(' boundAccountBucket="${_xmlAttr(flight.boundAccountBucket!)}"');
    }
    if (accountBucket != null) {
      buf.write(' storageBucket="${_xmlAttr(accountBucket)}"');
    }
    if (flight.clubId != null) {
      buf.write(' clubId="${_xmlAttr(flight.clubId!)}"');
    }
    buf
      ..writeln(' uploaded="${flight.uploaded ? 'true' : 'false'}"/>')
      ..writeln('    </extensions>')
      ..writeln('  </metadata>')
      ..writeln('  <trk>')
      ..writeln('    <name>$name</name>')
      ..writeln('    <trkseg>');
    for (final fix in flight.fixes) {
      buf.writeln(
        '      <trkpt lat="${_coord(fix.latitude)}" lon="${_coord(fix.longitude)}">',
      );
      if (fix.altitude != null && fix.altitude!.isFinite) {
        buf.writeln('        <ele>${_coord(fix.altitude!)}</ele>');
      }
      buf.writeln('        <time>${_utcIso(fix.timeMs)}</time>');
      final hasExt = fix.speed != null || fix.bearing != null;
      if (hasExt) {
        buf.write('        <extensions><fv:fix');
        if (fix.speed != null && fix.speed!.isFinite) {
          buf.write(' speed="${_coord(fix.speed!)}"');
        }
        if (fix.bearing != null && fix.bearing!.isFinite) {
          buf.write(' course="${_coord(fix.bearing!)}"');
        }
        buf.writeln('/></extensions>');
      }
      buf.writeln('      </trkpt>');
    }
    buf
      ..writeln('    </trkseg>')
      ..writeln('  </trk>')
      ..writeln('</gpx>');
    return buf.toString();
  }

  /// Parses GPX XML. When [tolerantTruncation] is true, recovers complete
  /// `<trkpt>...</trkpt>` elements before an abrupt end (crash mid-write).
  static GpxParseResult decode(
    String raw, {
    bool tolerantTruncation = false,
  }) {
    final truncated = tolerantTruncation && !_looksComplete(raw);
    final fixes = <LocalFix>[];
    final trkptPattern = RegExp(
      r'<trkpt\s+lat="([^"]+)"\s+lon="([^"]+)"[^>]*>(.*?)</trkpt>',
      dotAll: true,
    );
    for (final m in trkptPattern.allMatches(raw)) {
      final lat = double.tryParse(m.group(1) ?? '');
      final lon = double.tryParse(m.group(2) ?? '');
      if (lat == null || lon == null) continue;
      final inner = m.group(3) ?? '';
      final eleMatch = RegExp(r'<ele>([^<]+)</ele>').firstMatch(inner);
      final timeMatch = RegExp(r'<time>([^<]+)</time>').firstMatch(inner);
      final fixExt = RegExp(r'<fv:fix([^/>]*)/?>').firstMatch(inner);
      double? alt;
      if (eleMatch != null) {
        alt = double.tryParse(eleMatch.group(1)!.trim());
      }
      int? timeMs;
      if (timeMatch != null) {
        timeMs = _parseIsoMs(timeMatch.group(1)!.trim());
      }
      if (timeMs == null) continue;
      double? speed;
      double? bearing;
      if (fixExt != null) {
        final attrs = fixExt.group(1) ?? '';
        final speedM = RegExp(r'speed="([^"]+)"').firstMatch(attrs);
        final courseM = RegExp(r'course="([^"]+)"').firstMatch(attrs);
        if (speedM != null) speed = double.tryParse(speedM.group(1)!);
        if (courseM != null) bearing = double.tryParse(courseM.group(1)!);
      }
      final fix = LocalFix(
        timeMs: timeMs,
        latitude: lat,
        longitude: lon,
        altitude: alt,
        speed: speed,
        bearing: bearing,
      );
      if (fix.hasValidCoordinates) fixes.add(fix);
    }

    final flightTag = RegExp(r'<fv:flight([^/>]*)/?>').firstMatch(raw);
    String? id;
    String? flightUuid;
    int? startedAtMs;
    int? endedAtMs;
    String? tail;
    String? remoteFlightId;
    String? serverFlightId;
    String? boundAccountBucket;
    String? clubId;
    var syncState = LocalFlightCloudSyncState.localOnly;
    var uploaded = false;
    if (flightTag != null) {
      final attrs = flightTag.group(1) ?? '';
      id = _attr(attrs, 'id');
      flightUuid = _attr(attrs, 'flightUuid');
      startedAtMs = int.tryParse(_attr(attrs, 'startedAtMs') ?? '');
      endedAtMs = int.tryParse(_attr(attrs, 'endedAtMs') ?? '');
      tail = LocalFlight.sanitizeTail(_attr(attrs, 'tail'));
      remoteFlightId = _attr(attrs, 'remoteFlightId');
      serverFlightId = _attr(attrs, 'serverFlightId');
      boundAccountBucket = _attr(attrs, 'boundAccountBucket');
      clubId = _attr(attrs, 'clubId');
      syncState = cloudSyncStateFromStorage(_attr(attrs, 'syncState'));
      uploaded = _attr(attrs, 'uploaded') == 'true' || syncState == LocalFlightCloudSyncState.cloudSaved;
    }

    if (id == null || id.isEmpty) {
      final nameMatch = RegExp(r'<name>([^<]*)</name>').firstMatch(raw);
      if (nameMatch != null && fixes.isNotEmpty) {
        id = 'recovered_${fixes.first.timeMs}';
      }
    }

    if (flightUuid == null || flightUuid.isEmpty) {
      return GpxParseResult(
        flight: null,
        truncatedRecovery: truncated,
        recoveredPointCount: fixes.length,
      );
    }

    startedAtMs ??= fixes.isNotEmpty ? fixes.first.timeMs : 0;
    endedAtMs ??= fixes.isNotEmpty ? fixes.last.timeMs : startedAtMs;

    final flight = LocalFlight(
      id: id ?? 'unknown_${startedAtMs}',
      flightUuid: flightUuid,
      startedAtMs: startedAtMs,
      endedAtMs: endedAtMs,
      tail: tail,
      fixes: LocalFlight.capFixes(fixes),
      uploaded: uploaded,
      cloudSyncState: syncState,
      remoteFlightId: remoteFlightId ?? serverFlightId,
      boundAccountBucket: boundAccountBucket,
      clubId: clubId,
      serverFlightId: serverFlightId,
    );

    return GpxParseResult(
      flight: flight,
      truncatedRecovery: truncated,
      recoveredPointCount: fixes.length,
    );
  }

  static Future<void> atomicWriteGpx(File dest, String xml) async {
    final tmp = File('${dest.path}.tmp');
    final raf = await tmp.open(mode: FileMode.writeOnly);
    try {
      await raf.writeString(xml);
      await raf.flush();
      if (await _supportsFsync()) {
        await raf.close();
        final again = await tmp.open(mode: FileMode.append);
        try {
          // ignore: avoid_slow_async_io
          await again.flush();
        } finally {
          await again.close();
        }
      } else {
        await raf.close();
      }
    } catch (_) {
      await raf.close();
      rethrow;
    }
    if (await dest.exists()) {
      await dest.delete();
    }
    await tmp.rename(dest.path);
  }

  static Future<bool> _supportsFsync() async => Platform.isAndroid || Platform.isIOS || Platform.isLinux;

  static bool _looksComplete(String raw) => raw.trimRight().endsWith('</gpx>');

  static String? _attr(String attrs, String name) {
    final m = RegExp('$name="([^"]*)"').firstMatch(attrs);
    return m?.group(1);
  }

  static String _xmlAttr(String value) => _xmlText(value).replaceAll('\n', ' ');

  static String _xmlText(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  static String _coord(double v) {
    final s = v.toString();
    if (s.contains('e') || s.contains('E')) return v.toString();
    return s;
  }

  static String _utcIso(int epochMs) =>
      DateTime.fromMillisecondsSinceEpoch(epochMs, isUtc: true).toIso8601String();

  static int? _parseIsoMs(String iso) {
    try {
      return DateTime.parse(iso).millisecondsSinceEpoch;
    } catch (_) {
      return null;
    }
  }

  /// Safe export file name: `FlightVis_yyyy-mm-dd_HHmm_<tailOrId>.gpx`
  static String exportFileName(LocalFlight flight) {
    final dt = DateTime.fromMillisecondsSinceEpoch(flight.startedAtMs).toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    final slug = (flight.tail ?? flight.id)
        .replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')
        .replaceAll(RegExp(r'_+'), '_');
    final trimmed = slug.length > 48 ? slug.substring(0, 48) : slug;
    return 'FlightVis_${dt.year}-${two(dt.month)}-${two(dt.day)}_'
        '${two(dt.hour)}${two(dt.minute)}_$trimmed.gpx';
  }
}

class GpxParseResult {
  const GpxParseResult({
    required this.flight,
    required this.truncatedRecovery,
    required this.recoveredPointCount,
  });

  final LocalFlight? flight;
  final bool truncatedRecovery;
  final int recoveredPointCount;
}