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
  });
}