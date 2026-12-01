import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/distress_types.dart';
import '../api/flight_vis_client.dart';
import '../app_version.dart';
import '../map/own_trail_buffer.dart';
import '../models/emergency_numbers.dart';
import '../storage/distress_queue_store.dart';
import '../storage/preferences_store.dart';
import 'distress_fix_buffer.dart';
import 'distress_id.dart';
import 'distress_worker.dart';

enum DistressSendStatus { idle, sent, queued, retrying }

class DistressFlightContext {
  const DistressFlightContext({
    required this.signedIn,
    this.clubId,
    this.flightId,
    this.registration,
    this.aircraftType,
    this.flightMode = 'club',
  });

  final bool signedIn;
  final String? clubId;
  final String? flightId;
  final String? registration;
  final String? aircraftType;
  final String flightMode;
}

List<List<num>> trackRowsFromFixes(Iterable<LocalFix> fixes) {
  return [
    for (final f in fixes)
      [
        f.timeMs,
        f.latitude,
        f.longitude,
        if (f.altitude != null && f.altitude!.isFinite) f.altitude!,
      ],
  ];
}

DistressFixPayload? fixPayloadFromLocal(LocalFix? fix) {
  if (fix == null || !fix.hasValidCoordinates) return null;
  return DistressFixPayload(
    t: fix.timeMs,
    lat: fix.latitude,
    lon: fix.longitude,
    altM: fix.altitude,
    speedKt: fix.speed,
    courseDeg: fix.bearing,
  );
}

class DistressController extends ChangeNotifier {
  DistressController({
    required this.client,
    required this.prefs,
    required this.queue,
    required this.worker,
    DistressFixBuffer? fixBuffer,
    EmergencyNumbersConfig emergencyNumbers = EmergencyNumbersConfig.chileDefault,
  })  : _fixBuffer = fixBuffer ?? DistressFixBuffer(),
        _emergencyNumbers = emergencyNumbers {
    worker.onServerResponse = _onServerResponse;
    unawaited(_resumeFromPrefs());
  }

  final FlightVisClient client;
  final PreferencesStore prefs;
  final FileDistressQueueStore queue;
  @visibleForTesting
  final DistressWorker worker;
  final DistressFixBuffer _fixBuffer;

  EmergencyNumbersConfig _emergencyNumbers;
  DistressFlightContext _context = const DistressFlightContext(signedIn: false);

  StreamSubscription<LocalFix>? _fixSub;
  Timer? _updateTimer;

  bool _active = false;
  String? _alertUuid;
  String? _resolvedBy;
  DistressSendStatus _sendStatus = DistressSendStatus.idle;

  bool get isActive => _active;
  String? get alertUuid => _alertUuid;
  String? get resolvedBy => _resolvedBy;
  DistressSendStatus get sendStatus => _sendStatus;
  EmergencyNumbersConfig get emergencyNumbers => _emergencyNumbers;
  DistressFixBuffer get fixBufferForTest => _fixBuffer;

  String get disclaimerSentence => _emergencyNumbers.distressDisclaimerSentence();

  String get signedOutExplanation =>
      'No puedes avisar a tu club sin iniciar sesión.';

  bool needsFirstUseDisclaimer() => !prefs.distressDisclaimerAcknowledged();

  Future<void> acknowledgeDisclaimer() async {
    await prefs.setDistressDisclaimerAcknowledged(true);
    notifyListeners();
  }

  void setEmergencyNumbers(EmergencyNumbersConfig config) {
    _emergencyNumbers = config;
    notifyListeners();
  }

  void applyServerEmergencyNumbers(Map<String, dynamic>? json) {
    if (json == null) return;
    _emergencyNumbers = EmergencyNumbersConfig.mergeFromServer(
      json,
      fallback: _emergencyNumbers,
    );
    notifyListeners();
  }

  void setContext(DistressFlightContext context) {
    _context = context;
    notifyListeners();
  }

  void attachFixStream(Stream<LocalFix> stream) {
    _fixSub?.cancel();
    _fixSub = stream.listen(onFix);
  }

  /// Forked fix tap (does not alter recording / upload queues).
  void onFix(LocalFix fix) => _fixBuffer.addFix(fix);

  Future<void> _resumeFromPrefs() async {
    final saved = prefs.distressActiveAlertUuid();
    if (saved == null || saved.isEmpty) return;
    _alertUuid = saved;
    _active = true;
    _sendStatus = DistressSendStatus.queued;
    _startUpdateTimer();
    worker.kick();
    notifyListeners();
  }

  Future<void> raiseAlert({
    required Future<String?> Function() deviceTokenProvider,
  }) async {
    if (!_context.signedIn || !client.hasAnySession) return;
    if (_active) return;
    final uuid = newDistressAlertUuid();
    _alertUuid = uuid;
    _active = true;
    _resolvedBy = null;
    _sendStatus = DistressSendStatus.queued;
    await prefs.setDistressActiveAlertUuid(uuid);
    final fixes = _fixBuffer.fixesForRaise();
    final latest = _fixBuffer.latestFix();
    final body = DistressRequestBody(
      action: DistressAction.raise,
      alertUuid: uuid,
      clubId: _context.flightMode == 'club' ? _context.clubId : null,
      flightId: _context.flightId,
      aircraft: _aircraftMap(),
      fix: fixPayloadFromLocal(latest),
      track: trackRowsFromFixes(fixes),
      appVersion: AppVersion.label,
    );
    final item = await queue.allocate(
      alertUuid: uuid,
      action: DistressAction.raise,
      bodyJson: body.toJson(),
      raiseMustAck: true,
    );
    await queue.enqueue(item);
    worker.deviceTokenProvider = deviceTokenProvider;
    worker.kick();
    _startUpdateTimer();
    notifyListeners();
  }

  Map<String, String>? _aircraftMap() {
    final reg = _context.registration?.trim();
    final type = _context.aircraftType?.trim();
    if (reg == null || reg.isEmpty) return null;
    return {
      'registration': reg,
      if (type != null && type.isNotEmpty) 'type': type,
    };
  }

  void _startUpdateTimer() {
    _updateTimer?.cancel();
    _updateTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_sendUpdateIfNeeded());
    });
  }

  Future<void> _sendUpdateIfNeeded() async {
    if (!_active || _alertUuid == null) return;
    final delta = _fixBuffer.fixesSinceLastSend();
    if (delta.isEmpty) return;
    final latest = _fixBuffer.latestFix();
    final body = DistressRequestBody(
      action: DistressAction.update,
      alertUuid: _alertUuid!,
      clubId: _context.flightMode == 'club' ? _context.clubId : null,
      flightId: _context.flightId,
      aircraft: _aircraftMap(),
      fix: fixPayloadFromLocal(latest),
      track: trackRowsFromFixes(delta),
      appVersion: AppVersion.label,
    );
    final item = await queue.allocate(
      alertUuid: _alertUuid!,
      action: DistressAction.update,
      bodyJson: body.toJson(),
    );
    await queue.enqueue(item);
    _fixBuffer.markSent(delta);
    _sendStatus = DistressSendStatus.queued;
    worker.kick();
    notifyListeners();
  }

  Future<void> cancelAlert({
    required Future<String?> Function() deviceTokenProvider,
  }) async {
    if (!_active || _alertUuid == null) return;
    final uuid = _alertUuid!;
    final body = DistressRequestBody(
      action: DistressAction.cancel,
      alertUuid: uuid,
      clubId: _context.flightMode == 'club' ? _context.clubId : null,
      flightId: _context.flightId,
      appVersion: AppVersion.label,
    );
    final item = await queue.allocate(
      alertUuid: uuid,
      action: DistressAction.cancel,
      bodyJson: body.toJson(),
    );
    await queue.enqueue(item);
    worker.deviceTokenProvider = deviceTokenProvider;
    worker.kick();
    notifyListeners();
  }

  void _onServerResponse(DistressResponse response) {
    if (response.emergencyNumbers != null) {
      _emergencyNumbers = response.emergencyNumbers!;
    }
    if (response.isTerminal) {
      _clearLocalAlert(resolvedBy: response.resolvedBy);
      return;
    }
    _sendStatus = worker.pendingCount > 0
        ? DistressSendStatus.retrying
        : DistressSendStatus.sent;
    notifyListeners();
  }

  void _clearLocalAlert({String? resolvedBy}) {
    _active = false;
    _alertUuid = null;
    _resolvedBy = resolvedBy;
    _sendStatus = DistressSendStatus.idle;
    _updateTimer?.cancel();
    _updateTimer = null;
    unawaited(prefs.setDistressActiveAlertUuid(null));
    notifyListeners();
  }

  void onWorkerPendingChanged(int pending) {
    if (!_active) return;
    if (pending > 0) {
      _sendStatus = DistressSendStatus.retrying;
    } else if (_sendStatus != DistressSendStatus.sent) {
      _sendStatus = DistressSendStatus.sent;
    }
    notifyListeners();
  }

  Future<void> confirmCancelAlert({
    required Future<String?> Function() deviceTokenProvider,
  }) async {
    await cancelAlert(deviceTokenProvider: deviceTokenProvider);
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    unawaited(_fixSub?.cancel());
    worker.dispose();
    super.dispose();
  }
}