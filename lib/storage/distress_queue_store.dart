import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../api/distress_types.dart';

class DistressQueuedRequest {
  const DistressQueuedRequest({
    required this.id,
    required this.alertUuid,
    required this.action,
    required this.bodyJson,
    this.attempt = 0,
    this.nextAttemptMs,
    required this.enqueuedAtMs,
    this.raiseMustAck = false,
  });

  final int id;
  final String alertUuid;
  final DistressAction action;
  final Map<String, dynamic> bodyJson;
  final int attempt;
  final int? nextAttemptMs;
  final int enqueuedAtMs;

  /// When true (raise), remove only after a 2xx acknowledgement.
  final bool raiseMustAck;

  Map<String, dynamic> toStorageJson() => {
        'id': id,
        'alertUuid': alertUuid,
        'action': switch (action) {
          DistressAction.raise => 'raise',
          DistressAction.update => 'update',
          DistressAction.cancel => 'cancel',
        },
        'body': bodyJson,
        'attempt': attempt,
        if (nextAttemptMs != null) 'nextAttemptMs': nextAttemptMs,
        'enqueuedAtMs': enqueuedAtMs,
        'raiseMustAck': raiseMustAck,
      };

  static DistressQueuedRequest? fromStorageJson(Map<String, dynamic> json) {
    final id = (json['id'] as num?)?.toInt();
    final alertUuid = (json['alertUuid'] as String?)?.trim();
    final action = parseDistressAction(json['action'] as String?);
    final body = json['body'];
    if (id == null ||
        alertUuid == null ||
        alertUuid.isEmpty ||
        action == null ||
        body is! Map<String, dynamic>) {
      return null;
    }
    return DistressQueuedRequest(
      id: id,
      alertUuid: alertUuid,
      action: action,
      bodyJson: body,
      attempt: (json['attempt'] as num?)?.toInt() ?? 0,
      nextAttemptMs: (json['nextAttemptMs'] as num?)?.toInt(),
      enqueuedAtMs: (json['enqueuedAtMs'] as num?)?.toInt() ??
          DateTime.now().millisecondsSinceEpoch,
      raiseMustAck: json['raiseMustAck'] == true,
    );
  }

  DistressQueuedRequest copyWith({
    int? attempt,
    int? nextAttemptMs,
  }) =>
      DistressQueuedRequest(
        id: id,
        alertUuid: alertUuid,
        action: action,
        bodyJson: bodyJson,
        attempt: attempt ?? this.attempt,
        nextAttemptMs: nextAttemptMs,
        enqueuedAtMs: enqueuedAtMs,
        raiseMustAck: raiseMustAck,
      );
}

abstract class DistressQueueStore {
  Future<void> enqueue(DistressQueuedRequest item);
  Future<DistressQueuedRequest?> peekReady({required int nowMs});
  Future<void> remove(int id);
  Future<void> update(DistressQueuedRequest item);
  Future<int> pendingCount();
  Future<List<DistressQueuedRequest>> allItems();
}

class FileDistressQueueStore implements DistressQueueStore {
  FileDistressQueueStore({
    Future<Directory> Function()? directoryProvider,
    DateTime Function()? clock,
  })  : _directoryProvider =
            directoryProvider ?? getApplicationDocumentsDirectory,
        _clock = clock ?? DateTime.now;

  final Future<Directory> Function() _directoryProvider;
  final DateTime Function() _clock;

  bool _loaded = false;
  int _nextId = 1;
  final List<DistressQueuedRequest> _items = [];
  Future<void> _opChain = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function() action) {
    final next = _opChain.then((_) => action());
    _opChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<File> _queueFile() async {
    final base = await _directoryProvider();
    final sep = Platform.pathSeparator;
    final dir = Directory('${base.path}${sep}distress_queue');
    if (!await dir.exists()) await dir.create(recursive: true);
    return File('${dir.path}${sep}queue.json');
  }

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final file = await _queueFile();
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      _nextId = (decoded['nextId'] as num?)?.toInt() ?? 1;
      final rawItems = decoded['items'] as List<dynamic>? ?? const [];
      for (final entry in rawItems) {
        if (entry is! Map<String, dynamic>) continue;
        final item = DistressQueuedRequest.fromStorageJson(entry);
        if (item != null) {
          _items.add(item);
          if (item.id >= _nextId) _nextId = item.id + 1;
        }
      }
      _items.sort((a, b) => a.enqueuedAtMs.compareTo(b.enqueuedAtMs));
    } catch (_) {}
  }

  Future<void> _persist() async {
    final file = await _queueFile();
    final payload = {
      'version': 1,
      'nextId': _nextId,
      'items': [for (final i in _items) i.toStorageJson()],
    };
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(payload), flush: true);
    await tmp.rename(file.path);
  }

  @override
  Future<void> enqueue(DistressQueuedRequest item) => _serialized(() async {
        await _ensureLoaded();
        _items.add(item);
        _items.sort((a, b) => a.enqueuedAtMs.compareTo(b.enqueuedAtMs));
        await _persist();
      });

  int _nowMs() => _clock().millisecondsSinceEpoch;

  @override
  Future<DistressQueuedRequest?> peekReady({required int nowMs}) =>
      _serialized(() async {
        await _ensureLoaded();
        for (final item in _items) {
          final next = item.nextAttemptMs;
          if (next == null || next <= nowMs) return item;
        }
        return null;
      });

  @override
  Future<void> remove(int id) => _serialized(() async {
        await _ensureLoaded();
        _items.removeWhere((e) => e.id == id);
        await _persist();
      });

  @override
  Future<void> update(DistressQueuedRequest item) => _serialized(() async {
        await _ensureLoaded();
        final idx = _items.indexWhere((e) => e.id == item.id);
        if (idx >= 0) {
          _items[idx] = item;
          await _persist();
        }
      });

  @override
  Future<int> pendingCount() => _serialized(() async {
        await _ensureLoaded();
        return _items.length;
      });

  @override
  Future<List<DistressQueuedRequest>> allItems() => _serialized(() async {
        await _ensureLoaded();
        return List<DistressQueuedRequest>.unmodifiable(_items);
      });

  Future<DistressQueuedRequest> allocate({
    required String alertUuid,
    required DistressAction action,
    required Map<String, dynamic> bodyJson,
    bool raiseMustAck = false,
  }) async {
    await _ensureLoaded();
    final item = DistressQueuedRequest(
      id: _nextId++,
      alertUuid: alertUuid,
      action: action,
      bodyJson: bodyJson,
      enqueuedAtMs: _nowMs(),
      raiseMustAck: raiseMustAck,
    );
    return item;
  }
}