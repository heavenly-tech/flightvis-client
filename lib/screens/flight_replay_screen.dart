import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../map/flight_replay_controller.dart';
import '../map/flight_replay_track.dart';
import '../map/globe_bridge.dart';
import '../widgets/flight_readout_bar.dart';
import '../widgets/flight_replay_controls.dart';
import '../widgets/flight_replay_map.dart';
import '../widgets/globe_view.dart';

/// Opens replay for a stored track. A null [track] (no usable points) shows
/// [localFlightReplayEmpty] and does not navigate.
Future<void> pushFlightReplay(
  BuildContext context, {
  required FlightReplayTrack? track,
  required String title,
  required String baseUrl,
  TileProvider? tileProvider,
  GlobeViewControllerFactory? globeControllerFactory,
  Future<bool> Function()? isOnline,
  bool initialIs3d = true,
  Duration globeThrottleInterval = globeBridgeThrottleInterval,
}) {
  if (track == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.pilotL10n.localFlightReplayEmpty)),
    );
    return Future<void>.value();
  }
  return Navigator.push<void>(
    context,
    MaterialPageRoute<void>(
      builder:
          (_) => FlightReplayScreen(
            track: track,
            title: title,
            embedUri: buildGlobeEmbedUri(baseUrl),
            tileProvider: tileProvider,
            globeControllerFactory: globeControllerFactory,
            isOnline: isOnline,
            initialIs3d: initialIs3d,
            globeThrottleInterval: globeThrottleInterval,
          ),
    ),
  );
}

/// Offline replay of a stored track on the same 2D map and 3D globe used in
/// flight. GPS, recording, uploads, and live-trail polling stay off: the only
/// optional network is the existing 3D embed (terrain), and that falls back
/// to the 2D track when it cannot load.
class FlightReplayScreen extends StatefulWidget {
  const FlightReplayScreen({
    super.key,
    required this.track,
    required this.title,
    this.embedUri,
    this.tileProvider,
    this.globeControllerFactory,
    this.isOnline,
    this.initialIs3d = false,
    this.externalUrlLauncher,
    this.globeReadyTimeout = globeBridgeInflightReadyTimeout,
    this.globeThrottleInterval = globeBridgeThrottleInterval,
  });

  final FlightReplayTrack track;
  final String title;
  final Uri? embedUri;
  final TileProvider? tileProvider;
  final GlobeViewControllerFactory? globeControllerFactory;
  final Future<bool> Function()? isOnline;
  final bool initialIs3d;
  final GlobeExternalUrlLauncher? externalUrlLauncher;
  final Duration globeReadyTimeout;
  final Duration globeThrottleInterval;

  @override
  State<FlightReplayScreen> createState() => FlightReplayScreenState();
}

class FlightReplayScreenState extends State<FlightReplayScreen> {
  late final FlightReplayController replay;
  Timer? _playTimer;
  late bool _is3d;
  bool _followPlayhead = false;
  bool _terrainUnavailable = false;

  @override
  void initState() {
    super.initState();
    replay = FlightReplayController(track: widget.track);
    replay.addListener(_onReplay);
    // Stay on the 2D track until the embed host is known to be reachable, so
    // an offline open never starts the WebView.
    _is3d = false;
    if (widget.initialIs3d && widget.embedUri != null) {
      unawaited(_open3dIfOnline());
    }
  }

  @override
  void dispose() {
    _playTimer?.cancel();
    replay.removeListener(_onReplay);
    replay.dispose();
    super.dispose();
  }

  void _onReplay() {
    _syncPlayTimer();
    if (mounted) setState(() {});
  }

  void _syncPlayTimer() {
    if (replay.playing) {
      _playTimer ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
        replay.advance(const Duration(milliseconds: 100));
      });
    } else {
      _playTimer?.cancel();
      _playTimer = null;
    }
  }

  void _armFollow() {
    if (_followPlayhead) return;
    setState(() => _followPlayhead = true);
  }

  Future<bool> _checkOnline() async {
    final override = widget.isOnline;
    if (override != null) {
      try {
        return await override();
      } catch (_) {
        return false;
      }
    }
    if (widget.globeControllerFactory != null) return true;
    final uri = widget.embedUri;
    if (uri == null) return false;
    if (isLoopbackOrEmulatorHost(uri.host)) return true;
    try {
      final resolved = await InternetAddress.lookup(
        uri.host,
      ).timeout(const Duration(seconds: 2));
      return resolved.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<void> _open3dIfOnline() async {
    final online = await _checkOnline();
    if (!mounted) return;
    if (!online) {
      setState(() {
        _is3d = false;
        _terrainUnavailable = true;
      });
      return;
    }
    setState(() {
      _is3d = true;
      _terrainUnavailable = false;
    });
  }

  Future<void> _onSelectViewMode(bool want3d) async {
    if (want3d == _is3d) return;
    if (!want3d) {
      setState(() => _is3d = false);
      return;
    }
    if (widget.embedUri == null) {
      setState(() {
        _is3d = false;
        _terrainUnavailable = true;
      });
      return;
    }
    final online = await _checkOnline();
    if (!mounted) return;
    if (!online) {
      setState(() {
        _is3d = false;
        _terrainUnavailable = true;
      });
      return;
    }
    setState(() {
      _is3d = true;
      _terrainUnavailable = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    final theme = Theme.of(context);
    return Scaffold(
      key: FlightVisTestKeys.replayScreen,
      appBar: AppBar(title: Text(widget.title)),
      body: RepaintBoundary(
        key: FlightVisTestKeys.replayScreenshot,
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: FlightReadoutBar(snapshot: replay.instruments),
              ),
              if (_terrainUnavailable) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Text(
                    l10n.flightReplayTerrainOffline,
                    key: FlightVisTestKeys.replayTerrainNotice,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _ReplayViewToggle(
                    is3d: _is3d,
                    onChanged: (next) => unawaited(_onSelectViewMode(next)),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: theme.colorScheme.outlineVariant,
                        ),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: FlightReplayMap(
                        controller: replay,
                        is3d: _is3d,
                        followPlayhead: _followPlayhead,
                        tileProvider: widget.tileProvider,
                        embedUri: widget.embedUri,
                        globeControllerFactory: widget.globeControllerFactory,
                        externalUrlLauncher: widget.externalUrlLauncher,
                        globeReadyTimeout: widget.globeReadyTimeout,
                        globeThrottleInterval: widget.globeThrottleInterval,
                        onTerrainFallback: (_) {
                          if (!mounted) return;
                          setState(() {
                            _is3d = false;
                            _terrainUnavailable = true;
                          });
                        },
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                child: FlightReplayControls(
                  controller: replay,
                  onUserSeek: _armFollow,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReplayViewToggle extends StatelessWidget {
  const _ReplayViewToggle({required this.is3d, required this.onChanged});

  final bool is3d;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    return Semantics(
      label: l10n.mapViewModeLabel,
      child: SegmentedButton<bool>(
        key: FlightVisTestKeys.mapViewToggle,
        showSelectedIcon: false,
        style: const ButtonStyle(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        segments: [
          ButtonSegment<bool>(
            value: false,
            label: Text(
              l10n.mapViewMode2d,
              key: FlightVisTestKeys.mapViewToggle2d,
            ),
          ),
          ButtonSegment<bool>(
            value: true,
            label: Text(
              l10n.mapViewMode3d,
              key: FlightVisTestKeys.mapViewToggle3d,
            ),
          ),
        ],
        selected: <bool>{is3d},
        onSelectionChanged: (selection) {
          if (selection.isNotEmpty) onChanged(selection.first);
        },
      ),
    );
  }
}
