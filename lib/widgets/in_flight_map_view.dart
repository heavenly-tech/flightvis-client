import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../api/flight_vis_client.dart';
import '../map/globe_bridge.dart';
import '../map/inflight_own_trail_buffer.dart';
import '../map/live_trails_source.dart';
import '../map/own_trail_buffer.dart';
import '../services/device_location_provider.dart';
import '../services/local_fix_source.dart';
import '../services/native_fix_queue.dart';
import '../storage/preferences_store.dart';
import 'globe_view.dart';
import 'tracking_map_card.dart';

/// In-flight map (2D/3D) for active recording screens.
///
/// Forks [mapFixSource] from the recorder so WebView failures never affect fixes.
/// Seeds the 3D bridge with the full flight trail via [InflightOwnTrailBuffer].
class InFlightMapView extends StatefulWidget {
  const InFlightMapView({
    super.key,
    required this.client,
    required this.prefs,
    required this.mapFixSource,
    this.ownTail,
    this.ownFlightId,
    this.ownFlightMode = 'club',
    this.minOwnFixTimeMs,
    this.trailMinutesOverride,
    this.clubDefaultMinutes,
    this.trailsSource,
    this.deviceLocationProvider,
    this.onSessionExpired,
    this.mapHeight = 230,
    this.tileProvider,
    this.pollInterval = const Duration(seconds: 5),
    this.enablePolling,
    this.initialOwnFixes = const [],
    this.initialRemoteFlights = const [],
    this.onMapPointerActiveChanged,
    this.clock,
    this.globeControllerFactory,
    this.isOnline,
    this.globeReadyTimeout = globeBridgeInflightReadyTimeout,
    this.globeThrottleInterval = globeBridgeThrottleInterval,
    this.externalUrlLauncher,
    this.inflightOwnTrailBuffer,
    this.mapOverlay,
  });

  final FlightVisClient client;
  final PreferencesStore prefs;

  /// Copy of the recorder fix stream (not the recorder itself).
  final LocalFixSource mapFixSource;
  final String? ownTail;
  final String? ownFlightId;
  final String ownFlightMode;
  final int? minOwnFixTimeMs;
  final int? trailMinutesOverride;
  final int? clubDefaultMinutes;
  final LiveTrailsSource? trailsSource;
  final DeviceLocationProvider? deviceLocationProvider;
  final VoidCallback? onSessionExpired;
  final double mapHeight;
  final TileProvider? tileProvider;
  final Duration pollInterval;
  final bool? enablePolling;
  final List<LocalFix> initialOwnFixes;
  final List<LiveTrailFlight> initialRemoteFlights;
  final ValueChanged<bool>? onMapPointerActiveChanged;
  final DateTime Function()? clock;
  final GlobeViewControllerFactory? globeControllerFactory;
  final Future<bool> Function()? isOnline;
  final Duration globeReadyTimeout;
  final Duration globeThrottleInterval;
  final GlobeExternalUrlLauncher? externalUrlLauncher;

  /// Injectable buffer for tests (records full in-flight trail).
  final InflightOwnTrailBuffer? inflightOwnTrailBuffer;

  /// Optional control layered on the map canvas (e.g. in-flight SOS).
  final Widget? mapOverlay;

  @override
  State<InFlightMapView> createState() => _InFlightMapViewState();
}

class _InFlightMapViewState extends State<InFlightMapView> {
  late final InflightOwnTrailBuffer _inflightTrail;
  StreamSubscription<LocalFix>? _trailSub;

  @override
  void initState() {
    super.initState();
    _inflightTrail = widget.inflightOwnTrailBuffer ??
        InflightOwnTrailBuffer(minFixTimeMs: widget.minOwnFixTimeMs);
    _inflightTrail.addAll(widget.initialOwnFixes);
    unawaited(_seedRecentFromSource());
    _trailSub = widget.mapFixSource.watchFixes().listen((fix) {
      _inflightTrail.add(fix);
    });
  }

  Future<void> _seedRecentFromSource() async {
    final recent = await widget.mapFixSource.getRecentFixes();
  final filtered = widget.minOwnFixTimeMs == null
        ? recent
        : recent
            .where(
              (f) => isFixAtOrAfterFlightStart(
                tMs: f.timeMs,
                startedAtMs: widget.minOwnFixTimeMs,
              ),
            )
            .toList(growable: false);
    if (!mounted || filtered.isEmpty) return;
    _inflightTrail.addAll(filtered);
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    unawaited(_trailSub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TrackingMapCard(
      client: widget.client,
      prefs: widget.prefs,
      ownTail: widget.ownTail,
      ownFlightId: widget.ownFlightId,
      ownFlightMode: widget.ownFlightMode,
      minOwnFixTimeMs: widget.minOwnFixTimeMs,
      trailMinutesOverride: widget.trailMinutesOverride,
      clubDefaultMinutes: widget.clubDefaultMinutes,
      fixSource: widget.mapFixSource,
      trailsSource: widget.trailsSource,
      deviceLocationProvider: widget.deviceLocationProvider,
      onSessionExpired: widget.onSessionExpired,
      enable3dToggle: true,
      inflightOwnTrail: _inflightTrail,
      inflightFallbackMessages: true,
      followOwnIn3dInitially: true,
      mapHeight: widget.mapHeight,
      tileProvider: widget.tileProvider,
      pollInterval: widget.pollInterval,
      enablePolling: widget.enablePolling,
      initialOwnFixes: widget.initialOwnFixes,
      initialRemoteFlights: widget.initialRemoteFlights,
      onMapPointerActiveChanged: widget.onMapPointerActiveChanged,
      clock: widget.clock,
      globeControllerFactory: widget.globeControllerFactory,
      isOnline: widget.isOnline,
      globeReadyTimeout: widget.globeReadyTimeout,
      globeThrottleInterval: widget.globeThrottleInterval,
      externalUrlLauncher: widget.externalUrlLauncher,
      mapOverlay: widget.mapOverlay,
    );
  }
}