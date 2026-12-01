import '../api/flight_vis_client.dart';
import '../storage/preferences_store.dart';
import '../util/flight_deep_link.dart';

/// M-33 / M-35: confirm-dialog title email from trusted local state only
/// (never attacker-controlled link query / JWT claims).
String? resolveMagicLinkConfirmTitleEmail({
  required PendingMagicLinkRequest? pending,
  required AccountProfile? account,
  required PilotProfile? pilot,
  required AccountMagicLinkDeepLink link,
}) {
  final pendingEmail = pending?.email.trim();
  if (pendingEmail != null && pendingEmail.isNotEmpty) return pendingEmail;
  final accountEmail = account?.email.trim();
  if (accountEmail != null && accountEmail.isNotEmpty) return accountEmail;
  final pilotEmail = pilot?.email.trim();
  if (pilotEmail != null && pilotEmail.isNotEmpty) return pilotEmail;
  return null;
}