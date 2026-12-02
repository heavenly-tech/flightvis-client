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

  test('peek reads the email with Accept json and does not complete', () async {
    http.Request? seen;
    final client = FlightVisClient(
      baseUrl: 'https://flight.heavenly.cl',
      httpClient: MockClient((request) async {
        seen = request;
        return http.Response(jsonEncode({'email': 'ana@example.cl'}), 200);
      }),
    );
    final email = await client.peekAccountMagicEmail('raw-token');
    expect(email, 'ana@example.cl');
    expect(seen!.method, 'GET');
    expect(seen!.url.path, FlightVisApiPaths.accountAuthMagicConsume);
    expect(seen!.url.queryParameters['token'], 'raw-token');
    expect(seen!.headers['accept'], 'application/json');
  });

  test('peek maps 400, 410, 404, non-json, and network without a session', () async {
    Future<FlightVisException> capture(http.Response? response, {Object? error}) async {
      final client = FlightVisClient(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: MockClient((_) async {
          if (error != null) throw error;
          return response!;
        }),
      );
      try {
        await client.peekAccountMagicEmail('raw-token');
        fail('expected peek to fail');
      } on FlightVisException catch (e) {
        return e;
      }
    }

    final invalid = await capture(http.Response(jsonEncode({'error': 'invalid'}), 400));
    expect(invalid.statusCode, 400);
    final expired = await capture(http.Response(jsonEncode({'error': 'expired'}), 410));
    expect(expired.statusCode, 410);
    final missing = await capture(http.Response('missing', 404));
    expect(missing.statusCode, 404);
    final html = await capture(http.Response('<html></html>', 200));
    expect(html.statusCode, 200);
    expect(html.message, 'non-json');
    final offline = await capture(null, error: http.ClientException('offline'));
    expect(offline.statusCode, 0);
  });
}
