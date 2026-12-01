import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/models/local_flight.dart';

String testFlightUuid(String suffix) =>
    '00000000-0000-4000-8000-${suffix.padLeft(12, '0')}';

LocalFlight sampleLocalFlight(
  String id,
  String tail,
  int startMs, {
  String? flightUuid,
  List<LocalFix> fixes = const [
    LocalFix(timeMs: 1000, latitude: -33.45, longitude: -70.55),
  ],
}) =>
    LocalFlight(
      id: id,
      flightUuid: flightUuid ?? testFlightUuid(id.hashCode.abs().toString()),
      startedAtMs: startMs,
      endedAtMs: startMs + 120_000,
      tail: tail,
      fixes: fixes,
    );