import '../api/distress_types.dart';
import '../api/flight_vis_client.dart';
import '../storage/distress_queue_store.dart';

const int distressMaxSendAttempts = 12;

bool distressHttpErrorIsPermanent(int? statusCode) {
  if (statusCode == null) return false;
  return statusCode == 400 ||
      statusCode == 401 ||
      statusCode == 403 ||
      statusCode == 404 ||
      statusCode == 409;
}

bool distressExceptionIsPermanent(FlightVisException e) =>
    distressHttpErrorIsPermanent(e.statusCode);

bool distressItemAllowsMaxAttemptDrop(DistressQueuedRequest item) {
  return item.action == DistressAction.update;
}

bool distressCancelTreatsAsSuccess(FlightVisException e) =>
    e.statusCode == 404;

bool distressPermanentFailureShowsBanner(DistressQueuedRequest item) {
  return item.action == DistressAction.raise && item.raiseMustAck;
}

bool distressCancelPermanentFailure(FlightVisException e) =>
    e.statusCode == 400 || e.statusCode == 409;

bool distressExceptionIsSessionAuth(FlightVisException e) =>
    e.statusCode == 401 || e.statusCode == 403;

Duration distressBackoffForCancelAttempt(int attempt, {Duration? retryAfter}) {
  final base = switch (attempt) {
    <= 1 => const Duration(seconds: 2),
    2 => const Duration(seconds: 4),
    3 => const Duration(seconds: 8),
    4 => const Duration(seconds: 16),
    5 => const Duration(seconds: 32),
    _ => const Duration(seconds: 60),
  };
  if (retryAfter == null) return base;
  const max = Duration(seconds: 60);
  if (retryAfter.inMilliseconds > max.inMilliseconds) return max;
  return retryAfter.inMilliseconds > base.inMilliseconds ? retryAfter : base;
}

int distressActionSendPriority(DistressAction action) => switch (action) {
      DistressAction.cancel => 0,
      DistressAction.update => 1,
      DistressAction.raise => 2,
    };