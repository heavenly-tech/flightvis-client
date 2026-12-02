import 'dart:io';

import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/storage/gpx_flight_codec.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/sample_local_flight.dart';

void main() {
  group('GpxFlightCodec', () {
    test('round-trip preserves points, elevation, speed, extensions', () {
      final flight = LocalFlight(
        id: 'local_1',
        flightUuid: '11111111-1111-4111-8111-111111111111',
        startedAtMs: 1_700_000_000_000,
        endedAtMs: 1_700_000_600_000,
        tail: 'CC-ABC',
        boundAccountBucket: 'acct_test',
        cloudSyncState: LocalFlightCloudSyncState.pending,
        fixes: [
          LocalFix(
            timeMs: 1_700_000_001_000,
            latitude: -33.4567890123,
            longitude: -70.6543210987,
            altitude: 920.5,
            speed: 12.3,
            bearing: 45.0,
          ),
        ],
      );
      final xml = GpxFlightCodec.encode(flight, accountBucket: 'acct_test');
      final decoded = GpxFlightCodec.decode(xml).flight!;
      expect(decoded.fixes.length, 1);
      expect(decoded.fixes[0].latitude, -33.4567890123);
      expect(decoded.fixes[0].longitude, -70.6543210987);
      expect(decoded.fixes[0].altitude, 920.5);
      expect(decoded.fixes[0].speed, 12.3);
      expect(decoded.fixes[0].bearing, 45.0);
      expect(decoded.flightUuid, flight.flightUuid);
      expect(decoded.boundAccountBucket, 'acct_test');
    });

    test('human trk name and fv:aircraftId extension', () {
      final flight = sampleLocalFlight('n1', 'CC-ZZ', 1_700_000_000_000);
      final xml = GpxFlightCodec.encode(flight);
      expect(xml, contains('<name>Vuelo '));
      expect(xml, isNot(contains('<name>local_')));
      expect(xml, contains('<fv:aircraftId>CC-ZZ</fv:aircraftId>'));
      final noTail = GpxFlightCodec.encode(
        LocalFlight(
          id: 'n2',
          flightUuid: '33333333-3333-4333-8333-333333333333',
          startedAtMs: 1_700_000_000_000,
          endedAtMs: 1_700_000_600_000,
          fixes: const [
            LocalFix(timeMs: 1_700_000_001_000, latitude: -33.0, longitude: -70.0),
          ],
        ),
      );
      expect(noTail, isNot(contains('<fv:aircraftId>')));
    });

    test('coordinates avoid scientific notation', () {
      final flight = LocalFlight(
        id: 'local_sci',
        flightUuid: '22222222-2222-4222-8222-222222222222',
        startedAtMs: 1_700_000_000_000,
        endedAtMs: 1_700_000_001_000,
        fixes: [
          LocalFix(
            timeMs: 1_700_000_000_500,
            latitude: -33.4567890123,
            longitude: -70.0000001,
            altitude: 1e-5,
            speed: 0.0000001,
            bearing: 359.9999999,
          ),
        ],
      );
      final xml = GpxFlightCodec.encode(flight);
      expect(xml, isNot(contains('E')));
      expect(xml, isNot(contains('e+')));
      expect(xml, isNot(contains('e-')));
      final decoded = GpxFlightCodec.decode(xml).flight!;
      expect(decoded.fixes.single.latitude, flight.fixes.single.latitude);
      expect(decoded.fixes.single.longitude, flight.fixes.single.longitude);
      expect(decoded.fixes.single.altitude, flight.fixes.single.altitude);
      expect(decoded.fixes.single.speed, flight.fixes.single.speed);
      expect(decoded.fixes.single.bearing, flight.fixes.single.bearing);
    });

    test('awkward doubles round-trip bit-exact through GPX', () {
      const awkwardPairs = <List<double>>[
        [-33.4567890123, -70.6543210987],
        [-0.0000001, 0.0000001],
        [33.123456789012345, -179.99999999999999],
        [1.0000000000000002, -70.0000001],
        [-33.999999999999995, 70.12345678901234],
      ];
      for (var i = 0; i < awkwardPairs.length; i++) {
        final lat = awkwardPairs[i][0];
        final lon = awkwardPairs[i][1];
        final flight = LocalFlight(
          id: 'awk_$i',
          flightUuid: 'aaaaaaaa-aaaa-4aaa-8aaa-${i.toString().padLeft(12, '0')}',
          startedAtMs: 1_700_000_000_000,
          endedAtMs: 1_700_000_001_000,
          fixes: [
            LocalFix(timeMs: 1_700_000_000_500, latitude: lat, longitude: lon),
          ],
        );
        final decoded = GpxFlightCodec.decode(GpxFlightCodec.encode(flight)).flight!;
        expect(decoded.fixes.single.latitude, lat, reason: 'lat index $i');
        expect(decoded.fixes.single.longitude, lon, reason: 'lon index $i');
      }
    });

    test('local GPX keeps every fix beyond cloud import cap', () {
      const count = 20_001;
      final fixes = List<LocalFix>.generate(
        count,
        (i) => LocalFix(
          timeMs: 1_000_000_000 + i,
          latitude: -33.0 + i * 1e-9,
          longitude: -70.0 - i * 1e-9,
        ),
      );
      final flight = LocalFlight(
        id: 'mega',
        flightUuid: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
        startedAtMs: fixes.first.timeMs,
        endedAtMs: fixes.last.timeMs,
        fixes: fixes,
      );
      final decoded =
          GpxFlightCodec.decode(GpxFlightCodec.encode(flight)).flight!;
      expect(decoded.fixes.length, count);
      expect(decoded.fixes.first.timeMs, fixes.first.timeMs);
      expect(decoded.fixes.first.latitude, fixes.first.latitude);
      expect(decoded.fixes.first.longitude, fixes.first.longitude);
    });

  test('cloud import payload decimates but keeps first and last fix', () {
      const count = 20_001;
      final fixes = List<LocalFix>.generate(
        count,
        (i) => LocalFix(
          timeMs: 1_000_000_000 + i,
          latitude: -33.0,
          longitude: -70.0,
        ),
      );
      final flight = LocalFlight(
        id: 'import_cap',
        flightUuid: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
        startedAtMs: fixes.first.timeMs,
        endedAtMs: fixes.last.timeMs,
        fixes: fixes,
      );
      final importXml = GpxFlightCodec.encode(
        flight,
        maxTrackPoints: LocalFlight.maxCloudImportTrackPoints,
      );
      final decoded = GpxFlightCodec.decode(importXml).flight!;
      expect(decoded.fixes.length, LocalFlight.maxCloudImportTrackPoints);
      expect(decoded.fixes.first.timeMs, fixes.first.timeMs);
      expect(decoded.fixes.last.timeMs, fixes.last.timeMs);
    });

    test('truncated file recovers complete trkpt elements', () {
      final full = GpxFlightCodec.encode(
        sampleLocalFlight('t1', 'CC-X', 1000),
      );
      final cut = full.substring(0, full.length - 80);
      final parsed = GpxFlightCodec.decode(cut, tolerantTruncation: true);
      expect(parsed.truncatedRecovery, isTrue);
      expect(parsed.recoveredPointCount, greaterThanOrEqualTo(0));
    });
  });

  group('FileLocalFlightStore GPX', () {
    test('atomic write leaves no .tmp at final path', () async {
      final tempDir = await Directory.systemTemp.createTemp('fv_gpx_atomic_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final store = FileLocalFlightStore(directoryProvider: () async => tempDir);
      final flight = sampleLocalFlight('atomic_1', 'CC-AT', 5000);
      await store.save(flight);
      final root = Directory(
        '${tempDir.path}${Platform.pathSeparator}local_flights${Platform.pathSeparator}guest',
      );
      final files = await root
          .list()
          .where((e) => e is File)
          .map((e) => e.path)
          .toList();
      expect(files.any((p) => p.endsWith('.tmp')), isFalse);
      expect(files.any((p) => p.endsWith('.gpx')), isTrue);
    });

    test('persists more than 20k fixes with first point intact', () async {
      const count = 20_001;
      final fixes = List<LocalFix>.generate(
        count,
        (i) => LocalFix(
          timeMs: 1_000_000_000 + i,
          latitude: -33.4567890123 + i * 1e-12,
          longitude: -70.6543210987,
        ),
      );
      final flight = LocalFlight(
        id: 'disk_big',
        flightUuid: 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
        startedAtMs: fixes.first.timeMs,
        endedAtMs: fixes.last.timeMs,
        fixes: fixes,
      );
      final tempDir = await Directory.systemTemp.createTemp('fv_gpx_big_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final store = FileLocalFlightStore(directoryProvider: () async => tempDir);
      await store.save(flight);
      final loaded = await store.getFlight('disk_big');
      expect(loaded?.fixes.length, count);
      expect(loaded?.fixes.first.timeMs, fixes.first.timeMs);
      expect(loaded?.fixes.first.latitude, fixes.first.latitude);
    });
  });
}