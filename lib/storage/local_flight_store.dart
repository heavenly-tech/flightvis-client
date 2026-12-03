import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../api/flight_vis_client.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../services/gpx_import_limits.dart';
import 'gpx_flight_codec.dart';
import 'imported_gpx_parse.dart';

/// Persistent store for locally recorded flights on the device, scoped per
/// account bucket (`guest` when signed out, or a hashed pilot-ID bucket when
/// signed in).
///
/// Designed as a clean seam so a future "club-less app F" PR can stack upload
/// tracking on top without modifying UI or recorder code.
abstract class LocalFlightStore {
  static const String guestBucket = 'guest';

  /// Reserved internal folder for pre-#11 flat legacy files (`local_flights/*.json`).
  ///
  /// Never returned by [sanitizeBucket] or [bucketForPilotId], and never
  /// readable/writable through standard bucket APIs ([listFlights], [getFlight],
  /// [save], [deleteFlight], [moveFlights]).
  static const String legacyBucket = 'legacy';

  /// Returns [guestBucket] when signed out or not an approved account, else a
  /// stable, filesystem-safe hashed bucket derived from `pilot.id` (never email).
  static String bucketForPilot(PilotProfile? pilot) {
    if (pilot == null || !pilot.isApproved) return guestBucket;
    return bucketForPilotId(pilot.id);
  }

  /// Returns [guestBucket] when [pilotId] is null/empty, else a deterministic
  /// 128-bit hex hash bucket derived from [pilotId] (never plain-text email,
  /// and can never collide with [guestBucket] or [legacyBucket]).
  static String bucketForPilotId(String? pilotId) {
    final trimmed = pilotId?.trim() ?? '';
    if (trimmed.isEmpty) return guestBucket;
    return 'acct_${_stableAccountHashHex(trimmed)}';
  }

  static String _cleanBucketToken(String? bucket) {
    final trimmed = bucket?.trim() ?? '';
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') {
      return '';
    }
    return trimmed.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  }

  /// Returns true when [bucket] refers to a reserved internal bucket name
  /// (currently [legacyBucket], matched case-insensitively).
  static bool isReservedBucket(String? bucket) {
    final cleaned = _cleanBucketToken(bucket);
    return cleaned.toLowerCase() == legacyBucket;
  }

  /// Sanitizes an explicit bucket name to prevent path traversal and prevents
  /// any caller from targeting reserved buckets (such as [legacyBucket]).
  static String sanitizeBucket(String? bucket) {
    final cleaned = _cleanBucketToken(bucket);
    if (cleaned.isEmpty || cleaned.toLowerCase() == legacyBucket) {
      return guestBucket;
    }
    return cleaned;
  }

  /// Saves (or replaces) [flight] as GPX 1.1 into [bucket] (atomic write).
  Future<void> save(LocalFlight flight, {String? bucket});

  /// Reads the on-disk GPX bytes for [id] (for cloud import / share).
  ///
  /// An imported file is the picked bytes, unchanged.
  Future<String?> readGpxXml(String id, {String? bucket});

  /// Writes [gpxBytes] unchanged, keyed by [flight.id] and [flight.flightUuid].
  ///
  /// A later save of the same UUID in the bucket replaces the previous file.
  /// Returns false without writing when the bytes exceed the import cap.
  Future<bool> saveImportedGpx({
    required LocalFlight flight,
    required List<int> gpxBytes,
    String? bucket,
  });

  /// True when [id] is an imported copy (original bytes), not a recording.
  Future<bool> isImportedCopy(String id, {String? bucket});

  /// Deletes imported copies in [bucket]. Recordings stay.
  Future<void> deleteImportedFlights({String? bucket});

  /// Total byte size of GPX files in [bucket] (excludes legacy JSON left on disk).
  Future<int> totalGpxBytes({String? bucket});

  /// Lists stored flights in [bucket] ordered newest-first (`startedAtMs` desc).
  Future<List<LocalFlight>> listFlights({String? bucket});

  /// Loads a single flight by [id] from [bucket], or `null` if missing.
  Future<LocalFlight?> getFlight(String id, {String? bucket});

  /// Deletes a single stored flight by [id] from [bucket].
  Future<void> deleteFlight(String id, {String? bucket});

  /// Moves flights from [fromBucket] into [toBucket], removing moved GPX files
  /// from [fromBucket].
  ///
  /// When [flightIds] is provided, only flights whose `id` is in [flightIds]
  /// are moved. Refuses reserved buckets (returns `0`).
  /// Returns the number of flights moved.
  Future<int> moveFlights({
    required String fromBucket,
    required String toBucket,
    Set<String>? flightIds,
  });

  /// Returns the count of migrated pre-#11 legacy flights stored in the
  /// isolated `legacy/` folder. Never exposes legacy tracks to guest views.
  Future<int> countLegacyFlights();

  /// Moves GPX legacy flights from `legacy/` into [toBucket] (JSON ignored).
  ///
  /// Throws [ArgumentError] if [toBucket] resolves to [guestBucket] or a
  /// reserved bucket. Returns the number of flights moved.
  Future<int> adoptLegacyFlights({required String toBucket});

  /// Permanently deletes all migrated legacy flight files from `legacy/`.
  /// Returns the number of legacy files deleted.
  Future<int> deleteLegacyFlights();

  // TODO(club-less-app-f): Future<void> markUploaded(String id, String remoteId);
}

/// Deterministic 128-bit hash of UTF-8 input into 32 lowercase hex characters
/// using four independent 32-bit mixing lanes (zero external dependencies).
String _stableAccountHashHex(String input) {
  final bytes = utf8.encode(input);
  var h0 = 0x811c9dc5;
  var h1 = 0x9e3779b1;
  var h2 = 0x85ebca77;
  var h3 = 0xc2b2ae3d;

  for (var i = 0; i < bytes.length; i++) {
    final b = bytes[i];
    h0 = ((h0 ^ b) * 0x01000193) & 0xffffffff;
    h1 = (((h1 + b + (i & 0xff)) * 0x27d4eb2d) ^ (h0 >>> 7)) & 0xffffffff;
    h2 = (((h2 ^ (b + 0x55)) * 0x165667b1) + (h1 >>> 11)) & 0xffffffff;
    h3 = (((h3 + (b * 31) + 1) * 0x9e3779b9) ^ (h2 >>> 13)) & 0xffffffff;
  }

  int finalize(int v) {
    var x = (v ^ (bytes.length & 0xffffffff)) & 0xffffffff;
    x = ((x ^ (x >>> 16)) * 0x7feb352d) & 0xffffffff;
    x = ((x ^ (x >>> 15)) * 0x846ca68b) & 0xffffffff;
    return (x ^ (x >>> 16)) & 0xffffffff;
  }

  final words = [finalize(h0), finalize(h1), finalize(h2), finalize(h3)];
  final buf = StringBuffer();
  for (final w in words) {
    buf.write(w.toRadixString(16).padLeft(8, '0'));
  }
  return buf.toString();
}

/// File-backed [LocalFlightStore] writing one GPX 1.1 file per flight under
/// `<appDocumentsDir>/local_flights/<bucket>/<id>.gpx`.
///
/// Pre-existing `.json` flight files are left on disk but never read, listed,
/// converted, or deleted by this store.
///
/// Automatically migrates legacy un-bucketed `<appDocumentsDir>/local_flights/*.json`
/// files from earlier builds into the isolated reserved folder
/// `<appDocumentsDir>/local_flights/legacy/` on first access (never `guest/`).
class FileLocalFlightStore implements LocalFlightStore {
  FileLocalFlightStore({
    Future<Directory> Function()? directoryProvider,
    String defaultBucket = LocalFlightStore.guestBucket,
  }) : _directoryProvider =
           directoryProvider ?? getApplicationDocumentsDirectory,
       _defaultBucket = LocalFlightStore.sanitizeBucket(defaultBucket);

  final Future<Directory> Function() _directoryProvider;
  final String _defaultBucket;
  Future<void>? _legacyMigrationFuture;

  String _resolveBucket(String? bucket) =>
      bucket == null ? _defaultBucket : LocalFlightStore.sanitizeBucket(bucket);

  Future<Directory> _rootDir() async {
    final base = await _directoryProvider();
    final root = Directory(
      '${base.path}${Platform.pathSeparator}local_flights',
    );
    if (!await root.exists()) {
      await root.create(recursive: true);
    }
    final pending = _legacyMigrationFuture ??= _migrateLegacyRootFiles(root);
    try {
      await pending;
    } catch (_) {
      _legacyMigrationFuture = null;
      rethrow;
    }
    return root;
  }

  Future<Directory> _legacyDir({bool create = false}) async {
    final root = await _rootDir();
    final dir = Directory(
      '${root.path}${Platform.pathSeparator}${LocalFlightStore.legacyBucket}',
    );
    if (create && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<void> _migrateLegacyRootFiles(Directory root) async {
    final legacyFiles = <File>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is File && entity.path.endsWith('.json')) {
        legacyFiles.add(entity);
      }
    }
    if (legacyFiles.isEmpty) return;
    final legacyDir = Directory(
      '${root.path}${Platform.pathSeparator}${LocalFlightStore.legacyBucket}',
    );
    if (!await legacyDir.exists()) {
      await legacyDir.create(recursive: true);
    }
    for (final file in legacyFiles) {
      final sep = Platform.pathSeparator;
      final fileName = file.path.split(sep).last;
      final destPath = '${legacyDir.path}$sep$fileName';
      final dest = File(destPath);
      if (await dest.exists()) {
        // Keep already-migrated legacy copy and remove legacy root duplicate.
        try {
          await file.delete();
        } catch (_) {}
        continue;
      }
      try {
        await file.rename(destPath);
      } catch (_) {
        try {
          await file.copy(destPath);
          await file.delete();
        } catch (_) {}
      }
    }
  }

  Future<Directory> _bucketDir(String bucket, {bool create = true}) async {
    final root = await _rootDir();
    final safeBucket = LocalFlightStore.sanitizeBucket(bucket);
    final dir = Directory('${root.path}${Platform.pathSeparator}$safeBucket');
    if (create && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String _safeFileName(String id) {
    final safe = id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return '$safe.gpx';
  }

  @override
  Future<void> save(LocalFlight flight, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved);
    final capped = LocalFlight(
      id: flight.id,
      flightUuid: flight.flightUuid,
      startedAtMs: flight.startedAtMs,
      endedAtMs: flight.endedAtMs,
      tail: LocalFlight.sanitizeTail(flight.tail),
      fixes: LocalFlight.capFixes(flight.fixes),
      uploaded: flight.uploaded,
      cloudSyncState: flight.cloudSyncState,
      remoteFlightId: flight.remoteFlightId,
      boundAccountBucket: flight.boundAccountBucket,
      clubId: flight.clubId,
      serverFlightId: flight.serverFlightId,
      cloudUploadPermanentFailure: flight.cloudUploadPermanentFailure,
      lastUploadRejectReason: flight.lastUploadRejectReason,
    );
    final filePath =
        '${dir.path}${Platform.pathSeparator}${_safeFileName(capped.id)}';
    final xml = GpxFlightCodec.encode(capped, accountBucket: resolved);
    await GpxFlightCodec.atomicWriteGpx(File(filePath), xml);
    final meta = _importMetaFile(dir, capped.id);
    if (await meta.exists()) {
      try {
        await meta.delete();
      } catch (_) {}
    }
  }

  @override
  Future<bool> saveImportedGpx({
    required LocalFlight flight,
    required List<int> gpxBytes,
    String? bucket,
  }) async {
    if (gpxBytes.length > GpxImportLimits.maxBytes) return false;
    final id = flight.id.trim();
    final uuid = flight.flightUuid.trim();
    if (id.isEmpty || uuid.isEmpty) return false;
    final resolved = _resolveBucket(bucket);
    await _deleteImportedUuid(resolved, uuid, keepId: id);
    final dir = await _bucketDir(resolved);
    final dest = File(
      '${dir.path}${Platform.pathSeparator}${_safeFileName(id)}',
    );
    await _atomicWriteBytes(dest, gpxBytes);
    final meta = _importMetaFile(dir, id);
    await _atomicWriteBytes(
      meta,
      utf8.encode('{"flightUuid":${jsonEncode(uuid)}}'),
    );
    return true;
  }

  @override
  Future<bool> isImportedCopy(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    if (!await dir.exists()) return false;
    return _importMetaFile(dir, id).exists();
  }

  @override
  Future<void> deleteImportedFlights({String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    if (!await dir.exists()) return;
    final metas = <File>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && entity.path.endsWith('.import.json')) {
        metas.add(entity);
      }
    }
    for (final meta in metas) {
      final gpxPath = meta.path.replaceFirst(
        RegExp(r'\.import\.json$'),
        '.gpx',
      );
      try {
        await meta.delete();
      } catch (_) {}
      final gpx = File(gpxPath);
      if (await gpx.exists()) {
        try {
          await gpx.delete();
        } catch (_) {}
      }
    }
  }

  @override
  Future<String?> readGpxXml(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    if (!await dir.exists()) return null;
    final file = File(
      '${dir.path}${Platform.pathSeparator}${_safeFileName(id)}',
    );
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  @override
  Future<int> totalGpxBytes({String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && entity.path.endsWith('.gpx')) {
        total += await entity.length();
      }
    }
    return total;
  }

  File _importMetaFile(Directory dir, String id) {
    final gpxName = _safeFileName(id);
    final stem = gpxName.substring(0, gpxName.length - 4);
    return File('${dir.path}${Platform.pathSeparator}$stem.import.json');
  }

  Future<void> _atomicWriteBytes(File dest, List<int> bytes) async {
    final tmp = File('${dest.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    if (await dest.exists()) {
      await dest.delete();
    }
    await tmp.rename(dest.path);
  }

  Future<void> _deleteImportedUuid(
    String bucket,
    String uuid, {
    required String keepId,
  }) async {
    final dir = await _bucketDir(bucket, create: false);
    if (!await dir.exists()) return;
    final flights = await _readDirFlights(dir);
    for (final flight in flights) {
      if (flight.flightUuid == uuid && flight.id != keepId) {
        await deleteFlight(flight.id, bucket: bucket);
      }
    }
  }

  Future<LocalFlight?> _flightFromFile(File file, String bucket) async {
    final meta = File(
      file.path.replaceFirst(RegExp(r'\.gpx$'), '.import.json'),
    );
    if (await meta.exists()) {
      try {
        final side = jsonDecode(await meta.readAsString());
        final uuid = side is Map ? side['flightUuid'] as String? : null;
        if (uuid != null && uuid.trim().isNotEmpty) {
          final raw = await file.readAsString();
          final track = importedTrackFromGpxXml(raw);
          if (track != null) {
            final id = _idFromGpxFile(file);
            return LocalFlight(
              id: id,
              flightUuid: uuid.trim(),
              startedAtMs: track.startedAtMs,
              endedAtMs: track.endedAtMs,
              tail: track.tail,
              fixes: track.fixes,
              uploaded: true,
              cloudSyncState: LocalFlightCloudSyncState.cloudSaved,
              remoteFlightId: id,
              boundAccountBucket: bucket,
            );
          }
        }
      } catch (_) {
        return null;
      }
      return null;
    }
    try {
      final raw = await file.readAsString();
      final parsed = GpxFlightCodec.decode(raw, tolerantTruncation: true);
      if (parsed.truncatedRecovery && kDebugMode) {
        debugPrint(
          'GPX truncated recovery: ${file.path} (${parsed.recoveredPointCount} points)',
        );
      }
      return parsed.flight;
    } catch (_) {
      return null;
    }
  }

  String _idFromGpxFile(File file) {
    final name = file.uri.pathSegments.last;
    return name.endsWith('.gpx') ? name.substring(0, name.length - 4) : name;
  }

  Future<List<LocalFlight>> _readDirFlights(Directory dir) async {
    if (!await dir.exists()) return const [];
    final parts = dir.path.split(Platform.pathSeparator);
    final bucket = parts.isEmpty ? '' : parts.last;
    final out = <LocalFlight>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.gpx')) continue;
      final flight = await _flightFromFile(entity, bucket);
      if (flight != null) out.add(flight);
    }
    out.sort((a, b) {
      final byStart = b.startedAtMs.compareTo(a.startedAtMs);
      if (byStart != 0) return byStart;
      return b.id.compareTo(a.id);
    });
    return out;
  }

  @override
  Future<List<LocalFlight>> listFlights({String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    return _readDirFlights(dir);
  }

  @override
  Future<LocalFlight?> getFlight(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    if (!await dir.exists()) return null;
    final file = File(
      '${dir.path}${Platform.pathSeparator}${_safeFileName(id)}',
    );
    if (!await file.exists()) return null;
    return _flightFromFile(file, resolved);
  }

  @override
  Future<void> deleteFlight(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    if (!await dir.exists()) return;
    final file = File(
      '${dir.path}${Platform.pathSeparator}${_safeFileName(id)}',
    );
    if (await file.exists()) {
      await file.delete();
    }
    final meta = _importMetaFile(dir, id);
    if (await meta.exists()) {
      await meta.delete();
    }
  }

  @override
  Future<int> moveFlights({
    required String fromBucket,
    required String toBucket,
    Set<String>? flightIds,
  }) async {
    if (LocalFlightStore.isReservedBucket(fromBucket) ||
        LocalFlightStore.isReservedBucket(toBucket)) {
      return 0;
    }
    final sourceBucket = LocalFlightStore.sanitizeBucket(fromBucket);
    final targetBucket = LocalFlightStore.sanitizeBucket(toBucket);
    if (sourceBucket == targetBucket) return 0;

    final sourceDir = await _bucketDir(sourceBucket, create: false);
    if (!await sourceDir.exists()) return 0;

    final allFlights = await _readDirFlights(sourceDir);
    final flights =
        flightIds == null
            ? allFlights
            : allFlights.where((f) => flightIds.contains(f.id)).toList();
    if (flights.isEmpty) return 0;

    final targetDir = await _bucketDir(targetBucket, create: true);
    var moved = 0;
    for (final flight in flights) {
      final fileName = _safeFileName(flight.id);
      final srcFile = File(
        '${sourceDir.path}${Platform.pathSeparator}$fileName',
      );
      final dstPath = '${targetDir.path}${Platform.pathSeparator}$fileName';
      if (!await srcFile.exists()) continue;
      final srcMeta = _importMetaFile(sourceDir, flight.id);
      final dstMeta = _importMetaFile(targetDir, flight.id);
      try {
        await srcFile.rename(dstPath);
        if (await srcMeta.exists()) {
          if (await dstMeta.exists()) await dstMeta.delete();
          await srcMeta.rename(dstMeta.path);
        }
        moved++;
      } catch (_) {
        try {
          await srcFile.copy(dstPath);
          await srcFile.delete();
          if (await srcMeta.exists()) {
            await srcMeta.copy(dstMeta.path);
            await srcMeta.delete();
          }
          moved++;
        } catch (_) {}
      }
    }
    return moved;
  }

  @override
  Future<int> countLegacyFlights() async {
    final dir = await _legacyDir(create: false);
    final flights = await _readDirFlights(dir);
    return flights.length;
  }

  @override
  Future<int> adoptLegacyFlights({required String toBucket}) async {
    if (LocalFlightStore.isReservedBucket(toBucket)) {
      throw ArgumentError.value(
        toBucket,
        'toBucket',
        'Cannot adopt legacy flights into reserved bucket',
      );
    }
    final targetBucket = LocalFlightStore.sanitizeBucket(toBucket);
    if (targetBucket == LocalFlightStore.guestBucket) {
      throw ArgumentError.value(
        toBucket,
        'toBucket',
        'Cannot adopt legacy flights into guest bucket',
      );
    }

    final legacyDir = await _legacyDir(create: false);
    if (!await legacyDir.exists()) return 0;

    final flights = await _readDirFlights(legacyDir);
    if (flights.isEmpty) return 0;

    final targetDir = await _bucketDir(targetBucket, create: true);
    var moved = 0;
    for (final flight in flights) {
      final fileName = _safeFileName(flight.id);
      final srcFile = File(
        '${legacyDir.path}${Platform.pathSeparator}$fileName',
      );
      final dstPath = '${targetDir.path}${Platform.pathSeparator}$fileName';
      if (!await srcFile.exists()) continue;
      final dstFile = File(dstPath);
      if (await dstFile.exists()) {
        // Keep existing account copy and remove legacy duplicate.
        try {
          await srcFile.delete();
          moved++;
        } catch (_) {}
        continue;
      }
      try {
        await srcFile.rename(dstPath);
        moved++;
      } catch (_) {
        try {
          await srcFile.copy(dstPath);
          await srcFile.delete();
          moved++;
        } catch (_) {}
      }
    }
    await _removeLegacyDirIfEmpty(legacyDir);
    return moved;
  }

  @override
  Future<int> deleteLegacyFlights() async {
    final legacyDir = await _legacyDir(create: false);
    if (!await legacyDir.exists()) return 0;
    var deleted = 0;
    await for (final entity in legacyDir.list(followLinks: false)) {
      if (entity is! File) continue;
      final isGpx = entity.path.endsWith('.gpx');
      final isTmp = entity.path.endsWith('.gpx.tmp');
      if (!isGpx && !isTmp) continue;
      try {
        await entity.delete();
        if (isGpx) deleted++;
      } catch (_) {}
    }
    await _removeLegacyDirIfEmpty(legacyDir);
    return deleted;
  }

  Future<void> _removeLegacyDirIfEmpty(Directory legacyDir) async {
    try {
      if (await legacyDir.exists() && await legacyDir.list().isEmpty) {
        await legacyDir.delete();
      }
    } catch (_) {}
  }
}

/// Deterministic in-memory [LocalFlightStore] with per-account bucket isolation
/// and a separate reserved legacy pool for unit/widget/golden tests.
class InMemoryLocalFlightStore implements LocalFlightStore {
  InMemoryLocalFlightStore({
    List<LocalFlight> initial = const [],
    String initialBucket = LocalFlightStore.guestBucket,
    String defaultBucket = LocalFlightStore.guestBucket,
    List<LocalFlight> initialLegacy = const [],
  }) : _defaultBucket = LocalFlightStore.sanitizeBucket(defaultBucket) {
    final bucket = LocalFlightStore.sanitizeBucket(initialBucket);
    if (initial.isNotEmpty) {
      final map = _byBucket.putIfAbsent(bucket, () => {});
      for (final f in initial) {
        map[f.id] = f;
      }
    }
    for (final f in initialLegacy) {
      _legacy[f.id] = f;
    }
  }

  final String _defaultBucket;
  final Map<String, Map<String, LocalFlight>> _byBucket = {};
  final Map<String, Map<String, Uint8List>> _rawGpx = {};
  final Map<String, LocalFlight> _legacy = {};

  String _resolveBucket(String? bucket) =>
      bucket == null ? _defaultBucket : LocalFlightStore.sanitizeBucket(bucket);

  @override
  Future<void> save(LocalFlight flight, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final map = _byBucket.putIfAbsent(resolved, () => {});
    _rawGpx[resolved]?.remove(flight.id);
    map[flight.id] = LocalFlight(
      id: flight.id,
      flightUuid: flight.flightUuid,
      startedAtMs: flight.startedAtMs,
      endedAtMs: flight.endedAtMs,
      tail: LocalFlight.sanitizeTail(flight.tail),
      fixes: LocalFlight.capFixes(flight.fixes),
      uploaded: flight.uploaded,
      cloudSyncState: flight.cloudSyncState,
      remoteFlightId: flight.remoteFlightId,
      boundAccountBucket: flight.boundAccountBucket,
      clubId: flight.clubId,
      serverFlightId: flight.serverFlightId,
      cloudUploadPermanentFailure: flight.cloudUploadPermanentFailure,
      lastUploadRejectReason: flight.lastUploadRejectReason,
    );
  }

  @override
  Future<bool> saveImportedGpx({
    required LocalFlight flight,
    required List<int> gpxBytes,
    String? bucket,
  }) async {
    if (gpxBytes.length > GpxImportLimits.maxBytes) return false;
    final id = flight.id.trim();
    final uuid = flight.flightUuid.trim();
    if (id.isEmpty || uuid.isEmpty) return false;
    final resolved = _resolveBucket(bucket);
    final map = _byBucket.putIfAbsent(resolved, () => {});
    final raw = _rawGpx.putIfAbsent(resolved, () => {});
    final stale =
        map.entries
            .where((e) => e.value.flightUuid == uuid && e.key != id)
            .map((e) => e.key)
            .toList();
    for (final staleId in stale) {
      map.remove(staleId);
      raw.remove(staleId);
    }
    map[id] = flight;
    raw[id] = Uint8List.fromList(gpxBytes);
    return true;
  }

  @override
  Future<bool> isImportedCopy(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    return _rawGpx[resolved]?.containsKey(id) ?? false;
  }

  @override
  Future<void> deleteImportedFlights({String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final raw = _rawGpx[resolved];
    if (raw == null || raw.isEmpty) return;
    final ids = raw.keys.toList();
    raw.clear();
    final map = _byBucket[resolved];
    if (map == null) return;
    for (final id in ids) {
      map.remove(id);
    }
  }

  @override
  Future<String?> readGpxXml(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final raw = _rawGpx[resolved]?[id];
    if (raw != null) return utf8.decode(raw);
    final flight = await getFlight(id, bucket: bucket);
    if (flight == null) return null;
    return GpxFlightCodec.encode(flight, accountBucket: resolved);
  }

  @override
  Future<int> totalGpxBytes({String? bucket}) async {
    final flights = await listFlights(bucket: bucket);
    var total = 0;
    for (final f in flights) {
      total += GpxFlightCodec.encode(f).length;
    }
    return total;
  }

  @override
  Future<List<LocalFlight>> listFlights({String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final map = _byBucket[resolved];
    if (map == null || map.isEmpty) return const [];
    final list = map.values.toList();
    list.sort((a, b) {
      final byStart = b.startedAtMs.compareTo(a.startedAtMs);
      if (byStart != 0) return byStart;
      return b.id.compareTo(a.id);
    });
    return list;
  }

  @override
  Future<LocalFlight?> getFlight(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    return _byBucket[resolved]?[id];
  }

  @override
  Future<void> deleteFlight(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    _byBucket[resolved]?.remove(id);
    _rawGpx[resolved]?.remove(id);
  }

  @override
  Future<int> moveFlights({
    required String fromBucket,
    required String toBucket,
    Set<String>? flightIds,
  }) async {
    if (LocalFlightStore.isReservedBucket(fromBucket) ||
        LocalFlightStore.isReservedBucket(toBucket)) {
      return 0;
    }
    final source = LocalFlightStore.sanitizeBucket(fromBucket);
    final target = LocalFlightStore.sanitizeBucket(toBucket);
    if (source == target) return 0;
    final srcMap = _byBucket[source];
    if (srcMap == null || srcMap.isEmpty) return 0;
    final idsToMove =
        flightIds == null
            ? srcMap.keys.toList()
            : srcMap.keys.where(flightIds.contains).toList();
    if (idsToMove.isEmpty) return 0;
    final dstMap = _byBucket.putIfAbsent(target, () => {});
    final srcRaw = _rawGpx[source];
    final dstRaw = _rawGpx.putIfAbsent(target, () => {});
    for (final id in idsToMove) {
      final flight = srcMap.remove(id);
      if (flight != null) {
        dstMap[id] = flight;
      }
      final bytes = srcRaw?.remove(id);
      if (bytes != null) dstRaw[id] = bytes;
    }
    return idsToMove.length;
  }

  @override
  Future<int> countLegacyFlights() async => _legacy.length;

  @override
  Future<int> adoptLegacyFlights({required String toBucket}) async {
    if (LocalFlightStore.isReservedBucket(toBucket)) {
      throw ArgumentError.value(
        toBucket,
        'toBucket',
        'Cannot adopt legacy flights into reserved bucket',
      );
    }
    final target = LocalFlightStore.sanitizeBucket(toBucket);
    if (target == LocalFlightStore.guestBucket) {
      throw ArgumentError.value(
        toBucket,
        'toBucket',
        'Cannot adopt legacy flights into guest bucket',
      );
    }
    if (_legacy.isEmpty) return 0;
    final dstMap = _byBucket.putIfAbsent(target, () => {});
    final moved = _legacy.length;
    for (final entry in _legacy.entries) {
      dstMap.putIfAbsent(entry.key, () => entry.value);
    }
    _legacy.clear();
    return moved;
  }

  @override
  Future<int> deleteLegacyFlights() async {
    final deleted = _legacy.length;
    _legacy.clear();
    return deleted;
  }
}
