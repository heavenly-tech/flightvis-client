import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/api/distress_types.dart';
import 'package:flight_vis/models/emergency_numbers.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/services/distress_payload.dart';
import 'package:flight_vis/services/distress_registration.dart';

/// Matches `DistressBody` / `DistressAircraftBody` in
/// heavenly-tech/flight_vis `server-rs/src/club/distress_routes.rs`
/// (branch cursor/distress-alerts-e409): nested `aircraft.registration` and
/// `aircraft.type`, not top-level aircraftRegistration / aircraftTypeCode.
const _distressRequestTopLevelKeys = {
  'action',
  'alertUuid',
  'clubId',
  'flightId',
  'aircraft',
  'fix',
  'track',
  'batteryPct',
  'appVersion',
  'message',
};

const _distressAircraftKeys = {'registration', 'type'};

const _distressFixKeys = {'t', 'lat', 'lon', 'altM', 'speedKt', 'courseDeg'};

void main() {
  test('raise/update/cancel JSON always includes fix object', () {
    final fix = DistressFixPayload(t: 1, lat: -33.0, lon: -70.0);
    for (final action in DistressAction.values) {
      final body = DistressRequestBody(
        action: action,
        alertUuid: '550e8400-e29b-41d4-a716-446655440000',
        fix: fix,
        appVersion: '1.7.0+10',
      );
      final json = body.toJson();
      expect(json.containsKey('fix'), isTrue);
      expect(json['fix'], isMap);
    }
  });

  test('track rows are four values with null altitude when unknown', () {
    final rows = distressTrackRowsFromFixes([
      const LocalFix(timeMs: 1, latitude: 1, longitude: 2),
      const LocalFix(
        timeMs: 2,
        latitude: 3,
        longitude: 4,
        altitude: 900,
      ),
    ]);
    expect(rows, hasLength(2));
    expect(rows[0], [1, 1.0, 2.0, null]);
    expect(rows[1], [2, 3.0, 4.0, 900.0]);
    final encoded = jsonEncode({'track': rows});
    final decoded = jsonDecode(encoded) as Map<String, dynamic>;
    final track = decoded['track'] as List<dynamic>;
    expect((track[0] as List).length, 4);
    expect(track[0][3], isNull);
  });

  test('server emergency numbers are sanitized (L-120)', () {
    final cfg = EmergencyNumbersConfig.mergeFromServer({
      'emergencyNumbers': [
        {'number': '12<script>', 'label': 'x' * 50},
        {'number': '   ', 'label': 'spaces'},
        {'number': '199', 'label': 'bomberos'},
      ],
    });
    final text = cfg.distressDisclaimerSentence();
    expect(text, contains('133 Carabineros'));
    expect(text, contains('199 bomberos'));
    expect(text, isNot(contains('script')));
  });

  test('distress POST JSON uses server aircraft and fix field names', () {
    final aircraft = distressAircraftMap(
      registration: 'cc-lkm',
      aircraftType: 'PA18',
    );
    expect(aircraft, isNotNull);
    expect(aircraft!.keys.toSet(), _distressAircraftKeys);
    final fix = DistressFixPayload(
      t: 1_700_000_000_000,
      lat: -33.0,
      lon: -70.0,
      altM: 1200,
    );
    final body = DistressRequestBody(
      action: DistressAction.raise,
      alertUuid: '550e8400-e29b-41d4-a716-446655440000',
      clubId: 'club-1',
      flightId: 'flight-1',
      aircraft: aircraft,
      fix: fix,
      track: const [
        [1, -33.0, -70.0, null],
      ],
      batteryPct: 80,
      appVersion: '1.7.0+10',
      message: 'mayday',
    );
    final json = body.toJson();
    expect(json.keys.toSet().difference(_distressRequestTopLevelKeys), isEmpty);
    expect(json.containsKey('aircraftRegistration'), isFalse);
    expect(json.containsKey('aircraftTypeCode'), isFalse);
    final ac = json['aircraft'] as Map<String, dynamic>;
    expect(ac.keys.toSet(), _distressAircraftKeys);
    final fixJson = json['fix'] as Map<String, dynamic>;
    expect(fixJson.keys.toSet().difference(_distressFixKeys), isEmpty);
    expect(fixJson['t'], fix.t);
  });

  test('last-known fix t is accepted without client freshness gate', () {
    const staleMs = 1_600_000_000_000;
    final fix = distressFixFromLocal(
      const LocalFix(timeMs: staleMs, latitude: -33, longitude: -70),
    );
    expect(fix.t, staleMs);
    final body = DistressRequestBody(
      action: DistressAction.cancel,
      alertUuid: '550e8400-e29b-41d4-a716-446655440000',
      fix: fix,
      appVersion: '1.7.0+10',
    );
    expect(body.toJson()['fix']['t'], staleMs);
  });

  test('registration normalises to A-Z0-9-', () {
    expect(normalizeDistressRegistration('cc-abc'), 'CC-ABC');
    expect(normalizeDistressRegistration('cc abc'), isNull);
    expect(normalizeDistressRegistration('x' * 17), isNull);
  });
}