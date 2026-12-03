import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_map/flutter_map.dart';

import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../map/flight_replay_controller.dart';
import '../map/flight_replay_track.dart';
import '../map/globe_bridge.dart';
import '../services/screen_wakelock.dart';
import '../widgets/flight_readout_bar.dart';
import '../widgets/flight_replay_controls.dart';
import '../widgets/flight_replay_map.dart';
import '../widgets/globe_view.dart';

/// Bridge interval for replay. The live-trail default is 1 s. Forwarding that
/// into the globe made every speed share one push per second, so 5× snapped
/// the dot five times as far. [Duration.zero] sends the interpolated playhead
/// on every frame. The embed applies that point immediately
/// (`upsertFlightVisual` sets the entity position; it does not debounce the
/// aircraft). Anything slower than [flightReplayMaxFrameGap] is ignored.
Duration replayGlobePushInterval(Duration requested) {
  if (requested <= Duration.zero || requested > flightReplayMaxFrameGap) {
    return Duration.zero;
  }
  return requested;
}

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
    this.wakelock = const WakelockPlusScreenWakelock(),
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

  /// Screen-on lock for playback. Tests pass a fake. Plugin errors are caught.
  final ScreenWakelock wakelock;

  @override
  State<FlightReplayScreen> createState() => FlightReplayScreenState();
}

class FlightReplayScreenState extends State<FlightReplayScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  late final FlightReplayController replay;
  Ticker? _ticker;
  Duration _lastTickElapsed = Duration.zero;
  bool _rebaseOnNextTick = false;
  late bool _is3d;
  bool _followPlayhead = false;
  bool _terrainUnavailable = false;
  bool _foreground = true;
  bool _disposed = false;
  bool _wakeHeld = false;
  int _wakeEpoch = 0;
  Future<void> _wakeSerial = Future<void>.value();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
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
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.dispose();
    _ticker = null;
    replay.removeListener(_onReplay);
    unawaited(_releaseWake());
    replay.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    // The frame clock jumps across time spent paused, inactive, or hidden.
    // Rebase on the next tick so resume does not fast-forward the track.
    if (foreground && !_foreground && replay.playing) {
      _rebaseOnNextTick = true;
    }
    _foreground = foreground;
    _syncWake();
  }

  void _onReplay() {
    _syncClock();
    _syncWake();
    if (mounted) setState(() {});
  }

  /// One vsync clock for 2D and 3D. The ticker's elapsed time is the wall
  /// clock; [FlightReplayController.syncToWall] multiplies it by speed.
  void _syncClock() {
    if (!replay.playing) {
      if (_ticker?.isActive ?? false) _ticker!.stop();
      return;
    }
    _ticker ??= createTicker(_onTick);
    if (!_ticker!.isActive) {
      _lastTickElapsed = Duration.zero;
      _ticker!.start();
      replay.anchorWall(Duration.zero);
      return;
    }
    if (!replay.hasWallAnchor) {
      replay.anchorWall(_lastTickElapsed);
    }
  }

  void _onTick(Duration elapsed) {
    if (_disposed) return;
    if (_rebaseOnNextTick) {
      _rebaseOnNextTick = false;
      _lastTickElapsed = elapsed;
      replay.anchorWall(elapsed);
      return;
    }
    _lastTickElapsed = elapsed;
    replay.syncToWall(elapsed);
  }

  void _syncWake() {
    final should = !_disposed && _foreground && replay.playing;
    if (should == _wakeHeld) return;
    _wakeHeld = should;
    unawaited(_applyWake(should));
  }

  Future<void> _applyWake(bool on) {
    final epoch = ++_wakeEpoch;
    final done = _wakeSerial.then((_) => _applyWakeNow(on, epoch));
    // Keep the chain alive if a plugin call fails, so a later pause still runs.
    _wakeSerial = done.catchError((Object _) {});
    return done;
  }

  Future<void> _applyWakeNow(bool on, int epoch) async {
    try {
      if (on && !_disposed) {
        await widget.wakelock.enable();
        // enable() can resolve after pause or dispose already bumped the
        // epoch. Drop the lock those calls asked for, or the screen stays on.
        if (epoch != _wakeEpoch) {
          try {
            await widget.wakelock.disable();
          } catch (_) {}
        }
      } else {
        await widget.wakelock.disable();
      }
    } catch (_) {
      // A plugin failure must not tear down playback.
    }
    if (_disposed && on && epoch == _wakeEpoch) {
      try {
        await widget.wakelock.disable();
      } catch (_) {}
    }
  }

  Future<void> _releaseWake() {
    _wakeHeld = false;
    final epoch = ++_wakeEpoch;
    final done = _wakeSerial.then((_) async {
      try {
        await widget.wakelock.disable();
      } catch (_) {}
      if (epoch != _wakeEpoch) return;
    });
    _wakeSerial = done.catchError((Object _) {});
    return done;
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
                        globeThrottleInterval: replayGlobePushInterval(
                          widget.globeThrottleInterval,
                        ),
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
