import '../api/flight_vis_client.dart';

/// True when `POST /api/account/auth/magic/complete` rejects with a wrong
/// client nonce while the token is still redeemable (L-110).
bool isAccountMagicLinkWrongNonceError(FlightVisException e) {
  if (e.statusCode != 400) return false;
  final err = e.body?['error']?.toString().trim().toLowerCase();
  return err == 'invalid nonce';
}

/// True when `POST /api/account/auth/magic/complete` rejects the token
/// (used, expired, or consumed in the browser).
bool isAccountMagicLinkConsumedError(FlightVisException e) {
  if (e.statusCode != 400) return false;
  if (isAccountMagicLinkWrongNonceError(e)) return false;
  final err = e.body?['error']?.toString().trim().toLowerCase();
  return err == 'invalid' || err == 'invalid token';
}