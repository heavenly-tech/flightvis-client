import 'dart:io';

import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/storage/gpx_flight_codec.dart';

void main() {
  final xml = GpxFlightCodec.encode(
    LocalFlight(
      id: 'sample_1',
      flightUuid: '11111111-1111-4111-8111-111111111111',
      startedAtMs: 1_700_000_000_000,
      endedAtMs: 1_700_000_060_000,
      tail: 'CC-SYN',
      cloudSyncState: LocalFlightCloudSyncState.localOnly,
      fixes: const [
        LocalFix(
          timeMs: 1_700_000_001_000,
          latitude: -33.45,
          longitude: -70.66,
          altitude: 900,
        ),
      ],
    ),
  );
  final out = File('test/fixtures/sample_flight.gpx');
  out.parent.createSync(recursive: true);
  out.writeAsStringSync(xml);
  stdout.writeln('Wrote ${out.path} (${xml.length} bytes)');
}