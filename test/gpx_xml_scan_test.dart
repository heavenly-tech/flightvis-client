import 'dart:async';
import 'dart:convert';

import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/map/globe_bridge.dart';
import 'package:flight_vis/services/gpx_document_check.dart';
import 'package:flight_vis/services/gpx_import_limits.dart';
import 'package:flight_vis/services/gpx_xml_scan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('attribute reader accepts both quotes and ignores a name suffix', () {
    expect(gpxAttrDouble('lat="-33.45" lon="-70.66"', 'lat'), -33.45);
    expect(gpxAttrDouble("lat='-33.45' lon='-70.66'", 'lat'), -33.45);
    expect(gpxAttrDouble('xlat="99" lat="-33.45"', 'lat'), -33.45);
    expect(gpxAttrDouble('lon="1"', 'lat'), isNull);
    expect(gpxAttrDouble('lat="NaN"', 'lat'), isNull);
    expect(gpxAttrDouble('lat="Infinity"', 'lat'), isNull);
  });

  test('production globe throttle is not zero', () {
    expect(globeBridgeThrottleInterval, greaterThan(Duration.zero));
    expect(globeBridgeThrottleInterval, const Duration(seconds: 1));
  });

  test('end tags must match, and comments or CDATA cannot hide a point', () {
    expect(
      GpxDocumentCheck.validate(
        utf8.encode('<gpx><trkpt lat="0" lon="0"></rtept></gpx>'),
      ),
      GpxCheckFailure.notXml,
    );
    expect(
      GpxDocumentCheck.validate(
        utf8.encode('<gpx><trkpt lat="0" lon="0"></trkpt></gpx>'),
      ),
      isNull,
    );
    expect(
      GpxDocumentCheck.validate(
        utf8.encode('<gpx><!-- <trkpt lat="1" lon="2"/> --></gpx>'),
      ),
      GpxCheckFailure.noPoints,
    );
    expect(
      GpxDocumentCheck.validate(
        utf8.encode('<gpx><![CDATA[<trkpt lat="1" lon="2"/>]]></gpx>'),
      ),
      GpxCheckFailure.noPoints,
    );
  });

  test('DOCTYPE is a parser event, including case, comments, and CDATA', () {
    const point = '<gpx><trkpt lat="0" lon="0"/></gpx>';
    expect(scanGpxXml('<!DOCTYPE gpx>$point').failure, GpxScanFailure.doctype);
    expect(scanGpxXml('<!doctype gpx>$point').failure, isNotNull);
    expect(scanGpxXml('<!DocType gpx>$point').failure, isNotNull);
    expect(
      scanGpxXml('<!-- <!DOCTYPE gpx> --><!DOCTYPE gpx>$point').failure,
      GpxScanFailure.doctype,
    );
    expect(
      scanGpxXml(
        '<gpx><!-- <!DOCTYPE gpx> --><trkpt lat="0" lon="0"/></gpx>',
      ).failure,
      isNull,
    );
    expect(
      scanGpxXml(
        '<gpx><![CDATA[<!DOCTYPE gpx [<!ENTITY x "y">]>]]>'
        '<trkpt lat="0" lon="0"/></gpx>',
      ).failure,
      isNull,
    );
    expect(
      scanGpxXml(
        '<!DOCTYPE gpx [<!ENTITY x "y">]><gpx><trkpt lat="0" lon="0"/></gpx>',
      ).failure,
      GpxScanFailure.doctype,
    );
  });

  test(
    'non-finite and out-of-range coordinates and elevation are dropped',
    () async {
      const xml = '''
<gpx>
  <trkpt lat="NaN" lon="0"/>
  <trkpt lat="0" lon="Infinity"/>
  <trkpt lat="91" lon="0"/>
  <trkpt lat="0" lon="181"/>
  <trkpt lat="0" lon="0"><ele>NaN</ele></trkpt>
  <trkpt lat="0" lon="0"><ele>20001</ele></trkpt>
  <trkpt lat="0" lon="0"><ele>-1001</ele></trkpt>
  <trkpt lat="-33.45" lon="-70.66"><ele>20000</ele></trkpt>
  <trkpt lat="-33.46" lon="-70.67"><ele>-1000</ele></trkpt>
</gpx>
''';
      final track = await FlightReplayTrack.fromGpxXml(xml);
      expect(track, isNotNull);
      expect(track!.samples, hasLength(2));
      expect(track.samples.first.altitudeMeters, 20000);
      expect(track.samples.last.altitudeMeters, -1000);
      expect(gpxMinElevationMeters, -1000);
      expect(gpxMaxElevationMeters, 20000);
    },
  );

  test(
    'single quotes and a suffixed attribute name still yield the point',
    () async {
      const xml = '''
<gpx><trkpt xlat="99" lat='-33.45' lon='-70.66'/></gpx>
''';
      final track = await FlightReplayTrack.fromGpxXml(xml);
      expect(track, isNotNull);
      expect(track!.samples.single.latitude, -33.45);
      expect(track.samples.single.longitude, -70.66);
    },
  );

  test('10 MiB and 200000 points are the caps', () {
    expect(GpxImportLimits.maxBytes, 10 * 1024 * 1024);
    expect(gpxXmlMaxPoints, 200000);
    final over = paddedPastCap(GpxImportLimits.maxBytes + 1);
    expect(scanGpxXml(over).failure, GpxScanFailure.oversize);
    expect(
      scanGpxXml(_points(gpxXmlMaxPoints + 1)).failure,
      GpxScanFailure.tooManyPoints,
    );
    expect(scanGpxXml(_points(2)).failure, isNull);
  });

  test('a deep document past the depth cap is rejected', () {
    final buf = StringBuffer('<gpx>');
    for (var i = 0; i < gpxXmlMaxDepth; i++) {
      buf.write('<n$i>');
    }
    buf.write('<trkpt lat="0" lon="0"/>');
    for (var i = gpxXmlMaxDepth - 1; i >= 0; i--) {
      buf.write('</n$i>');
    }
    buf.write('</gpx>');
    expect(scanGpxXml(buf.toString()).failure, GpxScanFailure.tooDeep);
  });

  testWidgets('10 MiB pathological GPX parses off the UI isolate', (
    tester,
  ) async {
    final xml = _pathological();
    final bytes = utf8.encode(xml).length;
    expect(bytes, greaterThan(8 * 1024 * 1024));
    expect(bytes, lessThanOrEqualTo(GpxImportLimits.maxBytes));

    final gaps = <int>[];
    late final FlightReplayTrack? track;
    late final int totalMs;
    late final int scanMs;
    await tester.runAsync(() async {
      final scanClock = Stopwatch()..start();
      final scan = scanGpxXml(xml);
      scanMs = scanClock.elapsedMilliseconds;
      expect(scan.failure, isNull);
      final clock = Stopwatch()..start();
      var last = 0;
      final timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
        final now = clock.elapsedMilliseconds;
        gaps.add(now - last);
        last = now;
      });
      track = await FlightReplayTrack.fromGpxXml(xml);
      totalMs = clock.elapsedMilliseconds;
      timer.cancel();
    });
    final maxGapMs = gaps.fold<int>(0, (max, gap) => gap > max ? gap : max);
    // Budget: 15s. A blocked UI isolate would record one multi-second gap
    // and almost no 16 ms ticks during the parse.
    // ignore: avoid_print
    print(
      'GPX_PERF bytes=$bytes scanMs=$scanMs totalMs=$totalMs '
      'maxGapMs=$maxGapMs ticks=${gaps.length} points=${track?.samples.length}',
    );
    expect(track, isNotNull);
    expect(track!.samples.length, greaterThan(1000));
    expect(totalMs, lessThan(15000));
    expect(gaps.length, greaterThan(2));
    expect(maxGapMs, lessThan(2000));
  }, timeout: const Timeout(Duration(minutes: 2)));
}

String _points(int count) {
  final buf = StringBuffer('<gpx>');
  for (var i = 0; i < count; i++) {
    buf.write('<trkpt lat="0" lon="0"/>');
  }
  buf.write('</gpx>');
  return buf.toString();
}

String paddedPastCap(int length) {
  return ' ${'x' * length}';
}

String _pathological() {
  // ~10 MiB: a long comment, a large attribute, deep-but-legal nesting, and
  // many tiny points. The comment and attribute dominate the byte count so
  // the point list stays well under the 200000 cap.
  final buf = StringBuffer('<?xml version="1.0"?><gpx version="1.1" note="');
  buf.write('n' * (512 * 1024));
  buf.write('">');
  buf.write('<!--');
  buf.write('c' * (8 * 1024 * 1024));
  buf.write('-->');
  for (var i = 0; i < 40; i++) {
    buf.write('<w$i>');
  }
  buf.write('<trk><trkseg>');
  const point = '<trkpt lat="0.1" lon="0.1"/>';
  for (var i = 0; i < 8000; i++) {
    buf.write(point);
  }
  buf.write('</trkseg></trk>');
  for (var i = 39; i >= 0; i--) {
    buf.write('</w$i>');
  }
  buf.write('</gpx>');
  return buf.toString();
}
