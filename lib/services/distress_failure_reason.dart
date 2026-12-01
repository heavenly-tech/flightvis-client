import '../api/flight_vis_client.dart';

/// Stable failure reason codes for distress UI (H-12).
abstract final class DistressFailureReason {
  static const raiseNoClub = 'raise_no_club';
  static const raiseNoFix = 'raise_no_fix';
  static const raiseNoMembership = 'raise_no_membership';
  static const sessionExpired = 'session_expired';
  static const raiseRejected = 'raise_rejected';
  static const raiseForbidden = 'raise_forbidden';
  static const raiseNotFound = 'raise_not_found';
  static const raiseConflict = 'raise_conflict';
  static const cancelNoFix = 'cancel_no_fix';

  static String fromPermanentError(Object error) {
    if (error is FlightVisException) {
      return switch (error.statusCode) {
        401 || 403 => sessionExpired,
        404 => raiseNotFound,
        409 => raiseConflict,
        _ => raiseRejected,
      };
    }
    return raiseRejected;
  }
}