import 'dart:math';

/// URL-safe magic-link request nonce for `POST /api/account/magic-link`
/// (16–64 chars, `[A-Za-z0-9_-]`).
const int magicLinkNonceMinLength = 16;
const int magicLinkNonceMaxLength = 64;
const int magicLinkNonceDefaultLength = 43;

const _nonceAlphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-';

final RegExp magicLinkNoncePattern = RegExp(
  r'^[A-Za-z0-9_-]{16,64}$',
);

/// Generates a CSPRNG nonce suitable for server-side hashing (never embed in URLs).
String generateMagicLinkRequestNonce({
  int length = magicLinkNonceDefaultLength,
  Random? random,
}) {
  final len = length.clamp(magicLinkNonceMinLength, magicLinkNonceMaxLength);
  final rng = random ?? Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < len; i++) {
    buffer.write(_nonceAlphabet[rng.nextInt(_nonceAlphabet.length)]);
  }
  return buffer.toString();
}

bool isValidMagicLinkRequestNonce(String? raw) {
  if (raw == null) return false;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return false;
  return magicLinkNoncePattern.hasMatch(trimmed);
}