import '../storage/preferences_store.dart';

/// Whether [itemAlertUuid] is the globally saved active distress alert (H-17).
bool distressResponseTargetsSavedAlert(
  PreferencesStore prefs,
  String itemAlertUuid,
) {
  final active = prefs.distressActiveAlertUuid()?.trim();
  final item = itemAlertUuid.trim();
  if (active == null || active.isEmpty || item.isEmpty) return false;
  return active == item;
}