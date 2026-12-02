import '../storage/preferences_store.dart';

/// Fields this install sends on `POST /api/account/auth/magic/complete`.
class AccountMagicCompleteBinding {
  const AccountMagicCompleteBinding({
    required this.nonce,
    required this.applyPendingSignupPassword,
  });

  /// JSON `nonce`. Null omits the field (any phone may still sign in).
  final String? nonce;

  /// True only when this device sends its own fresh pending nonce.
  ///
  /// The server applies a pending signup password only if that nonce matches.
  /// The complete body never contains the password itself.
  final bool applyPendingSignupPassword;
}

/// [markerToSend] is the fresh marker whose nonce is sent today
/// (email match, else newest). Null when this install has no fresh marker,
/// including a stale one.
AccountMagicCompleteBinding accountMagicCompleteBinding(
  PendingMagicLinkRequest? markerToSend,
) {
  final nonce = markerToSend?.nonce.trim() ?? '';
  if (markerToSend == null || nonce.isEmpty) {
    return const AccountMagicCompleteBinding(
      nonce: null,
      applyPendingSignupPassword: false,
    );
  }
  return AccountMagicCompleteBinding(
    nonce: nonce,
    applyPendingSignupPassword: true,
  );
}
