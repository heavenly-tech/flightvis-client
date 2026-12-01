import 'dart:async';

import '../map/own_trail_buffer.dart';
import 'local_fix_source.dart';

/// Tap on [upstream] that re-broadcasts fixes so recording/upload paths can
/// subscribe to [upstream] directly while the map UI consumes a copy only.
class ForkedLocalFixSource implements LocalFixSource {
  ForkedLocalFixSource(this._upstream) {
    _upstreamSub = _upstream.watchFixes().listen(
      (fix) {
        if (!_broadcast.isClosed) _broadcast.add(fix);
      },
      onError: (_) {},
    );
  }

  final LocalFixSource _upstream;
  final StreamController<LocalFix> _broadcast =
      StreamController<LocalFix>.broadcast(sync: true);
  StreamSubscription<LocalFix>? _upstreamSub;

  @override
  Future<void> startRecording() => _upstream.startRecording();

  @override
  Future<List<LocalFix>> getRecentFixes() => _upstream.getRecentFixes();

  @override
  Future<void> clear() => _upstream.clear();

  @override
  Stream<LocalFix> watchFixes() => _broadcast.stream;

  Future<void> dispose() async {
    await _upstreamSub?.cancel();
    _upstreamSub = null;
    await _broadcast.close();
  }
}