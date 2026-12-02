import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flight_vis/storage/pending_magic_link_markers.dart';
import 'package:flight_vis/storage/preferences_store.dart';

void main() {
  group('pending magic-link markers', () {
    test('decode legacy single object and list wrapper', () {
      const single = '''
{"nonce":"n1","email":"a@x.cl","expiresAtMs":100}''';
      expect(decodePendingMagicLinkMarkers(single).single.nonce, 'n1');

      const list = '''
{"markers":[{"nonce":"n2","email":"b@x.cl","expiresAtMs":200}]}''';
      expect(decodePendingMagicLinkMarkers(list).single.nonce, 'n2');
    });

    test('retains up to three fresh markers', () {
      const now = 1_000_000;
      final markers = [
        PendingMagicLinkRequest(nonce: 'a', email: '1@x.cl', expiresAtMs: now + 1000),
        PendingMagicLinkRequest(nonce: 'b', email: '2@x.cl', expiresAtMs: now + 2000),
        PendingMagicLinkRequest(nonce: 'c', email: '3@x.cl', expiresAtMs: now + 3000),
        PendingMagicLinkRequest(nonce: 'd', email: '4@x.cl', expiresAtMs: now + 4000),
      ];
      final trimmed = trimPendingMagicLinkMarkers(markers, now);
      expect(trimmed, hasLength(3));
      expect(trimmed.map((m) => m.nonce), ['d', 'c', 'b']);
    });

    test('pick complete marker by email hint', () {
      const now = 1_000_000;
      final markers = [
        PendingMagicLinkRequest(nonce: 'old', email: 'old@x.cl', expiresAtMs: now + 5000),
        PendingMagicLinkRequest(nonce: 'new', email: 'new@x.cl', expiresAtMs: now + 6000),
      ];
      final picked = pickPendingMarkerForComplete(markers, now, emailHint: 'old@x.cl');
      expect(picked?.nonce, 'old');
    });
  });

  group('L-112 legacy prefs migration', () {
    test('PreferencesStore.open removes plain prefs pending marker', () async {
      SharedPreferences.setMockInitialValues({
        PreferencesStore.legacyPendingMagicLinkRequestKey: '{"nonce":"legacy"}',
      });
      await PreferencesStore.open();
      final sp = await SharedPreferences.getInstance();
      expect(sp.containsKey(PreferencesStore.legacyPendingMagicLinkRequestKey), isFalse);
    });
  });
}