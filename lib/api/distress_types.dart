import '../models/emergency_numbers.dart';

enum DistressAction { raise, update, cancel }

DistressAction? parseDistressAction(String? raw) {
  switch (raw?.trim().toLowerCase()) {
    case 'raise':
      return DistressAction.raise;
    case 'update':
      return DistressAction.update;
    case 'cancel':
      return DistressAction.cancel;
    default:
      return null;
  }
}

class DistressFixPayload {
  const DistressFixPayload({
    required this.t,
    required this.lat,
    required this.lon,
    this.altM,
    this.speedKt,
    this.courseDeg,
  });

  final int t;
  final double lat;
  final double lon;
  final double? altM;
  final double? speedKt;
  final double? courseDeg;

  Map<String, dynamic> toJson() => {
        't': t,
        'lat': lat,
        'lon': lon,
        if (altM != null && altM!.isFinite) 'altM': altM,
        if (speedKt != null && speedKt!.isFinite) 'speedKt': speedKt,
        if (courseDeg != null && courseDeg!.isFinite) 'courseDeg': courseDeg,
      };
}

class DistressRequestBody {
  const DistressRequestBody({
    required this.action,
    required this.alertUuid,
    this.clubId,
    this.flightId,
    this.aircraft,
    this.fix,
    this.track = const [],
    this.batteryPct,
    required this.appVersion,
    this.message,
  });

  final DistressAction action;
  final String alertUuid;
  final String? clubId;
  final String? flightId;
  final Map<String, String>? aircraft;
  final DistressFixPayload? fix;
  final List<List<num>> track;
  final int? batteryPct;
  final String appVersion;
  final String? message;

  Map<String, dynamic> toJson() => {
        'action': switch (action) {
          DistressAction.raise => 'raise',
          DistressAction.update => 'update',
          DistressAction.cancel => 'cancel',
        },
        'alertUuid': alertUuid,
        if (clubId != null && clubId!.isNotEmpty) 'clubId': clubId,
        if (flightId != null && flightId!.isNotEmpty) 'flightId': flightId,
        if (aircraft != null) 'aircraft': aircraft,
        if (fix != null) 'fix': fix!.toJson(),
        'track': track,
        if (batteryPct != null) 'batteryPct': batteryPct!.clamp(0, 100),
        'appVersion': appVersion,
        if (message != null && message!.isNotEmpty) 'message': message,
      };
}

class DistressResponse {
  const DistressResponse({
    required this.alertId,
    required this.status,
    this.created,
    this.resolvedBy,
    this.emergencyNumbers,
  });

  final String alertId;
  final String status;
  final bool? created;
  final String? resolvedBy;
  final EmergencyNumbersConfig? emergencyNumbers;

  bool get isTerminal {
    final s = status.toLowerCase();
    return s == 'cancelled' || s == 'resolved';
  }

  static DistressResponse fromJson(Map<String, dynamic> json) {
    final numbers = EmergencyNumbersConfig.mergeFromServer(
      json,
      fallback: EmergencyNumbersConfig.chileDefault,
    );
    return DistressResponse(
      alertId: json['alertId']?.toString() ?? '',
      status: json['status']?.toString() ?? 'active',
      created: json['created'] == true,
      resolvedBy: json['resolvedBy']?.toString(),
      emergencyNumbers:
          json['emergencyNumbers'] != null ? numbers : null,
    );
  }
}