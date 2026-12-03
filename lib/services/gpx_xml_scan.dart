import 'dart:convert';

import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import 'gpx_import_limits.dart';

/// GPX points kept by the streaming parser. Matches the server cap
/// (`GPX_IMPORT_MAX_POINTS` in flight_vis).
const int gpxXmlMaxPoints = 200000;

/// Nesting limit. Deeper documents are rejected without walking the rest.
const int gpxXmlMaxDepth = 64;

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

/// Result of a pull-parse. [points] is empty when [failure] is set.
class GpxScan {
  const GpxScan({
    required this.points,
    this.failure,
    this.rootLocalName,
    this.aircraftId,
    this.trackName,
    this.metadataTimeMs,
    this.sawTimedPoint = false,
  });

  final GpxScanFailure? failure;
  final String? rootLocalName;
  final List<GpxScannedPoint> points;
  final String? aircraftId;
  final String? trackName;
  final int? metadataTimeMs;
  final bool sawTimedPoint;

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
/// at [gpxXmlMaxPoints], or at [maxBytes] of UTF-8 input.
///
/// Comments and CDATA are not markup: a `<!DOCTYPE` hidden in either is not
/// a [XmlDoctypeEvent]. The parser's own DOCTYPE event is, for any case the
/// parser accepts. A DOCTYPE the parser rejects as malformed XML fails as
/// [GpxScanFailure.notXml]. Entities are not resolved beyond the XML
/// predefined set, and a DOCTYPE aborts the scan before the body is read.
GpxScan scanGpxXml(String xml, {int? maxBytes}) {
  final limit = maxBytes ?? GpxImportLimits.maxBytes;
  if (utf8.encode(xml).length > limit) {
    return const GpxScan(points: [], failure: GpxScanFailure.oversize);
  }
  final points = <GpxScannedPoint>[];
  final stack = <_Open>[];
  String? root;
  String? aircraftId;
  String? trackName;
  int? metadataTimeMs;
  var sawTimedPoint = false;
  var sawRoot = false;

  try {
    for (final event in parseEvents(xml, validateNesting: true)) {
      if (event is XmlDoctypeEvent) {
        return const GpxScan(points: [], failure: GpxScanFailure.doctype);
      }
      if (event is XmlTextEvent || event is XmlCDATAEvent) {
        final text =
            event is XmlTextEvent
                ? event.value
                : (event as XmlCDATAEvent).value;
        final top = stack.isEmpty ? null : stack.last;
        top?.text.write(text);
        continue;
      }
      if (event is XmlStartElementEvent) {
        if (stack.isEmpty && sawRoot) {
          return const GpxScan(points: [], failure: GpxScanFailure.notXml);
        }
        if (stack.length + 1 > gpxXmlMaxDepth) {
          return const GpxScan(points: [], failure: GpxScanFailure.tooDeep);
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
          _finish(
            open,
            points,
            (id) => aircraftId ??= id,
            (name) {
              trackName ??= name;
            },
            (time, fromMetadata) {
              if (fromMetadata) metadataTimeMs ??= time;
              if (!fromMetadata && time != null) sawTimedPoint = true;
            },
          );
          if (points.length > gpxXmlMaxPoints) {
            return const GpxScan(
              points: [],
              failure: GpxScanFailure.tooManyPoints,
            );
          }
        } else {
          stack.add(open);
        }
        continue;
      }
      if (event is XmlEndElementEvent) {
        if (stack.isEmpty || stack.last.local != event.localName) {
          return const GpxScan(points: [], failure: GpxScanFailure.notXml);
        }
        final open = stack.removeLast();
        _finish(
          open,
          points,
          (id) => aircraftId ??= id,
          (name) {
            trackName ??= name;
          },
          (time, fromMetadata) {
            if (fromMetadata) metadataTimeMs ??= time;
            if (!fromMetadata && time != null) sawTimedPoint = true;
          },
        );
        if (points.length > gpxXmlMaxPoints) {
          return const GpxScan(
            points: [],
            failure: GpxScanFailure.tooManyPoints,
          );
        }
      }
    }
  } on XmlParserException {
    return const GpxScan(points: [], failure: GpxScanFailure.notXml);
  } on XmlTagException {
    return const GpxScan(points: [], failure: GpxScanFailure.notXml);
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
  );
}

void _finish(
  _Open open,
  List<GpxScannedPoint> points,
  void Function(String id) aircraft,
  void Function(String name) trackName,
  void Function(int? time, bool fromMetadata) timeSeen,
) {
  final text = open.text.toString().trim();
  if (open.capture == 'aircraftId' && text.isNotEmpty) aircraft(text);
  if (open.capture == 'name' && text.isNotEmpty) trackName(text);
  if (open.capture == 'ele') {
    final parent = open.parent;
    if (parent != null && parent.isPoint) {
      if (text.isEmpty) return;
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
      timeSeen(parsed, true);
    }
    final parent = open.parent;
    if (parent != null && parent.isPoint) {
      if (parsed != null) {
        parent.timeMs ??= parsed;
        timeSeen(parsed, false);
      }
    }
  }
  if (open.isPoint && !open.skipPoint && !open.badEle) {
    points.add(
      GpxScannedPoint(
        latitude: open.lat,
        longitude: open.lon,
        altitudeMeters: open.ele,
        timeMs: open.timeMs,
      ),
    );
  }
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
