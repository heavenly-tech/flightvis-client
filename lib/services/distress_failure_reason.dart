import '../api/flight_vis_client.dart';

/// Stable failure reason codes for distress UI (H-12).
abstract final class DistressFailureReason {
  static const raiseNoClub = 'raise_no_club';
  static const raiseNoFix = 'raise_no_fix';
  static const raiseNoMembership = 'raise_no_membership';
  static const raiseNoRecipients = 'raise_no_recipients';
  static const sessionExpired = 'session_expired';
  static const raiseRejected = 'raise_rejected';
  static const raiseForbidden = 'raise_forbidden';
  static const raiseNotFound = 'raise_not_found';
  static const raiseConflict = 'raise_conflict';
  static const cancelNoFix = 'cancel_no_fix';
  static const cancelFailed = 'cancel_failed';
  static const sessionPausedUpdates = 'session_paused_updates';

  static String fromPermanentError(Object error) {
    if (error is FlightVisException) {
      final bodyCode = _normalizeServerErrorCode(error.body?['error']);
      if (bodyCode != null) {
        return switch (bodyCode) {
          'raise_no_club' => raiseNoClub,
          'raise_no_membership' => raiseNoMembership,
          'raise_no_recipients' => raiseNoRecipients,
          'session_expired' => sessionExpired,
          _ => _fromStatusOnly(error, bodyCode),
        };
      }
      return _fromStatusOnly(error, null);
    }
    return raiseRejected;
  }

  static String? _normalizeServerErrorCode(dynamic raw) {
    final norm = raw?.toString().trim().toLowerCase();
    if (norm == null || norm.isEmpty) return null;
    return norm;
  }

  static String _fromStatusOnly(FlightVisException error, String? bodyCode) {
    return switch (error.statusCode) {
      401 => sessionExpired,
      403 => raiseForbidden,
      404 => raiseNotFound,
      409 => raiseConflict,
      _ => raiseRejected,
    };
  }
}