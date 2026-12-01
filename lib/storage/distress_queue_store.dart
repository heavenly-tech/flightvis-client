import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../api/distress_types.dart';

const distressQueueMaxItems = 48;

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
    this.raiseDispatchStarted = false,
    this.accountId,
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

  /// True once the worker has started a POST for this raise (M-44).
  final bool raiseDispatchStarted;

  /// Owning account id for multi-user device isolation (M-42).
  final String? accountId;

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
        'raiseDispatchStarted': raiseDispatchStarted,
        if (accountId != null && accountId!.isNotEmpty) 'accountId': accountId,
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
      raiseDispatchStarted: json['raiseDispatchStarted'] == true,
      accountId: json['accountId'] as String?,
    );
  }

  DistressQueuedRequest copyWith({
    int? attempt,
    int? nextAttemptMs,
    Map<String, dynamic>? bodyJson,
    bool? raiseDispatchStarted,
  }) =>
      DistressQueuedRequest(
        id: id,
        alertUuid: alertUuid,
        action: action,
        bodyJson: bodyJson ?? this.bodyJson,
        attempt: attempt ?? this.attempt,
        nextAttemptMs: nextAttemptMs,
        enqueuedAtMs: enqueuedAtMs,
        raiseMustAck: raiseMustAck,
        raiseDispatchStarted: raiseDispatchStarted ?? this.raiseDispatchStarted,
        accountId: accountId,
      );
}

abstract class DistressQueueStore {
  Future<void> enqueue(DistressQueuedRequest item);
  Future<DistressQueuedRequest?> peekReady({
    required int nowMs,
    String? accountId,
  });
  Future<void> remove(int id);
  Future<bool> containsId(int id);
  Future<void> update(DistressQueuedRequest item);
  Future<int> pendingCount();
  Future<List<DistressQueuedRequest>> allItems();
  Future<void> purgeAll();
  Future<void> purgeExceptAccount(String accountId);
  Future<bool> hasUnackedRaiseFor(String alertUuid, {String? accountId});
  Future<bool> hasAnyForAccount(String? accountId);
  Future<bool> hasNonCancelWorkForAccount(String accountId);
  Future<bool> tryMarkRaiseDispatchStarted(int id);
  Future<void> flushPendingWrites();
  Future<bool> raiseWasAttemptedFor(String alertUuid);
  Future<bool> hasAnyForAlert(String alertUuid);
  Future<bool> hasCancelForAlert(String alertUuid);
  Future<bool> cancelUnattemptedRaiseBeforeAck(String alertUuid);
  Future<void> removeAllForAlert(String alertUuid);
}

class FileDistressQueueStore implements DistressQueueStore {
  FileDistressQueueStore({
    Future<Directory> Function()? directoryProvider,
    DateTime Function()? clock,
  })  : _directoryProvider =
            directoryProvider ?? getApplicationDocumentsDirectory,
        _clock = clock ?? DateTime.now;

  static final Map<String, Future<void>> _diskWriteChains = {};

  final Future<Directory> Function() _directoryProvider;
  final DateTime Function() _clock;

  bool _loaded = false;
  int _nextId = 1;
  final List<DistressQueuedRequest> _items = [];
  Future<void> _opChain = Future<void>.value();
  int _persistSeq = 0;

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
    final path = file.path;
    final prior = _diskWriteChains[path] ?? Future<void>.value();
    final write = prior.then((_) => _writeQueueFile(file));
    _diskWriteChains[path] = write.catchError((_) {});
    await write;
  }

  Future<void> _writeQueueFile(File file) async {
    final parent = file.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    final payload = {
      'version': 1,
      'nextId': _nextId,
      'items': [for (final i in _items) i.toStorageJson()],
    };
    final tmp = File(
      '${file.path}.${++_persistSeq}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await tmp.writeAsString(jsonEncode(payload), flush: true);
    try {
      await tmp.rename(file.path);
    } catch (_) {
      if (await tmp.exists()) {
        await tmp.delete();
      }
      rethrow;
    }
  }

  @override
  Future<void> flushPendingWrites() async {
    await _opChain;
    final file = await _queueFile();
    final pending = _diskWriteChains[file.path];
    if (pending != null) {
      await pending;
    }
  }

  @override
  Future<void> enqueue(DistressQueuedRequest item) => _serialized(() async {
        await _ensureLoaded();
        if (item.action == DistressAction.update) {
          _items.removeWhere(
            (e) =>
                e.alertUuid == item.alertUuid &&
                e.action == DistressAction.update,
          );
        }
        _items.add(item);
        _enforceCap();
        _items.sort((a, b) => a.enqueuedAtMs.compareTo(b.enqueuedAtMs));
        await _persist();
      });

  void _enforceCap() {
    while (_items.length > distressQueueMaxItems) {
      final dropIdx = _items.indexWhere(
        (e) => e.action == DistressAction.update,
      );
      if (dropIdx >= 0) {
        _items.removeAt(dropIdx);
        continue;
      }
      _items.removeAt(0);
    }
  }

  int _nowMs() => _clock().millisecondsSinceEpoch;

  @override
  Future<DistressQueuedRequest?> peekReady({
    required int nowMs,
    String? accountId,
  }) =>
      _serialized(() async {
        await _ensureLoaded();
        if (_items.isEmpty) return null;
        if (accountId == null || accountId.isEmpty) return null;
        final byAlert = <String, List<DistressQueuedRequest>>{};
        for (final item in _items) {
          final itemAcct = item.accountId?.trim();
          if (itemAcct == null ||
              itemAcct.isEmpty ||
              itemAcct != accountId) {
            continue;
          }
          byAlert.putIfAbsent(item.alertUuid, () => []).add(item);
        }
        final alertOrder = byAlert.keys.toList()
          ..sort((a, b) {
            final aMin = byAlert[a]!
                .map((e) => e.enqueuedAtMs)
                .reduce((x, y) => x < y ? x : y);
            final bMin = byAlert[b]!
                .map((e) => e.enqueuedAtMs)
                .reduce((x, y) => x < y ? x : y);
            return aMin.compareTo(bMin);
          });
        for (final alertUuid in alertOrder) {
          final items = byAlert[alertUuid]!;
          final hasRaise = items.any(
            (i) => i.action == DistressAction.raise && i.raiseMustAck,
          );
          if (hasRaise) {
            final raiseReady = items.where((i) {
              if (i.action != DistressAction.raise) return false;
              final next = i.nextAttemptMs;
              return next == null || next <= nowMs;
            }).toList();
            if (raiseReady.isNotEmpty) {
              raiseReady.sort((a, b) => a.enqueuedAtMs.compareTo(b.enqueuedAtMs));
              return raiseReady.first;
            }
            continue;
          }
          final alertReady = items.where((i) {
            final next = i.nextAttemptMs;
            return next == null || next <= nowMs;
          }).toList();
          if (alertReady.isEmpty) continue;
          alertReady.sort((a, b) {
            final pa = _actionOrder(a.action);
            final pb = _actionOrder(b.action);
            if (pa != pb) return pa.compareTo(pb);
            return a.enqueuedAtMs.compareTo(b.enqueuedAtMs);
          });
          return alertReady.first;
        }
        return null;
      });

  int _actionOrder(DistressAction action) => switch (action) {
        DistressAction.raise => 0,
        DistressAction.update => 1,
        DistressAction.cancel => 2,
      };

  @override
  Future<void> remove(int id) => _serialized(() async {
        await _ensureLoaded();
        _items.removeWhere((e) => e.id == id);
        await _persist();
      });

  @override
  Future<bool> containsId(int id) => _serialized(() async {
        await _ensureLoaded();
        return _items.any((e) => e.id == id);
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
    String? accountId,
  }) async {
    await _ensureLoaded();
    final item = DistressQueuedRequest(
      id: _nextId++,
      alertUuid: alertUuid,
      action: action,
      bodyJson: bodyJson,
      enqueuedAtMs: _nowMs(),
      raiseMustAck: raiseMustAck,
      raiseDispatchStarted: false,
      accountId: accountId,
    );
    return item;
  }

  @override
  Future<void> purgeAll() => _serialized(() async {
        await _ensureLoaded();
        _items.clear();
        await _persist();
      });

  @override
  Future<void> purgeExceptAccount(String accountId) => _serialized(() async {
        await _ensureLoaded();
        _items.removeWhere((e) => e.accountId != accountId);
        await _persist();
      });

  @override
  Future<bool> hasUnackedRaiseFor(
    String alertUuid, {
    String? accountId,
  }) =>
      _serialized(() async {
        await _ensureLoaded();
        return _items.any(
          (e) =>
              e.alertUuid == alertUuid &&
              e.action == DistressAction.raise &&
              e.raiseMustAck &&
              (accountId == null ||
                  (e.accountId?.trim().isNotEmpty == true &&
                      e.accountId == accountId)),
        );
      });

  @override
  Future<bool> hasAnyForAccount(String? accountId) => _serialized(() async {
        await _ensureLoaded();
        if (accountId == null || accountId.isEmpty) return false;
        return _items.any((e) => e.accountId?.trim() == accountId);
      });

  @override
  Future<bool> hasNonCancelWorkForAccount(String accountId) =>
      _serialized(() async {
        await _ensureLoaded();
        final acct = accountId.trim();
        if (acct.isEmpty) return false;
        return _items.any(
          (e) =>
              e.accountId?.trim() == acct &&
              e.action != DistressAction.cancel,
        );
      });

  @override
  Future<bool> hasAnyForAlert(String alertUuid) => _serialized(() async {
        await _ensureLoaded();
        return _items.any((e) => e.alertUuid == alertUuid);
      });

  @override
  Future<bool> hasCancelForAlert(String alertUuid) => _serialized(() async {
        await _ensureLoaded();
        return _items.any(
          (e) =>
              e.alertUuid == alertUuid && e.action == DistressAction.cancel,
        );
      });

  @override
  Future<bool> cancelUnattemptedRaiseBeforeAck(String alertUuid) =>
      _serialized(() async {
        await _ensureLoaded();
        final hasRaise = _items.any(
          (e) =>
              e.alertUuid == alertUuid &&
              e.action == DistressAction.raise &&
              e.raiseMustAck,
        );
        if (!hasRaise) return false;
        if (_items.any(
          (e) =>
              e.alertUuid == alertUuid &&
              e.action == DistressAction.raise &&
              (e.raiseDispatchStarted || e.attempt > 0),
        )) {
          return false;
        }
        _items.removeWhere((e) => e.alertUuid == alertUuid);
        await _persist();
        return true;
      });

  @override
  Future<bool> raiseWasAttemptedFor(String alertUuid) => _serialized(() async {
        await _ensureLoaded();
        return _items.any(
          (e) =>
              e.alertUuid == alertUuid &&
              e.action == DistressAction.raise &&
              e.raiseMustAck &&
              (e.raiseDispatchStarted || e.attempt > 0),
        );
      });

  @override
  Future<bool> tryMarkRaiseDispatchStarted(int id) => _serialized(() async {
        await _ensureLoaded();
        final idx = _items.indexWhere((e) => e.id == id);
        if (idx < 0) return false;
        final item = _items[idx];
        if (item.raiseDispatchStarted) return true;
        _items[idx] = item.copyWith(raiseDispatchStarted: true);
        await _persist();
        return true;
      });

  @override
  Future<void> removeAllForAlert(String alertUuid) => _serialized(() async {
        await _ensureLoaded();
        _items.removeWhere((e) => e.alertUuid == alertUuid);
        await _persist();
      });
}