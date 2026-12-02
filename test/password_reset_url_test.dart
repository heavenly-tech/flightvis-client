import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/util/password_reset_url.dart';

void main() {
  test('password reset URL is server-relative /recuperar with no query', () {
    final uri = PasswordResetUrl.build(
      serverBaseUrl: 'https://flight.example/',
    );
    expect(uri.toString(), 'https://flight.example/recuperar');
    expect(uri.query, isEmpty);

    final local = PasswordResetUrl.build(
      serverBaseUrl: 'http://10.0.2.2:18080',
    );
    expect(local.toString(), 'http://10.0.2.2:18080/recuperar');
    expect(local.queryParameters, isEmpty);
  });
}
