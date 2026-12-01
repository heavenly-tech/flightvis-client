import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/util/magic_link_nonce.dart';

void main() {
  test('generateMagicLinkRequestNonce matches server charset and length', () {
    final nonce = generateMagicLinkRequestNonce();
    expect(isValidMagicLinkRequestNonce(nonce), isTrue);
    expect(nonce.length, greaterThanOrEqualTo(32));
    expect(nonce.length, lessThanOrEqualTo(magicLinkNonceMaxLength));
  });
}