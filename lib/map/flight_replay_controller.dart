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

/// Playhead for one stored track. Shared by the 2D map and the 3D globe.
///
/// Seeking clamps to `[Duration.zero, total]`. Reaching the end pauses.
/// Changing speed or toggling the map does not move the playhead: the screen
/// keeps this object alive across the 2D/3D switch.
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
  void play() {
    if (total <= Duration.zero) return;
    if (_position >= total) {
      _position = Duration.zero;
    }
    if (_playing) return;
    _playing = true;
    notifyListeners();
  }

  void pause() {
    if (!_playing) return;
    _playing = false;
    notifyListeners();
  }

  void togglePlay() {
    if (_playing) {
      pause();
    } else {
      play();
    }
  }

  /// Keeps [position]. Notifies even when the rate is unchanged so a chip
  /// tap is a no-op without a rebuild only when it truly matches.
  void setSpeed(FlightReplaySpeed speed) {
    if (_speed == speed) return;
    _speed = speed;
    notifyListeners();
  }

  /// Moves the playhead. Values outside `[0, total]` clamp. Landing on
  /// [total] pauses.
  void seek(Duration target) {
    final next = _clamp(target);
    final hitEnd = total > Duration.zero && next >= total;
    final playingNext = hitEnd ? false : _playing;
    if (next == _position && playingNext == _playing) return;
    _position = next;
    _playing = playingNext;
    notifyListeners();
  }

  void skip(Duration delta) => seek(_position + delta);

  /// Advances by wall-clock [wall] multiplied by the current speed.
  /// No-op while paused. Pauses when the playhead reaches the end.
  void advance(Duration wall) {
    if (!_playing || wall <= Duration.zero) return;
    final scaledMicros = wall.inMicroseconds * _speed.factor;
    if (scaledMicros <= 0) return;
    seek(_position + Duration(microseconds: scaledMicros));
  }

  Duration _clamp(Duration value) {
    if (value.isNegative) return Duration.zero;
    if (value > total) return total;
    return value;
  }
}
