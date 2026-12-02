import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../api/flight_vis_client.dart';
import '../app_config.dart';
import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../map/globe_bridge.dart';
import '../map/live_trails_source.dart';
import '../map/own_trail_buffer.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../storage/local_flight_store.dart';
import '../util/flight_uuid.dart';
import '../services/app_repository.dart';
import '../services/device_location_provider.dart';
import '../services/flight_start_mode.dart';
import '../services/forked_local_fix_source.dart';
import '../services/distress_controller.dart';
import '../services/local_flight_recorder.dart';
import '../widgets/distress_active_banner.dart';
import '../widgets/distress_button.dart';
import '../widgets/distress_cancelling_banner.dart';
import '../widgets/distress_failure_banner.dart';
import '../widgets/in_flight_map_view.dart';

/// Active local-only flight recording screen.
///
/// Used when starting a flight signed out or signed in without a club check-in:
/// records GPS fixes purely on-device via [LocalFlightRecorder] and persists a
/// [LocalFlight] to [LocalFlightStore] when finished. Never calls
/// `POST /api/flights` and never starts Traccar upload.
class LocalFlightScreen extends StatefulWidget {
  const LocalFlightScreen({
    super.key,
    required this.repo,
    required this.localRecorder,
    required this.localFlightStore,
    required this.localReason,
    required this.onStopped,
    this.storageBucket,
    this.tail,
    this.onSessionExpired,
    this.deviceLocationProvider,
    this.tileProvider,
    this.enableMapPolling,
    this.mapPollInterval = const Duration(seconds: 5),
    this.initialOwnFixes = const [],
    this.initialRemoteFlights = const [],
    this.clock,
    this.distressController,
    this.autoStartDistress = true,
    this.onFlightSaved,
    this.flightUuid,
  });

  final AppRepository repo;
  final LocalFlightRecorder localRecorder;
  final LocalFlightStore localFlightStore;
  final LocalFlightReason localReason;
  final VoidCallback onStopped;
  final String? storageBucket;
  final String? tail;
  final VoidCallback? onSessionExpired;
  final DeviceLocationProvider? deviceLocationProvider;
  final TileProvider? tileProvider;
  final bool? enableMapPolling;
  final Duration mapPollInterval;
  final List<LocalFix> initialOwnFixes;
  final List<LiveTrailFlight> initialRemoteFlights;
  final DateTime Function()? clock;
  final DistressController? distressController;

  /// When false, does not create the on-device distress controller (widget tests).
  final bool autoStartDistress;

  /// Called after GPX is written locally (before any network upload).
  final Future<void> Function(LocalFlight flight, String storageBucket)?
  onFlightSaved;

  /// Inject for tests; generated at recording start when null.
  final String? flightUuid;

  @override
  State<LocalFlightScreen> createState() => _LocalFlightScreenState();
}

class _LocalFlightScreenState extends State<LocalFlightScreen> {
  int? _startedAtMs;
  String? _flightUuid;
  bool _active = false;
  bool _recordingStarted = false;
  bool _stopping = false;
  String? _error;
  bool _mapPointerActive = false;
  final List<LocalFix> _liveFixes = [];
  StreamSubscription<LocalFix>? _fixSub;
  late final ForkedLocalFixSource _mapFixFork;
  DistressController? _ownedDistressController;

  DistressController? get _distress =>
      widget.distressController ?? _ownedDistressController;

  DateTime _now() => widget.clock?.call() ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    if (widget.flightUuid != null) {
      _flightUuid = widget.flightUuid;
    }
    _liveFixes.addAll(widget.initialOwnFixes);
    _mapFixFork = ForkedLocalFixSource(widget.localRecorder.fixSource);
    _initDistressController();
    _fixSub = widget.localRecorder.fixSource.watchFixes().listen((fix) {
      if (!_recordingStarted) return;
      if (fix.hasValidCoordinates) {
        _liveFixes.add(fix);
        _distress?.onFix(fix);
      }
    });
  }

  void _initDistressController() {
    if (widget.distressController != null) return;
    if (!widget.autoStartDistress) return;
    if (AppConfig.screenshotTest) return;
    _ownedDistressController = widget.repo.distress.createController();
    _ownedDistressController!.setContext(
      DistressFlightContext(
        signedIn: widget.repo.client.hasAnySession,
        registration: widget.tail,
        flightMode: 'personal',
      ),
    );
    _ownedDistressController!.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    unawaited(_fixSub?.cancel());
    unawaited(_mapFixFork.dispose());
    _ownedDistressController?.dispose();
    super.dispose();
  }

  Future<void> _beginRecording() async {
    if (_recordingStarted || _stopping) return;
    _flightUuid ??= newFlightUuidV4();
    _startedAtMs ??= _now().millisecondsSinceEpoch;
    try {
      final ok = await widget.localRecorder.start();
      if (!mounted) return;
      if (ok) {
        setState(() {
          _recordingStarted = true;
          _active = true;
          _error = null;
        });
      } else {
        setState(() {
          _active = false;
          _error = context.pilotL10n.localFlightRecordingFailed;
        });
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('LocalFlightScreen._beginRecording failed: $e');
      }
      if (!mounted) return;
      setState(() {
        _active = false;
        _error = context.pilotL10n.localFlightRecordingFailed;
      });
    }
  }

  Future<void> _leaveWithoutSave() async {
    if (_stopping) return;
    widget.onStopped();
  }

  List<LocalFix> _mergeFixes(List<LocalFix> nativeFixes) {
    final byKey = <String, LocalFix>{};
    for (final f in [..._liveFixes, ...nativeFixes]) {
      if (!f.hasValidCoordinates) continue;
      final key =
          '${f.timeMs}|${f.latitude.toStringAsFixed(6)}|${f.longitude.toStringAsFixed(6)}';
      byKey[key] = f;
    }
    final merged =
        byKey.values.toList()..sort((a, b) => a.timeMs.compareTo(b.timeMs));
    return LocalFlight.capFixes(merged);
  }

  Future<void> _stopFlight() async {
    if (_stopping) return;
    if (!_recordingStarted) {
      await _leaveWithoutSave();
      return;
    }
    final l10n = context.pilotL10n;
    if (mounted && !AppConfig.screenshotTest) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder:
            (ctx) => AlertDialog(
              title: Text(l10n.localFlightEndConfirmTitle),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(l10n.cancelButton),
                ),
                FilledButton(
                  key: FlightVisTestKeys.localFlightStopConfirm,
                  style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(ctx).colorScheme.error,
                    foregroundColor: Theme.of(ctx).colorScheme.onError,
                  ),
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(l10n.pilotEndFlightConfirmAction),
                ),
              ],
            ),
      );
      if (confirmed != true) return;
    }

    setState(() => _stopping = true);
    try {
      final nativeFixes = await widget.localRecorder.stop();
      final mergedFixes = _mergeFixes(nativeFixes);
      final endedAtMs = _now().millisecondsSinceEpoch;
      final storageBucket = LocalFlightStore.sanitizeBucket(
        widget.storageBucket,
      );
      final bound =
          storageBucket == LocalFlightStore.guestBucket ? null : storageBucket;
      final clubId = widget.repo.client.clubSlug;
      final startedAt = _startedAtMs!;
      final flight = LocalFlight(
        id: 'local_$startedAt',
        flightUuid: _flightUuid!,
        startedAtMs: startedAt,
        endedAtMs: endedAtMs,
        tail: LocalFlight.sanitizeTail(widget.tail),
        fixes: mergedFixes,
        boundAccountBucket: bound,
        clubId: clubId,
        cloudSyncState:
            bound == null
                ? LocalFlightCloudSyncState.localOnly
                : LocalFlightCloudSyncState.pending,
      );
      await widget.localFlightStore.save(flight, bucket: storageBucket);
      await widget.onFlightSaved?.call(flight, storageBucket);
      if (mounted) widget.onStopped();
    } catch (e) {
      if (kDebugMode) {
        debugPrint('LocalFlightScreen._stopFlight failed: $e');
      }
      if (mounted) {
        setState(() {
          _stopping = false;
          _error = context.pilotL10n.errorGeneric;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    final theme = Theme.of(context);
    final sanitizedTail = LocalFlight.sanitizeTail(widget.tail);
    final screenHeight = MediaQuery.sizeOf(context).height;
    final mapHeight = (screenHeight * 0.36).clamp(200.0, 340.0);

    // Signed-out local flights use the anonymous public-only source (zero auth
    // headers, zero club/flight endpoints). Signed-in without check-in may view
    // Club + Público layers while recording strictly locally.
    final LiveTrailsSource trailsSource =
        widget.localReason == LocalFlightReason.signedOut
            ? PublicOnlyLiveTrailsSource(widget.repo.client)
            : AuthenticatedLiveTrailsSource(widget.repo.client);

    final distress = _distress;
    final signedIn = widget.repo.client.hasAnySession;

    final distressButton =
        distress == null
            ? null
            : DistressButton(
              layout: DistressButtonLayout.mapOverlay,
              controller: distress,
              signedIn: signedIn,
              onConfirmRaise:
                  () => distress.raiseAlert(
                    deviceTokenProvider:
                        () => widget.repo.readDeviceTokenForMode('personal'),
                  ),
            );

    return Scaffold(
      key: FlightVisTestKeys.localFlightScreen,
      appBar: AppBar(
        title: Text(l10n.localFlightScreenTitle),
        automaticallyImplyLeading: !_recordingStarted,
        actions: [
          if (!_recordingStarted)
            IconButton(
              key: FlightVisTestKeys.localFlightLeaveIdle,
              tooltip: l10n.cancelButton,
              onPressed: _leaveWithoutSave,
              icon: const Icon(Icons.close),
            ),
        ],
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (distress != null) ...[
              if (distress.showFailureBanner)
                DistressFailureBanner(
                  controller: distress,
                  onDismiss: distress.dismissFailureBanner,
                ),
              if (distress.showSessionWarning)
                DistressFailureBanner(
                  controller: distress,
                  onDismiss: distress.dismissSessionWarning,
                ),
              if (distress.isCancelling && !distress.isActive)
                DistressCancellingBanner(controller: distress),
              if (distress.isActive)
                DistressActiveBanner(
                  controller: distress,
                  onCancelConfirmed:
                      () => distress.confirmCancelAlert(
                        deviceTokenProvider:
                            () =>
                                widget.repo.readDeviceTokenForMode('personal'),
                      ),
                ),
            ],
            Expanded(
              child: SingleChildScrollView(
                physics:
                    _mapPointerActive
                        ? const NeverScrollableScrollPhysics()
                        : null,
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      sanitizedTail != null
                          ? l10n.pilotTailLine(sanitizedTail)
                          : l10n.localFlightNoTail,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Icon(
                          _active ? Icons.gps_fixed : Icons.gps_off,
                          size: 16,
                          color: _active ? Colors.green : Colors.grey,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _active
                                ? l10n.localFlightRecordingActive
                                : _recordingStarted
                                ? l10n.pilotBroadcastingPaused
                                : l10n.localFlightIdleReady,
                            style: theme.textTheme.bodySmall,
                          ),
                        ),
                      ],
                    ),
                    if (widget.localReason ==
                        LocalFlightReason.noClubCheckin) ...[
                      const SizedBox(height: 8),
                      Card(
                        key: FlightVisTestKeys.localFlightNoClubNote,
                        margin: EdgeInsets.zero,
                        color: theme.colorScheme.secondaryContainer,
                        child: Padding(
                          padding: const EdgeInsets.all(10),
                          child: Row(
                            children: [
                              Icon(
                                Icons.info_outline,
                                size: 18,
                                color: theme.colorScheme.onSecondaryContainer,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  l10n.localFlightNoClubNote,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color:
                                        theme.colorScheme.onSecondaryContainer,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    InFlightMapView(
                      client: widget.repo.client,
                      prefs: widget.repo.prefs,
                      mapFixSource: _mapFixFork,
                      ownTail: sanitizedTail,
                      ownFlightId: sanitizeGlobeBridgeId(_flightUuid),
                      ownFlightMode: 'personal',
                      minOwnFixTimeMs: _startedAtMs,
                      trailMinutesOverride: -1,
                      clubDefaultMinutes: null,
                      trailsSource: trailsSource,
                      deviceLocationProvider: widget.deviceLocationProvider,
                      onSessionExpired:
                          widget.localReason == LocalFlightReason.noClubCheckin
                              ? widget.onSessionExpired
                              : null,
                      mapHeight: mapHeight,
                      tileProvider: widget.tileProvider,
                      pollInterval: widget.mapPollInterval,
                      enablePolling: widget.enableMapPolling,
                      initialOwnFixes:
                          _recordingStarted ? widget.initialOwnFixes : const [],
                      initialRemoteFlights: widget.initialRemoteFlights,
                      onMapPointerActiveChanged: (active) {
                        if (_mapPointerActive != active && mounted) {
                          setState(() => _mapPointerActive = active);
                        }
                      },
                      mapOverlay: distressButton,
                    ),
                  ],
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                border: Border(
                  top: BorderSide(color: theme.colorScheme.outlineVariant),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_error != null) ...[
                      Text(
                        _error!,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (!_recordingStarted)
                      FilledButton(
                        key: FlightVisTestKeys.localFlightBeginRecording,
                        onPressed:
                            _stopping
                                ? null
                                : () => unawaited(_beginRecording()),
                        child: Text(l10n.pilotBeginRecording),
                      )
                    else
                      FilledButton(
                        key: FlightVisTestKeys.localFlightStop,
                        style: FilledButton.styleFrom(
                          backgroundColor: theme.colorScheme.error,
                          foregroundColor: theme.colorScheme.onError,
                        ),
                        onPressed: _stopping ? null : _stopFlight,
                        child: Text(l10n.localFlightStopAction),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
