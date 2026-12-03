import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../api/flight_vis_client.dart';
import '../app_config.dart';
import '../dev/dev_tools_gate.dart';
import '../services/locale_preferences.dart';
import 'gpx_import_idempotency_store.dart';
import 'local_flight_store.dart';

/// Persisted marker recording that THIS app install recently requested an
/// account magic link / signup (M-30).
///
/// Auto-completing an incoming `/api/account/auth/magic` App Link is permitted
/// ONLY when this marker is present and fresh (within [PreferencesStore.magicLinkRequestTtl],
/// default 30 minutes) AND the user is neither signed in nor tracking.
///
/// A link opened with no fresh marker (including a stale one) still completes
/// after confirmation. That request omits `nonce`.
class PendingMagicLinkRequest {
  const PendingMagicLinkRequest({
    required this.nonce,
    required this.email,
    required this.expiresAtMs,
  });

  final String nonce;
  final String email;
  final int expiresAtMs;

  bool isFresh(int nowMs) => nonce.isNotEmpty && nowMs < expiresAtMs;

  Map<String, dynamic> toJson() => {
    'nonce': nonce,
    'email': email,
    'expiresAtMs': expiresAtMs,
  };

  static PendingMagicLinkRequest? fromJson(Map<String, dynamic> json) {
    final nonce = (json['nonce'] as String?)?.trim();
    final email = (json['email'] as String?)?.trim() ?? '';
    final expiresAtMs = (json['expiresAtMs'] as num?)?.toInt();
    if (nonce == null || nonce.isEmpty || expiresAtMs == null) return null;
    return PendingMagicLinkRequest(
      nonce: nonce,
      email: email,
      expiresAtMs: expiresAtMs,
    );
  }
}

/// Pure M-30 gate deciding whether an incoming `/api/account/auth/magic` App
/// Link may auto-complete without a confirmation dialog.
///
/// Returns `true` ONLY when:
/// - the user is NOT currently signed in,
/// - the user is NOT currently tracking a flight, and
/// - this install recorded a fresh [PendingMagicLinkRequest] marker.
bool shouldAutoCompleteAccountMagicLink({
  required PendingMagicLinkRequest? pendingRequest,
  required int nowMs,
  required bool isSignedIn,
  required bool isTracking,
}) {
  if (isSignedIn || isTracking) return false;
  if (pendingRequest == null) return false;
  return pendingRequest.isFresh(nowMs);
}

class PreferencesStore {
  PreferencesStore(this._prefs);

  static const baseUrlKey = 'fv_base_url';
  static const checkinExpiresAtKey = 'fv_checkin_expires_at_ms';
  static const activeFlightIdKey = 'fv_active_flight_id';
  static const activeFlightModeKey = 'fv_active_flight_mode';
  static const activeFlightTailKey = 'fv_active_flight_tail';
  static const activeFlightStartedAtMsKey = 'fv_active_flight_started_at_ms';
  static const activeFlightTrailMinutesKey = 'fv_active_flight_trail_minutes';
  static const preferredFlightModeKey = 'fv_preferred_flight_mode';
  static const clubTrailMinutesDefaultKey = 'fv_club_trail_minutes_default';
  static const mapLayerOwnKey = 'fv_map_layer_own';
  static const mapLayerClubKey = 'fv_map_layer_club';
  static const mapLayerPublicKey = 'fv_map_layer_public';
  static const mapPublicRadiusKmKey = 'fv_map_public_radius_km';
  static const mapViewModeKey = 'fv_map_view_mode';
  static const permissionsOnboardingKey = 'fv_permissions_onboarding_done';

  /// Bounded map of SHA-256(GPX) + account id → UUID v4. Hashes only.
  static const gpxImportIdempotencyKey = 'fv_gpx_import_idempotency';

  /// Discrete pilot-selectable radii (km) for the Público map layer, matching
  /// the server's `5..500` clamp and `20` km default.
  static const List<int> publicRadiusKmOptions = [5, 10, 20, 50, 100, 200, 500];
  static const int defaultPublicRadiusKm = 20;
  static const int minPublicRadiusKm = 5;
  static const int maxPublicRadiusKm = 500;

  /// Clamps [raw] into `5..500` and snaps to the nearest allowed option in
  /// [publicRadiusKmOptions] (defaults to [defaultPublicRadiusKm] when `null`).
  static int normalizePublicRadiusKm(int? raw) {
    if (raw == null) return defaultPublicRadiusKm;
    final clamped = raw.clamp(minPublicRadiusKm, maxPublicRadiusKm);
    var best = publicRadiusKmOptions.first;
    var bestDiff = (clamped - best).abs();
    for (final option in publicRadiusKmOptions.skip(1)) {
      final diff = (clamped - option).abs();
      if (diff < bestDiff) {
        best = option;
        bestDiff = diff;
      }
    }
    return best;
  }

  static const activeClubSlugKey = 'fv_active_club_slug';
  static const activeClubNameKey = 'fv_active_club_name';
  static const activeClubIdKey = 'fv_active_club_id';
  static const pendingCheckinSlugKey = 'fv_pending_checkin_slug';
  static const pendingCheckinTokenKey = 'fv_pending_checkin_token';
  static const cachedPilotProfileKey = 'fv_cached_pilot_profile';
  static const cachedAccountProfileKey = 'fv_cached_account_profile';
  static const legacyFlightsResolvedKey = 'fv_legacy_flights_resolved';
  static const legacyFlightsClaimantBucketKey =
      'fv_legacy_flights_claimant_bucket';
  static const guestFlightsKeptOnPhoneKey = 'fv_guest_flights_kept_on_phone';
  static const lastSignedInAccountIdKey = 'fv_last_signed_in_account_id';
  static const distressDisclaimerAckKey = 'fv_distress_disclaimer_ack';
  static const distressActiveAlertUuidKey = 'fv_distress_active_alert_uuid';
  static const distressAlertAccountIdKey = 'fv_distress_alert_account_id';
  static const distressLastFixKey = 'fv_distress_last_fix';
  static const distressSavedFailureKey = 'fv_distress_saved_failure';
  static const distressAlertAckKey = 'fv_distress_alert_ack';
  static const distressCancellingKey = 'fv_distress_cancelling';
  static const distressSessionWarningKey = 'fv_distress_session_warning';

  /// Expiry window for a locally recorded magic-link / signup request marker
  /// (M-30: auto-complete allowed only while fresh). Matches server token TTL.
  static const Duration magicLinkRequestTtl = Duration(minutes: 15);

  final SharedPreferences _prefs;

  LocalePreferences get locale => LocalePreferences(_prefs);

  /// Legacy M-30 marker key before secure-storage migration (L-112).
  static const legacyPendingMagicLinkRequestKey =
      'fv_pending_magic_link_request';

  static Future<PreferencesStore> open() async {
    final prefs = await SharedPreferences.getInstance();
    // Older builds stored the pending magic-link marker in SharedPreferences.
    await prefs.remove(legacyPendingMagicLinkRequestKey);
    return PreferencesStore(prefs);
  }

  /// Effective API base URL (persisted override only in non-release builds).
  static String effectiveBaseUrl({
    required String? saved,
    required bool releaseMode,
  }) {
    if (!releaseMode && saved != null && saved.trim().isNotEmpty) {
      return AppConfig.normalizeBaseUrl(saved);
    }
    return AppConfig.normalizeBaseUrl(AppConfig.defaultBaseUrl);
  }

  String baseUrl() {
    return effectiveBaseUrl(
      saved: _prefs.getString(baseUrlKey),
      releaseMode: !hiddenServerSettingsEnabled,
    );
  }

  Future<void> setBaseUrl(String url) async {
    if (!hiddenServerSettingsEnabled) return;
    await _prefs.setString(baseUrlKey, AppConfig.normalizeBaseUrl(url));
  }

  int? checkinExpiresAtMs() => _prefs.getInt(checkinExpiresAtKey);

  Future<void> setCheckinExpiresAtMs(int? expiresAt) async {
    if (expiresAt == null) {
      await _prefs.remove(checkinExpiresAtKey);
    } else {
      await _prefs.setInt(checkinExpiresAtKey, expiresAt);
    }
  }

  String? activeFlightId() => _prefs.getString(activeFlightIdKey);

  bool permissionsOnboardingComplete() =>
      _prefs.getBool(permissionsOnboardingKey) ?? false;

  Future<void> setPermissionsOnboardingComplete(bool value) =>
      _prefs.setBool(permissionsOnboardingKey, value);

  String? gpxImportIdempotencyJson() =>
      _prefs.getString(gpxImportIdempotencyKey);

  Future<void> setGpxImportIdempotencyJson(String json) =>
      _prefs.setString(gpxImportIdempotencyKey, json);

  /// Drops every import idempotency row.
  Future<void> clearGpxImportIdempotency() =>
      _prefs.remove(gpxImportIdempotencyKey);

  /// Drops account idempotency rows and keeps the signed-out guest scope.
  ///
  /// Logout, session expiry, and account switch must not forget the UUID of
  /// a GPX that is still on this phone, and must not leave another account's
  /// UUID in the map.
  Future<void> clearAccountGpxImportIdempotency() async {
    final kept = GpxImportIdempotencyStore.withoutAccountRows(
      gpxImportIdempotencyJson(),
    );
    if (kept == null) {
      await _prefs.remove(gpxImportIdempotencyKey);
      return;
    }
    await setGpxImportIdempotencyJson(kept);
  }

  Future<void> setActiveFlightId(String? id) async {
    if (id == null) {
      await _prefs.remove(activeFlightIdKey);
      await _prefs.remove(activeFlightModeKey);
      await _prefs.remove(activeFlightTailKey);
      await _prefs.remove(activeFlightStartedAtMsKey);
      await _prefs.remove(activeFlightTrailMinutesKey);
    } else {
      await _prefs.setString(activeFlightIdKey, id);
    }
  }

  /// Epoch ms when the currently active broadcast flight started (L-94).
  int? activeFlightStartedAtMs() {
    final v = _prefs.getInt(activeFlightStartedAtMsKey);
    return (v != null && v > 0) ? v : null;
  }

  Future<void> setActiveFlightStartedAtMs(int? startedAtMs) async {
    if (startedAtMs == null || startedAtMs <= 0) {
      await _prefs.remove(activeFlightStartedAtMsKey);
    } else {
      await _prefs.setInt(activeFlightStartedAtMsKey, startedAtMs);
    }
  }

  /// Active broadcast flight mode (`'club'` or `'personal'`). Defaults to `'club'`.
  String activeFlightMode() =>
      _prefs.getString(activeFlightModeKey) == 'personal' ? 'personal' : 'club';

  Future<void> setActiveFlightMode(String? mode) async {
    if (mode == null || mode.isEmpty) {
      await _prefs.remove(activeFlightModeKey);
    } else {
      await _prefs.setString(activeFlightModeKey, mode);
    }
  }

  String? activeFlightTail() => _prefs.getString(activeFlightTailKey);

  Future<void> setActiveFlightTail(String? tail) async {
    if (tail == null || tail.isEmpty) {
      await _prefs.remove(activeFlightTailKey);
    } else {
      await _prefs.setString(activeFlightTailKey, tail);
    }
  }

  /// Last user-selected hub broadcast mode (`'club'` or `'personal'`).
  String? preferredFlightMode() => _prefs.getString(preferredFlightModeKey);

  Future<void> setPreferredFlightMode(String? mode) async {
    if (mode == null || mode.isEmpty) {
      await _prefs.remove(preferredFlightModeKey);
    } else {
      await _prefs.setString(preferredFlightModeKey, mode);
    }
  }

  int? activeFlightTrailMinutes() => _prefs.getInt(activeFlightTrailMinutesKey);

  Future<void> setActiveFlightTrailMinutes(int? minutes) async {
    if (minutes == null) {
      await _prefs.remove(activeFlightTrailMinutesKey);
    } else {
      await _prefs.setInt(activeFlightTrailMinutesKey, minutes);
    }
  }

  int? clubTrailMinutesDefault() => _prefs.getInt(clubTrailMinutesDefaultKey);

  Future<void> setClubTrailMinutesDefault(int? minutes) async {
    if (minutes == null) {
      await _prefs.remove(clubTrailMinutesDefaultKey);
    } else {
      await _prefs.setInt(clubTrailMinutesDefaultKey, minutes);
    }
  }

  /// Map layer toggle: own live trail/marker (default: ON).
  bool mapLayerOwn() => _prefs.getBool(mapLayerOwnKey) ?? true;

  Future<void> setMapLayerOwn(bool value) =>
      _prefs.setBool(mapLayerOwnKey, value);

  /// Map layer toggle: club aircraft (default: ON).
  bool mapLayerClub() => _prefs.getBool(mapLayerClubKey) ?? true;

  Future<void> setMapLayerClub(bool value) =>
      _prefs.setBool(mapLayerClubKey, value);

  /// Map layer toggle: public aircraft (default: OFF).
  bool mapLayerPublic() => _prefs.getBool(mapLayerPublicKey) ?? false;

  Future<void> setMapLayerPublic(bool value) =>
      _prefs.setBool(mapLayerPublicKey, value);

  /// Radius in km for the Público map layer (default: 20, clamped/snapped to
  /// [publicRadiusKmOptions] within `5..500`).
  int mapPublicRadiusKm() =>
      normalizePublicRadiusKm(_prefs.getInt(mapPublicRadiusKmKey));

  Future<void> setMapPublicRadiusKm(int radiusKm) =>
      _prefs.setInt(mapPublicRadiusKmKey, normalizePublicRadiusKm(radiusKm));

  /// Map view preference: `false` = 2D (default), `true` = 3D.
  bool mapViewIs3d() => _prefs.getString(mapViewModeKey) == '3d';

  Future<void> setMapViewIs3d(bool is3d) =>
      _prefs.setString(mapViewModeKey, is3d ? '3d' : '2d');

  String? activeClubSlug() => _prefs.getString(activeClubSlugKey);

  String? activeClubName() => _prefs.getString(activeClubNameKey);

  String? activeClubId() {
    final raw = _prefs.getString(activeClubIdKey)?.trim();
    return (raw != null && raw.isNotEmpty) ? raw : null;
  }

  String? pendingCheckinSlug() => _prefs.getString(pendingCheckinSlugKey);

  String? pendingCheckinToken() => _prefs.getString(pendingCheckinTokenKey);

  Future<void> setPendingCheckin({String? slug, String? token}) async {
    if (slug == null || slug.isEmpty) {
      await _prefs.remove(pendingCheckinSlugKey);
    } else {
      await _prefs.setString(pendingCheckinSlugKey, slug);
    }
    if (token == null || token.isEmpty) {
      await _prefs.remove(pendingCheckinTokenKey);
    } else {
      await _prefs.setString(pendingCheckinTokenKey, token);
    }
  }

  Future<void> clearPendingCheckin() =>
      setPendingCheckin(slug: null, token: null);

  Future<void> setActiveClub({
    String? slug,
    String? name,
    String? clubId,
  }) async {
    final previousSlug = activeClubSlug();
    if (slug != null &&
        slug.isNotEmpty &&
        slug != previousSlug &&
        (clubId == null || clubId.trim().isEmpty)) {
      await _prefs.remove(activeClubIdKey);
    }
    if (slug == null || slug.isEmpty) {
      await _prefs.remove(activeClubSlugKey);
      await _prefs.remove(activeClubIdKey);
    } else {
      await _prefs.setString(activeClubSlugKey, slug);
    }
    if (name == null || name.isEmpty) {
      await _prefs.remove(activeClubNameKey);
    } else {
      await _prefs.setString(activeClubNameKey, name);
    }
    final trimmedId = clubId?.trim();
    if (trimmedId == null || trimmedId.isEmpty) {
      if (slug == null || slug.isEmpty) {
        await _prefs.remove(activeClubIdKey);
      }
    } else {
      await _prefs.setString(activeClubIdKey, trimmedId);
    }
  }

  /// Cached last verified pilot profile so transient offline startups do not
  /// sign out the user while `/api/club/me` is unreachable.
  PilotProfile? cachedPilotProfile() {
    final raw = _prefs.getString(cachedPilotProfileKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return PilotProfile.fromJson(decoded);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> setCachedPilotProfile(PilotProfile? profile) async {
    if (profile == null) {
      await _prefs.remove(cachedPilotProfileKey);
    } else {
      await _prefs.setString(
        cachedPilotProfileKey,
        jsonEncode(profile.toJson()),
      );
    }
  }

  /// Cached last verified global account profile for offline startups.
  AccountProfile? cachedAccountProfile() {
    final raw = _prefs.getString(cachedAccountProfileKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return AccountProfile.fromJson(decoded);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> setCachedAccountProfile(AccountProfile? profile) async {
    if (profile == null) {
      await _prefs.remove(cachedAccountProfileKey);
    } else {
      await _prefs.setString(
        cachedAccountProfileKey,
        jsonEncode(profile.toJson()),
      );
    }
  }

  /// True once the first signed-in account has resolved the one-time legacy
  /// local-flights choice (adopted or deleted). Persists across restarts so no
  /// other account or guest is ever offered legacy files.
  bool legacyFlightsResolved() =>
      _prefs.getBool(legacyFlightsResolvedKey) ?? false;

  Future<void> setLegacyFlightsResolved(bool value) =>
      _prefs.setBool(legacyFlightsResolvedKey, value);

  /// Hashed account bucket ID (`acct_<hex>`) of the first account offered the
  /// legacy local-flights choice. When that account dismisses without deciding,
  /// only this bucket is offered the choice again.
  String? legacyFlightsClaimantBucket() {
    final raw = _prefs.getString(legacyFlightsClaimantBucketKey)?.trim();
    if (raw == null || raw.isEmpty) return null;
    if (LocalFlightStore.isReservedBucket(raw)) return null;
    final sanitized = LocalFlightStore.sanitizeBucket(raw);
    if (sanitized == LocalFlightStore.guestBucket) return null;
    return sanitized;
  }

  Future<void> setLegacyFlightsClaimantBucket(String? bucket) async {
    final trimmed = bucket?.trim() ?? '';
    if (trimmed.isEmpty) {
      await _prefs.remove(legacyFlightsClaimantBucketKey);
      return;
    }
    if (LocalFlightStore.isReservedBucket(trimmed)) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'Reserved bucket cannot claim legacy flights',
      );
    }
    final sanitized = LocalFlightStore.sanitizeBucket(trimmed);
    if (sanitized == LocalFlightStore.guestBucket) {
      throw ArgumentError.value(
        bucket,
        'bucket',
        'Guest bucket cannot claim legacy flights',
      );
    }
    await _prefs.setString(legacyFlightsClaimantBucketKey, sanitized);
  }

  Map<String, Set<String>> _readGuestFlightsKeptMap() {
    final raw = _prefs.getString(guestFlightsKeptOnPhoneKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return {};
      final out = <String, Set<String>>{};
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (value is List) {
          out[entry.key] = value.whereType<String>().toSet();
        }
      }
      return out;
    } catch (_) {
      return {};
    }
  }

  /// Guest flight IDs that [accountBucket] explicitly chose to leave on this
  /// phone ("Dejarlos en este teléfono"), persisted across sessions/reopens.
  Set<String> keptOnPhoneGuestFlightIds(String accountBucket) {
    if (LocalFlightStore.isReservedBucket(accountBucket)) return const {};
    final sanitized = LocalFlightStore.sanitizeBucket(accountBucket);
    if (sanitized == LocalFlightStore.guestBucket) return const {};
    final map = _readGuestFlightsKeptMap();
    return Set<String>.unmodifiable(map[sanitized] ?? const <String>{});
  }

  Future<void> markGuestFlightsKeptOnPhone(
    String accountBucket,
    Iterable<String> flightIds,
  ) async {
    if (LocalFlightStore.isReservedBucket(accountBucket)) return;
    final sanitized = LocalFlightStore.sanitizeBucket(accountBucket);
    if (sanitized == LocalFlightStore.guestBucket) return;
    final cleanedIds = flightIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    if (cleanedIds.isEmpty) return;
    final map = _readGuestFlightsKeptMap();
    final existing = map.putIfAbsent(sanitized, () => <String>{});
    existing.addAll(cleanedIds);
    final encoded = <String, List<String>>{
      for (final entry in map.entries)
        entry.key: (entry.value.toList()..sort()),
    };
    await _prefs.setString(guestFlightsKeptOnPhoneKey, jsonEncode(encoded));
  }

  /// Last signed-in global account id (or legacy pilot id) used to detect
  /// account changes and clear `fv_personal_device_token` (M-31).
  String? lastSignedInAccountId() {
    final raw = _prefs.getString(lastSignedInAccountIdKey)?.trim();
    return (raw != null && raw.isNotEmpty) ? raw : null;
  }

  Future<void> setLastSignedInAccountId(String? accountId) async {
    final trimmed = accountId?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      await _prefs.remove(lastSignedInAccountIdKey);
    } else {
      await _prefs.setString(lastSignedInAccountIdKey, trimmed);
    }
  }

  bool distressDisclaimerAcknowledged() =>
      _prefs.getBool(distressDisclaimerAckKey) ?? false;

  Future<void> setDistressDisclaimerAcknowledged(bool value) async {
    await _prefs.setBool(distressDisclaimerAckKey, value);
  }

  String? distressActiveAlertUuid() {
    final raw = _prefs.getString(distressActiveAlertUuidKey)?.trim();
    return (raw != null && raw.isNotEmpty) ? raw : null;
  }

  Future<void> setDistressActiveAlertUuid(String? uuid) async {
    await setDistressActiveAlert(uuid: uuid, accountId: null);
  }

  String? distressAlertAccountId() {
    final raw = _prefs.getString(distressAlertAccountIdKey)?.trim();
    return (raw != null && raw.isNotEmpty) ? raw : null;
  }

  /// Persists the active alert uuid and owning account (M-46).
  Future<void> setDistressActiveAlert({String? uuid, String? accountId}) async {
    final trimmed = uuid?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      await _prefs.remove(distressActiveAlertUuidKey);
      await _prefs.remove(distressAlertAccountIdKey);
      return;
    }
    await _prefs.setString(distressActiveAlertUuidKey, trimmed);
    final acct = accountId?.trim();
    if (acct != null && acct.isNotEmpty) {
      await _prefs.setString(distressAlertAccountIdKey, acct);
    }
  }

  /// Last known distress fix for resume/cancel without live GPS (L-123).
  Future<void> setDistressLastFix({
    required String accountId,
    required Map<String, dynamic> fixJson,
  }) async {
    final acct = accountId.trim();
    if (acct.isEmpty) return;
    await _prefs.setString(
      distressLastFixKey,
      jsonEncode({'accountId': acct, 'fix': fixJson}),
    );
  }

  Map<String, dynamic>? distressLastFixForAccount(String? accountId) {
    final acct = accountId?.trim();
    if (acct == null || acct.isEmpty) return null;
    final raw = _prefs.getString(distressLastFixKey)?.trim();
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['accountId']?.toString() != acct) return null;
      final fix = decoded['fix'];
      if (fix is! Map<String, dynamic>) return null;
      return fix;
    } catch (_) {
      return null;
    }
  }

  Future<void> clearDistressLastFix() async {
    await _prefs.remove(distressLastFixKey);
  }

  Future<void> setDistressSavedFailure({
    required String accountId,
    required String code,
  }) async {
    await _prefs.setString(
      distressSavedFailureKey,
      jsonEncode({'accountId': accountId.trim(), 'code': code}),
    );
  }

  String? distressSavedFailureForAccount(String? accountId) {
    final acct = accountId?.trim();
    if (acct == null || acct.isEmpty) return null;
    return _readScopedString(distressSavedFailureKey, acct, field: 'code');
  }

  Future<void> clearDistressSavedFailure() async {
    await _prefs.remove(distressSavedFailureKey);
  }

  Future<void> setDistressAlertAcknowledged({
    required String? accountId,
    required String? alertUuid,
  }) async {
    final acct = accountId?.trim();
    final uuid = alertUuid?.trim();
    if (acct == null || acct.isEmpty || uuid == null || uuid.isEmpty) {
      await _prefs.remove(distressAlertAckKey);
      return;
    }
    await _prefs.setString(
      distressAlertAckKey,
      jsonEncode({'accountId': acct, 'alertUuid': uuid}),
    );
  }

  bool distressAlertAcknowledgedFor(String? accountId, String alertUuid) {
    final acct = accountId?.trim();
    if (acct == null || acct.isEmpty) return false;
    final stored = _readScopedString(
      distressAlertAckKey,
      acct,
      field: 'alertUuid',
    );
    return stored == alertUuid;
  }

  Future<void> setDistressCancelling({
    required String accountId,
    required String alertUuid,
    required bool value,
  }) async {
    final acct = accountId.trim();
    if (!value) {
      final raw = _prefs.getString(distressCancellingKey);
      if (raw != null) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map && decoded['accountId']?.toString() == acct) {
            await _prefs.remove(distressCancellingKey);
          }
        } catch (_) {}
      }
      return;
    }
    await _prefs.setString(
      distressCancellingKey,
      jsonEncode({'accountId': acct, 'alertUuid': alertUuid}),
    );
  }

  bool distressCancellingForAccount(String? accountId) {
    final acct = accountId?.trim();
    if (acct == null || acct.isEmpty) return false;
    return _readScopedString(distressCancellingKey, acct, field: 'alertUuid') !=
        null;
  }

  String? distressCancellingAlertUuid(String? accountId) {
    final acct = accountId?.trim();
    if (acct == null || acct.isEmpty) return null;
    return _readScopedString(distressCancellingKey, acct, field: 'alertUuid');
  }

  Future<void> setDistressSessionWarning({
    required String accountId,
    required bool value,
  }) async {
    final acct = accountId.trim();
    if (!value) {
      await _prefs.remove(distressSessionWarningKey);
      return;
    }
    await _prefs.setString(
      distressSessionWarningKey,
      jsonEncode({'accountId': acct, 'active': true}),
    );
  }

  bool distressSessionWarningForAccount(String? accountId) {
    final acct = accountId?.trim();
    if (acct == null || acct.isEmpty) return false;
    final raw = _prefs.getString(distressSessionWarningKey);
    if (raw == null) return false;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return false;
      return decoded['accountId']?.toString() == acct &&
          decoded['active'] == true;
    } catch (_) {
      return false;
    }
  }

  String? _readScopedString(
    String key,
    String accountId, {
    required String field,
  }) {
    final raw = _prefs.getString(key)?.trim();
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      if (decoded['accountId']?.toString() != accountId) return null;
      final value = decoded[field]?.toString().trim();
      if (value == null || value.isEmpty) return null;
      return value;
    } catch (_) {
      return null;
    }
  }
}
