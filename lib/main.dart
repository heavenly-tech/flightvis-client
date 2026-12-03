import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import 'api/flight_vis_client.dart';
import 'app_config.dart';
import 'app_shell.dart';
import 'ci_test_keys.dart';
import 'l10n/pilot_l10n.dart';
import 'models/local_flight.dart';
import 'screens/checkin_screen.dart';
import 'screens/home_hub_screen.dart';
import 'screens/local_flight_screen.dart';
import 'screens/login_screen.dart';
import 'screens/permissions_onboarding_screen.dart';
import 'screens/tracking_screen.dart';
import 'services/app_repository.dart';
import 'services/fix_upload_clear.dart';
import 'services/fix_upload_worker.dart';
import 'services/account_magic_complete.dart';
import 'services/magic_link_confirm_email.dart';
import 'services/magic_link_errors.dart';
import 'services/deep_link_dispatcher.dart';
import 'services/device_location_provider.dart';
import 'services/flight_permissions.dart';
import 'services/flight_start_mode.dart';
import 'services/local_flight_recorder.dart';
import 'services/tracking_lifecycle.dart';
import 'services/tracking_service.dart';
import 'services/gpx_flight_upload_worker.dart';
import 'services/local_gpx_export.dart';
import 'services/imported_gpx_library.dart';
import 'widgets/gpx_export_sheet.dart';
import 'storage/fix_upload_queue.dart';
import 'storage/gpx_flight_upload_queue.dart';
import 'storage/gpx_import_idempotency_store.dart';
import 'storage/local_flight_migration.dart';
import 'storage/local_flight_store.dart';
import 'storage/preferences_store.dart';
import 'util/checkin_expiry_format.dart';
import 'util/flight_deep_link.dart';

Future<AppRepository> createAppRepository() => AppRepository.create();

/// Widget/integration tests invoke the real post-login handler without UI.
@visibleForTesting
Future<void> Function()? flightVisAppOnLoggedInTestHook;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  CheckinExpiryFormat.ensureInitialized();
  unawaited(LocalGpxExport.sweepStaleExportFiles());
  final repo = await createAppRepository();
  runApp(FlightVisApp(repo: repo));
}

class FlightVisApp extends StatefulWidget {
  const FlightVisApp({
    super.key,
    required this.repo,
    this.bindPlatformDeepLinks = true,
    this.stopStickyTrackerOnRestore = true,
    this.trackingService,
    this.permissions,
    this.deviceLocationProvider,
    this.localRecorder,
    this.localFlightStore,
    this.uploadQueue,
    this.gpxUploadQueue,
    this.uploadWorker,
    this.tileProvider,
    this.enableMapPolling,
    this.profileRetryDelay = const Duration(seconds: 5),
    this.clock,
    this.autoStartDistress = true,
    this.gpxExportTempDirectory,
  });

  final AppRepository repo;

  /// Widget tests set this to false to skip `app_links` platform setup.
  @visibleForTesting
  final bool bindPlatformDeepLinks;

  /// When false, widget tests avoid native Traccar [TrackingService.stop] on restore (L-33).
  @visibleForTesting
  final bool stopStickyTrackerOnRestore;

  /// Optional injectable [TrackingService] for widget tests.
  final TrackingService? trackingService;

  /// Optional injectable permissions adapter for widget tests.
  final FlightPermissionsClient? permissions;

  /// Optional injectable last-known location provider for tests.
  final DeviceLocationProvider? deviceLocationProvider;

  /// Optional injectable local-only flight recorder for tests.
  final LocalFlightRecorder? localRecorder;

  /// Optional injectable local flight store for tests.
  final LocalFlightStore? localFlightStore;

  /// Optional injectable store-and-forward upload queue for tests.
  final FixUploadQueueStore? uploadQueue;

  /// Optional injectable GPX flight upload queue for tests.
  final GpxFlightUploadQueue? gpxUploadQueue;

  /// Optional live upload worker coordinating queue clears (L-101).
  final FixUploadWorker? uploadWorker;

  /// Optional injectable map tile provider for tests.
  final TileProvider? tileProvider;

  /// Optional override for map polling in widget tests.
  final bool? enableMapPolling;

  /// Backoff delay before retrying `/api/club/me` after a transient error.
  final Duration profileRetryDelay;

  /// Optional injectable wall clock for deterministic expiry checks (M-30).
  final DateTime Function()? clock;

  /// When false, tracking/local flight screens skip auto distress init (widget tests).
  @visibleForTesting
  final bool autoStartDistress;

  /// Temp directory that holds shared GPX copies. Tests pass a directory they
  /// can inspect. Production uses the platform temp directory.
  @visibleForTesting
  final Future<Directory> Function()? gpxExportTempDirectory;

  @override
  State<FlightVisApp> createState() => _FlightVisAppState();
}

class _FlightVisAppState extends State<FlightVisApp>
    with WidgetsBindingObserver {
  late final TrackingService _defaultTracking;
  final _deepLinks = DeepLinkDispatcher();
  final _navigatorKey = GlobalKey<NavigatorState>();
  late final LocalFlightRecorder _defaultLocalRecorder;
  late final LocalFlightStore _defaultLocalFlightStore;
  late final GpxFlightUploadQueue _defaultGpxUploadQueue;
  GpxFlightUploadWorker? _gpxUploadWorker;

  _Flow _flow = _Flow.loading;
  PilotProfile? _pilot;
  AccountProfile? _accountProfile;
  String? _flightId;
  String? _tail;
  String _activeFlightMode = 'club';
  String? _localTail;
  LocalFlightReason _localReason = LocalFlightReason.signedOut;
  bool _appReady = false;
  bool _sessionExpiredNotice = false;
  bool _clubUnavailableNotice = false;
  String? _magicLinkNotice;
  bool _magicLinkNoticeIsError = false;
  String? _magicLinkNoticeActionLabel;
  VoidCallback? _magicLinkNoticeAction;
  bool _profileRetryPending = false;
  int _localFlightsRevision = 0;
  bool _migrationPromptOpen = false;
  bool _magicConfirmOpen = false;
  Timer? _profileRetryTimer;
  CheckinDeepLink? _queuedCheckin;
  AccountMagicLinkDeepLink? _queuedAccountMagicLink;
  bool _checkinRouteOpen = false;
  late Locale _locale;

  int _nowMs() =>
      widget.clock?.call().millisecondsSinceEpoch ?? widget.repo.nowMs();

  TrackingService get _tracking => widget.trackingService ?? _defaultTracking;

  LocalFlightRecorder get _localRecorder =>
      widget.localRecorder ?? _defaultLocalRecorder;

  LocalFlightStore get _localFlightStore =>
      widget.localFlightStore ?? _defaultLocalFlightStore;

  String get _currentFlightBucket => LocalFlightStore.bucketForPilot(_pilot);

  @override
  void initState() {
    super.initState();
    _defaultTracking = TrackingService();
    _defaultLocalRecorder = PlatformLocalFlightRecorder();
    _defaultLocalFlightStore = FileLocalFlightStore();
    _defaultGpxUploadQueue =
        widget.gpxUploadQueue ?? FileGpxFlightUploadQueue();
  _gpxUploadWorker = GpxFlightUploadWorker(
      queue: _defaultGpxUploadQueue,
      flightStore: _localFlightStore,
      importFlight: ({
        required String gpxBody,
        required String flightUuid,
        String? clubId,
        String? tail,
      }) =>
          widget.repo.client.importMeFlight(
            gpxBody: gpxBody,
            flightUuid: flightUuid,
            clubId: clubId,
            tail: tail,
          ),
      importFlightBytes: ({
        required List<int> gpxBytes,
        required String flightUuid,
        String? clubId,
        String? tail,
      }) =>
          widget.repo.client.importMeFlightBytes(
            gpxBytes: gpxBytes,
            flightUuid: flightUuid,
            clubId: clubId,
            tail: tail,
          ),
      currentAccountBucket: () {
        final bucket = _currentFlightBucket;
        return bucket == LocalFlightStore.guestBucket ? null : bucket;
      },
      hasAuth: () => widget.repo.client.hasAnySession,
      onFlightUpdated: (_, _) {
        if (mounted) setState(() => _localFlightsRevision++);
      },
    );
    WidgetsBinding.instance.addObserver(this);
    final device = WidgetsBinding.instance.platformDispatcher.locale;
    _locale = widget.repo.localePrefs.resolveLocale(device);
    widget.repo.syncApiLocale(_locale);
    widget.repo.onAccountSwitchedForL93 = _clearL93AuthState;
    DeepLinkTestHooks.handler = _onDeepLink;
    if (widget.bindPlatformDeepLinks) {
      _deepLinks.bind(_onDeepLink);
    }
    if (widget.autoStartDistress && !AppConfig.screenshotTest) {
      widget.repo.distress.ensureStarted();
    }
    _restore();
    flightVisAppOnLoggedInTestHook = _onLoggedIn;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_showRecoveredGpxSave());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _profileRetryTimer?.cancel();
    _profileRetryTimer = null;
    if (flightVisAppOnLoggedInTestHook == _onLoggedIn) {
      flightVisAppOnLoggedInTestHook = null;
    }
    if (DeepLinkTestHooks.handler == _onDeepLink) {
      DeepLinkTestHooks.handler = null;
    }
    _deepLinks.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_showRecoveredGpxSave());
      unawaited(_gpxUploadWorker?.onAppResume());
      if (_profileRetryPending) {
        unawaited(_retryProfileRefresh());
      }
    }
  }

  Future<void> _showRecoveredGpxSave() async {
    final outcome = await LocalGpxExport.consumePendingSave();
    if (outcome == null || !mounted) return;
    final ctx = _navigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final message = localFlightGpxSaveMessage(ctx.pilotL10n, outcome);
    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _onLocalFlightSaved(
    LocalFlight flight,
    String storageBucket,
  ) async {
    setState(() => _localFlightsRevision++);
    await _gpxUploadWorker?.enqueueAfterLocalSave(flight, storageBucket);
  }

  Future<void> _onDeepLink(ParsedDeepLink link) async {
    if (link is AppHomeDeepLink) {
      if (!_appReady) return;
      if (_flow == _Flow.tracking || _flow == _Flow.localTracking) return;
      if (mounted) _goHub();
      return;
    }
    if (link is AccountMagicLinkDeepLink) {
      if (!_appReady) {
        _queuedAccountMagicLink = link;
        return;
      }
      await _handleAccountMagicLink(link);
      return;
    }
    if (link is MagicLinkDeepLink) {
      try {
        var pilot = await widget.repo.client.completeMagicLink(
          link.token,
          clubSlug: widget.repo.prefs.activeClubSlug() ?? widget.repo.client.clubSlug,
        );
        if (!pilot.isApproved) return;
        try {
          final me = await widget.repo.client.meProfile();
          if (me != null) pilot = me;
        } catch (_) {}
        await widget.repo.clearPendingMagicLinkRequest();
        await widget.repo.persistSession();
        await widget.repo.prefs.setCachedPilotProfile(pilot);
        await widget.repo.ensureDeviceRegistered(preferPilotRegistration: true);
        if (mounted) {
          setState(() {
            _pilot = pilot;
            _sessionExpiredNotice = false;
            _clubUnavailableNotice = false;
            _profileRetryPending = false;
          });
          _profileRetryTimer?.cancel();
          await _resumePendingCheckin();
          if (_queuedCheckin == null) {
            _goHub();
            unawaited(_maybePromptLocalFlightsMigration());
          }
        }
      } catch (_) {}
      return;
    }
    if (link is CheckinDeepLink) {
      await _rememberPendingCheckin(link);
      if (!_appReady) {
        _queuedCheckin = link;
        return;
      }
      await _presentCheckinDeepLink(link);
    }
  }

  Future<void> _handleAccountMagicLink(AccountMagicLinkDeepLink link) async {
    final now = _nowMs();
    final pendingReq = await widget.repo.pendingMagicLinkRequest();
    final freshPending =
        (pendingReq != null && pendingReq.isFresh(now)) ? pendingReq : null;
    // No fresh marker (missing or stale): peek the account, confirm that email,
    // then complete without a nonce. A fresh marker keeps its nonce and skips
    // the peek.
    final PendingMagicLinkRequest? markerToSend;
    if (freshPending == null) {
      markerToSend = null;
    } else {
      final completeReq = await widget.repo.pendingMagicLinkRequestForComplete(
        emailHint: link.email,
      );
      markerToSend = completeReq ?? freshPending;
    }
    final binding = accountMagicCompleteBinding(markerToSend);

    final isSignedIn =
        (_pilot != null && _pilot!.isApproved) ||
            widget.repo.client.hasAnySession;
    final isTracking = _flow == _Flow.tracking ||
        _flow == _Flow.localTracking ||
        widget.repo.prefs.activeFlightId() != null;
    final autoComplete = shouldAutoCompleteAccountMagicLink(
      pendingRequest: freshPending,
      nowMs: now,
      isSignedIn: isSignedIn,
      isTracking: isTracking,
    );

    // A complete that omits nonce must show the peeked account first.
    // The requesting phone still completes with its own nonce and skips the peek.
    if (binding.nonce == null) {
      await _signInFromPeekedMagicLink(link: link, isTracking: isTracking);
      return;
    }

    if (!autoComplete) {
      if (_magicConfirmOpen) return;
      _magicConfirmOpen = true;
      bool? confirmed;
      try {
        final ctx = await _waitForNavigatorContext();
        if (!mounted || ctx == null || !ctx.mounted) return;
        final l10n = ctx.pilotL10n;
        final confirmEmail = isSignedIn
            ? null
            : resolveMagicLinkConfirmTitleEmail(
                pending: freshPending,
                account: _accountProfile,
                pilot: _pilot,
                link: link,
              );
        final title = isSignedIn
            ? l10n.magicLinkConfirmTitleGeneric
            : (confirmEmail != null
                ? l10n.magicLinkConfirmTitleWithEmail(confirmEmail)
                : l10n.magicLinkConfirmTitleGeneric);
        confirmed = await showDialog<bool>(
          context: ctx,
          barrierDismissible: true,
          builder: (dialogCtx) => AlertDialog(
            key: FlightVisTestKeys.magicLinkConfirmDialog,
            title: Text(title),
            content: isTracking
                ? Text(l10n.magicLinkConfirmTrackingWarning)
                : null,
            actions: [
              TextButton(
                key: FlightVisTestKeys.magicLinkConfirmCancel,
                onPressed: () => Navigator.pop(dialogCtx, false),
                child: Text(l10n.cancelButton),
              ),
              FilledButton(
                key: FlightVisTestKeys.magicLinkConfirmProceed,
                onPressed: () => Navigator.pop(dialogCtx, true),
                child: Text(l10n.pilotSignInButton),
              ),
            ],
          ),
        );
      } finally {
        _magicConfirmOpen = false;
      }
      if (confirmed != true) {
        if (confirmed == false) {
          await widget.repo.clearPendingMagicLinkRequest();
        }
        return;
      }
      if (!mounted) return;

      await _releaseTrackingBeforeMagicComplete();
    }

    try {
      widget.repo.refreshBaseUrl();
      String? installId;
      try {
        installId = await widget.repo.readInstallId();
      } catch (_) {}
      final model = await widget.repo.readDeviceModel();
      final prevClubSession = widget.repo.client.sessionId;
      // HTTP 200 signs in even when nonceMatched is false. Never log the
      // token or nonce. A pending signup password stays on the requesting
      // device: the body has no password, and the signup-nonce cookie is
      // attached only when [binding] sends this device's nonce.
      final auth = await widget.repo.client.completeAccountMagicLink(
        link.token,
        nonce: binding.nonce,
        applyPendingSignupPassword: binding.applyPendingSignupPassword,
        purpose: link.purpose,
        installId: installId,
        label: 'Android',
        model: model,
      );
      await _presentCompletedAccountMagic(
        auth: auth,
        prevClubSession: prevClubSession,
      );
    } on FlightVisException catch (e) {
      if (isAccountMagicLinkNonceMismatchError(e)) {
        // Token stays redeemable. Offer a nonceless retry behind the peeked
        // email. Declining keeps the local marker and any session.
        await _retryAccountMagicLinkWithoutNonce(link);
        return;
      }
      final wrongNonce = isAccountMagicLinkWrongNonceError(e);
      await _abortAccountMagicLinkAuth(clearPending: !wrongNonce);
      if (isAccountMagicLinkConsumedError(e)) {
        _setMagicLinkFailureNotice(consumed: true);
      } else {
        _setMagicLinkFailureNotice(generic: true);
      }
    } catch (_) {
      await _abortAccountMagicLinkAuth();
      _setMagicLinkFailureNotice(generic: true);
    }
  }

  Future<void> _signInFromPeekedMagicLink({
    required AccountMagicLinkDeepLink link,
    required bool isTracking,
  }) async {
    if (_magicConfirmOpen) return;
    final email = await _peekAccountMagicEmailForConfirm(link.token);
    if (email == null || !mounted) return;
    final confirmed = await _confirmPeekedAccountMagicLink(
      email: email,
      isTracking: isTracking,
    );
    if (confirmed != true) {
      if (confirmed == false) {
        await widget.repo.clearPendingMagicLinkRequest();
      }
      return;
    }
    if (!mounted) return;
    await _releaseTrackingBeforeMagicComplete();
    await _finishPeekedMagicSignIn(link);
  }

  Future<void> _retryAccountMagicLinkWithoutNonce(
    AccountMagicLinkDeepLink link,
  ) async {
    final email = await _peekAccountMagicEmailForConfirm(link.token);
    if (email == null || !mounted) return;
    final isTracking = _flow == _Flow.tracking ||
        _flow == _Flow.localTracking ||
        widget.repo.prefs.activeFlightId() != null;
    final confirmed = await _confirmPeekedAccountMagicLink(
      email: email,
      isTracking: isTracking,
    );
    if (confirmed != true || !mounted) {
      _setMagicLinkFailureNotice(nonceMismatch: true);
      return;
    }
    await _releaseTrackingBeforeMagicComplete();
    await _finishPeekedMagicSignIn(link);
  }

  /// Completes without a nonce and without a pending signup password.
  Future<void> _finishPeekedMagicSignIn(AccountMagicLinkDeepLink link) async {
    try {
      widget.repo.refreshBaseUrl();
      String? installId;
      try {
        installId = await widget.repo.readInstallId();
      } catch (_) {}
      final model = await widget.repo.readDeviceModel();
      final prevClubSession = widget.repo.client.sessionId;
      final auth = await widget.repo.client.completeAccountMagicLink(
        link.token,
        applyPendingSignupPassword: false,
        purpose: link.purpose,
        installId: installId,
        label: 'Android',
        model: model,
      );
      await _presentCompletedAccountMagic(
        auth: auth,
        prevClubSession: prevClubSession,
      );
    } on FlightVisException catch (e) {
      if (isAccountMagicLinkNonceMismatchError(e)) {
        _setMagicLinkFailureNotice(nonceMismatch: true);
        return;
      }
      final wrongNonce = isAccountMagicLinkWrongNonceError(e);
      await _abortAccountMagicLinkAuth(clearPending: !wrongNonce);
      if (isAccountMagicLinkConsumedError(e)) {
        _setMagicLinkFailureNotice(consumed: true);
      } else {
        _setMagicLinkFailureNotice(generic: true);
      }
    } catch (_) {
      await _abortAccountMagicLinkAuth();
      _setMagicLinkFailureNotice(generic: true);
    }
  }

  Future<void> _presentCompletedAccountMagic({
    required AccountAuthResult auth,
    required String? prevClubSession,
  }) async {
    await widget.repo.clearPendingMagicLinkRequest();
    final accountChanged = await widget.repo
        .clearPersonalDeviceTokenIfAccountChanged(auth.profile.id);
    if (accountChanged && auth.profile.activeMembershipId == null) {
      if (widget.repo.client.sessionId == prevClubSession) {
        widget.repo.client.setSessionId(null);
      }
      await widget.repo.prefs.setCheckinExpiresAtMs(null);
      await widget.repo.prefs.setActiveClub(slug: null, name: null);
      widget.repo.client.setClubSlug(null);
    }
    await widget.repo.persistSession();
    final device = auth.device;
    if (device != null && device.token.isNotEmpty) {
      if (auth.profile.activeMembershipId == null) {
        await widget.repo.persistPersonalDeviceToken(device.token);
      } else {
        await widget.repo.persistDeviceToken(device.token);
      }
    }
    var account = auth.profile;
    try {
      final fresh = await widget.repo.client.accountMe();
      if (fresh != null) account = fresh;
    } catch (_) {}
    await widget.repo.clearPersonalDeviceTokenIfAccountChanged(account.id);
    await widget.repo.prefs.setCachedAccountProfile(account);
    PilotProfile? pilot;
    final activeMem = account.activeMembership;
    if (activeMem != null) {
      await widget.repo.setActiveClub(
        slug: activeMem.slug,
        name: activeMem.name,
      );
      try {
        pilot = await widget.repo.client.meProfile();
      } catch (_) {}
    }
    pilot ??= account.toPersonalPilotProfile();
    await widget.repo.prefs.setCachedPilotProfile(pilot);
    if (!mounted) return;
    final keepSignedIn = await _confirmMagicLinkIdentity(account.email);
    if (!mounted) return;
    if (!keepSignedIn) {
      await _logout(bypassDistressWarning: true);
      return;
    }
    setState(() {
      _accountProfile = account;
      _pilot = pilot;
      _sessionExpiredNotice = false;
      _clubUnavailableNotice = false;
      _profileRetryPending = false;
      _magicLinkNotice = null;
      _magicLinkNoticeIsError = false;
      _magicLinkNoticeAction = null;
      _magicLinkNoticeActionLabel = null;
    });
    _profileRetryTimer?.cancel();
    await _resumePendingCheckin();
    if (_queuedCheckin == null) {
      _goHub();
      unawaited(_maybePromptLocalFlightsMigration());
    }
  }

  Future<String?> _peekAccountMagicEmailForConfirm(String token) async {
    try {
      return await widget.repo.client.peekAccountMagicEmail(token);
    } on FlightVisException catch (e) {
      if (e.statusCode == 400) {
        _setMagicLinkFailureNotice(peekInvalid: true);
      } else if (e.statusCode == 410) {
        _setMagicLinkFailureNotice(peekExpired: true);
      } else {
        _setMagicLinkFailureNotice(peekUnavailable: true);
      }
      return null;
    } catch (_) {
      _setMagicLinkFailureNotice(peekUnavailable: true);
      return null;
    }
  }

  Future<bool?> _confirmPeekedAccountMagicLink({
    required String email,
    required bool isTracking,
  }) async {
    if (_magicConfirmOpen) return null;
    _magicConfirmOpen = true;
    try {
      final ctx = await _waitForNavigatorContext();
      if (!mounted || ctx == null || !ctx.mounted) return null;
      final l10n = ctx.pilotL10n;
      return await showDialog<bool>(
        context: ctx,
        barrierDismissible: true,
        builder: (dialogCtx) => AlertDialog(
          key: FlightVisTestKeys.magicLinkConfirmDialog,
          title: Text(l10n.magicLinkConfirmPeekedEmail(email)),
          content: isTracking
              ? Text(l10n.magicLinkConfirmTrackingWarning)
              : null,
          actions: [
            TextButton(
              key: FlightVisTestKeys.magicLinkConfirmCancel,
              onPressed: () => Navigator.pop(dialogCtx, false),
              child: Text(l10n.cancelButton),
            ),
            FilledButton(
              key: FlightVisTestKeys.magicLinkConfirmProceed,
              onPressed: () => Navigator.pop(dialogCtx, true),
              child: Text(l10n.pilotSignInButton),
            ),
          ],
        ),
      );
    } finally {
      _magicConfirmOpen = false;
    }
  }

  Future<void> _releaseTrackingBeforeMagicComplete() async {
    if (_flow == _Flow.tracking ||
        widget.repo.prefs.activeFlightId() != null) {
      await _stopClubTrackingAndClearCheckin();
      if (mounted && _flow == _Flow.tracking) {
        setState(() => _flow = _Flow.hub);
      }
    } else if (_flow == _Flow.localTracking) {
      try {
        await _localRecorder.stop();
      } catch (_) {}
      _localTail = null;
      if (mounted) {
        setState(() => _flow = _Flow.hub);
      }
    }
  }

  Future<void> _abortAccountMagicLinkAuth({
    bool clearPending = true,
    bool serverLogout = false,
  }) async {
    if (serverLogout) {
      try {
        await widget.repo.client.logout();
      } catch (_) {}
    }
    widget.repo.client.setSessionId(null);
    widget.repo.client.setAccountSessionId(null);
    widget.repo.client.setDeviceToken(null);
    await widget.repo.secure.clearSessionId();
    await widget.repo.secure.clearAccountSessionId();
    await widget.repo.clearPersonalDeviceToken();
    if (clearPending) {
      await widget.repo.clearPendingMagicLinkRequest();
    }
  }

  Future<bool> _confirmMagicLinkIdentity(String email) async {
    final ctx = await _waitForNavigatorContext();
    // Anything other than an explicit "Sí, soy yo" must drop the session.
    if (!mounted || ctx == null || !ctx.mounted) return false;
    final l10n = ctx.pilotL10n;
    final result = await showDialog<bool>(
      context: ctx,
      barrierDismissible: false,
      builder: (dialogCtx) => PopScope(
        canPop: false,
        child: AlertDialog(
          key: FlightVisTestKeys.magicLinkIdentityDialog,
          title: Text(l10n.magicLinkSignedInAsTitle),
          content: Text(l10n.magicLinkSignedInAsBody(email)),
          actions: [
            TextButton(
              key: FlightVisTestKeys.magicLinkIdentityNotMe,
              onPressed: () => Navigator.pop(dialogCtx, false),
              child: Text(l10n.magicLinkNotMeAction),
            ),
            FilledButton(
              key: FlightVisTestKeys.magicLinkIdentityContinue,
              onPressed: () => Navigator.pop(dialogCtx, true),
              child: Text(l10n.magicLinkContinueAction),
            ),
          ],
        ),
      ),
    );
    return result == true;
  }

  void _setMagicLinkFailureNotice({
    bool generic = false,
    bool consumed = false,
    bool nonceMismatch = false,
    bool peekInvalid = false,
    bool peekExpired = false,
    bool peekUnavailable = false,
  }) {
    if (!mounted) return;
    final ctx = _navigatorKey.currentContext;
    final l10n = (ctx != null && ctx.mounted) ? ctx.pilotL10n : null;
    setState(() {
      if (peekInvalid) {
        _magicLinkNotice = l10n?.magicLinkPeekInvalid ??
            'Este enlace ya no es válido';
        _magicLinkNoticeActionLabel = l10n?.magicLinkRequestNewAction;
        _magicLinkNoticeAction = _openLoginForNewMagicLink;
      } else if (peekExpired) {
        _magicLinkNotice = l10n?.magicLinkPeekExpired ?? 'Este enlace expiró';
        _magicLinkNoticeActionLabel = l10n?.magicLinkRequestNewAction;
        _magicLinkNoticeAction = _openLoginForNewMagicLink;
      } else if (peekUnavailable) {
        _magicLinkNotice = l10n?.magicLinkPeekUnavailable ??
            'No pudimos comprobar este enlace. Pide uno nuevo desde la app.';
        _magicLinkNoticeActionLabel = l10n?.magicLinkRequestNewAction;
        _magicLinkNoticeAction = _openLoginForNewMagicLink;
      } else if (nonceMismatch) {
        _magicLinkNotice = l10n?.magicLinkNonceMismatch ??
            'Este enlace no coincide con el que pediste en este teléfono. No se usó: ábrelo en ese teléfono o pide uno nuevo.';
        _magicLinkNoticeActionLabel = l10n?.magicLinkRequestNewAction;
        _magicLinkNoticeAction = _openLoginForNewMagicLink;
      } else if (consumed) {
        _magicLinkNotice = l10n?.magicLinkUsedOrExpired ??
            'Este enlace ya se usó o venció. Pide uno nuevo desde la app.';
        _magicLinkNoticeActionLabel = l10n?.magicLinkRequestNewAction;
        _magicLinkNoticeAction = _openLoginForNewMagicLink;
      } else {
        _magicLinkNotice = l10n?.magicLinkGenericFailure ??
            'No pudimos verificar este enlace. Pide uno nuevo desde la app.';
        _magicLinkNoticeAction = null;
        _magicLinkNoticeActionLabel = null;
      }
      _magicLinkNoticeIsError = true;
    });
    _goHub();
  }

  void _openLoginForNewMagicLink() {
    if (!mounted) return;
    setState(() {
      _magicLinkNotice = null;
      _magicLinkNoticeIsError = false;
      _magicLinkNoticeAction = null;
      _magicLinkNoticeActionLabel = null;
      _flow = _Flow.login;
    });
  }

  Future<void> _rememberPendingCheckin(CheckinDeepLink link) async {
    await widget.repo.prefs.setPendingCheckin(slug: link.clubSlug, token: link.token);
    widget.repo.client.setClubSlug(link.clubSlug);
  }

  Future<void> _presentCheckinDeepLink(CheckinDeepLink link) async {
    if (!mounted) return;
    if (_flow == _Flow.tracking || _flow == _Flow.localTracking) return;

    if (_flow == _Flow.permissions) {
      _queuedCheckin = link;
      return;
    }

    _queuedCheckin = null;
    await _openCheckinScreen(link);
  }

  Future<void> _openCheckinScreen(CheckinDeepLink link) async {
    if (_checkinRouteOpen || !mounted) return;

    Future<void> pushWhenReady() async {
      if (!mounted || _checkinRouteOpen) return;
      final ctx = _navigatorKey.currentContext;
      if (ctx == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          unawaited(pushWhenReady());
        });
        return;
      }
      _checkinRouteOpen = true;
      _queuedCheckin = null;
      await widget.repo.prefs.clearPendingCheckin();
      if (!mounted || !ctx.mounted) {
        _checkinRouteOpen = false;
        return;
      }
      final navigator = Navigator.of(ctx);
      unawaited(
        navigator
            .push(
          MaterialPageRoute(
            builder: (_) => CheckinScreen(
              repo: widget.repo,
              pilot: _pilot,
              permissions: widget.permissions,
              initialScan: link.token,
              initialClubSlug: link.clubSlug,
              onCheckedIn: () async {
                await widget.repo.prefs.clearPendingCheckin();
                if (mounted) setState(() {});
              },
              onLoginRequired: () {
                if (mounted) setState(() => _flow = _Flow.login);
              },
              onStartFlight: _startFlight,
            ),
          ),
        )
            .whenComplete(() {
          if (mounted) setState(() => _checkinRouteOpen = false);
        }),
      );
    }

    await pushWhenReady();
  }

  Future<void> _resumePendingCheckin() async {
    final slug = widget.repo.prefs.pendingCheckinSlug();
    final token = widget.repo.prefs.pendingCheckinToken();
    if (slug == null || token == null) return;
    final link = CheckinDeepLink(clubSlug: slug, token: token);
    _queuedCheckin = null;
    await _presentCheckinDeepLink(link);
  }

  /// L-93: purge native durable queue, active flight tag, prior-account
  /// Dart upload queues, and GPX import idempotency rows on logout, session
  /// expiry, or account switch.
  Future<void> _clearL93AuthState({bool wipeDistress = false}) async {
    try {
      if (wipeDistress) {
        await widget.repo.distress.clearOnAuthReset();
        unawaited(widget.repo.distress.purgeDistressQueueOnAuthReset());
      } else {
        await widget.repo.distress.onSessionExpired();
      }
    } catch (_) {}
    try {
      await _tracking.nativeFixQueue.clearAll();
    } catch (_) {}
    try {
      await LocalGpxExport.clearPendingSave();
    } catch (_) {}
    // L-167: a share that just returned is still in the cache. Logout, session
    // expiry, and account switch remove every shared file.
    try {
      await _sweepSharedGpxOnSignOut();
    } catch (_) {}
    final buckets = widget.repo.uploadQueueBucketsForAuthReset(
      pilot: _pilot,
      account: _accountProfile,
    );
    try {
      await clearImportedGpxForBuckets(
        _localFlightStore,
        buckets,
      ).timeout(const Duration(seconds: 2));
    } catch (_) {
      // Best-effort; path_provider may hang or fail in widget tests.
    }
    // L-166: `.move.pending.bad` and a stray `.gpx.moving` are not flights,
    // so the import clear above does not remove them.
    try {
      final store = _localFlightStore;
      if (store is FileLocalFlightStore) {
        for (final bucket in buckets) {
          await store.deleteMoveCrashLeftovers(bucket: bucket);
        }
      }
    } catch (_) {}
    try {
      await widget.repo.prefs.clearAccountGpxImportIdempotency();
    } catch (_) {}
    if (widget.uploadQueue != null) {
      await clearFixUploadQueueCoordinated(
        queue: widget.uploadQueue!,
        worker: widget.uploadWorker,
      );
      return;
    }
    try {
      await widget.repo
          .clearUploadQueuesForBuckets(
            widget.repo.uploadQueueBucketsForAuthReset(
              pilot: _pilot,
              account: _accountProfile,
            ),
          )
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      // Best-effort; path_provider may hang or fail in widget tests.
    }
  }

  /// Deletes every shared GPX. [Duration.zero] includes a file just written
  /// and one whose mtime is in the future.
  ///
  /// A widget test that does not inject [FlightVisApp.gpxExportTempDirectory]
  /// has no path_provider handler. Waiting on that channel, or timing it out,
  /// leaves a pending timer after the test disposes the tree.
  Future<void> _sweepSharedGpxOnSignOut() async {
    final override = widget.gpxExportTempDirectory;
    if (override == null && _isAutomatedWidgetTest) return;
    await LocalGpxExport.sweepStaleExportFiles(
      olderThan: Duration.zero,
      tempDirectory: override,
    );
  }

  bool get _isAutomatedWidgetTest {
    final name = WidgetsBinding.instance.runtimeType.toString();
    return name.contains('TestWidgetsFlutterBinding') &&
        !name.contains('Integration');
  }

  /// Stops active club tracking and clears active flight + check-in state
  /// consistently on both logout and session expiry (M-24).
  Future<void> _stopClubTrackingAndClearCheckin() async {
    await _tracking.stop();
    await widget.repo.prefs.setActiveFlightId(null);
    await widget.repo.prefs.setCheckinExpiresAtMs(null);
    await widget.repo.prefs.setActiveClub(slug: null, name: null);
    widget.repo.client.setClubSlug(null);
    _flightId = null;
    _tail = null;
  }

  Future<void> _clearExpiredSession({bool clearDeviceToken = false}) async {
    await _stopClubTrackingAndClearCheckin();
    await widget.repo.secure.clearSessionId();
    await widget.repo.secure.clearAccountSessionId();
    widget.repo.client.setSessionId(null);
    widget.repo.client.setAccountSessionId(null);
    // M-31: always clear personal device token on session expiry (M-24 paths).
    await widget.repo.clearPersonalDeviceToken();
    if (clearDeviceToken) {
      await widget.repo.secure.clearDeviceToken();
      widget.repo.client.setDeviceToken(null);
    }
    await widget.repo.prefs.setLastSignedInAccountId(null);
    await widget.repo.clearPendingMagicLinkRequest();
    await widget.repo.prefs.setCachedPilotProfile(null);
    await widget.repo.prefs.setCachedAccountProfile(null);
    await widget.repo.prefs.setClubTrailMinutesDefault(null);
    _accountProfile = null;
    _profileRetryTimer?.cancel();
    _profileRetryTimer = null;
    _profileRetryPending = false;
    _clubUnavailableNotice = false;
    _sessionExpiredNotice = true;
    await _clearL93AuthState(wipeDistress: false);
  }

  void _scheduleProfileRetry() {
    if (AppConfig.screenshotTest) return;
    _profileRetryPending = true;
    _profileRetryTimer?.cancel();
    _profileRetryTimer = Timer(widget.profileRetryDelay, () {
      unawaited(_retryProfileRefresh());
    });
  }

  Future<void> _retryProfileRefresh() async {
    if (!mounted || !widget.repo.client.hasAnySession) {
      _profileRetryPending = false;
      return;
    }
    if (widget.repo.client.hasAccountSession) {
      try {
        final account = await widget.repo.client.accountMe();
        if (!mounted) return;
        if (account == null) {
          await _clearExpiredSession();
          if (mounted) {
            setState(() {
              _pilot = null;
              _accountProfile = null;
              if (_flow == _Flow.tracking) _flow = _Flow.hub;
            });
          }
          return;
        }
        await widget.repo.clearPersonalDeviceTokenIfAccountChanged(account.id);
        await widget.repo.prefs.setCachedAccountProfile(account);
        PilotProfile? pilot;
        var clubUnavailable = false;
        if (account.activeMembershipId != null) {
          try {
            pilot = await widget.repo.client.meProfile();
          } on FlightVisException catch (e) {
            if (e.isClubUnavailable) {
              clubUnavailable = true;
            }
          } catch (_) {}
        }
        pilot ??= account.toPersonalPilotProfile();
        await widget.repo.prefs.setCachedPilotProfile(pilot);
        await widget.repo.prefs.setClubTrailMinutesDefault(
          widget.repo.client.clubTrailMinutesDefault,
        );
        _profileRetryPending = clubUnavailable;
        if (!clubUnavailable) {
          _profileRetryTimer?.cancel();
          _profileRetryTimer = null;
        }
        if (mounted) {
          setState(() {
            _accountProfile = account;
            _pilot = pilot;
            _sessionExpiredNotice = false;
            _clubUnavailableNotice = clubUnavailable;
          });
        }
        return;
      } on FlightVisException catch (e) {
        if (!mounted) return;
        if (e.statusCode == 401) {
          await _clearExpiredSession(
            clearDeviceToken: e.reason == 'invalid_device',
          );
          if (mounted) {
            setState(() {
              _pilot = null;
              _accountProfile = null;
              if (_flow == _Flow.tracking) _flow = _Flow.hub;
            });
          }
          return;
        }
        _profileRetryPending = true;
        return;
      } catch (_) {
        if (mounted) _profileRetryPending = true;
        return;
      }
    }
    try {
      final pilot = await widget.repo.client.meProfile();
      if (!mounted) return;
      if (pilot != null) {
        await widget.repo.prefs.setCachedPilotProfile(pilot);
        await widget.repo.prefs.setClubTrailMinutesDefault(
          widget.repo.client.clubTrailMinutesDefault,
        );
        _profileRetryPending = false;
        _profileRetryTimer?.cancel();
        _profileRetryTimer = null;
        if (mounted) {
          setState(() {
            _pilot = pilot;
            _sessionExpiredNotice = false;
            _clubUnavailableNotice = false;
          });
        }
      } else {
        await _clearExpiredSession();
        if (mounted) {
          setState(() {
            _pilot = null;
            if (_flow == _Flow.tracking) _flow = _Flow.hub;
          });
        }
      }
    } on FlightVisException catch (e) {
      if (!mounted) return;
      if (e.statusCode == 401) {
        await _clearExpiredSession(
          clearDeviceToken: e.reason == 'invalid_device',
        );
        if (mounted) {
          setState(() {
            _pilot = null;
            if (_flow == _Flow.tracking) _flow = _Flow.hub;
          });
        }
      } else if (e.isClubUnavailable) {
        if (_flow == _Flow.tracking && _activeFlightMode != 'personal') {
          await _tracking.stop();
          await widget.repo.prefs.setActiveFlightId(null);
          _flightId = null;
          _tail = null;
        }
        _profileRetryPending = true;
        if (mounted) {
          setState(() {
            _clubUnavailableNotice = true;
            _sessionExpiredNotice = false;
            if (_flow == _Flow.tracking && _activeFlightMode != 'personal') {
              _flow = _Flow.hub;
            }
          });
        }
      } else {
        _profileRetryPending = true;
      }
    } catch (_) {
      if (mounted) _profileRetryPending = true;
    }
  }

  Future<void> _restore() async {
    if (AppConfig.screenshotTest) {
      // ignore: avoid_print
      print(
        'flightvis-ci: screenshot=1 baseUrl=${AppConfig.defaultBaseUrl} '
        'saved=${widget.repo.prefs.baseUrl()}',
      );
      if (!widget.repo.prefs.permissionsOnboardingComplete()) {
        await widget.repo.prefs.setPermissionsOnboardingComplete(true);
      }
    }
    widget.repo.refreshBaseUrl();
    widget.repo.syncClubFromPrefs();
    final rawSession = await widget.repo.secure.readSessionId();
    final session = rawSession?.trim();
    var hasClubSession = session != null && session.isNotEmpty;
    final rawAccountSession = await widget.repo.secure.readAccountSessionId();
    final accountSession = rawAccountSession?.trim();
    var hasAccountSession =
        accountSession != null && accountSession.isNotEmpty;
    final rawToken = await widget.repo.secure.readDeviceToken();
    final token = rawToken?.trim();
    final rawPersonalToken =
        await widget.repo.secure.readPersonalDeviceToken();
    final personalToken = rawPersonalToken?.trim();
    widget.repo.client.setSessionId(hasClubSession ? session : null);
    widget.repo.client
        .setAccountSessionId(hasAccountSession ? accountSession : null);
    if (token != null && token.isNotEmpty) {
      widget.repo.client.setDeviceToken(token);
    }
    if (personalToken != null && personalToken.isNotEmpty) {
      widget.repo.client.setPersonalDeviceToken(personalToken);
    }

    PilotProfile? pilot;
    AccountProfile? account;
    if (hasAccountSession) {
      try {
        account = await widget.repo.client.accountMe();
        if (account != null) {
          await widget.repo.clearPersonalDeviceTokenIfAccountChanged(account.id);
          await widget.repo.prefs.setCachedAccountProfile(account);
          _sessionExpiredNotice = false;
          _clubUnavailableNotice = false;
          _profileRetryPending = false;
          _profileRetryTimer?.cancel();
          _profileRetryTimer = null;
          final activeMem = account.activeMembership;
          if (activeMem != null) {
            await widget.repo.setActiveClub(
              slug: activeMem.slug,
              name: activeMem.name,
            );
            try {
              pilot = await widget.repo.client.meProfile();
              await widget.repo.prefs.setClubTrailMinutesDefault(
                widget.repo.client.clubTrailMinutesDefault,
              );
            } on FlightVisException catch (e) {
              if (e.isClubUnavailable) {
                _clubUnavailableNotice = true;
                _scheduleProfileRetry();
              }
            } catch (_) {}
          }
          pilot ??= account.toPersonalPilotProfile();
          await widget.repo.prefs.setCachedPilotProfile(pilot);
        } else {
          await _clearExpiredSession();
          hasAccountSession = false;
          hasClubSession = false;
          pilot = null;
          account = null;
        }
      } on FlightVisException catch (e) {
        if (e.statusCode == 401) {
          await _clearExpiredSession(
            clearDeviceToken: e.reason == 'invalid_device',
          );
          hasAccountSession = false;
          hasClubSession = false;
          pilot = null;
          account = null;
        } else {
          account = widget.repo.prefs.cachedAccountProfile();
          pilot = widget.repo.prefs.cachedPilotProfile() ??
              account?.toPersonalPilotProfile();
          _scheduleProfileRetry();
        }
      } catch (_) {
        account = widget.repo.prefs.cachedAccountProfile();
        pilot = widget.repo.prefs.cachedPilotProfile() ??
            account?.toPersonalPilotProfile();
        _scheduleProfileRetry();
      }
    } else if (hasClubSession) {
      try {
        pilot = await widget.repo.client.meProfile();
        if (pilot != null) {
          await widget.repo.prefs.setCachedPilotProfile(pilot);
          await widget.repo.prefs.setClubTrailMinutesDefault(
            widget.repo.client.clubTrailMinutesDefault,
          );
          _sessionExpiredNotice = false;
          _clubUnavailableNotice = false;
          _profileRetryPending = false;
          _profileRetryTimer?.cancel();
          _profileRetryTimer = null;
        } else {
          // Server reported pilot=null for a stored session -> expired/stale.
          await _clearExpiredSession();
          hasClubSession = false;
          pilot = null;
        }
      } on FlightVisException catch (e) {
        if (e.statusCode == 401) {
          await _clearExpiredSession(
            clearDeviceToken: e.reason == 'invalid_device',
          );
          hasClubSession = false;
          pilot = null;
        } else if (e.isClubUnavailable) {
          // Suspended club (403 {"error":"club unavailable"}) is NOT expiry:
          // keep session & cached profile, show banner, block club broadcast.
          _clubUnavailableNotice = true;
          _sessionExpiredNotice = false;
          pilot = widget.repo.prefs.cachedPilotProfile();
          _scheduleProfileRetry();
        } else {
          // Transient 5xx/other server error: keep session & cached profile, retry later.
          pilot = widget.repo.prefs.cachedPilotProfile();
          _scheduleProfileRetry();
        }
      } catch (_) {
        // Network / offline error: keep session & cached profile, retry later.
        pilot = widget.repo.prefs.cachedPilotProfile();
        _scheduleProfileRetry();
      }
    } else {
      _clubUnavailableNotice = false;
    }

    final hasAnySession = hasClubSession || hasAccountSession;
    if (hasClubSession && pilot != null && !pilot.isClublessAccount && !_clubUnavailableNotice) {
      try {
        final register = widget.repo.ensureDeviceRegistered(
          preferPilotRegistration: true,
        );
        if (AppConfig.screenshotTest) {
          await register.timeout(const Duration(seconds: 20));
        } else {
          await register;
        }
      } catch (_) {}
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var activeFlight = widget.repo.prefs.activeFlightId();
    final activeFlightMode = widget.repo.prefs.activeFlightMode();
    final isPersonalActive = activeFlightMode == 'personal';
    final canResumeSession = isPersonalActive
        ? hasAnySession
        : (hasAnySession && !_clubUnavailableNotice);
    bool? serverSaysActive;
    if (activeFlight != null && canResumeSession) {
      try {
        final activeToken = await widget.repo.readDeviceTokenForMode(
          activeFlightMode,
        );
        serverSaysActive = await widget.repo.client.isFlightActiveOnServer(
          activeFlight,
          mode: isPersonalActive ? 'personal' : null,
          deviceToken: isPersonalActive ? activeToken : null,
        );
      } catch (e) {
        serverSaysActive = serverFlightActiveFromError(e);
      }
    } else if (activeFlight != null) {
      serverSaysActive = false;
    }
    final resumeTracking = shouldResumeTracking(
      activeFlightId: activeFlight,
      serverSaysActive: serverSaysActive,
      checkinExpiresAtMs: widget.repo.prefs.checkinExpiresAtMs(),
      nowMs: nowMs,
      hasSession: canResumeSession,
      isPersonalFlight: isPersonalActive,
    );
    if (!resumeTracking) {
      if (widget.stopStickyTrackerOnRestore || activeFlight != null) {
        await _tracking.stop();
      }
      if (activeFlight != null) {
        await widget.repo.prefs.setActiveFlightId(null);
        activeFlight = null;
      }
    }
    // When resuming an active broadcast flight, import & truncate the native
    // queue BEFORE mounting TrackingScreen so there is no dual-store race on
    // queue.json. When no flight is active, run the cleanup import after
    // setState so hub/permissions restore is never delayed by platform I/O.
    if (!AppConfig.screenshotTest && activeFlight != null) {
      await _importNativeQueueOnStartup(
        pilot: pilot,
        activeFlightId: activeFlight,
      );
    }

    if (!mounted) return;
    setState(() {
      _accountProfile = account;
      _pilot = pilot;
      if (activeFlight != null) {
        _flightId = activeFlight;
        _activeFlightMode = activeFlightMode;
        _tail = widget.repo.prefs.activeFlightTail() ?? _tail ?? '—';
        _flow = _Flow.tracking;
        _appReady = true;
        return;
      }
      if (!widget.repo.prefs.permissionsOnboardingComplete() && !AppConfig.screenshotTest) {
        _flow = _Flow.permissions;
      } else {
        _flow = _Flow.hub;
      }
      _appReady = true;
    });

    if (!AppConfig.screenshotTest && activeFlight == null) {
      unawaited(
        _importNativeQueueOnStartup(
          pilot: pilot,
          activeFlightId: null,
        ),
      );
    }

    final queuedMagic = _queuedAccountMagicLink;
    if (queuedMagic != null) {
      _queuedAccountMagicLink = null;
      await _handleAccountMagicLink(queuedMagic);
      return;
    }

    final queued = _queuedCheckin;
    if (queued != null) {
      await _presentCheckinDeepLink(queued);
    } else if (widget.repo.prefs.pendingCheckinSlug() != null) {
      await _resumePendingCheckin();
    } else if (_flow == _Flow.hub) {
      await _maybePromptLocalFlightsMigration();
    }
  }

  Future<void> _importNativeQueueOnStartup({
    required PilotProfile? pilot,
    required String? activeFlightId,
  }) async {
    try {
      final nativeFixes = await _tracking.nativeFixQueue.readQueuedFixes();
      if (nativeFixes.isEmpty) return;
      final store = widget.uploadQueue ??
          FileFixUploadQueueStore(
            accountBucket: LocalFlightStore.bucketForPilot(pilot),
          );
      await store.enqueueAll(nativeFixes);
      await _tracking.nativeFixQueue.truncateQueuedFixes(
        importedDedupKeys: nativeFixes.map((f) => f.dedupKey),
      );
      await store.pruneOrphaned(activeFlightId: activeFlightId);
    } catch (_) {}
  }

  void _goHub() => setState(() => _flow = _Flow.hub);

  void _refreshLocale() {
    final device = WidgetsBinding.instance.platformDispatcher.locale;
    final resolved = widget.repo.localePrefs.resolveLocale(device);
    widget.repo.syncApiLocale(resolved);
    setState(() => _locale = resolved);
  }

  Future<void> _onLoggedIn() async {
    _sessionExpiredNotice = false;
    _clubUnavailableNotice = false;
    await _restore();
    _gpxUploadWorker?.onSignedIn();
  }

  Future<BuildContext?> _waitForNavigatorContext() async {
    final immediate = _navigatorKey.currentContext;
    if (immediate != null && immediate.mounted) return immediate;
    if (!mounted) return null;
    final completer = Completer<BuildContext?>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _navigatorKey.currentContext;
      completer.complete(mounted && ctx != null && ctx.mounted ? ctx : null);
    });
    return completer.future;
  }

  Future<void> _maybePromptLocalFlightsMigration() async {
    if (_migrationPromptOpen) return;
    final pilot = _pilot;
    if (!mounted || pilot == null || !pilot.isApproved) return;
    if (_flow != _Flow.hub || _checkinRouteOpen || _queuedCheckin != null) return;
    if (widget.repo.prefs.pendingCheckinSlug() != null) return;
    if (AppConfig.screenshotTest) return;
    final accountBucket = LocalFlightStore.bucketForPilot(pilot);
    if (accountBucket == LocalFlightStore.guestBucket ||
        LocalFlightStore.isReservedBucket(accountBucket)) {
      return;
    }

    _migrationPromptOpen = true;
    try {
      await _promptLegacyFlightsOnce(accountBucket);
      if (!mounted ||
          _pilot == null ||
          LocalFlightStore.bucketForPilot(_pilot) != accountBucket ||
          _flow != _Flow.hub) {
        return;
      }
      await _promptGuestFlightsAdoption(accountBucket);
    } finally {
      _migrationPromptOpen = false;
    }
  }

  Future<void> _promptLegacyFlightsOnce(String accountBucket) async {
    int legacyCount;
    try {
      legacyCount = await LocalFlightMigration.claimOrCheckLegacyFlights(
        store: _localFlightStore,
        prefs: widget.repo.prefs,
        accountBucket: accountBucket,
      );
    } catch (_) {
      return;
    }
    if (!mounted || legacyCount <= 0) return;

    while (mounted) {
      final ctx = await _waitForNavigatorContext();
      if (!mounted || ctx == null || !ctx.mounted) return;
      final l10n = ctx.pilotL10n;
      final choice = await showDialog<_LegacyChoice>(
        context: ctx,
        barrierDismissible: true,
        builder: (dialogCtx) => AlertDialog(
          key: FlightVisTestKeys.localFlightsLegacyDialog,
          title: Text(l10n.localFlightsLegacyTitle(legacyCount)),
          content: Text(l10n.localFlightsLegacyBody(legacyCount)),
          actions: [
            TextButton(
              key: FlightVisTestKeys.localFlightsLegacyDelete,
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(dialogCtx).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialogCtx, _LegacyChoice.delete),
              child: Text(l10n.localFlightDeleteConfirmAction),
            ),
            FilledButton(
              key: FlightVisTestKeys.localFlightsLegacyAdopt,
              onPressed: () => Navigator.pop(dialogCtx, _LegacyChoice.adopt),
              child: Text(l10n.localFlightsMoveToAccountAction),
            ),
          ],
        ),
      );

      if (choice == _LegacyChoice.adopt) {
        try {
          await LocalFlightMigration.adoptClaimedLegacyFlights(
            store: _localFlightStore,
            prefs: widget.repo.prefs,
            accountBucket: accountBucket,
          );
          if (mounted) {
            setState(() => _localFlightsRevision++);
          }
        } catch (_) {}
        return;
      }

      if (choice == _LegacyChoice.delete) {
        if (!mounted || !ctx.mounted) return;
        final confirmed = await showDialog<bool>(
          context: ctx,
          builder: (confirmCtx) => AlertDialog(
            key: FlightVisTestKeys.localFlightsLegacyDeleteConfirmDialog,
            title: Text(l10n.localFlightsLegacyDeleteConfirmTitle(legacyCount)),
            content: Text(
              l10n.localFlightsLegacyDeleteConfirmBody(legacyCount),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(confirmCtx, false),
                child: Text(l10n.cancelButton),
              ),
              FilledButton(
                key: FlightVisTestKeys.localFlightsLegacyDeleteConfirm,
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(confirmCtx).colorScheme.error,
                  foregroundColor: Theme.of(confirmCtx).colorScheme.onError,
                ),
                onPressed: () => Navigator.pop(confirmCtx, true),
                child: Text(l10n.localFlightDeleteConfirmAction),
              ),
            ],
          ),
        );
        if (confirmed == true) {
          try {
            await LocalFlightMigration.deleteClaimedLegacyFlights(
              store: _localFlightStore,
              prefs: widget.repo.prefs,
              accountBucket: accountBucket,
            );
            if (mounted) {
              setState(() => _localFlightsRevision++);
            }
          } catch (_) {}
          return;
        }
        // User cancelled delete confirmation: re-show the choice so they can
        // adopt, retry delete, or dismiss without deciding.
        continue;
      }

      // Dismissed without deciding: claimant bucket is already persisted so
      // only this account is ever offered these legacy flights again.
      return;
    }
  }

  Future<void> _promptGuestFlightsAdoption(String accountBucket) async {
    List<LocalFlight> guestFlights;
    try {
      guestFlights = await LocalFlightMigration.unacknowledgedGuestFlights(
        store: _localFlightStore,
        prefs: widget.repo.prefs,
        accountBucket: accountBucket,
      );
    } catch (_) {
      return;
    }
    if (!mounted || guestFlights.isEmpty) return;
    final ctx = await _waitForNavigatorContext();
    if (!mounted || ctx == null || !ctx.mounted) return;
    final l10n = ctx.pilotL10n;
    final moveToAccount = await showDialog<bool>(
      context: ctx,
      barrierDismissible: true,
      builder: (dialogCtx) => AlertDialog(
        key: FlightVisTestKeys.localFlightsGuestDialog,
        title: Text(l10n.localFlightsGuestBannerTitle(guestFlights.length)),
        content: Text(l10n.localFlightsGuestBannerBody),
        actions: [
          TextButton(
            key: FlightVisTestKeys.localFlightsKeepOnPhone,
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: Text(l10n.localFlightsKeepOnPhoneAction),
          ),
          FilledButton(
            key: FlightVisTestKeys.localFlightsMoveToAccount,
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: Text(l10n.localFlightsMoveToAccountAction),
          ),
        ],
      ),
    );
    final guestIds = guestFlights.map((f) => f.id).toSet();
    if (moveToAccount == true) {
      if (!mounted ||
          LocalFlightStore.bucketForPilot(_pilot) != accountBucket) {
        return;
      }
      try {
        await LocalFlightMigration.moveGuestFlightsToAccount(
          store: _localFlightStore,
          accountBucket: accountBucket,
          flightIds: guestIds,
          activeAccountBucket: () => accountBucketWhileMounted(
            mounted: mounted,
            pilot: _pilot,
          ),
          guestIdempotency: GpxImportIdempotencyStore(
            readJson: () async => widget.repo.prefs.gpxImportIdempotencyJson(),
            writeJson: widget.repo.prefs.setGpxImportIdempotencyJson,
          ),
          uploadBytes: ({
            required List<int> gpxBytes,
            required String flightUuid,
            String? tail,
          }) => widget.repo.client.importMeFlightBytes(
            gpxBytes: gpxBytes,
            flightUuid: flightUuid,
            tail: tail,
          ),
          enqueuePendingUpload: (flight, storageBucket) {
            final worker = _gpxUploadWorker;
            if (worker == null) return Future<void>.value();
            return worker.enqueueAfterLocalSave(flight, storageBucket);
          },
        );
        if (mounted) {
          setState(() => _localFlightsRevision++);
        }
      } catch (_) {}
    } else if (moveToAccount == false) {
      try {
        await widget.repo.prefs.markGuestFlightsKeptOnPhone(
          accountBucket,
          guestIds,
        );
      } catch (_) {}
    }
  }

  void _afterPermissions() async {
    await widget.repo.prefs.setPermissionsOnboardingComplete(true);
    _goHub();
    final queued = _queuedCheckin;
    if (queued != null) {
      await _presentCheckinDeepLink(queued);
    } else if (widget.repo.prefs.pendingCheckinSlug() != null) {
      await _resumePendingCheckin();
    } else {
      await _maybePromptLocalFlightsMigration();
    }
  }

  void _startFlight(String id, String tail) =>
      _startBroadcastFlight(id, tail, flightMode: 'club');

  void _startBroadcastFlight(
    String id,
    String tail, {
    String flightMode = 'club',
    int? startedAtMs,
  }) async {
    await widget.repo.prefs.setActiveFlightId(id);
    await widget.repo.prefs.setActiveFlightStartedAtMs(startedAtMs ?? _nowMs());
    await widget.repo.prefs.setActiveFlightMode(flightMode);
    await widget.repo.prefs.setActiveFlightTail(tail);
    if (!mounted) return;
    setState(() {
      _flightId = id;
      _tail = tail;
      _activeFlightMode = flightMode;
      _flow = _Flow.tracking;
    });
  }

  Future<void> _switchClub(AccountMembership membership) async {
    final prevSlug = widget.repo.prefs.activeClubSlug();
    final result = await widget.repo.client.switchClub(membership.id);
    await widget.repo.persistSession();
    if (prevSlug != null && prevSlug != result.clubSlug) {
      await widget.repo.prefs.setCheckinExpiresAtMs(null);
    }
    await widget.repo.setActiveClub(
      slug: result.clubSlug,
      name: result.clubName,
    );
    var account = _accountProfile;
    try {
      final fresh = await widget.repo.client.accountMe();
      if (fresh != null) account = fresh;
    } catch (_) {}
    if (account != null) {
      await widget.repo.clearPersonalDeviceTokenIfAccountChanged(account.id);
      await widget.repo.prefs.setCachedAccountProfile(account);
    }
    PilotProfile? pilot = _pilot;
    try {
      final clubPilot = await widget.repo.client.meProfile();
      if (clubPilot != null) pilot = clubPilot;
      await widget.repo.prefs.setClubTrailMinutesDefault(
        widget.repo.client.clubTrailMinutesDefault,
      );
    } catch (_) {}
    if (pilot != null) {
      await widget.repo.prefs.setCachedPilotProfile(pilot);
    }
    try {
      final installId = await widget.repo.readInstallId();
      final model = await widget.repo.readDeviceModel();
      final reg = await widget.repo.client.registerAccountDevice(
        mode: 'club',
        installId: installId,
        label: 'Android',
        model: model,
      );
      await widget.repo.persistDeviceToken(reg.token);
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _accountProfile = account;
      _pilot = pilot;
      _clubUnavailableNotice = false;
    });
  }

  void _startLocalFlight({String? tail, required LocalFlightReason reason}) {
    setState(() {
      _localTail = tail;
      _localReason = reason;
      _flow = _Flow.localTracking;
    });
  }

  void _stopped() {
    setState(() {
      _flightId = null;
      _tail = null;
      _activeFlightMode = 'club';
      _flow = _Flow.hub;
    });
  }

  void _localStopped() {
    setState(() {
      _localTail = null;
      _flow = _Flow.hub;
    });
    unawaited(_gpxUploadWorker?.drain());
  }

  Future<void> _logout({bool bypassDistressWarning = false}) async {
    if (!bypassDistressWarning && await widget.repo.distress.needsLogoutWarning()) {
      if (!mounted) return;
      final l10n = context.pilotL10n;
      final proceed = await showDialog<bool>(
          context: context,
          builder: (dialogCtx) => AlertDialog(
            title: Text(l10n.distressLogoutWarningTitle),
            content: Text(l10n.distressLogoutWarningBody),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx, false),
                child: Text(l10n.distressLogoutStay),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx, true),
                child: Text(l10n.distressLogoutProceed),
              ),
            ],
          ),
        );
      if (proceed != true) return;
    }
    try {
      await widget.repo.client.logout();
    } catch (_) {}
    await _stopClubTrackingAndClearCheckin();
    await widget.repo.secure.clearSessionId();
    await widget.repo.secure.clearAccountSessionId();
    widget.repo.client.setSessionId(null);
    widget.repo.client.setAccountSessionId(null);
    // M-31: always clear personal device token on logout.
    await widget.repo.clearPersonalDeviceToken();
    await widget.repo.prefs.setLastSignedInAccountId(null);
    await widget.repo.clearPendingMagicLinkRequest();
    await widget.repo.prefs.setCachedPilotProfile(null);
    await widget.repo.prefs.setCachedAccountProfile(null);
    await widget.repo.prefs.setClubTrailMinutesDefault(null);
    await widget.repo.prefs.setPreferredFlightMode(null);
    _accountProfile = null;
    _sessionExpiredNotice = false;
    _clubUnavailableNotice = false;
    _magicLinkNotice = null;
    _magicLinkNoticeIsError = false;
    _magicLinkNoticeAction = null;
    _magicLinkNoticeActionLabel = null;
    _profileRetryPending = false;
    _profileRetryTimer?.cancel();
    _profileRetryTimer = null;
    await _clearL93AuthState(wipeDistress: false);
    _gpxUploadWorker?.onSignedOut();
    await _restore();
  }

  void _openSignInFromActiveFlight() {
    final ctx = _navigatorKey.currentContext;
    if (ctx == null) {
      setState(() {
        _sessionExpiredNotice = true;
        _flow = _Flow.login;
      });
      return;
    }
    Navigator.of(ctx).push(
      MaterialPageRoute<void>(
        builder: (routeContext) => LoginScreen(
          repo: widget.repo,
          notice: routeContext.pilotL10n.sessionExpiredPrompt,
          onLoggedIn: () async {
            Navigator.of(routeContext).pop();
            await _retryProfileRefresh();
          },
        ),
      ),
    );
  }

  Widget _home(BuildContext context) {
    return switch (_flow) {
      _Flow.loading => const Scaffold(
          key: FlightVisTestKeys.appLoading,
          body: Center(child: CircularProgressIndicator()),
        ),
      _Flow.login => LoginScreen(
          repo: widget.repo,
          notice: _sessionExpiredNotice
              ? context.pilotL10n.sessionExpiredPrompt
              : null,
          onLoggedIn: _onLoggedIn,
          onContinueAsGuest: () async {
            _goHub();
            final slug = widget.repo.prefs.pendingCheckinSlug();
            final token = widget.repo.prefs.pendingCheckinToken();
            if (slug != null && token != null) {
              await _openCheckinScreen(CheckinDeepLink(clubSlug: slug, token: token));
            }
          },
        ),
      _Flow.permissions => PermissionsOnboardingScreen(
          repo: widget.repo,
          onComplete: _afterPermissions,
          permissions: widget.permissions,
        ),
      _Flow.hub => HomeHubScreen(
          repo: widget.repo,
          pilot: _pilot,
          accountProfile: _accountProfile,
          onStartFlight: _startFlight,
          onStartBroadcastFlight: _startBroadcastFlight,
          onSwitchClub: _switchClub,
          onStartLocalFlight: _startLocalFlight,
          onRequestLogin: () => setState(() => _flow = _Flow.login),
          onLogout: _logout,
          onLocaleChanged: _refreshLocale,
          permissions: widget.permissions,
          deviceLocationProvider: widget.deviceLocationProvider,
          localRecorder: _localRecorder,
          localFlightStore: _localFlightStore,
          sessionExpiredNotice: _sessionExpiredNotice,
          clubUnavailableNotice: _clubUnavailableNotice,
          magicLinkNotice: _magicLinkNotice,
          magicLinkNoticeIsError: _magicLinkNoticeIsError,
          magicLinkNoticeActionLabel: _magicLinkNoticeActionLabel,
          onMagicLinkNoticeAction: _magicLinkNoticeAction,
          localFlightsRevision: _localFlightsRevision,
          gpxUploadWorker: _gpxUploadWorker,
          tileProvider: widget.tileProvider,
          enableMapPolling: widget.enableMapPolling,
          autoStartDistress: widget.autoStartDistress,
        ),
      _Flow.tracking => TrackingScreen(
          key: ValueKey<String>('tracking_${_flightId!}'),
          repo: widget.repo,
          flightId: _flightId!,
          tail: _tail ?? '—',
          flightMode: _activeFlightMode,
          accountBucket: _currentFlightBucket,
          tracking: _tracking,
          uploadQueue: widget.uploadQueue,
          localFlightStore: _localFlightStore,
          onStopped: _stopped,
          onSessionExpired: _openSignInFromActiveFlight,
          deviceLocationProvider: widget.deviceLocationProvider,
          tileProvider: widget.tileProvider,
          enableMapPolling: widget.enableMapPolling,
          autoStartDistress: widget.autoStartDistress,
        ),
      _Flow.localTracking => LocalFlightScreen(
          repo: widget.repo,
          localRecorder: _localRecorder,
          localFlightStore: _localFlightStore,
          storageBucket: _currentFlightBucket,
          localReason: _localReason,
          tail: _localTail,
          onStopped: _localStopped,
          onFlightSaved: _onLocalFlightSaved,
          onSessionExpired: _openSignInFromActiveFlight,
          deviceLocationProvider: widget.deviceLocationProvider,
          tileProvider: widget.tileProvider,
          enableMapPolling: widget.enableMapPolling,
          autoStartDistress: widget.autoStartDistress,
        ),
    };
  }

  @override
  Widget build(BuildContext context) {
    return PilotAppShell(
      navigatorKey: _navigatorKey,
      locale: _locale,
      home: Builder(builder: _home),
    );
  }
}

enum _Flow { loading, login, permissions, hub, tracking, localTracking }

enum _LegacyChoice { adopt, delete }
