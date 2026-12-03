import 'dart:io';

import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import '../map/own_trail_buffer.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';

/// [GpxEncodeMode.storage] is the library document. [GpxEncodeMode.export]
/// omits the account bucket, club id, server ids, flight uuid, local id,
/// sync flags, and upload reject reason.
enum GpxEncodeMode { storage, export }

/// GPX 1.1 XML namespace and FlightVis extension namespace.
abstract final class GpxFlightCodec {
  static const gpxNs = 'http://www.topografix.com/GPX/1/1';
  static const gpxSchema = 'http://www.topografix.com/GPX/1/1/gpx.xsd';
  static const xsiNs = 'http://www.w3.org/2001/XMLSchema-instance';
  static const fvNs = 'https://flight.heavenly.cl/xmlns/gpx/1';
  static const creator = 'FlightVis 1.5.0+7';

  /// Human-readable `<trk><name>` (never a machine `local_*` id).
  static String humanTrackName(LocalFlight flight) {
    final dt = DateTime.fromMillisecondsSinceEpoch(flight.startedAtMs).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return 'Vuelo ${dt.year}-${two(dt.month)}-${two(dt.day)} '
        '${two(dt.hour)}:${two(dt.minute)}';
  }

  /// Serializes [flight] to GPX 1.1 XML.
  ///
  /// Pass [maxTrackPoints] only for cloud import payloads (see
  /// [LocalFlight.maxCloudImportTrackPoints]); on-device `.gpx` files must omit
  /// it so every fix is retained.
  ///
  /// [accountBucket] is ignored in [GpxEncodeMode.export].
  static String encode(
    LocalFlight flight, {
    String? accountBucket,
    int? maxTrackPoints,
    GpxEncodeMode mode = GpxEncodeMode.storage,
  }) {
    final fixes = maxTrackPoints == null
        ? flight.fixes
        : LocalFlight.decimateFixes(
            flight.fixes,
            maxPoints: maxTrackPoints,
          );
    final payload =
        identical(fixes, flight.fixes) ? flight : flight.copyWith(fixes: fixes);
    final started = _utcIso(payload.startedAtMs);
    final trackName = _xmlText(humanTrackName(payload));
    final buf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln(
        '<gpx version="1.1" creator="${_xmlAttr(creator)}" '
        'xmlns="$gpxNs" '
        'xmlns:xsi="$xsiNs" '
        'xmlns:fv="$fvNs" '
        'xsi:schemaLocation="$gpxNs $gpxSchema">',
      )
      ..writeln('  <metadata>')
      ..writeln('    <time>$started</time>')
      ..writeln('    <extensions>');
    if (mode == GpxEncodeMode.export) {
      buf.write(
        '      <fv:flight startedAtMs="${payload.startedAtMs}"'
        ' endedAtMs="${payload.endedAtMs}"',
      );
      if (payload.tail != null) {
        buf.write(' tail="${_xmlAttr(payload.tail!)}"');
      }
      buf.writeln('/>');
    } else {
      buf
        ..writeln('      <fv:flight')
        ..write(' id="${_xmlAttr(payload.id)}"')
        ..write(' flightUuid="${_xmlAttr(payload.flightUuid)}"')
        ..write(' startedAtMs="${payload.startedAtMs}"')
        ..write(' endedAtMs="${payload.endedAtMs}"')
        ..write(
          ' syncState="${_xmlAttr(cloudSyncStateToStorage(payload.cloudSyncState))}"',
        );
      if (payload.tail != null) {
        buf.write(' tail="${_xmlAttr(payload.tail!)}"');
      }
      if (payload.remoteFlightId != null) {
        buf.write(' remoteFlightId="${_xmlAttr(payload.remoteFlightId!)}"');
      }
      if (payload.serverFlightId != null) {
        buf.write(' serverFlightId="${_xmlAttr(payload.serverFlightId!)}"');
      }
      if (payload.boundAccountBucket != null) {
        buf.write(
          ' boundAccountBucket="${_xmlAttr(payload.boundAccountBucket!)}"',
        );
      }
      if (accountBucket != null) {
        buf.write(' storageBucket="${_xmlAttr(accountBucket)}"');
      }
      if (payload.clubId != null) {
        buf.write(' clubId="${_xmlAttr(payload.clubId!)}"');
      }
      if (payload.cloudUploadPermanentFailure) {
        buf.write(' uploadPermanentFailure="true"');
      }
      if (payload.lastUploadRejectReason != null) {
        buf.write(
          ' uploadRejectReason="${_xmlAttr(payload.lastUploadRejectReason!)}"',
        );
      }
      buf.writeln(' uploaded="${payload.uploaded ? 'true' : 'false'}"/>');
    }
    if (payload.tail != null) {
      buf.writeln(
        '      <fv:aircraftId>${_xmlText(payload.tail!)}</fv:aircraftId>',
      );
    }
    buf
      ..writeln('    </extensions>')
      ..writeln('  </metadata>')
      ..writeln('  <trk>')
      ..writeln('    <name>$trackName</name>')
      ..writeln('    <trkseg>');
    for (final fix in payload.fixes) {
      buf.writeln(
        '      <trkpt lat="${_coord(fix.latitude)}" lon="${_coord(fix.longitude)}">',
      );
      if (fix.altitude != null && fix.altitude!.isFinite) {
        buf.writeln('        <ele>${_coord(fix.altitude!)}</ele>');
      }
      buf.writeln('        <time>${_utcIso(fix.timeMs)}</time>');
      final hasExt = fix.speed != null || fix.bearing != null;
      if (hasExt) {
        buf.writeln('        <extensions>');
        buf.write('          <fv:fix');
        if (fix.speed != null && fix.speed!.isFinite) {
          buf.write(' speed="${_coord(fix.speed!)}"');
        }
        if (fix.bearing != null && fix.bearing!.isFinite) {
          buf.write(' course="${_coord(fix.bearing!)}"');
        }
        buf.writeln('/>');
        if (fix.speed != null && fix.speed!.isFinite) {
          buf.writeln('          <fv:speed>${_coord(fix.speed!)}</fv:speed>');
        }
        if (fix.bearing != null && fix.bearing!.isFinite) {
          buf.writeln('          <fv:course>${_coord(fix.bearing!)}</fv:course>');
        }
        buf.writeln('        </extensions>');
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
  ///
  /// Returns [GpxParseResult.flight] == null for foreign GPX without
  /// `fv:flight` / `flightUuid` (intentional; not an error).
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
      final speedEl = RegExp(r'<fv:speed>([^<]+)</fv:speed>').firstMatch(inner);
      final courseEl = RegExp(r'<fv:course>([^<]+)</fv:course>').firstMatch(inner);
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
      if (speedEl != null) {
        speed = double.tryParse(speedEl.group(1)!.trim()) ?? speed;
      }
      if (courseEl != null) {
        bearing = double.tryParse(courseEl.group(1)!.trim()) ?? bearing;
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
    final aircraftIdMatch =
        RegExp(r'<fv:aircraftId>([^<]*)</fv:aircraftId>').firstMatch(raw);
    String? id;
    String? flightUuid;
    int? startedAtMs;
    int? endedAtMs;
    String? tail;
    String? remoteFlightId;
    String? serverFlightId;
    String? boundAccountBucket;
    String? clubId;
    String? uploadRejectReason;
    var uploadPermanentFailure = false;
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
      uploadRejectReason = _attr(attrs, 'uploadRejectReason');
      uploadPermanentFailure = _attr(attrs, 'uploadPermanentFailure') == 'true';
      syncState = cloudSyncStateFromStorage(_attr(attrs, 'syncState'));
      uploaded = _attr(attrs, 'uploaded') == 'true' || syncState == LocalFlightCloudSyncState.cloudSaved;
    }
    if (tail == null && aircraftIdMatch != null) {
      tail = LocalFlight.sanitizeTail(aircraftIdMatch.group(1));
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
      id: id ?? 'unknown_$startedAtMs',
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
      cloudUploadPermanentFailure: uploadPermanentFailure,
      lastUploadRejectReason: uploadRejectReason,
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

  static Future<bool> _supportsFsync() async =>
      Platform.isAndroid || Platform.isIOS || Platform.isLinux;

  static bool _looksComplete(String raw) => raw.trimRight().endsWith('</gpx>');

  /// Attribute names that identify the account, the club, the server row, or
  /// why an upload was rejected. They stay in [GpxEncodeMode.storage] files
  /// and are removed from anything a pilot exports.
  static const Set<String> _sensitiveExportNames = {
    'flightUuid',
    'remoteFlightId',
    'serverFlightId',
    'boundAccountBucket',
    'storageBucket',
    'uploadPermanentFailure',
    'uploadRejectReason',
    'syncState',
    'uploaded',
    'clubId',
    'id',
  };

  /// Counts [redactForExport] calls. Tests reset it; production does not read it.
  static int redactForExportCalls = 0;

  /// Returns [xml] with internal `fv:flight` fields removed.
  ///
  /// The element is parsed and written again with package:xml, so a
  /// self-closing tag stays well-formed and quotes or `>` inside an attribute
  /// value are not treated as markup. Bytes outside that element, including
  /// every track point, are left as they were. A document with no `fv:flight`
  /// element is returned unchanged.
  ///
  /// Nesting is not validated, so a truncated track can still lose its
  /// internal fields. A parse error never returns [xml]: the flight is
  /// re-encoded with [GpxEncodeMode.export], or the export is refused.
  static String? redactForExport(String xml) {
    redactForExportCalls++;
    if (!xml.contains('<fv:flight')) return xml;
    try {
      final redacted = _redactFlightTags(xml);
      if (redacted != null) return redacted;
    } on XmlException {
      // Fall through to a clean re-encode, or refuse.
    }
    return _reencodeExportOrRefuse(xml);
  }

  static String? _redactFlightTags(String xml) {
    final events = parseEvents(
      xml,
      validateNesting: false,
      withLocation: true,
    );
    final spans = <_ExportTagSpan>[];
    for (final event in events) {
      if (event is! XmlStartElementEvent || event.name != 'fv:flight') {
        continue;
      }
      final start = event.start;
      final stop = event.stop;
      if (start == null || stop == null || stop < start) continue;
      final kept = <XmlAttribute>[
        for (final attr in event.attributes)
          if (!_sensitiveExportNames.contains(_attrLocalName(attr.name)))
            XmlAttribute(XmlName.fromString(attr.name), attr.value),
      ];
      spans.add(
        _ExportTagSpan(
          start,
          stop,
          _serializedFlightTag(kept, selfClosing: event.isSelfClosing),
        ),
      );
    }
    if (spans.isEmpty) return null;
    final buf = StringBuffer();
    var cursor = 0;
    for (final span in spans) {
      if (span.start < cursor || span.stop > xml.length) return null;
      buf
        ..write(xml.substring(cursor, span.start))
        ..write(span.replacement);
      cursor = span.stop;
    }
    buf.write(xml.substring(cursor));
    final redacted = buf.toString();
    if (redacted.contains('<fv:flight') &&
        _stillHasSensitiveExportField(redacted)) {
      return null;
    }
    return redacted;
  }

  static bool _stillHasSensitiveExportField(String xml) {
    for (final name in _sensitiveExportNames) {
      if (RegExp('(?:^|[\\s])${RegExp.escape(name)}\\s*=').hasMatch(xml)) {
        return true;
      }
    }
    return false;
  }

  /// Builds an export GPX from whatever points [decode] can still read.
  ///
  /// Null when that also fails. Callers must not send the original bytes.
  static String? _reencodeExportOrRefuse(String xml) {
    try {
      final parsed = decode(xml, tolerantTruncation: true);
      final flight = parsed.flight;
      if (flight == null || flight.fixes.isEmpty) return null;
      if (!LocalFlight.epochMsFitsDateTime(flight.startedAtMs) ||
          !LocalFlight.epochMsFitsDateTime(flight.endedAtMs)) {
        return null;
      }
      return encode(flight, mode: GpxEncodeMode.export);
    } catch (_) {
      return null;
    }
  }

  static String _attrLocalName(String qualified) {
    final colon = qualified.indexOf(':');
    if (colon < 0 || colon == qualified.length - 1) return qualified;
    return qualified.substring(colon + 1);
  }

  /// Writes only the start tag. A non-empty element keeps its existing close
  /// tag in the surrounding document.
  static String _serializedFlightTag(
    List<XmlAttribute> attributes, {
    required bool selfClosing,
  }) {
    if (attributes.isEmpty && selfClosing) return '';
    final element = XmlElement(
      XmlName.fromString('fv:flight'),
      attributes,
      const [],
      selfClosing,
    );
    final written = element.toXmlString();
    if (selfClosing) return written;
    const closer = '</fv:flight>';
    if (written.endsWith(closer)) {
      return written.substring(0, written.length - closer.length);
    }
    return written;
  }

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

  /// Decimal serialization with shortest exact round-trip (no exponent form).
  static String _coord(double v) {
    if (!v.isFinite) return '0';
    final shortest = _shortestExactDecimal(v);
    assert(!shortest.contains('e') && !shortest.contains('E'));
    return shortest;
  }

  static String _shortestExactDecimal(double v) {
    final plain = v.toString();
    if (_isPlainDecimal(plain) && double.parse(plain) == v) {
      return _trimTrailingZeros(plain);
    }
    for (var digits = 1; digits <= 17; digits++) {
      final candidate = v.toStringAsFixed(digits);
      if (double.parse(candidate) == v) {
        return _trimTrailingZeros(candidate);
      }
    }
    return _trimTrailingZeros(v.toStringAsFixed(17));
  }

  static bool _isPlainDecimal(String s) =>
      !s.contains('e') && !s.contains('E');

  static String _trimTrailingZeros(String s) {
    if (!s.contains('.')) return s;
    var out = s.replaceFirst(RegExp(r'0+$'), '');
    out = out.replaceFirst(RegExp(r'\.$'), '');
    return out;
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

  /// `YYYY-MM-DD_HHMM_<callsign or registration>.gpx` from the flight start.
  ///
  /// Clock fields come from the device local zone (or [localTime] in tests).
  /// The label is [LocalFlight.tail] — the only aircraft id this app stores
  /// (matrícula / registration, also used as the callsign when the pilot
  /// typed one). Missing or unsafe labels become `vuelo`.
  static String exportFileName(
    LocalFlight flight, {
    DateTime Function(int epochMs)? localTime,
  }) {
    return exportFileNameFor(
      startedAtMs: flight.startedAtMs,
      callsignOrRegistration: flight.tail,
      localTime: localTime,
    );
  }

  /// Same as [exportFileName] for a stored track that is not only a [LocalFlight].
  ///
  /// [localTime] must return the civil time whose year, month, day, hour, and
  /// minute are written into the name. The default is the device local zone.
  static String exportFileNameFor({
    required int startedAtMs,
    String? callsignOrRegistration,
    DateTime Function(int epochMs)? localTime,
  }) {
    final clock = localTime ?? DateTime.fromMillisecondsSinceEpoch;
    final dt = clock(startedAtMs);
    String two(int v) => v.toString().padLeft(2, '0');
    final label = sanitizeExportLabel(callsignOrRegistration);
    final year = dt.year.abs().toString().padLeft(4, '0');
    return '$year-${two(dt.month)}-${two(dt.day)}_'
        '${two(dt.hour)}${two(dt.minute)}_$label.gpx';
  }

  /// Filesystem-safe label. Empty results become `vuelo`.
  static String sanitizeExportLabel(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return 'vuelo';
    var cleaned = trimmed
        .replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (cleaned.isEmpty) return 'vuelo';
    if (cleaned.length > 48) {
      cleaned = cleaned.substring(0, 48).replaceAll(RegExp(r'_+$'), '');
    }
    if (cleaned.isEmpty) return 'vuelo';
    return cleaned;
  }

  /// `name.gpx`, then `name (1).gpx`, `name (2).gpx`, … matching [existing]
  /// without regard to case.
  static String uniqueExportFileName(String desired, Iterable<String> existing) {
    final taken = <String>{
      for (final name in existing) name.trim().toLowerCase(),
    };
    bool used(String name) => taken.contains(name.toLowerCase());
    if (!used(desired)) return desired;
    final lower = desired.toLowerCase();
    final dot = lower.endsWith('.gpx')
        ? desired.length - 4
        : desired.lastIndexOf('.');
    final stem = dot > 0 ? desired.substring(0, dot) : desired;
    final ext = dot > 0 ? desired.substring(dot) : '';
    for (var n = 1; n < 10000; n++) {
      final candidate = '$stem ($n)$ext';
      if (!used(candidate)) return candidate;
    }
    throw StateError('No free GPX file name for $desired');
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

class _ExportTagSpan {
  const _ExportTagSpan(this.start, this.stop, this.replacement);

  final int start;
  final int stop;
  final String replacement;
}