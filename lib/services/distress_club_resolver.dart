import '../api/flight_vis_client.dart';
import '../storage/preferences_store.dart';

/// Resolves the server `clubId` for distress raise using account memberships +
/// persisted active club (H-11).
String? resolveDistressClubId({
  required PreferencesStore prefs,
  AccountProfile? account,
  String? flightClubId,
}) {
  final memberships = account?.activeMemberships ?? const <AccountMembership>[];
  if (memberships.isEmpty) return null;

  String? candidate = flightClubId?.trim();
  if (candidate == null || candidate.isEmpty) {
    final active = account?.activeMembership;
    if (active != null && active.clubId.isNotEmpty) {
      candidate = active.clubId;
    }
  }
  if (candidate == null || candidate.isEmpty) {
    candidate = prefs.activeClubId();
  }
  if (candidate == null || candidate.isEmpty) {
    final slug = prefs.activeClubSlug();
    if (slug != null && slug.isNotEmpty) {
      for (final m in memberships) {
        if (m.slug == slug && m.clubId.isNotEmpty) return m.clubId;
      }
    }
    if (memberships.length == 1) return memberships.first.clubId;
    return null;
  }

  final ok = memberships.any((m) => m.clubId == candidate);
  return ok ? candidate : null;
}