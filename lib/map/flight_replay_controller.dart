import 'package:flutter/foundation.dart';

import 'flight_kinematics.dart';
import 'flight_replay_track.dart';

/// Playback rate choices for the local replay player.
enum FlightReplaySpeed {
  x1(1),
  x2(2),
  x5(5),
  x10(10),
  x30(30);

  const FlightReplaySpeed(this.factor);

  final int factor;

  static FlightReplaySpeed fromFactor(int factor) {
    for (final speed in FlightReplaySpeed.values) {
      if (speed.factor == factor) return speed;
    }
    return FlightReplaySpeed.x1;
  }
}

/// Longest wall gap that still counts as a smooth replay frame (30 Hz).
///
/// The 2D marker and the 3D globe both read this playhead. A slower push
/// (the live-trail bridge used 1 s) makes 5× look like a 5× jump: simulated
/// time is already `wall × speed`, and the embed snaps the aircraft to the
/// last point of each message.
const Duration flightReplayMaxFrameGap = Duration(microseconds: 1000000 ~/ 30);

/// Playhead for one stored track. Shared by the 2D map and the 3D globe.
///
/// [syncToWall] is the playback clock. Simulated time is the anchored
/// playhead plus wall time since that anchor, multiplied by [speed]. Seeking
/// clamps to `[Duration.zero, total]`. Reaching the end pauses. Changing
/// speed or seeking rebases the anchor so the playhead does not jump.
/// Toggling the map does not move the playhead: the screen keeps this object
/// alive across the 2D/3D switch.
class FlightReplayController extends ChangeNotifier {
  FlightReplayController({required FlightReplayTrack track}) : _track = track {
    _trail = ReplayTrailBuffer(track.samples);
    if (track.samples.length >= flightKinematicsIsolateThreshold) {
      _kinematicsReady = prepareFlightTrackKinematics(track.samples).then((
        value,
      ) {
        _kinematics = value;
        if (!_closed) notifyListeners();
        return value;
      });
    } else {
      _kinematics =
          track.samples.length < 2
              ? null
              : FlightTrackKinematics.build(track.samples);
      _kinematicsReady = Future<FlightTrackKinematics?>.value(_kinematics);
    }
  }

  final FlightReplayTrack _track;
  late final ReplayTrailBuffer _trail;
  FlightTrackKinematics? _kinematics;
  late final Future<FlightTrackKinematics?> _kinematicsReady;
  bool _closed = false;

  Duration _position = Duration.zero;
  bool _playing = false;
  FlightReplaySpeed _speed = FlightReplaySpeed.x1;

  /// Wall time of the current speed/seek anchor. Null while paused.
  Duration? _wallOrigin;

  /// Simulated playhead at [_wallOrigin].
  Duration _simOrigin = Duration.zero;

  /// Last wall sample applied to the playhead.
  Duration? _lastWall;

  /// Completes when segment speeds and the altitude index are ready.
  /// Large tracks finish on a background isolate.
  Future<void> get kinematicsReady => _kinematicsReady.then((_) {});

  FlightTrackKinematics? get kinematics => _kinematics;

  FlightReplayTrack get track => _track;

  Duration get position => _position;

  Duration get total => _track.duration;

  bool get playing => _playing;

  FlightReplaySpeed get speed => _speed;

  bool get atEnd => total > Duration.zero && _position >= total;

  /// True after [anchorWall] until pause, seek-to-end, or a backward clock.
  bool get hasWallAnchor => _wallOrigin != null;

  FlightTrackSample get playhead => _track.sampleAt(_position);

  /// Trail through the playhead. The returned list is a snapshot.
  List<FlightTrackSample> get trailSoFar {
    _trail.sync(_track, _position);
    return List<FlightTrackSample>.of(_trail.points);
  }

  /// Appends only what the playhead newly passed. Null when the playhead
  /// jumped backward and the buffer was rebuilt.
  List<FlightTrackSample>? syncTrail() => _trail.sync(_track, _position);

  FlightInstrumentSnapshot get instruments => deriveFlightInstruments(
    samples: _track.samples,
    playhead: playhead,
    originTimeMs: _track.originTimeMs,
    clockIsReal: _track.clockIsReal,
    kinematics: _kinematics,
  );

  @override
  void dispose() {
    _closed = true;
    super.dispose();
  }

  /// Starts playback. At the end, restarts from the beginning.
  ///
  /// The screen must call [anchorWall] with the fresh ticker time. Until
  /// then [syncToWall] only anchors and does not move the playhead.
  void play() {
    if (total <= Duration.zero) return;
    if (_position >= total) {
      _position = Duration.zero;
    }
    if (_playing) return;
    _playing = true;
    _wallOrigin = null;
    _simOrigin = _position;
    notifyListeners();
  }

  void pause() {
    if (!_playing) return;
    _playing = false;
    _wallOrigin = null;
    notifyListeners();
  }

  void togglePlay() {
    if (_playing) {
      pause();
    } else {
      play();
    }
  }

  /// Keeps [position]. Rebases the clock when playback is running so the
  /// next frame uses the new speed from the current playhead.
  void setSpeed(FlightReplaySpeed speed) {
    if (_speed == speed) return;
    _speed = speed;
    if (_playing) _rebaseClock();
    notifyListeners();
  }

  /// Binds the clock to [wallNow] without moving the playhead.
  void anchorWall(Duration wallNow) {
    _wallOrigin = wallNow;
    _simOrigin = _position;
    _lastWall = wallNow;
  }

  /// Samples the shared clock. No-op while paused.
  ///
  /// Simulated time is `_simOrigin + (wallNow - _wallOrigin) × speed`.
  /// The step is one frame of wall time, not the gap to the next stored fix.
  /// Pauses when the playhead reaches the end.
  void syncToWall(Duration wallNow) {
    if (!_playing || _closed) return;
    final origin = _wallOrigin;
    if (origin == null || wallNow < origin) {
      anchorWall(wallNow);
      return;
    }
    final elapsed = wallNow - origin;
    final scaledMicros = elapsed.inMicroseconds * _speed.factor;
    if (scaledMicros <= 0) return;
    final next = _clamp(_simOrigin + Duration(microseconds: scaledMicros));
    final hitEnd = total > Duration.zero && next >= total;
    if (next == _position && !hitEnd) return;
    _position = next;
    _lastWall = wallNow;
    if (hitEnd) {
      _playing = false;
      _wallOrigin = null;
    }
    notifyListeners();
  }

  /// Moves the playhead. Values outside `[0, total]` clamp. Landing on
  /// [total] pauses. While playing, the clock restarts at the new playhead.
  void seek(Duration target) {
    final next = _clamp(target);
    final hitEnd = total > Duration.zero && next >= total;
    final playingNext = hitEnd ? false : _playing;
    if (next == _position && playingNext == _playing) return;
    _position = next;
    _playing = playingNext;
    _rebaseClock();
    notifyListeners();
  }

  void skip(Duration delta) => seek(_position + delta);

  /// Advances by wall-clock [wall] multiplied by the current speed.
  /// No-op while paused. Pauses when the playhead reaches the end.
  ///
  /// Prefer [syncToWall] for playback. This remains for a single explicit
  /// step and rebases the clock so a later frame does not apply it twice.
  void advance(Duration wall) {
    if (!_playing || wall <= Duration.zero) return;
    final scaledMicros = wall.inMicroseconds * _speed.factor;
    if (scaledMicros <= 0) return;
    final next = _clamp(_position + Duration(microseconds: scaledMicros));
    final hitEnd = total > Duration.zero && next >= total;
    if (next == _position && !hitEnd) return;
    _position = next;
    if (hitEnd) {
      _playing = false;
      _wallOrigin = null;
    } else {
      _simOrigin = _position;
      if (_lastWall != null) _wallOrigin = _lastWall;
    }
    notifyListeners();
  }

  void _rebaseClock() {
    _simOrigin = _position;
    _wallOrigin = _playing ? _lastWall : null;
  }

  Duration _clamp(Duration value) {
    if (value.isNegative) return Duration.zero;
    if (value > total) return total;
    return value;
  }
}
