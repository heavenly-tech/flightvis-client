import 'dart:async';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/widgets.dart';

import '../api/flight_vis_client.dart';
import '../util/magic_link_nonce.dart';
import 'device_install_id.dart';
import '../services/locale_preferences.dart';
import '../storage/fix_upload_queue.dart';
import '../storage/local_flight_store.dart';
import '../storage/pending_magic_link_markers.dart';
import '../storage/preferences_store.dart';
import '../storage/secure_store.dart';
import 'distress_service.dart';

typedef InstallIdProvider = Future<String> Function();
typedef DeviceModelProvider = Future<String?> Function();

/// Wires HTTP client, secure storage, and preferences.
class AppRepository {
  AppRepository({
    required this.secure,
    required this.prefs,
    required this.client,
    InstallIdProvider? installIdProvider,
    DeviceModelProvider? deviceModelProvider,
    DateTime Function()? clock,
  })  : _installIdProvider = installIdProvider ?? DeviceInstallId.getOrCreate,
        _deviceModelProvider = deviceModelProvider ?? _defaultDeviceModel,
        _clock = clock ?? DateTime.now;

  final SecureStore secure;
  final PreferencesStore prefs;
  final FlightVisClient client;
  final InstallIdProvider _installIdProvider;
  final DeviceModelProvider _deviceModelProvider;
  final DateTime Function() _clock;

  DistressService? _distressService;
  DistressService get distress => _distressService ??= DistressService(repo: this);

  int nowMs() => _clock().millisecondsSinceEpoch;

  LocalePreferences get localePrefs => prefs.locale;

  static Future<String?> _defaultDeviceModel() async {
    try {
      final info = DeviceInfoPlugin();
      final android = await info.androidInfo;
      final model = android.model.trim();
      return model.isEmpty ? null : model;
    } catch (_) {
      return null;
    }
  }

  Future<String> readInstallId() => _installIdProvider();

  Future<String?> readDeviceModel() => _deviceModelProvider();

  static Future<AppRepository> create({
    SecureStore? secure,
    PreferencesStore? prefs,
    FlightVisClient? client,
  }) async {
    final secureStore = secure ?? SecureStore();
    final preferences = prefs ?? await PreferencesStore.open();
    final sessionId = await secureStore.readSessionId();
    final accountSessionId = await secureStore.readAccountSessionId();
    final deviceToken = await secureStore.readDeviceToken();
    final personalDeviceToken = await secureStore.readPersonalDeviceToken();
    final api = client ??
        FlightVisClient(
          baseUrl: preferences.baseUrl(),
          sessionId: sessionId,
          accountSessionId: accountSessionId,
          deviceToken: deviceToken,
          personalDeviceToken: personalDeviceToken,
          clubSlug: preferences.activeClubSlug(),
        );
    final repo = AppRepository(secure: secureStore, prefs: preferences, client: api);
    final device = WidgetsBinding.instance.platformDispatcher.locale;
    final resolved = repo.localePrefs.resolveLocale(device);
    repo.client.setAcceptLanguage(repo.localePrefs.apiLocaleTag(resolved));
    return repo;
  }

  void syncApiLocale(Locale locale) {
    client.setAcceptLanguage(localePrefs.apiLocaleTag(locale));
  }

  void syncClubFromPrefs() {
    client.setClubSlug(prefs.activeClubSlug());
  }

  Future<void> setActiveClub({required String slug, String? name, String? clubId}) async {
    await prefs.setActiveClub(slug: slug, name: name, clubId: clubId);
    client.setClubSlug(slug);
  }

  Future<void> persistSession() async {
    final id = client.sessionId;
    if (id == null) {
      await secure.clearSessionId();
    } else {
      await secure.writeSessionId(id);
    }
    final acctId = client.accountSessionId;
    if (acctId == null) {
      await secure.clearAccountSessionId();
    } else {
      await secure.writeAccountSessionId(acctId);
    }
  }

  Future<void> persistDeviceToken(String token) async {
    await secure.writeDeviceToken(token);
    client.setDeviceToken(token);
  }

  Future<void> persistPersonalDeviceToken(String token) async {
    await secure.writePersonalDeviceToken(token);
    client.setPersonalDeviceToken(token);
  }

  /// Clears `fv_personal_device_token` from secure storage and memory (M-31).
  Future<void> clearPersonalDeviceToken() async {
    await secure.clearPersonalDeviceToken();
    client.setPersonalDeviceToken(null);
  }

  /// Optional hook invoked when [clearPersonalDeviceTokenIfAccountChanged]
  /// detects an account switch (L-93 durable fix queue + upload queue purge).
  Future<void> Function()? onAccountSwitchedForL93;

  /// Clears `fv_personal_device_token` whenever the signed-in account id
  /// changes (M-31), and persists [newAccountId] as the active account id.
  /// Returns `true` when an account switch was detected and the token cleared.
  Future<bool> clearPersonalDeviceTokenIfAccountChanged(
    String newAccountId,
  ) async {
    final normalized = newAccountId.trim();
    if (normalized.isEmpty) return false;
    final pilotId = prefs.cachedPilotProfile()?.id?.trim();
    final accountId = prefs.cachedAccountProfile()?.id?.trim();
    if (pilotId != null &&
        pilotId.isNotEmpty &&
        normalized == pilotId &&
        (accountId == null || accountId.isEmpty || normalized != accountId)) {
      return false;
    }
    final previous = (prefs.lastSignedInAccountId() ??
            prefs.cachedAccountProfile()?.id)
        ?.trim();
    final hadPreviousAccount =
        previous != null && previous.isNotEmpty;
    final changed = hadPreviousAccount && previous != normalized;
    if (changed) {
      await clearPersonalDeviceToken();
      await onAccountSwitchedForL93?.call();
      unawaited(
        distress.onDifferentAccountSignedIn(normalized).catchError((_) {}),
      );
    }
    await prefs.setLastSignedInAccountId(normalized);
    return changed;
  }

  /// Account buckets whose on-disk upload queues should be purged on auth reset.
  Set<String> uploadQueueBucketsForAuthReset({
    PilotProfile? pilot,
    AccountProfile? account,
  }) {
    return <String>{
      LocalFlightStore.guestBucket,
      LocalFlightStore.bucketForPilot(pilot),
      LocalFlightStore.bucketForPilotId(account?.id),
      LocalFlightStore.bucketForPilotId(prefs.cachedPilotProfile()?.id),
      LocalFlightStore.bucketForPilotId(prefs.cachedAccountProfile()?.id),
      LocalFlightStore.bucketForPilotId(prefs.lastSignedInAccountId()),
    };
  }

  /// Clears Dart [FileFixUploadQueueStore] JSONL queues for [buckets] (L-93).
  Future<void> clearUploadQueuesForBuckets(Iterable<String> buckets) async {
    final seen = <String>{};
    for (final raw in buckets) {
      final bucket = LocalFlightStore.sanitizeBucket(raw);
      if (bucket.isEmpty || !seen.add(bucket)) continue;
      try {
        await FileFixUploadQueueStore(accountBucket: bucket).clear();
      } catch (_) {
        // Best-effort during auth reset (e.g. missing path_provider in unit tests).
      }
    }
  }

  Future<String?> readDeviceTokenForMode(String flightMode) async {
    if (flightMode == 'personal') {
      final inMem = client.personalDeviceToken?.trim();
      if (inMem != null && inMem.isNotEmpty) return inMem;
      final stored = (await secure.readPersonalDeviceToken())?.trim();
      if (stored != null && stored.isNotEmpty) {
        client.setPersonalDeviceToken(stored);
        return stored;
      }
      return null;
    }
    final inMem = client.deviceToken?.trim();
    if (inMem != null && inMem.isNotEmpty) return inMem;
    final stored = (await secure.readDeviceToken())?.trim();
    if (stored != null && stored.isNotEmpty) {
      client.setDeviceToken(stored);
      return stored;
    }
    return null;
  }

  void refreshBaseUrl() {
    client.baseUrl = prefs.baseUrl();
  }

  /// Ensures a club device bearer token exists when a session is active.
  ///
  /// When there is no session, skips `POST /api/me/devices` so anonymous/guest
  /// startup never triggers or surfaces a 401.
  Future<void> ensureDeviceRegistered({bool preferPilotRegistration = false}) async {
    final existing = (await secure.readDeviceToken())?.trim();
    if (existing != null && existing.length >= 32) {
      client.setDeviceToken(existing);
      return;
    }
    if (!client.hasSession) {
      final storedSession = (await secure.readSessionId())?.trim();
      if (storedSession != null && storedSession.isNotEmpty) {
        client.setSessionId(storedSession);
      }
    }
    if (!client.hasAccountSession) {
      final storedAcct = (await secure.readAccountSessionId())?.trim();
      if (storedAcct != null && storedAcct.isNotEmpty) {
        client.setAccountSessionId(storedAcct);
      }
    }
    if (!client.hasAnySession) return;
    final reg = await client.registerDevice(
      installId: await _installIdProvider(),
      model: await _deviceModelProvider(),
    );
    if (reg != null && reg.token.isNotEmpty) {
      await persistDeviceToken(reg.token);
    }
  }

  /// Ensures a personal (club-less) device bearer token exists via
  /// `POST /api/account/devices {mode: "personal"}` without overwriting any
  /// club device token.
  Future<String> ensurePersonalDeviceRegistered() async {
    final inMem = client.personalDeviceToken?.trim();
    if (inMem != null && inMem.length >= 32) {
      return inMem;
    }
    final existing = (await secure.readPersonalDeviceToken())?.trim();
    if (existing != null && existing.length >= 32) {
      client.setPersonalDeviceToken(existing);
      return existing;
    }
    if (!client.hasAccountSession) {
      final storedAcct = (await secure.readAccountSessionId())?.trim();
      if (storedAcct != null && storedAcct.isNotEmpty) {
        client.setAccountSessionId(storedAcct);
      }
    }
    final reg = await client.registerAccountDevice(
      mode: 'personal',
      installId: await _installIdProvider(),
      label: 'Android',
      model: await _deviceModelProvider(),
    );
    await persistPersonalDeviceToken(reg.token);
    return reg.token;
  }

  /// Submits a rotating QR (`v1.…`) or browser-landing handoff/claim (`h1.…`)
  /// token to `POST /api/checkin`.
  ///
  /// For a first-scan guest with no session and no device token:
  /// 1. Opens an anonymous guest session via `POST /api/devices/anonymous`.
  /// 2. Posts the token to `POST /api/checkin` with the guest session cookie.
  /// 3. Persists the server-issued device token (`result.deviceToken`, never
  ///    the raw `deviceId`) so tracking sends `id=<deviceToken>` to `/api/osmand`.
  /// 4. Also handles E1 multi-club check-ins where the server mints/reuses a
  ///    target-club device token without rebinding the old club or personal device.
  Future<CheckinResult> submitCheckin(
    String token, {
    String? clubSlug,
  }) async {
    syncClubFromPrefs();
    if (!client.hasDeviceToken) {
      final storedToken = (await secure.readDeviceToken())?.trim();
      if (storedToken != null && storedToken.isNotEmpty) {
        client.setDeviceToken(storedToken);
      }
    }
    if (!client.hasSession) {
      final storedSession = (await secure.readSessionId())?.trim();
      if (storedSession != null && storedSession.isNotEmpty) {
        client.setSessionId(storedSession);
      }
    }
    if (!client.hasAccountSession) {
      final storedAcct = (await secure.readAccountSessionId())?.trim();
      if (storedAcct != null && storedAcct.isNotEmpty) {
        client.setAccountSessionId(storedAcct);
      }
    }
    if (!client.hasDeviceToken && !client.hasAnySession) {
      await client.startGuestSession(name: 'Android');
      await persistSession();
    }
    String? installId;
    String? model;
    if (client.hasAccountSession) {
      try {
        installId = await _installIdProvider();
      } catch (_) {}
      model = await _deviceModelProvider();
    }
    final result = await client.checkin(
      token,
      clubSlug: clubSlug,
      installId: installId,
      label: installId != null ? 'Android' : null,
      model: model,
    );
    final issuedToken = result.deviceToken?.trim();
    if (issuedToken != null && issuedToken.isNotEmpty) {
      await persistDeviceToken(issuedToken);
    } else if (!client.hasDeviceToken && client.hasAnySession) {
      try {
        await ensureDeviceRegistered();
      } catch (_) {}
    }
    final expiresMs = result.expiresAtEpochMs();
    await prefs.setCheckinExpiresAtMs(expiresMs);
    await applyCheckinClub(result, fallbackSlug: clubSlug);
    return result;
  }

  Future<List<PendingMagicLinkRequest>> _readPendingMagicLinkMarkers() async {
    final raw = await secure.readPendingMagicLinkRequestJson();
    if (raw == null || raw.isEmpty) return const [];
    return decodePendingMagicLinkMarkers(raw);
  }

  Future<void> _writePendingMagicLinkMarkers(
    List<PendingMagicLinkRequest> markers,
  ) async {
    if (markers.isEmpty) {
      await secure.clearPendingMagicLinkRequest();
      return;
    }
    await secure.writePendingMagicLinkRequestJson(
      encodePendingMagicLinkMarkers(markers),
    );
  }

  /// Reads the device-bound magic-link pending marker (nonce + email in secure
  /// storage only — M-33).
  Future<PendingMagicLinkRequest?> pendingMagicLinkRequest() async {
    final now = nowMs();
    return pickNewestFreshPendingMarker(
      await _readPendingMagicLinkMarkers(),
      now,
    );
  }

  /// Pending marker whose nonce should be sent on `magic/complete` (L-110).
  Future<PendingMagicLinkRequest?> pendingMagicLinkRequestForComplete({
    String? emailHint,
  }) async {
    final now = nowMs();
    return pickPendingMarkerForComplete(
      await _readPendingMagicLinkMarkers(),
      now,
      emailHint: emailHint,
    );
  }

  Future<void> clearPendingMagicLinkRequest() async {
    await secure.clearPendingMagicLinkRequest();
  }

  Future<PendingMagicLinkRequest> recordMagicLinkRequest({
    required String email,
    int? nowMs,
    Duration ttl = PreferencesStore.magicLinkRequestTtl,
    String? nonce,
  }) async {
    final effectiveNow = nowMs ?? this.nowMs();
    final effectiveNonce = (nonce != null && nonce.trim().isNotEmpty)
        ? nonce.trim()
        : generateMagicLinkRequestNonce();
    final marker = PendingMagicLinkRequest(
      nonce: effectiveNonce,
      email: email.trim(),
      expiresAtMs: effectiveNow + ttl.inMilliseconds,
    );
    final existing = await _readPendingMagicLinkMarkers();
    final withoutDup = [
      for (final m in existing)
        if (m.nonce != marker.nonce) m,
      marker,
    ];
    final trimmed = trimPendingMagicLinkMarkers(
      withoutDup,
      effectiveNow,
    );
    await _writePendingMagicLinkMarkers(trimmed);
    return marker;
  }

  /// Sends `POST /api/account/magic-link` with a fresh CSPRNG nonce and records
  /// the pending marker on this device (M-33).
  Future<PendingMagicLinkRequest> requestAccountMagicLink(String email) async {
    final nonce = generateMagicLinkRequestNonce();
    final marker = await recordMagicLinkRequest(email: email, nonce: nonce);
    refreshBaseUrl();
    await client.sendAccountMagicLink(
      email,
      nonce: nonce,
      locale: client.acceptLanguage,
    );
    return marker;
  }

  /// In-app signup with device-bound nonce (M-40): record marker, then POST signup.
  Future<PendingMagicLinkRequest> requestAccountSignup({
    required String email,
    String? password,
    String? clubSlug,
  }) async {
    final nonce = generateMagicLinkRequestNonce();
    final marker = await recordMagicLinkRequest(email: email, nonce: nonce);
    refreshBaseUrl();
    await client.accountSignup(
      email: email,
      nonce: nonce,
      password: password,
      clubSlug: clubSlug,
    );
    return marker;
  }

  Future<void> applyCheckinClub(CheckinResult result, {String? fallbackSlug}) async {
    final slug = result.clubSlug ?? fallbackSlug;
    var name = result.clubName;
    var clubId = result.clubId;
    if (slug != null) {
      if (name == null || name.isEmpty) {
        try {
          final club = await client.fetchClub(slug);
          name = club.name;
          clubId ??= club.id;
        } catch (_) {
          name = slug;
        }
      }
      await setActiveClub(slug: slug, name: name, clubId: clubId);
    }
  }
}