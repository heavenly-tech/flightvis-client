import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/map/globe_bridge.dart';
import 'package:flight_vis/map/own_trail_buffer.dart';
import 'package:flight_vis/services/native_fix_queue.dart';

void main() {
  group('buildGlobeEmbedUri', () {
    test('builds exact /embed/3d?ui=mobile&v=1 on https base', () {
      final uri = buildGlobeEmbedUri('https://flight.heavenly.cl');
      expect(uri, isNotNull);
      expect(uri.toString(), 'https://flight.heavenly.cl/embed/3d?ui=mobile&v=1');
    });
  });

  group('decideGlobeNavigation', () {
    final embed = Uri.parse('https://flight.heavenly.cl/embed/3d?ui=mobile&v=1');

    test('allows exact embed URL only', () {
      expect(
        decideGlobeNavigation(embed, embed, isMainFrame: true),
        GlobeNavigationAction.allow,
      );
    });

    test('blocks other paths on same host', () {
      final other = Uri.parse('https://flight.heavenly.cl/api/me');
      expect(
        decideGlobeNavigation(other, embed, isMainFrame: true),
        GlobeNavigationAction.prevent,
      );
    });

    test('opens allowlisted https credit links externally (L-99)', () {
      final credits = Uri.parse('https://cesium.com/attribution');
      expect(
        decideGlobeNavigation(credits, embed, isMainFrame: true),
        GlobeNavigationAction.preventAndOpenExternal,
      );
      final osm = Uri.parse('https://www.openstreetmap.org/copyright');
      expect(
        decideGlobeNavigation(osm, embed, isMainFrame: true),
        GlobeNavigationAction.preventAndOpenExternal,
      );
    });

    test('blocks non-allowlisted external https navigation (L-99)', () {
      final evil = Uri.parse('https://evil.example/phish');
      expect(
        decideGlobeNavigation(evil, embed, isMainFrame: true),
        GlobeNavigationAction.prevent,
      );
    });
  });

  group('GlobeBridgeEncoder', () {
    test('wraps payloads without session secrets (incl. U+2028/U+2029)', () {
      final state = _GlobeBridgeSecretsAppState(
        session: 'super-session-token-abc',
        deviceToken: '01234567890123456789012345678901',
        magicLinkNonce: 'nonce_example_0123456789abcdef',
        accountEmail: 'pilot@example.cl',
        ownFlightId: 'flt-1',
        lang: 'es',
      );
      final js = GlobeBridgeEncoder.toReceiveJavaScript(state.buildInitPayload());
      expect(js, contains('window.fvBridge.receive'));
      for (final secret in state.secretValues) {
        expect(js, isNot(contains(secret)));
      }
      expect(js, isNot(contains('\u2028')));
      expect(js, isNot(contains('\u2029')));
    });

    test('init + flights shapes respect caps and altitude meters', () {
      final flights = buildGlobeBridgeFlights(
        showOwn: true,
        ownFlightId: 'own-1',
        ownTail: 'CC-OWN',
        ownTrailPoints: [
          LocalFix(
            timeMs: 1_700_000_000_000,
            latitude: -33.45,
            longitude: -70.66,
            altitude: 1200.5,
          ),
        ],
        remoteFlights: [
          LiveTrailFlight(
            flightId: 'remote-1',
            tail: 'CC-R1',
            layer: 'public',
            trailMinutes: 5,
            otherClub: true,
            points: const [
              LiveTrailPoint(
                timeMs: 1_700_000_100_000,
                latitude: -33.44,
                longitude: -70.65,
                altitude: 900,
              ),
            ],
          ),
        ],
      );
      expect(flights, hasLength(2));
      expect(flights.last.otherClub, isTrue);
      final payload = GlobeBridgeEncoder.flights(mode: 'full', flights: flights);
      final remote = (payload['flights'] as List).last as Map<String, dynamic>;
      expect(remote['otherClub'], true);
      final point = (remote['points'] as List).single as List;
      expect(point[3], 900);
    });

    test('includes own layer with LOCAL tail when ownTail is null', () {
      final flights = buildGlobeBridgeFlights(
        showOwn: true,
        ownFlightId: 'flt-local',
        ownTail: null,
        ownTrailPoints: const [
          LocalFix(
            timeMs: 1_700_000_000_000,
            latitude: -33.45,
            longitude: -70.66,
            altitude: 800,
          ),
        ],
      );
      expect(flights, hasLength(1));
      final own = flights.single;
      expect(own.layer, 'own');
      expect(own.tail, globeBridgeLocalOwnTailPlaceholder);
      expect(own.id, 'flt-local');
    });
  });

  group('decimateTrailFixesForBridge', () {
    test('keeps first and last when over max', () {
      final fixes = [
        for (var i = 0; i < 6000; i++)
          LocalFix(
            timeMs: i,
            latitude: -33.0,
            longitude: -70.0,
            altitude: i.toDouble(),
          ),
      ];
      final out = decimateTrailFixesForBridge(fixes);
      expect(out.length, globeBridgeMaxPointsPerFlight);
      expect(out.first.timeMs, 0);
      expect(out.last.timeMs, 5999);
    });
  });

  group('GlobeFlightSyncTracker', () {
    test('emits full then delta on append', () {
      final tracker = GlobeFlightSyncTracker();
      final initial = [
        GlobeBridgeFlight(
          id: 'f1',
          tail: 'CC-A',
          tailSource: 'club',
          layer: 'own',
          points: [
            GlobeBridgePoint(
              timeMs: 1,
              latitude: 0,
              longitude: 0,
              altitudeMeters: 10,
            ),
          ],
        ),
      ];
      final full = tracker.buildNextMessage(initial);
      expect(full?['mode'], 'full');
      final updated = [
        GlobeBridgeFlight(
          id: 'f1',
          tail: 'CC-A',
          tailSource: 'club',
          layer: 'own',
          points: [
            ...initial.single.points,
            GlobeBridgePoint(
              timeMs: 2,
              latitude: 0.1,
              longitude: 0.1,
              altitudeMeters: 11,
            ),
          ],
        ),
      ];
      final delta = tracker.buildNextMessage(updated);
      expect(delta?['mode'], 'delta');
    });
  });

  group('parseGlobeInboundMessage', () {
    test('ignores unknown inbound types', () {
      expect(parseGlobeInboundMessage(jsonEncode({'type': 'unknown'})), isNull);
    });

    test('parses pong', () {
      final event = parseGlobeInboundMessage(
        jsonEncode(<String, dynamic>{'type': 'pong', 'protocol': 1}),
      );
      expect(event, isA<GlobePongEvent>());
    });
  });

  group('GlobeBridgeLivenessWatchdog', () {
    test('fires after silence limit', () async {
      var fired = false;
      final watchdog = GlobeBridgeLivenessWatchdog(
        silenceLimit: const Duration(milliseconds: 100),
        probeInterval: const Duration(milliseconds: 30),
        onSilenceExpired: () => fired = true,
      );
      watchdog.setProbe(() async => false);
      watchdog.start();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      watchdog.dispose();
      expect(fired, isTrue);
    });
  });

  group('L-94 isFixAtOrAfterFlightStart', () {
    test('drops strict pre-start fixes with zero tolerance', () {
      expect(
        isFixAtOrAfterFlightStart(tMs: 999, startedAtMs: 1000),
        isFalse,
      );
      expect(
        isFixAtOrAfterFlightStart(tMs: 1000, startedAtMs: 1000),
        isTrue,
      );
    });
  });
}

/// Holds sensitive auth markers like production app state; only safe fields
/// cross into the WebView bridge payload.
class _GlobeBridgeSecretsAppState {
  _GlobeBridgeSecretsAppState({
    required this.session,
    required this.deviceToken,
    required this.magicLinkNonce,
    required this.accountEmail,
    required this.ownFlightId,
    required this.lang,
  });

  final String session;
  final String deviceToken;
  final String magicLinkNonce;
  final String accountEmail;
  final String ownFlightId;
  final String lang;

  List<String> get secretValues => [session, deviceToken, magicLinkNonce, accountEmail];

  Map<String, dynamic> buildInitPayload() {
    return GlobeBridgeEncoder.init(
      lang: lang,
      ownFlightId: ownFlightId,
    );
  }
}