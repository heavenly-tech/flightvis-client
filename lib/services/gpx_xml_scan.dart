import 'dart:convert';

import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import 'gpx_import_limits.dart';

/// GPX points kept by the streaming parser.
///
/// A 50 MiB track with latitude, longitude, and a few fields per point is
/// about 400_000 points. 500_000 fits that log and still rejects an
/// unbounded point list.
const int gpxXmlMaxPoints = 500000;

/// Nesting limit. Deeper documents are rejected without walking the rest.
///
/// A realistic track is `gpx` / `trk` / `trkseg` / `trkpt` / `extensions`
/// plus one or two extension elements. 64 is enough and stays as it was.
const int gpxXmlMaxDepth = 64;

/// Longest single attribute value, in characters.
///
/// Per-point extension attributes are short. 512 KiB is the parser stress
/// document's metadata attribute: large enough for that file, far above a
/// flight log, and well under the 50 MiB file cap. One attribute does not
/// grow with the file.
const int gpxXmlMaxAttributeChars = 512 * 1024;

/// Longest single text, CDATA, comment, or processing-instruction value.
///
/// Per-point extension text is a few dozen characters. 8 MiB stays the
/// stress-document comment size. One text, CDATA, comment, or processing
/// instruction value does not grow with the file: the 50 MiB cap is the sum
/// of many small nodes, and the markup guard still stops at this bound
/// before [parseEvents] reads the rest of the token.
const int gpxXmlMaxTextChars = 8 * 1024 * 1024;

/// Longest element or attribute name, in characters.
///
/// GPX names (`trkpt`, `xsi:schemaLocation`) are short. 256 is far above a
/// real extension vocabulary and rejects a multi-megabyte name.
const int gpxXmlMaxNameChars = 256;

/// Longest processing-instruction target (`xml`, `xml-stylesheet`).
const int gpxXmlMaxPiTargetChars = 256;

/// Attributes allowed on one element, or on the XML declaration.
///
/// A normal `<gpx>` root has a handful of xmlns bindings. 64 is above that
/// and still bounds a document made of empty attributes.
const int gpxXmlMaxAttributes = 64;

/// Elevation accepted from a GPX point, in meters.
///
/// -1000 m is below the Dead Sea and above typical GPS sentinels.
/// 20000 m covers high-altitude balloons and stays under junk values such
/// as 99999. A point whose `<ele>` is missing is kept. A point whose
/// `<ele>`, latitude, or longitude is non-finite or outside these bounds
/// is dropped.
const double gpxMinElevationMeters = -1000;
const double gpxMaxElevationMeters = 20000;

/// Why [scanGpxXml] stopped.
enum GpxScanFailure { notXml, doctype, tooManyPoints, oversize, tooDeep }

/// One `trkpt` or `rtept` with finite, in-range coordinates.
class GpxScannedPoint {
  const GpxScannedPoint({
    required this.latitude,
    required this.longitude,
    this.altitudeMeters,
    this.timeMs,
  });

  final double latitude;
  final double longitude;
  final double? altitudeMeters;
  final int? timeMs;
}

/// Result of a pull-parse. [points] is empty when [failure] is set, and also
/// when the caller asked not to retain points. [pointCount] is the number of
/// in-range points seen either way.
class GpxScan {
  const GpxScan({
    required this.points,
    this.failure,
    this.rootLocalName,
    this.aircraftId,
    this.trackName,
    this.metadataTimeMs,
    this.sawTimedPoint = false,
    this.pointCount = 0,
  });

  final GpxScanFailure? failure;
  final String? rootLocalName;
  final List<GpxScannedPoint> points;
  final String? aircraftId;
  final String? trackName;
  final int? metadataTimeMs;
  final bool sawTimedPoint;
  final int pointCount;

  bool get accepted => failure == null && rootLocalName == 'gpx';
}

/// Reads a numeric attribute from a raw attribute list.
///
/// [name] matches only as a whole attribute (a suffix such as `xlat` does
/// not satisfy `lat`). Both single and double quotes are accepted.
double? gpxAttrDouble(String attrs, String name) {
  final match = RegExp(
    '(?:^|[\\s])${RegExp.escape(name)}\\s*=\\s*("[^"]*"|\'[^\']*\')',
  ).firstMatch(attrs);
  if (match == null) return null;
  final quoted = match.group(1)!;
  return gpxFiniteDouble(quoted.substring(1, quoted.length - 1));
}

/// Finite [double.tryParse] result, or null for blank, NaN, and infinities.
double? gpxFiniteDouble(String raw) {
  final value = double.tryParse(raw.trim());
  if (value == null || !value.isFinite) return null;
  return value;
}

bool gpxLatInRange(double value) => value >= -90 && value <= 90;

bool gpxLonInRange(double value) => value >= -180 && value <= 180;

bool gpxElevationInRange(double value) =>
    value >= gpxMinElevationMeters && value <= gpxMaxElevationMeters;

/// Pull-parses [xml]. Stops at the first DOCTYPE, at [gpxXmlMaxDepth], at
/// [gpxXmlMaxPoints], at a name, attribute, or text node past its cap, or at
/// [maxBytes] of UTF-8 input.
///
/// The UTF-8 size is counted from code units. The string is not encoded into
/// a second full buffer. Events are pulled one at a time; the document is
/// not built as a tree. A markup guard rejects a DOCTYPE, and any name or
/// token past its cap, before [parseEvents] reads the rest of that token.
///
/// [retainPoints] is false for the import check, which only needs the count.
/// Comments and CDATA are not markup: a `<!DOCTYPE` hidden in either is not
/// a DOCTYPE. A DOCTYPE the parser would reject as malformed XML fails as
/// [GpxScanFailure.notXml] only when this pass does not already recognize it.
/// Entities are not resolved beyond the XML predefined set.
GpxScan scanGpxXml(String xml, {int? maxBytes, bool retainPoints = true}) {
  final limit = maxBytes ?? GpxImportLimits.maxBytes;
  if (xml.length > limit) {
    return const GpxScan(points: [], failure: GpxScanFailure.oversize);
  }
  final guarded = _guardMarkup(xml);
  if (guarded != null) {
    return GpxScan(points: const [], failure: guarded);
  }
  if (_utf8LengthExceeds(xml, limit)) {
    return const GpxScan(points: [], failure: GpxScanFailure.oversize);
  }
  return _parseEvents(xml, retainPoints: retainPoints);
}

/// Decodes [bytes] once and pull-parses that string.
///
/// Same rules and caps as [scanGpxXml]. The chunked event decoder is not
/// used: it re-scans an unfinished token on every slice, so a multi-megabyte
/// name or DOCTYPE is quadratic. One UTF-8 decode plus the linear string
/// parser stays proportional to the file. Length is [bytes.length].
/// [retainPoints] follows [scanGpxXml].
GpxScan scanGpxXmlBytes(
  List<int> bytes, {
  int? maxBytes,
  bool retainPoints = true,
}) {
  final limit = maxBytes ?? GpxImportLimits.maxBytes;
  if (bytes.length > limit) {
    return const GpxScan(points: [], failure: GpxScanFailure.oversize);
  }
  final String xml;
  try {
    xml = utf8.decode(bytes);
  } on FormatException {
    return const GpxScan(points: [], failure: GpxScanFailure.notXml);
  }
  final guarded = _guardMarkup(xml);
  if (guarded != null) {
    return GpxScan(points: const [], failure: guarded);
  }
  return _parseEvents(xml, retainPoints: retainPoints);
}

GpxScan _parseEvents(String xml, {required bool retainPoints}) {
  final pull = _Pull(retainPoints: retainPoints);
  try {
    for (final event in parseEvents(xml, validateNesting: true)) {
      pull.add(event);
      if (pull.failure != null) return pull.finish();
    }
  } on XmlParserException {
    return const GpxScan(points: [], failure: GpxScanFailure.notXml);
  } on XmlTagException {
    return const GpxScan(points: [], failure: GpxScanFailure.notXml);
  }
  return pull.finish();
}

/// True when the UTF-8 form of [input] is longer than [limit].
///
/// Walks code units and stops at the first extra byte. Does not allocate
/// the encoded buffer. Unpaired surrogates throw [ArgumentError], matching
/// [utf8.encode].
bool _utf8LengthExceeds(String input, int limit) {
  if (input.length > limit) return true;
  var length = 0;
  final units = input.codeUnits;
  for (var i = 0; i < units.length; i++) {
    final unit = units[i];
    if (unit <= 0x7f) {
      length += 1;
    } else if (unit <= 0x7ff) {
      length += 2;
    } else if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (i + 1 >= units.length) {
        throw ArgumentError.value(input, 'input');
      }
      final next = units[++i];
      if (next < 0xDC00 || next > 0xDFFF) {
        throw ArgumentError.value(input, 'input');
      }
      length += 4;
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
      throw ArgumentError.value(input, 'input');
    } else {
      length += 3;
    }
    if (length > limit) return true;
  }
  return false;
}

class _GuardInconclusive implements Exception {
  const _GuardInconclusive();
}

/// Stops at a DOCTYPE keyword or at the first token past a cap.
///
/// Returns null when [parseEvents] should read the document. A DOCTYPE is
/// returned at the keyword, before its internal subset. A name, attribute,
/// or processing-instruction target past its cap is returned at that length,
/// before the rest of the token. Markup this pass does not understand throws
/// [_GuardInconclusive] so the caller parses instead.
GpxScanFailure? _guardMarkup(String xml) {
  try {
    return _MarkupGuard(xml).run();
  } on _GuardInconclusive {
    return null;
  }
}

class _MarkupGuard {
  _MarkupGuard(this.xml);

  final String xml;
  var i = 0;
  GpxScanFailure? failure;

  GpxScanFailure? run() {
    final n = xml.length;
    while (i < n) {
      final lt = xml.indexOf('<', i);
      if (lt < 0) {
        if (n - i > gpxXmlMaxTextChars) return GpxScanFailure.notXml;
        return null;
      }
      if (lt - i > gpxXmlMaxTextChars) return GpxScanFailure.notXml;
      i = lt;
      _markup();
      if (failure != null) return failure;
    }
    return null;
  }

  void _markup() {
    if (i + 1 >= xml.length) {
      failure = GpxScanFailure.notXml;
      return;
    }
    final next = xml.codeUnitAt(i + 1);
    if (next == 0x21) {
      _bang();
      return;
    }
    if (next == 0x3F) {
      _pi();
      return;
    }
    _tag();
  }

  void _bang() {
    if (xml.startsWith('<!--', i)) {
      _boundedCloser('-->', i + 4);
      return;
    }
    if (xml.startsWith('<![CDATA[', i)) {
      _boundedCloser(']]>', i + 9);
      return;
    }
    if (_atDoctype(i)) {
      failure = GpxScanFailure.doctype;
      return;
    }
    throw const _GuardInconclusive();
  }

  /// Finds [closer]. A body longer than the text cap is rejected.
  void _boundedCloser(String closer, int start) {
    final end = xml.indexOf(closer, start);
    if (end < 0 || end - start > gpxXmlMaxTextChars) {
      failure = GpxScanFailure.notXml;
      return;
    }
    i = end + closer.length;
  }

  bool _atDoctype(int at) {
    const word = 'doctype';
    if (at + 2 + word.length > xml.length) return false;
    if (xml.codeUnitAt(at) != 0x3C || xml.codeUnitAt(at + 1) != 0x21) {
      return false;
    }
    for (var k = 0; k < word.length; k++) {
      var unit = xml.codeUnitAt(at + 2 + k);
      if (unit >= 0x41 && unit <= 0x5A) unit += 0x20;
      if (unit != word.codeUnitAt(k)) return false;
    }
    final after = at + 2 + word.length;
    if (after >= xml.length) return true;
    final unit = xml.codeUnitAt(after);
    return unit <= 0x20 || unit == 0x5B || unit == 0x3E;
  }

  void _pi() {
    var p = i + 2;
    final targetStart = p;
    while (p < xml.length) {
      final unit = xml.codeUnitAt(p);
      if (unit <= 0x20 || unit == 0x3F) break;
      p++;
      if (p - targetStart > gpxXmlMaxPiTargetChars) {
        failure = GpxScanFailure.notXml;
        return;
      }
    }
    if (p == targetStart) throw const _GuardInconclusive();
    final valueStart = p;
    final end = valueStart + gpxXmlMaxTextChars + 2;
    final bound = end < xml.length ? end : xml.length;
    for (var j = valueStart; j + 1 < bound; j++) {
      if (xml.codeUnitAt(j) == 0x3F && xml.codeUnitAt(j + 1) == 0x3E) {
        i = j + 2;
        return;
      }
    }
    failure = GpxScanFailure.notXml;
  }

  void _tag() {
    var p = i + 1;
    if (p >= xml.length) {
      failure = GpxScanFailure.notXml;
      return;
    }
    final first = xml.codeUnitAt(p);
    if (first == 0x2F) p++;
    final nameStart = p;
    while (p < xml.length) {
      final unit = xml.codeUnitAt(p);
      if (unit <= 0x20 || unit == 0x2F || unit == 0x3E) break;
      p++;
      if (p - nameStart > gpxXmlMaxNameChars) {
        failure = GpxScanFailure.notXml;
        return;
      }
    }
    if (p == nameStart) throw const _GuardInconclusive();
    if (p >= xml.length) {
      failure = GpxScanFailure.notXml;
      return;
    }
    if (first == 0x2F) {
      p = _skipWs(p);
      if (p >= xml.length || xml.codeUnitAt(p) != 0x3E) {
        failure = GpxScanFailure.notXml;
        return;
      }
      i = p + 1;
      return;
    }
    var attrs = 0;
    while (true) {
      p = _skipWs(p);
      if (p >= xml.length) {
        failure = GpxScanFailure.notXml;
        return;
      }
      final unit = xml.codeUnitAt(p);
      if (unit == 0x3E) {
        i = p + 1;
        return;
      }
      if (unit == 0x2F) {
        if (p + 1 < xml.length && xml.codeUnitAt(p + 1) == 0x3E) {
          i = p + 2;
          return;
        }
        throw const _GuardInconclusive();
      }
      attrs++;
      if (attrs > gpxXmlMaxAttributes) {
        failure = GpxScanFailure.notXml;
        return;
      }
      final attrStart = p;
      while (p < xml.length) {
        final attrUnit = xml.codeUnitAt(p);
        if (attrUnit <= 0x20 ||
            attrUnit == 0x3D ||
            attrUnit == 0x2F ||
            attrUnit == 0x3E) {
          break;
        }
        p++;
        if (p - attrStart > gpxXmlMaxNameChars) {
          failure = GpxScanFailure.notXml;
          return;
        }
      }
      if (p == attrStart) throw const _GuardInconclusive();
      p = _skipWs(p);
      if (p >= xml.length || xml.codeUnitAt(p) != 0x3D) {
        throw const _GuardInconclusive();
      }
      p = _skipWs(p + 1);
      if (p >= xml.length) {
        failure = GpxScanFailure.notXml;
        return;
      }
      final quote = xml.codeUnitAt(p);
      if (quote != 0x22 && quote != 0x27) throw const _GuardInconclusive();
      p++;
      final valueStart = p;
      while (p < xml.length && xml.codeUnitAt(p) != quote) {
        p++;
        if (p - valueStart > gpxXmlMaxAttributeChars) {
          failure = GpxScanFailure.notXml;
          return;
        }
      }
      if (p >= xml.length) {
        failure = GpxScanFailure.notXml;
        return;
      }
      p++;
    }
  }

  int _skipWs(int p) {
    while (p < xml.length && xml.codeUnitAt(p) <= 0x20) {
      p++;
    }
    return p;
  }
}

class _Pull {
  _Pull({required this.retainPoints});

  final bool retainPoints;
  final List<GpxScannedPoint> points = [];
  final List<_Open> stack = [];
  String? root;
  String? aircraftId;
  String? trackName;
  int? metadataTimeMs;
  var sawTimedPoint = false;
  var sawRoot = false;
  var pointCount = 0;
  GpxScanFailure? failure;

  void add(XmlEvent event) {
    if (failure != null) return;
    if (event is XmlDoctypeEvent) {
      failure = GpxScanFailure.doctype;
      return;
    }
    if (event is XmlCommentEvent) {
      if (event.value.length > gpxXmlMaxTextChars) {
        failure = GpxScanFailure.notXml;
      }
      return;
    }
    if (event is XmlProcessingEvent) {
      if (event.target.length > gpxXmlMaxPiTargetChars ||
          event.value.length > gpxXmlMaxTextChars) {
        failure = GpxScanFailure.notXml;
      }
      return;
    }
    if (event is XmlDeclarationEvent) {
      if (_attributesHostile(event.attributes)) {
        failure = GpxScanFailure.notXml;
      }
      return;
    }
    if (event is XmlTextEvent || event is XmlCDATAEvent) {
      final text = event is XmlTextEvent
          ? event.value
          : (event as XmlCDATAEvent).value;
      if (text.length > gpxXmlMaxTextChars) {
        failure = GpxScanFailure.notXml;
        return;
      }
      final top = stack.isEmpty ? null : stack.last;
      top?.text.write(text);
      return;
    }
    if (event is XmlStartElementEvent) {
      if (event.name.length > gpxXmlMaxNameChars ||
          _attributesHostile(event.attributes)) {
        failure = GpxScanFailure.notXml;
        return;
      }
      if (stack.isEmpty && sawRoot) {
        failure = GpxScanFailure.notXml;
        return;
      }
      if (stack.length + 1 > gpxXmlMaxDepth) {
        failure = GpxScanFailure.tooDeep;
        return;
      }
      final local = event.localName;
      if (!sawRoot) {
        root = local;
        sawRoot = true;
      }
      final open = _Open(local);
      final inPoint = stack.any((frame) => frame.isPoint);
      final parent = stack.isEmpty ? null : stack.last.local;
      if (local == 'trkpt' || local == 'rtept') {
        open.isPoint = true;
        final lat = _attr(event, 'lat');
        final lon = _attr(event, 'lon');
        if (lat == null ||
            lon == null ||
            !gpxLatInRange(lat) ||
            !gpxLonInRange(lon)) {
          open.skipPoint = true;
        } else {
          open.lat = lat;
          open.lon = lon;
        }
      } else if (local == 'ele' || local == 'time') {
        open.capture = local;
      } else if (!inPoint && (local == 'name' || local == 'aircraftId')) {
        open.capture = local;
      }
      open.parentLocal = parent;
      open.parent = stack.isEmpty ? null : stack.last;
      if (event.isSelfClosing) {
        _keep(_finishedPoint(open));
      } else {
        stack.add(open);
      }
      return;
    }
    if (event is XmlEndElementEvent) {
      if (event.name.length > gpxXmlMaxNameChars) {
        failure = GpxScanFailure.notXml;
        return;
      }
      if (stack.isEmpty || stack.last.local != event.localName) {
        failure = GpxScanFailure.notXml;
        return;
      }
      _keep(_finishedPoint(stack.removeLast()));
    }
  }

  void _keep(GpxScannedPoint? point) {
    if (point == null || failure != null) return;
    pointCount++;
    if (retainPoints) points.add(point);
    if (pointCount > gpxXmlMaxPoints) {
      failure = GpxScanFailure.tooManyPoints;
    }
  }

  GpxScannedPoint? _finishedPoint(_Open open) {
    final text = open.text.toString().trim();
    if (open.capture == 'aircraftId' && text.isNotEmpty) {
      aircraftId ??= text;
    }
    if (open.capture == 'name' && text.isNotEmpty) {
      trackName ??= text;
    }
    if (open.capture == 'ele') {
      final parent = open.parent;
      if (parent != null && parent.isPoint) {
        if (text.isEmpty) return null;
        final ele = gpxFiniteDouble(text);
        if (ele == null || !gpxElevationInRange(ele)) {
          parent.badEle = true;
        } else {
          parent.ele ??= ele;
        }
      }
    }
    if (open.capture == 'time') {
      final parsed = text.isEmpty ? null : _timeMs(text);
      if (open.parentLocal == 'metadata') {
        metadataTimeMs ??= parsed;
      }
      final parent = open.parent;
      if (parent != null && parent.isPoint && parsed != null) {
        parent.timeMs ??= parsed;
        sawTimedPoint = true;
      }
    }
    if (!open.isPoint || open.skipPoint || open.badEle) return null;
    return GpxScannedPoint(
      latitude: open.lat,
      longitude: open.lon,
      altitudeMeters: open.ele,
      timeMs: open.timeMs,
    );
  }

  GpxScan finish() {
    final failed = failure;
    if (failed != null) {
      return GpxScan(points: const [], failure: failed);
    }
    if (!sawRoot || stack.isNotEmpty) {
      return const GpxScan(points: [], failure: GpxScanFailure.notXml);
    }
    return GpxScan(
      points: List<GpxScannedPoint>.unmodifiable(points),
      rootLocalName: root,
      aircraftId: aircraftId,
      trackName: trackName,
      metadataTimeMs: metadataTimeMs,
      sawTimedPoint: sawTimedPoint,
      pointCount: pointCount,
    );
  }
}

bool _attributesHostile(List<XmlEventAttribute> attributes) {
  if (attributes.length > gpxXmlMaxAttributes) return true;
  for (final attribute in attributes) {
    if (attribute.name.length > gpxXmlMaxNameChars) return true;
    if (attribute.value.length > gpxXmlMaxAttributeChars) return true;
  }
  return false;
}

double? _attr(XmlStartElementEvent event, String local) {
  for (final attr in event.attributes) {
    if (attr.localName != local) continue;
    final value = attr.value;
    if (value.contains('"') && value.contains("'")) {
      return gpxFiniteDouble(value);
    }
    final quote = value.contains('"') ? "'" : '"';
    return gpxAttrDouble('$local=$quote$value$quote', local);
  }
  return null;
}

int? _timeMs(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return null;
  final hasZone =
      text.endsWith('Z') || RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(text);
  if (!hasZone && text.contains('T')) text = '${text}Z';
  return DateTime.tryParse(text)?.millisecondsSinceEpoch;
}

class _Open {
  _Open(this.local);

  final String local;
  String? parentLocal;
  _Open? parent;
  bool isPoint = false;
  bool skipPoint = false;
  bool badEle = false;
  double lat = 0;
  double lon = 0;
  double? ele;
  int? timeMs;
  String? capture;
  final StringBuffer text = StringBuffer();
}
