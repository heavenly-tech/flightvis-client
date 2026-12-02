import 'dart:convert';

import 'package:flight_vis/api/flight_vis_api_paths.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/services/account_magic_complete.dart';
import 'package:flight_vis/services/magic_link_errors.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const marker = PendingMagicLinkRequest(
    nonce: 'nonce_example_0123456789abcdef',
    email: 'a@example.cl',
    expiresAtMs: 99,
  );

  test('null marker omits nonce and does not apply a pending signup password', () {
    final binding = accountMagicCompleteBinding(null);
    expect(binding.nonce, isNull);
    expect(binding.applyPendingSignupPassword, isFalse);
  });

  test('blank nonce does not apply a pending signup password', () {
    final binding = accountMagicCompleteBinding(
      const PendingMagicLinkRequest(
        nonce: '   ',
        email: 'a@example.cl',
        expiresAtMs: 1,
      ),
    );
    expect(binding.nonce, isNull);
    expect(binding.applyPendingSignupPassword, isFalse);
  });

  test('fresh marker keeps its nonce for a matched complete', () {
    final binding = accountMagicCompleteBinding(marker);
    expect(binding.nonce, marker.nonce);
    expect(binding.applyPendingSignupPassword, isTrue);
  });

  test('unmatched complete does not send or apply a pending signup password', () async {
    Map<String, dynamic>? body;
    String? cookie;
    var calls = 0;
    final client = FlightVisClient(
      baseUrl: 'https://flight.heavenly.cl',
      httpClient: MockClient((request) async {
        calls++;
        expect(request.url.path, FlightVisApiPaths.accountAuthMagicComplete);
        expect(request.url.path, isNot('/api/account/password'));
        body = jsonDecode(request.body) as Map<String, dynamic>;
        cookie = request.headers['cookie'];
        return http.Response(
          jsonEncode({
            'ok': true,
            'nonceMatched': false,
            'account': {
              'id': 'acct-1',
              'email': 'a@example.cl',
              'emailVerified': true,
            },
            'memberships': [],
          }),
          200,
          headers: {'set-cookie': 'fv_account_session=sess-1; Path=/'},
        );
      }),
    );
    client.setSignupNonceForTest('pending-signup-secret');
    final auth = await client.completeAccountMagicLink(
      'tok-cross-device',
      nonce: accountMagicCompleteBinding(null).nonce,
      applyPendingSignupPassword:
          accountMagicCompleteBinding(null).applyPendingSignupPassword,
    );
    expect(calls, 1);
    expect(auth.nonceMatched, isFalse);
    expect(auth.profile.email, 'a@example.cl');
    expect(body, isNotNull);
    expect(body!.containsKey('nonce'), isFalse);
    expect(body!.containsKey('password'), isFalse);
    expect(cookie ?? '', isNot(contains('pending-signup-secret')));
    expect(cookie ?? '', isNot(contains('signup_nonce')));
  });

  test('matched complete sends the device nonce and still omits the password', () async {
    Map<String, dynamic>? body;
    String? cookie;
    final client = FlightVisClient(
      baseUrl: 'https://flight.heavenly.cl',
      httpClient: MockClient((request) async {
        body = jsonDecode(request.body) as Map<String, dynamic>;
        cookie = request.headers['cookie'];
        return http.Response(
          jsonEncode({
            'ok': true,
            'nonceMatched': true,
            'account': {
              'id': 'acct-1',
              'email': 'a@example.cl',
              'emailVerified': true,
            },
            'memberships': [],
          }),
          200,
          headers: {'set-cookie': 'fv_account_session=sess-1; Path=/'},
        );
      }),
    );
    client.setSignupNonceForTest('pending-signup-secret');
    final binding = accountMagicCompleteBinding(marker);
    final auth = await client.completeAccountMagicLink(
      'tok-same-device',
      nonce: binding.nonce,
      applyPendingSignupPassword: binding.applyPendingSignupPassword,
    );
    expect(auth.nonceMatched, isTrue);
    expect(body!['nonce'], marker.nonce);
    expect(body!.containsKey('password'), isFalse);
    expect(cookie, contains('__Host-fv_account_signup_nonce=pending-signup-secret'));
  });

  test('nonce_mismatch is not treated as a consumed link', () {
    final mismatch = FlightVisException(
      'nonce_mismatch',
      statusCode: 400,
      body: const {'error': 'nonce_mismatch'},
    );
    expect(isAccountMagicLinkNonceMismatchError(mismatch), isTrue);
    expect(isAccountMagicLinkWrongNonceError(mismatch), isTrue);
    expect(isAccountMagicLinkConsumedError(mismatch), isFalse);
  });
}
