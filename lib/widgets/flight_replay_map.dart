import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../ci_test_keys.dart';
import '../map/flight_replay_controller.dart';
import '../map/flight_replay_track.dart';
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
  List<LatLng>? _routePoints;
  LatLng? _routeCenter;
  String? _routeTrackId;
  final List<LatLng> _playedPoints = <LatLng>[];
  int _playedStored = 0;
  String? _playedTrackId;
  List<GlobeBridgeFlight>? _overviewFlights;
  String? _overviewTrackId;
  final List<GlobeBridgePoint> _followPoints = <GlobeBridgePoint>[];
  GlobeBridgeFlight? _followFlight;
  int _followStored = 0;
  int _followAccepted = 0;
  String? _followTrackId;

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
      _routePoints = null;
      _overviewFlights = null;
      _resetPlayed();
      _resetFollow();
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
    if (!widget.followPlayhead) return _cachedOverview();
    _syncFollowBridge();
    final flight = _followFlight;
    if (flight == null) return const [];
    return <GlobeBridgeFlight>[flight];
  }

  List<GlobeBridgeFlight> _cachedOverview() {
    final track = widget.controller.track;
    if (_overviewFlights != null && _overviewTrackId == track.id) {
      return _overviewFlights!;
    }
    _overviewTrackId = track.id;
    _overviewFlights = buildGlobeBridgeFlights(
      showOwn: true,
      ownFlightId: track.id,
      ownTail: track.tail,
      ownTailSource: 'pilot',
      ownTrailPoints: [
        for (final sample in track.openingFrameSamples()) sample.toLocalFix(),
      ],
      includeClub: false,
      includePublic: false,
    );
    return _overviewFlights!;
  }

  void _resetFollow() {
    _followPoints.clear();
    _followFlight = null;
    _followStored = 0;
    _followAccepted = 0;
    _followTrackId = null;
  }

  void _syncFollowBridge() {
    final track = widget.controller.track;
    final timeMs = track.timeMsAt(widget.controller.position);
    final prefix = track.countStrictlyBefore(timeMs);
    if (_followTrackId != track.id || prefix < _followStored) {
      _resetFollow();
      _followTrackId = track.id;
    }
    if (_followPoints.length > _followAccepted) {
      _followPoints.removeRange(_followAccepted, _followPoints.length);
    }
    final samples = track.samples;
    while (_followStored < prefix) {
      final point = _bridgePoint(samples[_followStored]);
      _followStored++;
      if (point == null) continue;
      _followPoints.add(point);
      _followAccepted++;
    }
    final tip = widget.controller.playhead;
    final tipPoint = _bridgePoint(tip);
    final duplicateTip =
        tipPoint != null &&
        _followAccepted > 0 &&
        _sameBridgePoint(_followPoints[_followAccepted - 1], tipPoint);
    if (tipPoint != null && !duplicateTip) {
      _followPoints.add(tipPoint);
    }
    if (_followPoints.isEmpty) return;
    _followFlight ??= _flightShell();
  }

  GlobeBridgePoint? _bridgePoint(FlightTrackSample sample) {
    return GlobeBridgePoint.tryCreate(
      timeMs: sample.timeMs ?? 0,
      latitude: sample.latitude,
      longitude: sample.longitude,
      altitudeMeters: sample.altitudeMeters,
    );
  }

  bool _sameBridgePoint(GlobeBridgePoint a, GlobeBridgePoint b) {
    return a.timeMs == b.timeMs &&
        a.latitude == b.latitude &&
        a.longitude == b.longitude;
  }

  GlobeBridgeFlight _flightShell() {
    final track = widget.controller.track;
    final id = sanitizeGlobeBridgeId(track.id) ?? 'replay';
    final tail =
        sanitizeGlobeBridgeTail(track.tail) ??
        globeBridgeLocalOwnTailPlaceholder;
    return GlobeBridgeFlight(
      id: id,
      tail: tail,
      tailSource: 'pilot',
      layer: 'own',
      points: _followPoints,
    );
  }

  void _resetPlayed() {
    _playedPoints.clear();
    _playedStored = 0;
    _playedTrackId = null;
  }

  void _syncPlayedTrail() {
    final track = widget.controller.track;
    final timeMs = track.timeMsAt(widget.controller.position);
    final prefix = track.countStrictlyBefore(timeMs);
    if (_playedTrackId != track.id || prefix < _playedStored) {
      _resetPlayed();
      _playedTrackId = track.id;
    }
    final samples = track.samples;
    while (_playedStored < prefix) {
      final sample = samples[_playedStored++];
      _playedPoints.add(LatLng(sample.latitude, sample.longitude));
    }
    final tip = widget.controller.playhead;
    final tipPoint = LatLng(tip.latitude, tip.longitude);
    final sameAsLastStored =
        _playedPoints.length == _playedStored &&
        _playedStored > 0 &&
        _playedPoints[_playedStored - 1].latitude == tip.latitude &&
        _playedPoints[_playedStored - 1].longitude == tip.longitude;
    if (sameAsLastStored) {
      if (_playedPoints.length > _playedStored) {
        _playedPoints.removeRange(_playedStored, _playedPoints.length);
      }
      return;
    }
    if (_playedPoints.length == _playedStored) {
      _playedPoints.add(tipPoint);
    } else {
      _playedPoints[_playedStored] = tipPoint;
      if (_playedPoints.length > _playedStored + 1) {
        _playedPoints.removeRange(_playedStored + 1, _playedPoints.length);
      }
    }
  }

  List<LatLng> _cachedRoute() {
    final track = widget.controller.track;
    if (_routePoints != null && _routeTrackId == track.id) {
      return _routePoints!;
    }
    _routeTrackId = track.id;
    _routePoints = <LatLng>[
      for (final sample in track.samples)
        LatLng(sample.latitude, sample.longitude),
    ];
    _routeCenter = _average(_routePoints!);
    return _routePoints!;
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
    final playhead = widget.controller.playhead;
    _syncPlayedTrail();
    final tileProvider =
        widget.tileProvider ?? TrackingMapTestHooks.tileProviderOverride;
    final fullPoints = _cachedRoute();
    final center = _routeCenter ?? _average(fullPoints);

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
        if (_playedPoints.length >= 2)
          PolylineLayer(
            polylines: [
              Polyline(
                points: _playedPoints,
                strokeWidth: 7,
                color: Colors.white.withValues(alpha: 0.85),
              ),
              Polyline(
                points: _playedPoints,
                strokeWidth: 5,
                color: TrailPalette.ownColor,
              ),
            ],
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
