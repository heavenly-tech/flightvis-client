import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../ci_test_keys.dart';
import '../map/flight_replay_controller.dart';
import '../map/globe_bridge.dart';
import '../map/map_tile_config.dart';
import '../map/trail_styles.dart';
import 'globe_view.dart';

/// 2D map or the existing in-flight [GlobeView], driven by one replay
/// controller. Toggling the view does not own the playhead.
class FlightReplayMap extends StatefulWidget {
  const FlightReplayMap({
    super.key,
    required this.controller,
    required this.is3d,
    required this.followPlayhead,
    this.tileProvider,
    this.embedUri,
    this.globeControllerFactory,
    this.externalUrlLauncher,
    this.globeReadyTimeout = globeBridgeInflightReadyTimeout,
    this.globeThrottleInterval = globeBridgeThrottleInterval,
    this.onTerrainFallback,
  });

  final FlightReplayController controller;
  final bool is3d;

  /// When false, the camera frames the whole track. When true, it follows the
  /// aircraft at the playhead.
  final bool followPlayhead;
  final TileProvider? tileProvider;
  final Uri? embedUri;
  final GlobeViewControllerFactory? globeControllerFactory;
  final GlobeExternalUrlLauncher? externalUrlLauncher;
  final Duration globeReadyTimeout;
  final Duration globeThrottleInterval;
  final ValueChanged<GlobeFallbackReason>? onTerrainFallback;

  @override
  State<FlightReplayMap> createState() => _FlightReplayMapState();
}

class _FlightReplayMapState extends State<FlightReplayMap> {
  final MapController _mapController = MapController();
  bool _mapReady = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onPlayhead);
  }

  @override
  void didUpdateWidget(covariant FlightReplayMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onPlayhead);
      widget.controller.addListener(_onPlayhead);
    }
    if (!widget.is3d &&
        (oldWidget.is3d || oldWidget.followPlayhead != widget.followPlayhead)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _apply2dCamera());
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onPlayhead);
    _mapController.dispose();
    super.dispose();
  }

  void _onPlayhead() {
    if (!mounted || widget.is3d || !widget.followPlayhead) return;
    _apply2dCamera();
  }

  void _onMapReady() {
    _mapReady = true;
    _apply2dCamera();
  }

  void _apply2dCamera() {
    if (!_mapReady || widget.is3d) return;
    final track = widget.controller.track;
    if (track.samples.isEmpty) return;
    try {
      if (!widget.followPlayhead && track.samples.length >= 2) {
        final bounds = LatLngBounds.fromPoints([
          for (final sample in track.samples)
            LatLng(sample.latitude, sample.longitude),
        ]);
        _mapController.fitCamera(
          CameraFit.bounds(
            bounds: bounds,
            padding: const EdgeInsets.all(28),
            maxZoom: 15,
          ),
        );
        return;
      }
      final playhead = widget.controller.playhead;
      final zoom =
          _mapController.camera.zoom.isFinite
              ? _mapController.camera.zoom.clamp(11.0, 16.0)
              : 13.0;
      _mapController.move(LatLng(playhead.latitude, playhead.longitude), zoom);
    } catch (_) {
      // MapController throws if fit/move races the first layout. The next
      // playhead tick retries.
    }
  }

  List<GlobeBridgeFlight> _globeFlights() {
    final track = widget.controller.track;
    final samples =
        widget.followPlayhead
            ? widget.controller.trailSoFar
            : track.openingFrameSamples();
    return buildGlobeBridgeFlights(
      showOwn: true,
      ownFlightId: track.id,
      ownTail: track.tail,
      ownTailSource: 'pilot',
      ownTrailPoints: [for (final sample in samples) sample.toLocalFix()],
      includeClub: false,
      includePublic: false,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.is3d && widget.embedUri != null) {
      final lang = normalizeGlobeBridgeLang(
        Localizations.maybeLocaleOf(context)?.languageCode,
      );
      return GlobeView(
        embedUri: widget.embedUri!,
        lang: lang,
        ownFlightId: widget.controller.track.id,
        flights: _globeFlights(),
        hasOwnAircraft: true,
        paused: false,
        followOwnInitially: false,
        replayCamera:
            widget.followPlayhead
                ? GlobeReplayCamera.follow
                : GlobeReplayCamera.overview,
        onFallback: (reason) => widget.onTerrainFallback?.call(reason),
        controllerFactory: widget.globeControllerFactory,
        externalUrlLauncher: widget.externalUrlLauncher,
        readyTimeout: widget.globeReadyTimeout,
        throttleInterval: widget.globeThrottleInterval,
      );
    }
    return _build2d(context);
  }

  Widget _build2d(BuildContext context) {
    final theme = Theme.of(context);
    final track = widget.controller.track;
    final playhead = widget.controller.playhead;
    final trail = widget.controller.trailSoFar;
    final tileProvider =
        widget.tileProvider ?? TrackingMapTestHooks.tileProviderOverride;
    final fullPoints = [
      for (final sample in track.samples)
        LatLng(sample.latitude, sample.longitude),
    ];
    final center = _average(fullPoints);

    return FlutterMap(
      key: FlightVisTestKeys.trackingMap,
      mapController: _mapController,
      options: MapOptions(
        initialCenter: center,
        initialZoom: 12,
        minZoom: kOsmTileConfig.minZoom,
        maxZoom: kOsmTileConfig.maxZoom,
        backgroundColor: TrailPalette.mapCanvasBackground,
        onMapReady: _onMapReady,
      ),
      children: [
        TileLayer(
          urlTemplate: kOsmTileConfig.urlTemplate,
          userAgentPackageName: kOsmTileConfig.userAgentPackageName,
          maxZoom: kOsmTileConfig.maxZoom,
          maxNativeZoom: kOsmTileConfig.maxNativeZoom,
          panBuffer: 0,
          keepBuffer: 1,
          tileProvider: tileProvider,
          tileDisplay:
              tileProvider != null
                  ? const TileDisplay.instantaneous()
                  : const TileDisplay.fadeIn(),
        ),
        if (fullPoints.length >= 2)
          PolylineLayer(
            polylines: [
              Polyline(
                points: fullPoints,
                strokeWidth: 3,
                color: TrailPalette.publicColor.withValues(alpha: 0.45),
              ),
            ],
          ),
        if (trail.length >= 2)
          PolylineLayer(
            polylines: buildFadedTrailPolylines(
              points: [
                for (final sample in trail)
                  LatLng(sample.latitude, sample.longitude),
              ],
              timestampsMs: [for (final sample in trail) sample.timeMs ?? 0],
              kind: MapTrailKind.own,
            ),
          ),
        MarkerLayer(
          markers: [
            Marker(
              point: LatLng(playhead.latitude, playhead.longitude),
              width: 28,
              height: 28,
              alignment: Alignment.center,
              child: Transform.rotate(
                angle: ((playhead.bearingDeg ?? 0) * math.pi) / 180,
                child: const DecoratedBox(
                  key: FlightVisTestKeys.replayAircraft,
                  decoration: BoxDecoration(
                    color: TrailPalette.ownColor,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.navigation, size: 16, color: Colors.white),
                ),
              ),
            ),
          ],
        ),
        Align(
          alignment: Alignment.bottomRight,
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: ColoredBox(
              color: theme.colorScheme.surface.withValues(alpha: 0.85),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Text(
                  kOsmTileConfig.attributionSource,
                  key: FlightVisTestKeys.mapAttribution,
                  style: theme.textTheme.labelSmall?.copyWith(fontSize: 9),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

LatLng _average(List<LatLng> points) {
  if (points.isEmpty) return const LatLng(-33.45, -70.55);
  var lat = 0.0;
  var lon = 0.0;
  for (final point in points) {
    lat += point.latitude;
    lon += point.longitude;
  }
  return LatLng(lat / points.length, lon / points.length);
}
