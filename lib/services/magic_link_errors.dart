import '../api/flight_vis_client.dart';

/// True when `POST /api/account/auth/magic/complete` rejects the token/nonce
/// (used, expired, or consumed in the browser).
bool isAccountMagicLinkConsumedError(FlightVisException e) {
  if (e.statusCode != 400) return false;
  final err = e.body?['error']?.toString().trim().toLowerCase();
  return err == 'invalid' || err == 'invalid token';
}