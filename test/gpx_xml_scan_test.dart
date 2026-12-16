import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flight_vis/l10n/app_localizations_es.dart';
import 'package:flight_vis/map/flight_replay_track.dart';
import 'package:flight_vis/map/globe_bridge.dart';
import 'package:flight_vis/services/gpx_document_check.dart';
import 'package:flight_vis/services/gpx_import_limits.dart';
import 'package:flight_vis/services/gpx_import_messages.dart';
import 'package:flight_vis/services/gpx_xml_scan.dart';
import 'package:flight_vis/storage/imported_gpx_parse.dart';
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

  test('50 MiB and 500000 points are the caps', () {
    expect(GpxImportLimits.maxBytes, 50 * 1024 * 1024);
    expect(GpxImportLimits.maxBytes, 52428800);
    expect(gpxXmlMaxPoints, 500000);
    expect(gpxXmlMaxPoints, greaterThanOrEqualTo(400000));
    expect(gpxXmlMaxDepth, 64);
    expect(gpxXmlMaxAttributeChars, 512 * 1024);
    expect(gpxXmlMaxTextChars, 8 * 1024 * 1024);
    expect(gpxXmlMaxNameChars, 256);
    expect(gpxXmlMaxPiTargetChars, 256);
    expect(gpxXmlMaxAttributes, 64);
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

  test('a multibyte UTF-8 name decodes as one string', () {
    const boundary = 256 * 1024;
    const prefix = '<gpx><name>';
    final pad = boundary - prefix.length - 1;
    final xml = '$prefix${'a' * pad}ñ</name><trkpt lat="1" lon="2"/></gpx>';
    final bytes = utf8.encode(xml);
    expect(bytes[boundary - 1], 0xC3);
    expect(bytes[boundary], 0xB1);
    final scan = scanGpxXmlBytes(bytes);
    expect(scan.failure, isNull);
    expect(scan.trackName, contains('ñ'));
    expect(scan.points, hasLength(1));
  });

  test('a node past the attribute or text cap is rejected', () {
    final attribute = 'n' * (gpxXmlMaxAttributeChars + 1);
    expect(
      scanGpxXml('<gpx note="$attribute"><trkpt lat="0" lon="0"/></gpx>')
          .failure,
      GpxScanFailure.notXml,
    );
    final text = 'c' * (gpxXmlMaxTextChars + 1);
    expect(
      scanGpxXml('<gpx><!--$text--><trkpt lat="0" lon="0"/></gpx>').failure,
      GpxScanFailure.notXml,
    );
    expect(
      scanGpxXml(
        '<gpx><!--${'c' * gpxXmlMaxTextChars}--><trkpt lat="0" lon="0"/></gpx>',
      ).failure,
      isNull,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('an 8 MiB text node is rejected at import and on open', () {
    final text = 't' * (gpxXmlMaxTextChars + 1);
    final bytes = utf8.encode(
      '<gpx><name>$text</name><trkpt lat="0" lon="0"/></gpx>',
    );
    expect(bytes.length, lessThanOrEqualTo(GpxImportLimits.maxBytes));
    final clock = Stopwatch()..start();
    expect(GpxDocumentCheck.validate(bytes), GpxCheckFailure.notXml);
    expect(importedTrackFromGpxBytes(bytes), isNull);
    final elapsedMs = clock.elapsedMilliseconds;
    // ignore: avoid_print
    print('GPX_HOSTILE textNode ms=$elapsedMs');
    expect(elapsedMs, lessThan(3000));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('hostile tokens are rejected within a few seconds', () {
    const huge = 24 * 1024 * 1024;
    final filler = 'a' * huge;
    final cases = <String, String>{
      'elementName': '<$filler>',
      'attributeName': '<gpx $filler="1"/>',
      'piTarget': '<?$filler?>',
      'doctype': '<!DOCTYPE $filler>',
      'unterminatedName': '<$filler',
      'unterminatedValue': '<gpx note="$filler',
    };
    cases.forEach((label, xml) {
      final bytes = utf8.encode(xml);
      expect(bytes.length, lessThanOrEqualTo(GpxImportLimits.maxBytes));
      final clock = Stopwatch()..start();
      final failure = scanGpxXml(xml).failure;
      final stringMs = clock.elapsedMilliseconds;
      clock
        ..reset()
        ..start();
      final bytesFailure = scanGpxXmlBytes(bytes).failure;
      final bytesMs = clock.elapsedMilliseconds;
      // ignore: avoid_print
      print(
        'GPX_HOSTILE $label stringMs=$stringMs bytesMs=$bytesMs '
        'failure=$failure bytesFailure=$bytesFailure',
      );
      final expected = label == 'doctype'
          ? GpxScanFailure.doctype
          : GpxScanFailure.notXml;
      expect(failure, expected);
      expect(bytesFailure, expected);
      expect(stringMs, lessThan(3000));
      expect(bytesMs, lessThan(3000));
    });

    final many = StringBuffer('<gpx');
    for (var i = 0; i < gpxXmlMaxAttributes + 1; i++) {
      many.write(' a$i="1"');
    }
    many.write('><trkpt lat="0" lon="0"/></gpx>');
    final manyClock = Stopwatch()..start();
    expect(scanGpxXml(many.toString()).failure, GpxScanFailure.notXml);
    final manyMs = manyClock.elapsedMilliseconds;
    // ignore: avoid_print
    print('GPX_HOSTILE manyAttributes ms=$manyMs');
    expect(manyMs, lessThan(3000));

    final exactName = '<${'n' * gpxXmlMaxNameChars}/>';
    expect(scanGpxXml(exactName).failure, isNull);
    expect(
      scanGpxXml('<${'n' * (gpxXmlMaxNameChars + 1)}/>').failure,
      GpxScanFailure.notXml,
    );
    final exactAttrs = StringBuffer('<gpx');
    for (var i = 0; i < gpxXmlMaxAttributes; i++) {
      exactAttrs.write(' a$i="1"');
    }
    exactAttrs.write('><trkpt lat="0" lon="0"/></gpx>');
    expect(scanGpxXml(exactAttrs.toString()).failure, isNull);
    final exactPi =
        '<?${'p' * gpxXmlMaxPiTargetChars}?><gpx><trkpt lat="0" lon="0"/></gpx>';
    expect(scanGpxXml(exactPi).failure, isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a synthetic flight above 25 MiB and at or under 50 MiB parses', () {
    const points = 250000;
    final bytes = _longFlight(points);
    expect(bytes.length, greaterThan(25 * 1024 * 1024));
    expect(bytes.length, lessThanOrEqualTo(GpxImportLimits.maxBytes));
    expect(GpxDocumentCheck.validate(bytes), isNull);
    final track = importedTrackFromGpxBytes(bytes);
    expect(track, isNotNull);
    expect(track!.fixes, hasLength(points));
    expect(track.fixes.first.latitude, closeTo(-33.45, 0.001));
    expect(track.fixes.last.latitude, isNot(track.fixes.first.latitude));
    final over = Uint8List(GpxImportLimits.maxBytes + 1);
    expect(GpxDocumentCheck.validate(over), GpxCheckFailure.oversize);
    expect(
      gpxImportMessageForCheck(AppLocalizationsEs(), GpxCheckFailure.oversize),
      'El archivo es demasiado grande (máx. 50 MB)',
    );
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

/// Points at 5 Hz with ele, time, speed, and course.
///
/// Built in the test. Not a committed fixture. A 250_000-point log is above
/// the old 25 MiB cap and at or under 50 MiB.
List<int> _longFlight(int count) {
  final buf = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8"?>')
    ..write('<gpx version="1.1" creator="flightvis-test">')
    ..write('<trk><name>SYNTH</name><trkseg>');
  for (var i = 0; i < count; i++) {
    final totalSeconds = (i * 200) ~/ 1000;
    final millis = (i * 200) % 1000;
    final hour = 12 + totalSeconds ~/ 3600;
    final minute = (totalSeconds ~/ 60) % 60;
    final second = totalSeconds % 60;
    final lat = (-33.45 + (i % 5000) / 100000).toStringAsFixed(5);
    final lon = (-70.66 + (i % 5000) / 100000).toStringAsFixed(5);
    buf.write(
      '<trkpt lat="$lat" lon="$lon">'
      '<ele>120.5</ele>'
      '<time>2024-06-01T${_two(hour)}:${_two(minute)}:${_two(second)}.'
      '${_three(millis)}Z</time>'
      '<extensions><speed>12.5</speed><course>180</course></extensions>'
      '</trkpt>',
    );
  }
  buf.write('</trkseg></trk></gpx>');
  return utf8.encode(buf.toString());
}

String _two(int value) => value.toString().padLeft(2, '0');

String _three(int value) => value.toString().padLeft(3, '0');

String _pathological() {
  // ~10 MiB: a long comment, a large attribute, deep-but-legal nesting, and
  // many tiny points. The comment and attribute dominate the byte count so
  // the point list stays well under the 500000 cap.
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
