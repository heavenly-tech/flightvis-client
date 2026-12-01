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

int distressActionSendPriority(DistressAction action) => switch (action) {
      DistressAction.cancel => 0,
      DistressAction.update => 1,
      DistressAction.raise => 2,
    };