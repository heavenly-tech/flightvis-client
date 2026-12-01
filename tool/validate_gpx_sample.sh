#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SAMPLE="$ROOT/test/fixtures/sample_flight.gpx"
XSD="$ROOT/test/fixtures/gpx.xsd"
mkdir -p "$(dirname "$SAMPLE")" "$(dirname "$XSD")"
if [[ ! -f "$XSD" ]]; then
  curl -fsSL https://www.topografix.com/gpx/1/1/gpx.xsd -o "$XSD"
fi
dart run - <<'DART' >"$SAMPLE"
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/storage/gpx_flight_codec.dart';

void main() {
  final flight = LocalFlight(
    id: 'sample_1',
    flightUuid: '11111111-1111-4111-8111-111111111111',
    startedAtMs: 1_700_000_000_000,
    endedAtMs: 1_700_000_060_000,
    tail: 'CC-SYN',
    cloudSyncState: LocalFlightCloudSyncState.localOnly,
    fixes: const [
      LocalFix(timeMs: 1_700_000_001_000, latitude: -33.45, longitude: -70.66, altitude: 900),
    ],
  );
  print(GpxFlightCodec.encode(flight));
}
DART
if command -v xmllint >/dev/null 2>&1; then
  xmllint --noout --schema "$XSD" "$SAMPLE"
  echo "GPX 1.1 schema validation: OK"
else
  echo "xmllint not installed; skipped XSD validation (sample at $SAMPLE)"
fi