final _distressRegistrationPattern = RegExp(r'^[A-Z0-9-]{1,16}$');

/// Normalises aircraft registration for distress (L-118).
String? normalizeDistressRegistration(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final upper = trimmed.toUpperCase();
  if (!_distressRegistrationPattern.hasMatch(upper)) return null;
  return upper;
}