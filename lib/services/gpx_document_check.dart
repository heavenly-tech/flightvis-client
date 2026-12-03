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
    if (bytes.isEmpty) return GpxCheckFailure.notXml;
    // Count points without keeping them. A 25 MiB track is not copied into
    // a String, and the check does not allocate a point object per fix.
    final scan = scanGpxXmlBytes(
      bytes,
      maxBytes: maxBytes,
      retainPoints: false,
    );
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
    if (scan.pointCount == 0) return GpxCheckFailure.noPoints;
    return null;
  }
}
