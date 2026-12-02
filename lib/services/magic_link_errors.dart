import '../api/flight_vis_client.dart';

/// True when `POST /api/account/auth/magic/complete` rejects a presented nonce
/// that does not match the token (`nonce_mismatch`). The token is not consumed.
bool isAccountMagicLinkNonceMismatchError(FlightVisException e) {
  if (e.statusCode != 400) return false;
  final err = e.body?['error']?.toString().trim().toLowerCase();
  return err == 'nonce_mismatch';
}

/// True when `POST /api/account/auth/magic/complete` rejects with a wrong
/// client nonce while the token is still redeemable (L-110).
///
/// `nonce_mismatch` is the current server code. `invalid nonce` is a malformed
/// nonce rejected before the token is consumed.
bool isAccountMagicLinkWrongNonceError(FlightVisException e) {
  if (isAccountMagicLinkNonceMismatchError(e)) return true;
  if (e.statusCode != 400) return false;
  final err = e.body?['error']?.toString().trim().toLowerCase();
  return err == 'invalid nonce';
}

/// True when `POST /api/account/auth/magic/complete` rejects the token
/// (used, expired, or consumed in the browser).
bool isAccountMagicLinkConsumedError(FlightVisException e) {
  if (e.statusCode != 400) return false;
  if (isAccountMagicLinkNonceMismatchError(e)) return false;
  if (isAccountMagicLinkWrongNonceError(e)) return false;
  final err = e.body?['error']?.toString().trim().toLowerCase();
  return err == 'invalid' || err == 'invalid token';
}