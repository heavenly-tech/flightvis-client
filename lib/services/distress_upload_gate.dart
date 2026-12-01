/// Brief yield for fix ingest while a raise is first in flight (L-121).
abstract final class DistressUploadGate {
  static const uploadBlockMaxMs = 15000;

  /// Hard cap from first raise enqueue; uploads resume after 15s even if raise retries.
  static int? raiseUploadBlockUntilMs;

  /// Test hook for deterministic gate timing (L-121).
  static int Function()? nowMsProvider;

  static int _nowMs() =>
      nowMsProvider?.call() ?? DateTime.now().millisecondsSinceEpoch;

  static bool get blocksFixUpload {
    final until = raiseUploadBlockUntilMs;
    if (until == null) return false;
    return _nowMs() < until;
  }

  static void armRaiseUploadBlock({required int nowMs}) {
    raiseUploadBlockUntilMs = nowMs + uploadBlockMaxMs;
  }

  static void clear() {
    raiseUploadBlockUntilMs = null;
    nowMsProvider = null;
  }
}