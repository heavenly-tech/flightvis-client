/// When distress has unacked raise work, fix ingest uploads may briefly yield.
abstract final class DistressUploadGate {
  static const uploadBlockMaxMs = 15000;

  /// True while a raise is still waiting for first 2xx acknowledgement.
  static bool Function()? hasUnackedRaise;

  /// Wall-clock millis until which uploads stay blocked (bounded backoff window).
  static int? blockUntilMs;

  static bool get blocksFixUpload {
    if (hasUnackedRaise?.call() ?? false) return true;
    final until = blockUntilMs;
    if (until == null) return false;
    return DateTime.now().millisecondsSinceEpoch < until;
  }

  static void armBoundedBlock({required int nowMs, int? durationMs}) {
    final d = durationMs ?? uploadBlockMaxMs;
    blockUntilMs = nowMs + d;
  }

  static void clear() {
    hasUnackedRaise = null;
    blockUntilMs = null;
  }
}