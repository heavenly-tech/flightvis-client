import 'dart:convert';

import 'preferences_store.dart';

/// At most this many fresh pending markers are retained (L-110).
const int pendingMagicLinkMarkerCap = 3;

/// Parses secure-storage JSON for account magic-link pending markers.
///
/// Supports a legacy single-object shape and a list wrapper `{ "markers": [...] }`.
List<PendingMagicLinkRequest> decodePendingMagicLinkMarkers(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) {
      if (decoded.containsKey('markers')) {
        final list = decoded['markers'];
        if (list is List) {
          return [
            for (final item in list)
              if (item is Map<String, dynamic>)
                PendingMagicLinkRequest.fromJson(item),
          ].whereType<PendingMagicLinkRequest>().toList();
        }
        return const [];
      }
      final single = PendingMagicLinkRequest.fromJson(decoded);
      return single == null ? const [] : [single];
    }
  } catch (_) {}
  return const [];
}

String encodePendingMagicLinkMarkers(List<PendingMagicLinkRequest> markers) {
  return jsonEncode({
    'markers': [for (final m in markers) m.toJson()],
  });
}

/// Newest fresh marker (by expiry) for gating an incoming App Link.
PendingMagicLinkRequest? pickNewestFreshPendingMarker(
  List<PendingMagicLinkRequest> markers,
  int nowMs,
) {
  PendingMagicLinkRequest? best;
  for (final m in markers) {
    if (!m.isFresh(nowMs)) continue;
    if (best == null || m.expiresAtMs >= best.expiresAtMs) {
      best = m;
    }
  }
  return best;
}

/// Marker to send on `magic/complete`: match [emailHint] when set, else newest fresh.
PendingMagicLinkRequest? pickPendingMarkerForComplete(
  List<PendingMagicLinkRequest> markers,
  int nowMs, {
  String? emailHint,
}) {
  final fresh = markers.where((m) => m.isFresh(nowMs)).toList();
  if (fresh.isEmpty) return null;
  final hint = emailHint?.trim().toLowerCase();
  if (hint != null && hint.isNotEmpty) {
    PendingMagicLinkRequest? emailMatch;
    for (final m in fresh) {
      if (m.email.trim().toLowerCase() == hint) {
        if (emailMatch == null || m.expiresAtMs >= emailMatch.expiresAtMs) {
          emailMatch = m;
        }
      }
    }
    if (emailMatch != null) return emailMatch;
  }
  return pickNewestFreshPendingMarker(fresh, nowMs);
}

List<PendingMagicLinkRequest> trimPendingMagicLinkMarkers(
  List<PendingMagicLinkRequest> markers,
  int nowMs, {
  int cap = pendingMagicLinkMarkerCap,
}) {
  final fresh = markers.where((m) => m.isFresh(nowMs)).toList()
    ..sort((a, b) => b.expiresAtMs.compareTo(a.expiresAtMs));
  return fresh.take(cap).toList();
}