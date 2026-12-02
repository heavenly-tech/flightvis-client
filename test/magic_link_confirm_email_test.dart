import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/services/magic_link_confirm_email.dart';
import 'package:flight_vis/storage/preferences_store.dart';
import 'package:flight_vis/util/flight_deep_link.dart';

void main() {
  test('M-33 prefers stored magic-link request email over link query email', () {
    final pendingEmail = 'pilot@club.test';
    final link = AccountMagicLinkDeepLink(
      token: 'tok',
      email: 'attacker@evil.test',
    );

    expect(
      resolveMagicLinkConfirmTitleEmail(
        pending: PendingMagicLinkRequest(
          nonce: 'n',
          email: pendingEmail,
          expiresAtMs: 2,
        ),
        account: null,
        pilot: null,
        link: link,
      ),
      pendingEmail,
    );
    expect(
      resolveMagicLinkConfirmTitleEmail(
        pending: null,
        account: AccountProfile(
          id: 'a1',
          email: 'acct@heavenly.cl',
          emailVerified: true,
        ),
        pilot: null,
        link: link,
      ),
      'acct@heavenly.cl',
    );
    expect(
      resolveMagicLinkConfirmTitleEmail(
        pending: null,
        account: null,
        pilot: PilotProfile(
          id: 'p1',
          name: 'Pablo',
          email: 'pilot@heavenly.cl',
          status: 'approved',
          role: 'pilot',
        ),
        link: link,
      ),
      'pilot@heavenly.cl',
    );
    expect(
      resolveMagicLinkConfirmTitleEmail(
        pending: null,
        account: null,
        pilot: null,
        link: link,
      ),
      isNull,
    );
  });
}