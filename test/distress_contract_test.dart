import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/api/distress_types.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/services/distress_payload.dart';
import 'package:flight_vis/services/distress_registration.dart';

void main() {
  test('raise/update/cancel JSON always includes fix object', () {
    final fix = DistressFixPayload(t: 1, lat: -33.0, lon: -70.0);
    for (final action in DistressAction.values) {
      final body = DistressRequestBody(
        action: action,
        alertUuid: '550e8400-e29b-41d4-a716-446655440000',
        fix: fix,
        appVersion: '1.5.1+8',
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

  test('registration normalises to A-Z0-9-', () {
    expect(normalizeDistressRegistration('cc-abc'), 'CC-ABC');
    expect(normalizeDistressRegistration('cc abc'), isNull);
    expect(normalizeDistressRegistration('x' * 17), isNull);
  });
}