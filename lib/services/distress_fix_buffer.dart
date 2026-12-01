import '../map/own_trail_buffer.dart';

/// Ring buffer of recent fixes for distress payloads (forked from recording).
class DistressFixBuffer {
  static const defaultWindowMs = 5 * 60 * 1000;

  DistressFixBuffer({
    this.windowMs = defaultWindowMs,
    this.maxRaisePoints = 600,
    this.maxUpdatePoints = 120,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final int windowMs;
  final int maxRaisePoints;
  final int maxUpdatePoints;
  final DateTime Function() _clock;

  final List<LocalFix> _fixes = [];
  LocalFix? _lastEverValidFix;
  int _lastSentTimeMs = 0;

  void addFix(LocalFix fix) {
    if (!fix.hasValidCoordinates) return;
    _lastEverValidFix = fix;
    _fixes.add(fix);
    _prune();
  }

  void _prune() {
    final cutoff = _clock().millisecondsSinceEpoch - windowMs;
    while (_fixes.isNotEmpty && _fixes.first.timeMs < cutoff) {
      _fixes.removeAt(0);
    }
    while (_fixes.length > maxRaisePoints) {
      _fixes.removeAt(0);
    }
  }

  LocalFix? latestFix() => _fixes.isEmpty ? null : _fixes.last;

  LocalFix? latestValidFix() => _lastEverValidFix ?? latestFix();

  void seedLastKnownFix(LocalFix fix) {
    if (!fix.hasValidCoordinates) return;
    _lastEverValidFix = fix;
  }

  List<LocalFix> fixesForRaise() {
    _prune();
    final slice = _fixes.length > maxRaisePoints
        ? _fixes.sublist(_fixes.length - maxRaisePoints)
        : List<LocalFix>.from(_fixes);
    return List<LocalFix>.unmodifiable(slice);
  }

  List<LocalFix> fixesSinceLastSend() {
    _prune();
    final out = <LocalFix>[];
    for (final f in _fixes) {
      if (f.timeMs > _lastSentTimeMs) out.add(f);
    }
    if (out.length > maxUpdatePoints) {
      return List<LocalFix>.unmodifiable(
        out.sublist(out.length - maxUpdatePoints),
      );
    }
    return List<LocalFix>.unmodifiable(out);
  }

  void markSent(Iterable<LocalFix> sent) {
    for (final f in sent) {
      if (f.timeMs > _lastSentTimeMs) _lastSentTimeMs = f.timeMs;
    }
  }

  void reset() {
    _fixes.clear();
    _lastSentTimeMs = 0;
  }

  int get fixCount => _fixes.length;
}