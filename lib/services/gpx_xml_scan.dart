import 'dart:convert';

import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import 'gpx_import_limits.dart';

/// GPX points kept by the streaming parser.
///
/// 8 hours at 5 Hz is 144_000 points. 200_000 leaves a little room for a
/// denser log and still rejects an unbounded point list.
const int gpxXmlMaxPoints = 200000;

/// Nesting limit. Deeper documents are rejected without walking the rest.
///
/// A realistic track is `gpx` / `trk` / `trkseg` / `trkpt` / `extensions`
/// plus one or two extension elements. 64 is enough and stays as it was.
const int gpxXmlMaxDepth = 64;

/// Longest single attribute value, in characters.
///
/// Per-point extension attributes are short. 512 KiB is the parser stress
/// document's metadata attribute: large enough for that file, far above a
/// flight log, and well under the file cap.
const int gpxXmlMaxAttributeChars = 512 * 1024;

/// Longest single text, CDATA, or comment node, in characters.
///
/// Per-point extension text is a few dozen characters. 8 MiB is the parser
/// stress document's comment: finite, under the 25 MiB file cap, and enough
/// for that document.
const int gpxXmlMaxTextChars = 8 * 1024 * 1024;

/// Bytes fed to the chunked decoder at a time.
///
/// A normal track point is a few hundred bytes, so the decoder's unfinished
/// tail stays one point. A token larger than this is buffered until it ends,
/// then dropped unless it is a kept field.
const int _gpxParseChunkBytes = 256 * 1024;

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

/// Pull-parses [xml]. Stops at the first DOCTYPE event, at [gpxXmlMaxDepth],
/// at [gpxXmlMaxPoints], at an attribute or text node past its cap, or at
/// [maxBytes] of UTF-8 input.
///
/// The UTF-8 size is counted from code units. The string is not encoded into
/// a second full buffer. Events are pulled one at a time; the document is
/// not built as a tree.
///
/// [retainPoints] is false for the import check, which only needs the count.
/// Comments and CDATA are not markup: a `<!DOCTYPE` hidden in either is not
/// a [XmlDoctypeEvent]. The parser's own DOCTYPE event is, for any case the
/// parser accepts. A DOCTYPE the parser rejects as malformed XML fails as
/// [GpxScanFailure.notXml]. Entities are not resolved beyond the XML
/// predefined set, and a DOCTYPE aborts the scan before the body is read.
GpxScan scanGpxXml(String xml, {int? maxBytes, bool retainPoints = true}) {
  final limit = maxBytes ?? GpxImportLimits.maxBytes;
  if (_utf8LengthExceeds(xml, limit)) {
    return const GpxScan(points: [], failure: GpxScanFailure.oversize);
  }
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

/// Pull-parses [bytes] without decoding them into one [String].
///
/// Length is [bytes.length], so a 25 MiB file is not held as bytes plus a
/// UTF-16 copy plus a re-encoded copy. The decoder sees 256 KiB slices.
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
  final pull = _Pull(retainPoints: retainPoints);
  final xmlSink = XmlEventDecoder(validateNesting: true)
      .startChunkedConversion(_EventSink(pull));
  final byteSink = utf8.decoder.startChunkedConversion(xmlSink);
  try {
    for (var start = 0; start < bytes.length; start += _gpxParseChunkBytes) {
      final end = start + _gpxParseChunkBytes < bytes.length
          ? start + _gpxParseChunkBytes
          : bytes.length;
      byteSink.addSlice(bytes, start, end, false);
      if (pull.failure != null) return pull.finish();
    }
    byteSink.close();
  } on _ParseStopped {
    return pull.finish();
  } on FormatException {
    // UTF-8 errors, and XML parse or tag errors (those types implement
    // FormatException). All of them are a rejected document.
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

class _ParseStopped implements Exception {
  const _ParseStopped();
}

class _EventSink implements Sink<List<XmlEvent>> {
  _EventSink(this._pull);

  final _Pull _pull;

  @override
  void add(List<XmlEvent> events) {
    for (final event in events) {
      _pull.add(event);
      if (_pull.failure != null) throw const _ParseStopped();
    }
  }

  @override
  void close() {}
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
    if (event is XmlCommentEvent || event is XmlProcessingEvent) {
      final text = event is XmlCommentEvent
          ? event.value
          : (event as XmlProcessingEvent).value;
      if (text.length > gpxXmlMaxTextChars) {
        failure = GpxScanFailure.notXml;
      }
      return;
    }
    if (event is XmlDeclarationEvent) {
      if (_attributesTooLong(event.attributes)) {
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
      if (_attributesTooLong(event.attributes)) {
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

bool _attributesTooLong(List<XmlEventAttribute> attributes) {
  for (final attribute in attributes) {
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
