import '../api/distress_types.dart';
import '../map/own_trail_buffer.dart';
import 'distress_fix_buffer.dart';
import 'distress_registration.dart';

/// Server distress track rows are always four values: t, lat, lon, altM (null ok).
List<List<Object?>> distressTrackRowsFromFixes(Iterable<LocalFix> fixes) {
  return [
    for (final f in fixes)
      [
        f.timeMs,
        f.latitude,
        f.longitude,
        f.altitude != null && f.altitude!.isFinite ? f.altitude : null,
      ],
  ];
}

DistressFixPayload distressFixFromLocal(LocalFix fix) {
  return DistressFixPayload(
    t: fix.timeMs,
    lat: fix.latitude,
    lon: fix.longitude,
    altM: fix.altitude != null && fix.altitude!.isFinite ? fix.altitude : null,
    speedKt: fix.speed != null && fix.speed!.isFinite ? fix.speed : null,
    courseDeg: fix.bearing != null && fix.bearing!.isFinite ? fix.bearing : null,
  );
}

/// Last known valid fix required on every raise/update/cancel (server contract).
DistressFixPayload? distressFixFromBuffer(DistressFixBuffer buffer) {
  final fix = buffer.latestValidFix();
  if (fix == null) return null;
  return distressFixFromLocal(fix);
}

Map<String, String>? distressAircraftMap({
  String? registration,
  String? aircraftType,
}) {
  final reg = normalizeDistressRegistration(registration);
  if (reg == null) return null;
  final type = aircraftType?.trim();
  return {
    'registration': reg,
    if (type != null && type.isNotEmpty) 'type': type,
  };
}