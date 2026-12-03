import 'dart:convert';

import 'gpx_import_limits.dart';
import 'gpx_xml_scan.dart';
import 'off_ui.dart';

/// Why a picked file was rejected before upload.
enum GpxCheckFailure { notXml, wrongRoot, noPoints, oversize }

/// Bounded GPX check: UTF-8 XML, `<gpx>` root, and at least one `trkpt` or
/// `rtept`. Does not resolve entities or fetch external DTDs. A DOCTYPE is
/// the parser's doctype event (comments and CDATA do not count). End tags
/// must name the element they close.
abstract final class GpxDocumentCheck {
  static const int maxDepth = gpxXmlMaxDepth;

  /// Same rules as [validate], on a background isolate.
  static Future<GpxCheckFailure?> validateAwayFromUi(
    List<int> bytes, {
    int? maxBytes,
  }) {
    return runOffUi(() => validate(bytes, maxBytes: maxBytes));
  }

  static GpxCheckFailure? validate(List<int> bytes, {int? maxBytes}) {
    final limit = maxBytes ?? GpxImportLimits.maxBytes;
    if (bytes.length > limit) return GpxCheckFailure.oversize;
    if (bytes.isEmpty) return GpxCheckFailure.notXml;
    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      return GpxCheckFailure.notXml;
    }
    return _scan(text);
  }

  static GpxCheckFailure? _scan(String s) {
    final scan = scanGpxXml(s);
    switch (scan.failure) {
      case GpxScanFailure.oversize:
      case GpxScanFailure.tooManyPoints:
        return GpxCheckFailure.oversize;
      case GpxScanFailure.doctype:
      case GpxScanFailure.notXml:
      case GpxScanFailure.tooDeep:
        return GpxCheckFailure.notXml;
      case null:
        break;
    }
    if (scan.rootLocalName != 'gpx') return GpxCheckFailure.wrongRoot;
    if (scan.points.isEmpty) return GpxCheckFailure.noPoints;
    return null;
  }
}
