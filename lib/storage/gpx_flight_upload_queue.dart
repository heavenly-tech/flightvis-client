import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'local_flight_store.dart';

/// One GPX flight awaiting `POST /api/me/flights/import`.
class GpxFlightUploadItem {
  const GpxFlightUploadItem({
    required this.localFlightId,
    required this.flightUuid,
    required this.storageBucket,
    required this.boundAccountBucket,
    this.clubId,
    this.attemptCount = 0,
    this.nextAttemptAtMs = 0,
    this.manual = false,
  });

  final String localFlightId;
  final String flightUuid;
  final String storageBucket;
  final String boundAccountBucket;
  final String? clubId;
  final int attemptCount;
  final int nextAttemptAtMs;
  final bool manual;

  GpxFlightUploadItem copyWith({
    int? attemptCount,
    int? nextAttemptAtMs,
    bool? manual,
  }) =>
      GpxFlightUploadItem(
        localFlightId: localFlightId,
        flightUuid: flightUuid,
        storageBucket: storageBucket,
        boundAccountBucket: boundAccountBucket,
        clubId: clubId,
        attemptCount: attemptCount ?? this.attemptCount,
        nextAttemptAtMs: nextAttemptAtMs ?? this.nextAttemptAtMs,
        manual: manual ?? this.manual,
      );

  Map<String, dynamic> toJson() => {
        'localFlightId': localFlightId,
        'flightUuid': flightUuid,
        'storageBucket': storageBucket,
        'boundAccountBucket': boundAccountBucket,
        if (clubId != null) 'clubId': clubId,
        'attemptCount': attemptCount,
        'nextAttemptAtMs': nextAttemptAtMs,
        'manual': manual,
      };

  static GpxFlightUploadItem? fromJson(Map<String, dynamic> json) {
    final localId = (json['localFlightId'] as String?)?.trim();
    final uuid = (json['flightUuid'] as String?)?.trim();
    final storage = LocalFlightStore.sanitizeBucket(json['storageBucket'] as String?);
    final bound = (json['boundAccountBucket'] as String?)?.trim();
    if (localId == null ||
        localId.isEmpty ||
        uuid == null ||
        uuid.isEmpty ||
        bound == null ||
        bound.isEmpty) {
      return null;
    }
    return GpxFlightUploadItem(
      localFlightId: localId,
      flightUuid: uuid,
      storageBucket: storage,
      boundAccountBucket: bound,
      clubId: (json['clubId'] as String?)?.trim(),
      attemptCount: (json['attemptCount'] as num?)?.toInt() ?? 0,
      nextAttemptAtMs: (json['nextAttemptAtMs'] as num?)?.toInt() ?? 0,
      manual: json['manual'] == true,
    );
  }
}

abstract class GpxFlightUploadQueue {
  Future<void> enqueue(GpxFlightUploadItem item);
  Future<bool> remove(String localFlightId, String storageBucket);
  Future<List<GpxFlightUploadItem>> listAll();
  Future<void> replaceAll(List<GpxFlightUploadItem> items);
  Future<void> clear();
}

/// `<appDocumentsDir>/gpx_upload_queue/queue.json`
class FileGpxFlightUploadQueue implements GpxFlightUploadQueue {
  FileGpxFlightUploadQueue({
    Future<Directory> Function()? directoryProvider,
  }) : _directoryProvider = directoryProvider ?? getApplicationDocumentsDirectory;

  final Future<Directory> Function() _directoryProvider;
  bool _loaded = false;
  final List<GpxFlightUploadItem> _items = [];
  Future<void> _opChain = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function() action) {
    final next = _opChain.then((_) => action());
    _opChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<File> _queueFile() async {
    final base = await _directoryProvider();
    final sep = Platform.pathSeparator;
    final dir = Directory('${base.path}${sep}gpx_upload_queue');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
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
      final list = decoded['items'] as List<dynamic>? ?? const [];
      for (final entry in list) {
        if (entry is! Map<String, dynamic>) continue;
        final item = GpxFlightUploadItem.fromJson(entry);
        if (item != null) _items.add(item);
      }
    } catch (_) {}
  }

  Future<void> _persist() async {
    final file = await _queueFile();
    final payload = {
      'version': 1,
      'items': [for (final i in _items) i.toJson()],
    };
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(payload), flush: true);
    await tmp.rename(file.path);
  }

  @override
  Future<void> enqueue(GpxFlightUploadItem item) => _serialized(() async {
        await _ensureLoaded();
        _items.removeWhere(
          (e) =>
              e.localFlightId == item.localFlightId &&
              e.storageBucket == item.storageBucket,
        );
        _items.add(item);
        await _persist();
      });

  @override
  Future<bool> remove(String localFlightId, String storageBucket) =>
      _serialized(() async {
        await _ensureLoaded();
        final before = _items.length;
        _items.removeWhere(
          (e) => e.localFlightId == localFlightId && e.storageBucket == storageBucket,
        );
        if (_items.length != before) {
          await _persist();
          return true;
        }
        return false;
      });

  @override
  Future<List<GpxFlightUploadItem>> listAll() => _serialized(() async {
        await _ensureLoaded();
        return List<GpxFlightUploadItem>.unmodifiable(_items);
      });

  @override
  Future<void> replaceAll(List<GpxFlightUploadItem> items) =>
      _serialized(() async {
        await _ensureLoaded();
        _items
          ..clear()
          ..addAll(items);
        await _persist();
      });

  @override
  Future<void> clear() => _serialized(() async {
        await _ensureLoaded();
        if (_items.isEmpty) return;
        _items.clear();
        await _persist();
      });
}

class InMemoryGpxFlightUploadQueue implements GpxFlightUploadQueue {
  final List<GpxFlightUploadItem> _items = [];

  @override
  Future<void> enqueue(GpxFlightUploadItem item) async {
    _items.removeWhere(
      (e) =>
          e.localFlightId == item.localFlightId &&
          e.storageBucket == item.storageBucket,
    );
    _items.add(item);
  }

  @override
  Future<bool> remove(String localFlightId, String storageBucket) async {
    final before = _items.length;
    _items.removeWhere(
      (e) => e.localFlightId == localFlightId && e.storageBucket == storageBucket,
    );
    return _items.length != before;
  }

  @override
  Future<List<GpxFlightUploadItem>> listAll() async =>
      List<GpxFlightUploadItem>.unmodifiable(_items);

  @override
  Future<void> replaceAll(List<GpxFlightUploadItem> items) async {
    _items
      ..clear()
      ..addAll(items);
  }

  @override
  Future<void> clear() async => _items.clear();
}