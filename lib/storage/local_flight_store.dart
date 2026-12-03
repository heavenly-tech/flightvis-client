import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../api/flight_vis_client.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../services/gpx_bytes_hash.dart';
import '../services/gpx_import_limits.dart';
import 'gpx_flight_codec.dart';
import 'imported_gpx_parse.dart';
import 'imported_gpx_quota.dart';
import 'imported_gpx_summary.dart';

/// Account bucket for an adoption check, or null once the widget is gone.
///
/// Closures passed as `activeAccountBucket` outlive the screen that created
/// them. After dispose, [pilot] must not be read off a defunct widget.
String? accountBucketWhileMounted({
  required bool mounted,
  required PilotProfile? pilot,
}) {
  if (!mounted) return null;
  return LocalFlightStore.bucketForPilot(pilot);
}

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

  /// Reads the on-disk GPX text for [id] (for cloud import / share).
  ///
  /// An imported file is the picked bytes, unchanged.
  Future<String?> readGpxXml(String id, {String? bucket});

  /// Raw GPX bytes for [id], or null when the file is missing.
  ///
  /// Open, backfill, and upload use this so the file is not decoded on the
  /// caller and copied again into an isolate. The default encodes
  /// [readGpxXml] for a store that only keeps text.
  Future<List<int>?> readGpxBytes(String id, {String? bucket}) async {
    final xml = await readGpxXml(id, bucket: bucket);
    if (xml == null) return null;
    return utf8.encode(xml);
  }

  /// Writes [gpxBytes] unchanged, keyed by [flight.id] and [flight.flightUuid].
  ///
  /// A later save of the same UUID in the bucket replaces the previous file.
  /// The GPX is written with a temp file and rename, then the `{id}.import.json`
  /// sidecar (including the list summary) is written last. Returns
  /// [ImportedGpxWrite.rejected] without writing when the bytes exceed the
  /// import cap, and [ImportedGpxWrite.overQuota] when the bucket — guest or
  /// account — cannot hold another copy.
  Future<ImportedGpxWrite> saveImportedGpx({
    required LocalFlight flight,
    required List<int> gpxBytes,
    String? bucket,
  });

  /// Updates sync metadata without rewriting an imported GPX.
  ///
  /// Recordings go through [save]. An imported copy keeps its original bytes
  /// and only the sidecar (or the in-memory record) changes.
  Future<void> updateFlightStatus(LocalFlight flight, {String? bucket});

  /// True when [id] is an imported copy (original bytes), not a recording.
  Future<bool> isImportedCopy(String id, {String? bucket});

  /// Deletes imported copies in [bucket]. Recordings stay.
  Future<void> deleteImportedFlights({String? bucket});

  /// Total byte size of GPX files in [bucket] (excludes legacy JSON left on disk).
  Future<int> totalGpxBytes({String? bucket});

  /// Lists stored flights in [bucket] ordered newest-first (`startedAtMs` desc).
  Future<List<LocalFlight>> listFlights({String? bucket});

  /// Loads a single flight by [id] from [bucket], or `null` if missing.
  ///
  /// An imported copy is the sidecar summary only. The GPX is not parsed.
  Future<LocalFlight?> getFlight(String id, {String? bucket});

  /// Loads [id] for replay or the detail map.
  ///
  /// Recordings come back from [getFlight]. An imported copy parses its GPX
  /// off the UI isolate.
  Future<LocalFlight?> loadFlightForOpen(String id, {String? bucket});

  /// Deletes a single stored flight by [id] from [bucket].
  Future<void> deleteFlight(String id, {String? bucket});

  /// Moves flights from [fromBucket] into [toBucket].
  ///
  /// When [flightIds] is provided, only flights whose `id` is in [flightIds]
  /// are considered. Reserved buckets move nothing. A same-id file already in
  /// [toBucket] is kept. The source is removed only when its bytes hash to the
  /// same value as the destination. An imported source stays when that
  /// destination has no sidecar: the next sweep deletes a GPX with no sidecar,
  /// and removing the source would lose the only copy. Recovery applies that
  /// sidecar check to every marker, including one that claims the move was
  /// not a collision. A different copy stays in [fromBucket]. Imported copies
  /// that would exceed [toBucket]'s byte or
  /// count quota stay in [fromBucket] as well. The destination pending marker
  /// is written before a source file is moved or deleted.
  /// [LocalFlightMoveResult.moved] is how many flights left [fromBucket].
  Future<LocalFlightMoveResult> moveFlights({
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

/// Durable steps of [FileLocalFlightStore.moveFlights], in order.
///
/// A crash after a step leaves either the source or the verified destination
/// copy, never both and never neither. The next store open finishes or rolls
/// the move back. Tests throw [LocalFlightMoveCrash] from [FileLocalFlightStore.moveFault].
enum LocalFlightMoveStep {
  destinationPending,
  destinationSidecar,
  destinationGpxTemp,
  destinationGpxCommitted,
  sourceRemoved,
  pendingCleared,
}

/// Thrown by a [FileLocalFlightStore.moveFault] to stop a move mid-flight.
final class LocalFlightMoveCrash implements Exception {
  const LocalFlightMoveCrash();
}

/// Why [LocalFlightStore.moveFlights] left a flight in the source bucket.
enum LocalFlightMoveSkipReason {
  /// Destination already holds a different file with this id.
  differentCopy,

  /// Destination import quota (bytes or count) cannot take this copy.
  overQuota,
}

/// One flight that [LocalFlightStore.moveFlights] did not move.
final class LocalFlightMoveSkip {
  const LocalFlightMoveSkip(this.id, this.reason);

  final String id;
  final LocalFlightMoveSkipReason reason;
}

/// How many flights left the source bucket, and which ones stayed.
final class LocalFlightMoveResult {
  const LocalFlightMoveResult({
    required this.moved,
    this.skipped = const [],
  });

  final int moved;
  final List<LocalFlightMoveSkip> skipped;

  static const none = LocalFlightMoveResult(moved: 0);
}

/// [LocalFlightStore.save] was asked to rewrite an imported GPX.
///
/// The original bytes and the sidecar stay. Sync updates go through
/// [LocalFlightStore.updateFlightStatus].
final class ImportedFlightSaveRefused implements Exception {
  const ImportedFlightSaveRefused();
}

/// Temp files younger than this belong to a writer that may still be open.
const Duration localFlightLeftoverTmpMinAge = Duration(minutes: 5);

/// A `.tmp` mtime this far past the sweep clock is not a live writer.
///
/// A file a few seconds ahead can be a write that started after the sweep
/// sampled `now`, or a small clock step. Only a skew past this limit is
/// discarded.
const Duration localFlightTmpFutureSkew = Duration(hours: 1);

enum _OneMove { moved, differentCopy, absent, keptSource }

class _ParsedMoveMarker {
  const _ParsedMoveMarker({
    required this.sourceBucket,
    required this.bytes,
    required this.sha256,
    required this.sidecar,
    required this.collision,
  });

  final String sourceBucket;
  final int bytes;
  final String sha256;
  final bool sidecar;
  final bool collision;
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
    int importedQuotaBytes = ImportedGpxQuota.maxBytesPerBucket,
    int importedQuotaCount = ImportedGpxQuota.maxFlightsPerBucket,
    this.moveFault,
  }) : _directoryProvider =
           directoryProvider ?? getApplicationDocumentsDirectory,
       _defaultBucket = LocalFlightStore.sanitizeBucket(defaultBucket),
       _importedQuotaBytes = importedQuotaBytes,
       _importedQuotaCount = importedQuotaCount;

  /// When set, called after each durable [LocalFlightMoveStep].
  ///
  /// Throw [LocalFlightMoveCrash] to leave that step's files on disk. A later
  /// [FileLocalFlightStore] recovers them. Production leaves this null.
  final void Function(LocalFlightMoveStep step)? moveFault;

  final Future<Directory> Function() _directoryProvider;
  final String _defaultBucket;
  final int _importedQuotaBytes;
  final int _importedQuotaCount;
  Future<void>? _legacyMigrationFuture;
  Future<void>? _importSweepFuture;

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
    final sweep = _importSweepFuture ??= _sweepImportArtifacts(root);
    try {
      await sweep;
    } catch (_) {
      _importSweepFuture = null;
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
    if (await isImportedCopy(flight.id, bucket: resolved)) {
      throw const ImportedFlightSaveRefused();
    }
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
  Future<ImportedGpxWrite> saveImportedGpx({
    required LocalFlight flight,
    required List<int> gpxBytes,
    String? bucket,
  }) async {
    if (gpxBytes.length > GpxImportLimits.maxBytes) {
      return ImportedGpxWrite.rejected;
    }
    final id = flight.id.trim();
    final uuid = flight.flightUuid.trim();
    if (id.isEmpty || uuid.isEmpty) return ImportedGpxWrite.rejected;
    if (!isSafeImportedFlightId(id)) return ImportedGpxWrite.unsafeId;
    final summary = ImportedFlightSummary.fromFixes(
      fixes: flight.fixes,
      startedAtMs: flight.startedAtMs,
      endedAtMs: flight.endedAtMs,
      tail: flight.tail,
    );
    if (summary == null) return ImportedGpxWrite.rejected;
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved);
    final rows = await _importRows(dir);
    final replacing = rows.where((row) => row.id == id || row.uuid == uuid);
    final replacingBytes = replacing.fold<int>(
      0,
      (sum, row) => sum + row.bytes,
    );
    if (!importedCopyWithinQuota(
      existingBytes: rows.fold<int>(0, (sum, row) => sum + row.bytes),
      existingCount: rows.length,
      replacingBytes: replacingBytes,
      replacingCount: replacing.length,
      incomingBytes: gpxBytes.length,
      maxBytes: _importedQuotaBytes,
      maxCount: _importedQuotaCount,
    )) {
      return ImportedGpxWrite.overQuota;
    }
    final pending = _importPendingFile(dir, id);
    await _atomicWriteBytes(pending, utf8.encode('1'));
    final dest = File(
      '${dir.path}${Platform.pathSeparator}${_safeFileName(id)}',
    );
    await _atomicWriteBytes(dest, gpxBytes);
    // Sidecar last. A crash before this leaves the pending marker so startup
    // can remove the GPX that has no sidecar.
    await _atomicWriteBytes(
      _importMetaFile(dir, id),
      utf8.encode(jsonEncode(_importSidecarJson(flight, uuid, summary))),
    );
    try {
      if (await pending.exists()) await pending.delete();
    } catch (_) {}
    try {
      await _deleteImportedUuid(resolved, uuid, keepId: id);
    } catch (_) {}
    return ImportedGpxWrite.saved;
  }

  @override
  Future<void> updateFlightStatus(LocalFlight flight, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    if (!await isImportedCopy(flight.id, bucket: resolved)) {
      await save(flight, bucket: resolved);
      return;
    }
    final dir = await _bucketDir(resolved);
    final meta = _importMetaFile(dir, flight.id);
    final side = <String, dynamic>{};
    try {
      final decoded = jsonDecode(await meta.readAsString());
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          side[entry.key.toString()] = entry.value;
        }
      }
    } catch (_) {}
    side['flightUuid'] = flight.flightUuid.trim();
    final summary = side['summary'];
    final tail = flight.tail?.trim();
    if (summary is Map && tail != null && tail.isNotEmpty) {
      side['summary'] = {
        for (final entry in summary.entries) entry.key.toString(): entry.value,
        'tail': tail,
      };
    }
    side['uploaded'] = flight.uploaded;
    side['cloudSyncState'] = cloudSyncStateToStorage(flight.cloudSyncState);
    final remote = flight.remoteFlightId?.trim();
    if (remote == null || remote.isEmpty) {
      side.remove('remoteFlightId');
    } else {
      side['remoteFlightId'] = remote;
    }
    final bound = flight.boundAccountBucket?.trim();
    if (bound == null || bound.isEmpty) {
      side.remove('boundAccountBucket');
    } else {
      side['boundAccountBucket'] = bound;
    }
    if (flight.cloudUploadPermanentFailure) {
      side['uploadPermanentFailure'] = true;
    } else {
      side.remove('uploadPermanentFailure');
    }
    final reason = flight.lastUploadRejectReason?.trim();
    if (reason == null || reason.isEmpty) {
      side.remove('uploadRejectReason');
    } else {
      side['uploadRejectReason'] = reason;
    }
    await _atomicWriteBytes(meta, utf8.encode(jsonEncode(side)));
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
      final stem = meta.path.replaceFirst(RegExp(r'\.import\.json$'), '');
      try {
        await meta.delete();
      } catch (_) {}
      for (final extra in [
        File(gpxPath),
        File('$gpxPath.tmp'),
        File('$gpxPath.moving'),
        File('$stem.move.pending'),
        File('$stem.move.pending.bad'),
        File('$stem.import.pending'),
        File('$stem.import.json.tmp'),
      ]) {
        if (await extra.exists()) {
          try {
            await extra.delete();
          } catch (_) {}
        }
      }
    }
    // A crash at destinationPending quarantines the marker and never writes
    // a sidecar, so the loop above does not see `.move.pending.bad` or a
    // stray `.gpx.moving` left beside it.
    await _deleteMoveCrashLeftovers(dir);
    await _deleteLeftoverTmp(dir, minAge: Duration.zero);
  }

  /// Removes quarantined move markers and stray `{id}.gpx.moving` files.
  ///
  /// Logout calls this for every auth-reset bucket. [deleteImportedFlights]
  /// calls it as well. Flight GPX files are not touched.
  Future<void> deleteMoveCrashLeftovers({String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    await _deleteMoveCrashLeftovers(dir);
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
  Future<List<int>?> readGpxBytes(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final dir = await _bucketDir(resolved, create: false);
    if (!await dir.exists()) return null;
    final file = File(
      '${dir.path}${Platform.pathSeparator}${_safeFileName(id)}',
    );
    if (!await file.exists()) return null;
    return file.readAsBytes();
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

  Map<String, dynamic> _importSidecarJson(
    LocalFlight flight,
    String uuid,
    ImportedFlightSummary summary,
  ) {
    final remote = flight.remoteFlightId?.trim();
    final bound = flight.boundAccountBucket?.trim();
    final reason = flight.lastUploadRejectReason?.trim();
    return {
      'flightUuid': uuid,
      'summary': summary.toJson(),
      'uploaded': flight.uploaded,
      'cloudSyncState': cloudSyncStateToStorage(flight.cloudSyncState),
      if (remote != null && remote.isNotEmpty) 'remoteFlightId': remote,
      if (bound != null && bound.isNotEmpty) 'boundAccountBucket': bound,
      if (flight.cloudUploadPermanentFailure) 'uploadPermanentFailure': true,
      if (reason != null && reason.isNotEmpty) 'uploadRejectReason': reason,
    };
  }

  File _importMetaFile(Directory dir, String id) {
    final gpxName = _safeFileName(id);
    final stem = gpxName.substring(0, gpxName.length - 4);
    return File('${dir.path}${Platform.pathSeparator}$stem.import.json');
  }

  Future<void> _atomicWriteBytes(File dest, List<int> bytes) async {
    final tmp = File('${dest.path}.tmp');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      try {
        await tmp.rename(dest.path);
      } on FileSystemException {
        if (await dest.exists()) await dest.delete();
        await tmp.rename(dest.path);
      }
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  File _importPendingFile(Directory dir, String id) {
    final gpxName = _safeFileName(id);
    final stem = gpxName.substring(0, gpxName.length - 4);
    return File('${dir.path}${Platform.pathSeparator}$stem.import.pending');
  }

  Future<List<_ImportDiskRow>> _importRows(Directory dir) async {
    if (!await dir.exists()) return const [];
    final rows = <_ImportDiskRow>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.import.json')) continue;
      final gpx = File(
        entity.path.replaceFirst(RegExp(r'\.import\.json$'), '.gpx'),
      );
      if (!await gpx.exists()) continue;
      String? uuid;
      try {
        final side = jsonDecode(await entity.readAsString());
        final raw = side is Map ? side['flightUuid'] : null;
        if (raw is String && raw.trim().isNotEmpty) uuid = raw.trim();
      } catch (_) {}
      rows.add(
        _ImportDiskRow(
          id: _idFromGpxFile(gpx),
          uuid: uuid,
          bytes: await gpx.length(),
        ),
      );
    }
    return rows;
  }

  Future<void> _deleteImportedUuid(
    String bucket,
    String uuid, {
    required String keepId,
  }) async {
    final dir = await _bucketDir(bucket, create: false);
    if (!await dir.exists()) return;
    final rows = await _importRows(dir);
    for (final row in rows) {
      if (row.uuid == uuid && row.id != keepId) {
        await deleteFlight(row.id, bucket: bucket);
      }
    }
  }

  Future<LocalFlight?> _flightFromFile(File file, String bucket) async {
    final meta = File(
      file.path.replaceFirst(RegExp(r'\.gpx$'), '.import.json'),
    );
    if (await meta.exists()) {
      return _importedFlightFromSidecar(file, meta, bucket);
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

  /// Sidecar only. A 1.7.1 sidecar without [ImportedFlightSummary] is parsed
  /// once, off the UI isolate, and written back.
  Future<LocalFlight?> _importedFlightFromSidecar(
    File file,
    File meta,
    String bucket,
  ) async {
    Map<dynamic, dynamic>? side;
    try {
      final decoded = jsonDecode(await meta.readAsString());
      if (decoded is Map) side = decoded;
    } catch (_) {
      return null;
    }
    final rawUuid = side?['flightUuid'];
    if (rawUuid is! String || rawUuid.trim().isEmpty) return null;
    final uuid = rawUuid.trim();
    final summaryRaw = side?['summary'];
    if (ImportedFlightSummary.timesOutOfRange(summaryRaw)) {
      return _summaryFlightUnknownTime(file, uuid, summaryRaw, bucket, side);
    }
    final summary = ImportedFlightSummary.fromJson(summaryRaw);
    if (summary != null) {
      return _summaryFlight(file, uuid, summary, bucket, side);
    }
    return _backfillImportedSummary(file, meta, uuid, bucket, side);
  }

  /// Keeps the row when the sidecar clock cannot be formatted.
  ///
  /// The GPX and the sidecar are left as they are. Opening the flight still
  /// parses the track. The list shows a fallback date instead of throwing.
  LocalFlight _summaryFlightUnknownTime(
    File file,
    String uuid,
    Object? summaryRaw,
    String bucket,
    Map<dynamic, dynamic>? side,
  ) {
    final id = _idFromGpxFile(file);
    final sync = _importSyncFromSide(side, id: id, bucket: bucket);
    var points = 0;
    String? tail;
    if (summaryRaw is Map) {
      final count = summaryRaw['pointCount'];
      if (count is int && count > 0) points = count;
      final rawTail = summaryRaw['tail'];
      if (rawTail is String) tail = LocalFlight.sanitizeTail(rawTail);
    }
    return LocalFlight(
      id: id,
      flightUuid: uuid,
      startedAtMs: 0,
      endedAtMs: 0,
      tail: tail,
      fixes: const [],
      summaryPointCount: points,
      trackDeferred: true,
      summaryTimeKnown: false,
      uploaded: sync.uploaded,
      cloudSyncState: sync.state,
      remoteFlightId: sync.remoteFlightId,
      boundAccountBucket: sync.boundAccountBucket,
      cloudUploadPermanentFailure: sync.permanentFailure,
      lastUploadRejectReason: sync.rejectReason,
    );
  }

  LocalFlight _summaryFlight(
    File file,
    String uuid,
    ImportedFlightSummary summary,
    String bucket,
    Map<dynamic, dynamic>? side,
  ) {
    final id = _idFromGpxFile(file);
    final sync = _importSyncFromSide(side, id: id, bucket: bucket);
    return deferredImportedFlight(
      flight: LocalFlight(
        id: id,
        flightUuid: uuid,
        startedAtMs: summary.startedAtMs,
        endedAtMs: summary.endedAtMs,
        tail: summary.tail,
        fixes: const [],
        uploaded: sync.uploaded,
        cloudSyncState: sync.state,
        remoteFlightId: sync.remoteFlightId,
        boundAccountBucket: sync.boundAccountBucket,
        cloudUploadPermanentFailure: sync.permanentFailure,
        lastUploadRejectReason: sync.rejectReason,
      ),
      summary: summary,
    );
  }

  Future<LocalFlight?> _backfillImportedSummary(
    File file,
    File meta,
    String uuid,
    String bucket,
    Map<dynamic, dynamic>? side,
  ) async {
    final List<int> bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (_) {
      return null;
    }
    final track = await parseImportedGpxBytes(bytes);
    final summary = track == null
        ? null
        : ImportedFlightSummary.fromTrack(track);
    if (summary == null) return null;
    try {
      final payload = <String, dynamic>{
        'flightUuid': uuid,
        'summary': summary.toJson(),
      };
      if (side != null && side.containsKey('cloudSyncState')) {
        payload['uploaded'] = side['uploaded'] == true;
        payload['cloudSyncState'] = side['cloudSyncState'];
        if (side['remoteFlightId'] != null) {
          payload['remoteFlightId'] = side['remoteFlightId'];
        }
        if (side['boundAccountBucket'] != null) {
          payload['boundAccountBucket'] = side['boundAccountBucket'];
        }
        if (side['uploadPermanentFailure'] == true) {
          payload['uploadPermanentFailure'] = true;
        }
        if (side['uploadRejectReason'] != null) {
          payload['uploadRejectReason'] = side['uploadRejectReason'];
        }
      }
      await _atomicWriteBytes(meta, utf8.encode(jsonEncode(payload)));
    } catch (_) {}
    return _summaryFlight(file, uuid, summary, bucket, side);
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
  Future<LocalFlight?> loadFlightForOpen(String id, {String? bucket}) async {
    final flight = await getFlight(id, bucket: bucket);
    if (flight == null || !flight.trackDeferred) return flight;
    final bytes = await readGpxBytes(id, bucket: bucket);
    return flightWithImportedBytes(flight, bytes);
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
    final pending = _importPendingFile(dir, id);
    final movePending = _movePendingFile(dir, id);
    final moving = File('${file.path}.moving');
    for (final extra in [
      pending,
      movePending,
      moving,
      File('${file.path}.tmp'),
      File('${meta.path}.tmp'),
      File('${pending.path}.tmp'),
      File('${movePending.path}.tmp'),
      File('${movePending.path}.bad'),
      File('${moving.path}.tmp'),
    ]) {
      if (await extra.exists()) {
        try {
          await extra.delete();
        } catch (_) {}
      }
    }
  }

  @override
  Future<LocalFlightMoveResult> moveFlights({
    required String fromBucket,
    required String toBucket,
    Set<String>? flightIds,
  }) async {
    if (LocalFlightStore.isReservedBucket(fromBucket) ||
        LocalFlightStore.isReservedBucket(toBucket)) {
      return LocalFlightMoveResult.none;
    }
    final sourceBucket = LocalFlightStore.sanitizeBucket(fromBucket);
    final targetBucket = LocalFlightStore.sanitizeBucket(toBucket);
    if (sourceBucket == targetBucket) return LocalFlightMoveResult.none;

    final sourceDir = await _bucketDir(sourceBucket, create: false);
    if (!await sourceDir.exists()) return LocalFlightMoveResult.none;

    final allFlights = await _readDirFlights(sourceDir);
    final flights = flightIds == null
        ? allFlights
        : allFlights.where((f) => flightIds.contains(f.id)).toList();
    if (flights.isEmpty) return LocalFlightMoveResult.none;

    final targetDir = await _bucketDir(targetBucket, create: true);
    final rows = await _importRows(targetDir);
    var usedBytes = rows.fold<int>(0, (sum, row) => sum + row.bytes);
    var usedCount = rows.length;
    var moved = 0;
    final skipped = <LocalFlightMoveSkip>[];
    for (final flight in flights) {
      try {
        final sep = Platform.pathSeparator;
        final fileName = _safeFileName(flight.id);
        final srcFile = File('${sourceDir.path}$sep$fileName');
        final dstFile = File('${targetDir.path}$sep$fileName');
        final isImport = await _importMetaFile(sourceDir, flight.id).exists();
        final destExists = await dstFile.exists();
        if (!destExists && isImport && await srcFile.exists()) {
          final incoming = await srcFile.length();
          if (!importedCopyWithinQuota(
            existingBytes: usedBytes,
            existingCount: usedCount,
            replacingBytes: 0,
            replacingCount: 0,
            incomingBytes: incoming,
            maxBytes: _importedQuotaBytes,
            maxCount: _importedQuotaCount,
          )) {
            skipped.add(
              LocalFlightMoveSkip(
                flight.id,
                LocalFlightMoveSkipReason.overQuota,
              ),
            );
            continue;
          }
        }
        final outcome = await _moveOneFlight(
          sourceDir: sourceDir,
          targetDir: targetDir,
          sourceBucket: sourceBucket,
          flightId: flight.id,
        );
        switch (outcome) {
          case _OneMove.moved:
            moved++;
            if (!destExists && isImport && await dstFile.exists()) {
              usedBytes += await dstFile.length();
              usedCount += 1;
            }
          case _OneMove.differentCopy:
            skipped.add(
              LocalFlightMoveSkip(
                flight.id,
                LocalFlightMoveSkipReason.differentCopy,
              ),
            );
          case _OneMove.absent:
          case _OneMove.keptSource:
            break;
        }
      } on LocalFlightMoveCrash {
        rethrow;
      } catch (_) {
        try {
          await _recoverBucketMoves(targetDir);
        } catch (_) {}
      }
    }
    return LocalFlightMoveResult(moved: moved, skipped: skipped);
  }

  /// Writes the destination marker, then the sidecar, then the GPX, and only
  /// then deletes the source. [moveFault] runs after each of those writes.
  Future<_OneMove> _moveOneFlight({
    required Directory sourceDir,
    required Directory targetDir,
    required String sourceBucket,
    required String flightId,
  }) async {
    final sep = Platform.pathSeparator;
    final fileName = _safeFileName(flightId);
    final srcFile = File('${sourceDir.path}$sep$fileName');
    if (!await srcFile.exists()) return _OneMove.absent;
    final dstFile = File('${targetDir.path}$sep$fileName');
    final srcMeta = _importMetaFile(sourceDir, flightId);
    final pending = _movePendingFile(targetDir, flightId);
    final moving = File('${dstFile.path}.moving');

    if (await pending.exists() || await moving.exists()) {
      await _recoverBucketMoves(targetDir);
      if (!await srcFile.exists()) return _OneMove.moved;
    }
    if (await dstFile.exists()) {
      // Same id already in the destination. Keep that copy. Delete the source
      // only when the bytes match and the destination already has a sidecar,
      // or the source is a recording. A different file stays where it is.
      final dstBytes = await dstFile.readAsBytes();
      final srcBytes = await srcFile.readAsBytes();
      final dstDigest = await gpxSha256Hex(dstBytes);
      if (await gpxSha256Hex(srcBytes) != dstDigest) {
        return _OneMove.differentCopy;
      }
      final dstMeta = _importMetaFile(targetDir, flightId);
      final destHasSidecar = await dstMeta.exists();
      // Identical bytes. Keep an imported source unless the destination
      // already has the sidecar. The sweep treats a GPX with no sidecar and
      // no `fv:flight` header as an orphan and deletes it, so dropping the
      // source here would lose the only copy.
      if (await srcMeta.exists() && !destHasSidecar) {
        return _OneMove.keptSource;
      }
      await _atomicWriteBytes(
        pending,
        utf8.encode(
          jsonEncode({
            'v': 1,
            'sourceBucket': sourceBucket,
            'bytes': dstBytes.length,
            'sha256': dstDigest,
            'sidecar': destHasSidecar,
            'collision': true,
          }),
        ),
      );
      await _deleteQuiet(srcFile);
      await _deleteQuiet(srcMeta);
      if (!await srcFile.exists()) await _deleteQuiet(pending);
      return await srcFile.exists() ? _OneMove.absent : _OneMove.moved;
    }

    final bytes = await srcFile.readAsBytes();
    final digest = await gpxSha256Hex(bytes);
    final hasSidecar = await srcMeta.exists();
    await _atomicWriteBytes(
      pending,
      utf8.encode(
        jsonEncode({
          'v': 1,
          'sourceBucket': sourceBucket,
          'bytes': bytes.length,
          'sha256': digest,
          'sidecar': hasSidecar,
        }),
      ),
    );
    _fault(LocalFlightMoveStep.destinationPending);

    if (hasSidecar) {
      final sideBytes = await srcMeta.readAsBytes();
      await _atomicWriteBytes(_importMetaFile(targetDir, flightId), sideBytes);
    }
    _fault(LocalFlightMoveStep.destinationSidecar);

    await _atomicWriteBytes(moving, bytes);
    _fault(LocalFlightMoveStep.destinationGpxTemp);

    if (!await _gpxMatches(moving, bytes.length, digest)) {
      throw const FileSystemException(
        'moved GPX temp did not match the source',
      );
    }
    await _renameOver(moving, dstFile);
    if (!await _gpxMatches(dstFile, bytes.length, digest)) {
      throw const FileSystemException('moved GPX did not match the source');
    }
    _fault(LocalFlightMoveStep.destinationGpxCommitted);

    await _deleteQuiet(srcFile);
    await _deleteQuiet(srcMeta);
    _fault(LocalFlightMoveStep.sourceRemoved);

    await _deleteQuiet(pending);
    await _deleteQuiet(moving);
    _fault(LocalFlightMoveStep.pendingCleared);
    return _OneMove.moved;
  }

  void _fault(LocalFlightMoveStep step) => moveFault?.call(step);

  Future<void> _renameOver(File from, File to) async {
    try {
      await from.rename(to.path);
    } on FileSystemException {
      if (await to.exists()) await to.delete();
      await from.rename(to.path);
    }
  }

  Future<bool> _gpxMatches(File file, int length, String digest) async {
    if (length < 0 || digest.isEmpty || !await file.exists()) return false;
    final bytes = await file.readAsBytes();
    return bytes.length == length && await gpxSha256Hex(bytes) == digest;
  }

  Future<void> _deleteQuiet(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  File _movePendingFile(Directory dir, String id) {
    final gpxName = _safeFileName(id);
    final stem = gpxName.substring(0, gpxName.length - 4);
    return File('${dir.path}${Platform.pathSeparator}$stem.move.pending');
  }

  Future<void> _recoverIncompleteMoves(Directory root) async {
    if (!await root.exists()) return;
    final dirs = <Directory>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is Directory) dirs.add(entity);
    }
    for (final dir in dirs) {
      await _recoverBucketMoves(dir);
    }
  }

  Future<void> _recoverBucketMoves(Directory destDir) async {
    if (!await destDir.exists()) return;
    final sep = Platform.pathSeparator;
    final markers = <File>[];
    await for (final entity in destDir.list(followLinks: false)) {
      if (entity is File && entity.path.endsWith('.move.pending')) {
        markers.add(entity);
      }
    }
    for (final markerFile in markers) {
      try {
        await _recoverOneMove(destDir, markerFile, sep);
      } catch (_) {
        await _quarantineMarker(markerFile);
      }
    }
  }

  Future<void> _recoverOneMove(
    Directory destDir,
    File markerFile,
    String sep,
  ) async {
    final name = markerFile.path.split(sep).last;
    const suffix = '.move.pending';
    if (!name.endsWith(suffix)) return;
    final stem = name.substring(0, name.length - suffix.length);
    if (stem.isEmpty || stem.contains('..') || stem.contains(sep)) {
      await _quarantineMarker(markerFile);
      return;
    }
    final dstGpx = File('${destDir.path}$sep$stem.gpx');
    final moving = File('${dstGpx.path}.moving');
    final dstMeta = File('${destDir.path}$sep$stem.import.json');
    final Map<String, dynamic>? marker;
    try {
      final decoded = jsonDecode(await markerFile.readAsString());
      if (decoded is! Map) {
        await _quarantineMarker(markerFile);
        return;
      }
      marker = {
        for (final entry in decoded.entries) entry.key.toString(): entry.value,
      };
    } catch (_) {
      await _quarantineMarker(markerFile);
      return;
    }
    final parsed = _parseMoveMarker(marker);
    if (parsed == null) {
      await _quarantineMarker(markerFile);
      return;
    }
    // A marker that claims a sidecar was copied must not delete the source
    // until that sidecar is actually in the destination.
    if (parsed.sidecar && !await dstMeta.exists()) {
      await _deleteQuiet(moving);
      await _deleteQuiet(File('${moving.path}.tmp'));
      await _quarantineMarker(markerFile);
      return;
    }
    final destBucket = destDir.path.split(sep).last;
    if (parsed.sourceBucket == destBucket) {
      await _quarantineMarker(markerFile);
      return;
    }
    final committed = await _gpxMatches(dstGpx, parsed.bytes, parsed.sha256);
    if (committed) {
      final root = destDir.parent;
      final sourceDir = Directory('${root.path}$sep${parsed.sourceBucket}');
      final srcGpx = File('${sourceDir.path}$sep$stem.gpx');
      final srcMeta = File('${sourceDir.path}$sep$stem.import.json');
      final srcExists = await srcGpx.exists();
      final sourceMatches =
          srcExists && await _gpxMatches(srcGpx, parsed.bytes, parsed.sha256);
      // The marker is untrusted. Whenever the source sidecar is still on
      // disk, the destination sidecar must exist before the source is
      // deleted. A crafted non-collision marker with sidecar:false would
      // otherwise drop the import, and the sweep would then remove the
      // destination GPX that has no sidecar.
      if (await srcMeta.exists() && !await dstMeta.exists()) {
        await _deleteQuiet(moving);
        await _deleteQuiet(File('${moving.path}.tmp'));
        await _deleteQuiet(markerFile);
        return;
      }
      // Collision drops the guest file only when it is the same bytes.
      // A copy in progress drops a source that still matches, or is already gone.
      final dropSource =
          parsed.collision ? sourceMatches : (!srcExists || sourceMatches);
      if (dropSource) {
        await _deleteQuiet(srcGpx);
        await _deleteQuiet(srcMeta);
      }
      await _deleteQuiet(moving);
      await _deleteQuiet(File('${moving.path}.tmp'));
      await _deleteQuiet(markerFile);
      return;
    }
    await _deleteQuiet(moving);
    await _deleteQuiet(File('${moving.path}.tmp'));
    if (!await dstGpx.exists() && !parsed.sidecar) {
      await _deleteQuiet(dstMeta);
    }
    await _deleteQuiet(markerFile);
  }

  /// Guest is the only source a recovery marker may name.
  ///
  /// Anything else, including another account bucket, is not acted on.
  _ParsedMoveMarker? _parseMoveMarker(Map<String, dynamic> marker) {
    if (marker['v'] != 1) return null;
    final source = marker['sourceBucket'];
    if (source is! String || source != LocalFlightStore.guestBucket) {
      return null;
    }
    final digest = marker['sha256'];
    if (digest is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      return null;
    }
    final length = marker['bytes'];
    if (length is! int || length < 0) return null;
    final sidecar = marker['sidecar'];
    if (sidecar is! bool) return null;
    final collision = marker['collision'];
    if (collision != null && collision is! bool) return null;
    return _ParsedMoveMarker(
      sourceBucket: source,
      bytes: length,
      sha256: digest,
      sidecar: sidecar,
      collision: collision == true,
    );
  }

  /// Moves a marker aside so a later open does not parse it again.
  ///
  /// A `{stem}.gpx.moving` file beside the marker is removed. The GPX and
  /// its sidecar are not touched. If the rename fails, the marker itself is
  /// deleted and nothing else is.
  Future<void> _quarantineMarker(File marker) async {
    await _deleteMovingBesideMarker(marker);
    try {
      if (!await marker.exists()) return;
      final quarantined = File('${marker.path}.bad');
      if (await quarantined.exists()) {
        await quarantined.delete();
      }
      await marker.rename(quarantined.path);
    } catch (_) {
      try {
        if (await marker.exists()) await marker.delete();
      } catch (_) {}
    }
  }

  /// `{stem}.move.pending` and `{stem}.gpx.moving` share a stem.
  Future<void> _deleteMovingBesideMarker(File marker) async {
    const suffix = '.move.pending';
    if (!marker.path.endsWith(suffix)) return;
    final stem = marker.path.substring(0, marker.path.length - suffix.length);
    await _deleteQuiet(File('$stem.gpx.moving'));
    await _deleteQuiet(File('$stem.gpx.moving.tmp'));
  }

  Future<void> _deleteMoveCrashLeftovers(Directory dir) async {
    if (!await dir.exists()) return;
    final sep = Platform.pathSeparator;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.path.split(sep).last;
      if (!name.endsWith('.move.pending.bad') &&
          !name.endsWith('.gpx.moving')) {
        continue;
      }
      try {
        await entity.delete();
      } catch (_) {}
    }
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

  Future<void> _sweepImportArtifacts(Directory root) async {
    // Recover moves before tmp and orphan cleanup. An imported GPX with no
    // sidecar is deleted below; the marker is what keeps that from becoming
    // the only copy's deletion.
    await _recoverIncompleteMoves(root);
    await _deleteLeftoverTmp(root);
    if (!await root.exists()) return;
    await for (final entity in root.list(followLinks: false)) {
      if (entity is Directory) {
        await _sweepBucketImports(entity);
      }
    }
  }

  Future<void> _sweepBucketImports(Directory dir) async {
    await _deleteLeftoverTmp(dir);
    final sep = Platform.pathSeparator;
    final pending = <String, File>{};
    final sidecars = <String, File>{};
    final gpx = <String, File>{};
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.path.split(sep).last;
      if (name.endsWith('.import.pending')) {
        pending[name.substring(0, name.length - '.import.pending'.length)] =
            entity;
      } else if (name.endsWith('.import.json')) {
        sidecars[name.substring(0, name.length - '.import.json'.length)] =
            entity;
      } else if (name.endsWith('.gpx')) {
        gpx[name.substring(0, name.length - 4)] = entity;
      }
    }
    for (final entry in pending.entries) {
      final id = entry.key;
      try {
        await entry.value.delete();
      } catch (_) {}
      if (sidecars.containsKey(id)) continue;
      final orphan = gpx.remove(id);
      if (orphan != null) {
        try {
          await orphan.delete();
        } catch (_) {}
      }
    }
    final legacy =
        dir.path.split(sep).last.toLowerCase() == LocalFlightStore.legacyBucket;
    if (!legacy) {
      for (final entry in gpx.entries) {
        if (sidecars.containsKey(entry.key)) continue;
        if (await _gpxHeadIsRecording(entry.value)) continue;
        try {
          await entry.value.delete();
        } catch (_) {}
      }
    }
    for (final entry in sidecars.entries) {
      final file = gpx[entry.key];
      if (file != null && await file.exists()) continue;
      try {
        await entry.value.delete();
      } catch (_) {}
    }
  }

  Future<void> _deleteLeftoverTmp(
    Directory dir, {
    Duration minAge = localFlightLeftoverTmpMinAge,
  }) async {
    if (!await dir.exists()) return;
    final now = DateTime.now();
    final cutoff = now.subtract(minAge);
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.tmp')) continue;
      if (minAge > Duration.zero) {
        try {
          final modified = await entity.lastModified();
          // A timestamp more than [localFlightTmpFutureSkew] ahead of this
          // sweep is bogus. A few seconds ahead can still be an in-flight
          // write that landed after [now] was sampled.
          final bogusFuture = modified.isAfter(
            now.add(localFlightTmpFutureSkew),
          );
          if (!bogusFuture && !modified.isBefore(cutoff)) continue;
        } catch (_) {
          // A file whose age we cannot read may still be in flight.
          continue;
        }
      }
      try {
        await entity.delete();
      } catch (_) {}
    }
  }

  /// FlightVis recordings carry `fv:flight` in the GPX header. An imported
  /// file does not, so a GPX left behind without its sidecar is an orphan.
  Future<bool> _gpxHeadIsRecording(File file) async {
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      final length = await raf.length();
      final count = length < 8192 ? length : 8192;
      final bytes = await raf.read(count);
      final head = utf8.decode(bytes, allowMalformed: true);
      return head.contains('fv:flight');
    } catch (_) {
      return true;
    } finally {
      await raf?.close();
    }
  }
}

class _ImportSyncFields {
  const _ImportSyncFields({
    required this.uploaded,
    required this.state,
    required this.remoteFlightId,
    required this.boundAccountBucket,
    required this.permanentFailure,
    required this.rejectReason,
  });

  final bool uploaded;
  final LocalFlightCloudSyncState state;
  final String? remoteFlightId;
  final String? boundAccountBucket;
  final bool permanentFailure;
  final String? rejectReason;
}

/// A sidecar written before sync fields existed is a signed-in import that
/// already reached the account. A present `cloudSyncState` is authoritative,
/// including a missing bound account (guest copies must not inherit the folder).
_ImportSyncFields _importSyncFromSide(
  Map<dynamic, dynamic>? side, {
  required String id,
  required String bucket,
}) {
  if (side == null || !side.containsKey('cloudSyncState')) {
    return _ImportSyncFields(
      uploaded: true,
      state: LocalFlightCloudSyncState.cloudSaved,
      remoteFlightId: id,
      boundAccountBucket: bucket,
      permanentFailure: false,
      rejectReason: null,
    );
  }
  final remote = side['remoteFlightId']?.toString().trim();
  final bound = side['boundAccountBucket']?.toString().trim();
  final reason = side['uploadRejectReason']?.toString().trim();
  return _ImportSyncFields(
    uploaded: side['uploaded'] == true,
    state: cloudSyncStateFromStorage(side['cloudSyncState']?.toString()),
    remoteFlightId: remote == null || remote.isEmpty ? null : remote,
    boundAccountBucket: bound == null || bound.isEmpty ? null : bound,
    permanentFailure: side['uploadPermanentFailure'] == true,
    rejectReason: reason == null || reason.isEmpty ? null : reason,
  );
}

class _ImportDiskRow {
  const _ImportDiskRow({
    required this.id,
    required this.uuid,
    required this.bytes,
  });

  final String id;
  final String? uuid;
  final int bytes;
}

/// Deterministic in-memory [LocalFlightStore] with per-account bucket isolation
/// and a separate reserved legacy pool for unit/widget/golden tests.
class InMemoryLocalFlightStore implements LocalFlightStore {
  InMemoryLocalFlightStore({
    List<LocalFlight> initial = const [],
    String initialBucket = LocalFlightStore.guestBucket,
    String defaultBucket = LocalFlightStore.guestBucket,
    List<LocalFlight> initialLegacy = const [],
    int importedQuotaBytes = ImportedGpxQuota.maxBytesPerBucket,
    int importedQuotaCount = ImportedGpxQuota.maxFlightsPerBucket,
  }) : _defaultBucket = LocalFlightStore.sanitizeBucket(defaultBucket),
       _importedQuotaBytes = importedQuotaBytes,
       _importedQuotaCount = importedQuotaCount {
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
  final int _importedQuotaBytes;
  final int _importedQuotaCount;
  final Map<String, Map<String, LocalFlight>> _byBucket = {};
  final Map<String, Map<String, Uint8List>> _rawGpx = {};
  final Map<String, LocalFlight> _legacy = {};

  String _resolveBucket(String? bucket) =>
      bucket == null ? _defaultBucket : LocalFlightStore.sanitizeBucket(bucket);

  @override
  Future<void> save(LocalFlight flight, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    if (_rawGpx[resolved]?.containsKey(flight.id) ?? false) {
      throw const ImportedFlightSaveRefused();
    }
    final map = _byBucket.putIfAbsent(resolved, () => {});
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
  Future<ImportedGpxWrite> saveImportedGpx({
    required LocalFlight flight,
    required List<int> gpxBytes,
    String? bucket,
  }) async {
    if (gpxBytes.length > GpxImportLimits.maxBytes) {
      return ImportedGpxWrite.rejected;
    }
    final id = flight.id.trim();
    final uuid = flight.flightUuid.trim();
    if (id.isEmpty || uuid.isEmpty) return ImportedGpxWrite.rejected;
    if (!isSafeImportedFlightId(id)) return ImportedGpxWrite.unsafeId;
    final summary = ImportedFlightSummary.fromFixes(
      fixes: flight.fixes,
      startedAtMs: flight.startedAtMs,
      endedAtMs: flight.endedAtMs,
      tail: flight.tail,
    );
    if (summary == null) return ImportedGpxWrite.rejected;
    final resolved = _resolveBucket(bucket);
    final map = _byBucket.putIfAbsent(resolved, () => {});
    final raw = _rawGpx.putIfAbsent(resolved, () => {});
    final replacingIds = <String>[
      for (final entry in map.entries)
        if (raw.containsKey(entry.key) &&
            (entry.key == id || entry.value.flightUuid == uuid))
          entry.key,
    ];
    final existingBytes = raw.values.fold<int>(
      0,
      (sum, bytes) => sum + bytes.length,
    );
    final replacingBytes = replacingIds.fold<int>(
      0,
      (sum, key) => sum + (raw[key]?.length ?? 0),
    );
    if (!importedCopyWithinQuota(
      existingBytes: existingBytes,
      existingCount: raw.length,
      replacingBytes: replacingBytes,
      replacingCount: replacingIds.length,
      incomingBytes: gpxBytes.length,
      maxBytes: _importedQuotaBytes,
      maxCount: _importedQuotaCount,
    )) {
      return ImportedGpxWrite.overQuota;
    }
    for (final staleId in replacingIds) {
      if (staleId == id) continue;
      map.remove(staleId);
      raw.remove(staleId);
    }
    map[id] = deferredImportedFlight(flight: flight, summary: summary);
    raw[id] = Uint8List.fromList(gpxBytes);
    return ImportedGpxWrite.saved;
  }

  @override
  Future<void> updateFlightStatus(LocalFlight flight, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final raw = _rawGpx[resolved];
    if (raw == null || !raw.containsKey(flight.id)) {
      await save(flight, bucket: resolved);
      return;
    }
    final map = _byBucket.putIfAbsent(resolved, () => {});
    final existing = map[flight.id];
    final clearRemote =
        flight.remoteFlightId == null || flight.remoteFlightId!.trim().isEmpty;
    final clearBound =
        flight.boundAccountBucket == null ||
        flight.boundAccountBucket!.trim().isEmpty;
    map[flight.id] = existing == null
        ? flight
        : existing.copyWith(
            flightUuid: flight.flightUuid,
            tail: flight.tail,
            uploaded: flight.uploaded,
            cloudSyncState: flight.cloudSyncState,
            remoteFlightId: clearRemote ? null : flight.remoteFlightId,
            clearRemoteFlightId: clearRemote,
            boundAccountBucket: clearBound ? null : flight.boundAccountBucket,
            clearBoundAccountBucket: clearBound,
            cloudUploadPermanentFailure: flight.cloudUploadPermanentFailure,
            lastUploadRejectReason: flight.lastUploadRejectReason,
            clearLastUploadRejectReason: flight.lastUploadRejectReason == null,
          );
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
  Future<List<int>?> readGpxBytes(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final raw = _rawGpx[resolved]?[id];
    if (raw != null) return raw;
    final xml = await readGpxXml(id, bucket: bucket);
    if (xml == null) return null;
    return utf8.encode(xml);
  }

  @override
  Future<int> totalGpxBytes({String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    final flights = await listFlights(bucket: bucket);
    var total = 0;
    for (final flight in flights) {
      final raw = _rawGpx[resolved]?[flight.id];
      if (raw != null) {
        total += raw.length;
      } else {
        total += GpxFlightCodec.encode(flight).length;
      }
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
  Future<LocalFlight?> loadFlightForOpen(String id, {String? bucket}) async {
    final flight = await getFlight(id, bucket: bucket);
    if (flight == null || !flight.trackDeferred) return flight;
    return flightWithImportedBytes(
      flight,
      await readGpxBytes(id, bucket: bucket),
    );
  }

  @override
  Future<void> deleteFlight(String id, {String? bucket}) async {
    final resolved = _resolveBucket(bucket);
    _byBucket[resolved]?.remove(id);
    _rawGpx[resolved]?.remove(id);
  }

  @override
  Future<LocalFlightMoveResult> moveFlights({
    required String fromBucket,
    required String toBucket,
    Set<String>? flightIds,
  }) async {
    if (LocalFlightStore.isReservedBucket(fromBucket) ||
        LocalFlightStore.isReservedBucket(toBucket)) {
      return LocalFlightMoveResult.none;
    }
    final source = LocalFlightStore.sanitizeBucket(fromBucket);
    final target = LocalFlightStore.sanitizeBucket(toBucket);
    if (source == target) return LocalFlightMoveResult.none;
    final srcMap = _byBucket[source];
    if (srcMap == null || srcMap.isEmpty) return LocalFlightMoveResult.none;
    final idsToMove = flightIds == null
        ? srcMap.keys.toList()
        : srcMap.keys.where(flightIds.contains).toList();
    if (idsToMove.isEmpty) return LocalFlightMoveResult.none;
    final dstMap = _byBucket.putIfAbsent(target, () => {});
    final srcRaw = _rawGpx[source];
    final dstRaw = _rawGpx.putIfAbsent(target, () => {});
    var usedBytes = dstRaw.values.fold<int>(0, (sum, bytes) => sum + bytes.length);
    var usedCount = dstRaw.length;
    var moved = 0;
    final skipped = <LocalFlightMoveSkip>[];
    for (final id in idsToMove) {
      final flight = srcMap[id];
      if (flight == null) continue;
      final srcBytes = srcRaw?[id];
      if (dstMap.containsKey(id)) {
        final same = await _sameMoveBytes(
          source: srcBytes ?? utf8.encode(GpxFlightCodec.encode(flight)),
          destination:
              dstRaw[id] ??
              utf8.encode(
                GpxFlightCodec.encode(dstMap[id] ?? flight),
              ),
        );
        if (!same) {
          skipped.add(
            LocalFlightMoveSkip(id, LocalFlightMoveSkipReason.differentCopy),
          );
          continue;
        }
        srcMap.remove(id);
        srcRaw?.remove(id);
        moved++;
        continue;
      }
      if (srcBytes != null &&
          !importedCopyWithinQuota(
            existingBytes: usedBytes,
            existingCount: usedCount,
            replacingBytes: 0,
            replacingCount: 0,
            incomingBytes: srcBytes.length,
            maxBytes: _importedQuotaBytes,
            maxCount: _importedQuotaCount,
          )) {
        skipped.add(
          LocalFlightMoveSkip(id, LocalFlightMoveSkipReason.overQuota),
        );
        continue;
      }
      srcMap.remove(id);
      dstMap[id] = flight;
      if (srcBytes != null) {
        srcRaw?.remove(id);
        dstRaw[id] = srcBytes;
        usedBytes += srcBytes.length;
        usedCount += 1;
      }
      moved++;
    }
    return LocalFlightMoveResult(moved: moved, skipped: skipped);
  }

  Future<bool> _sameMoveBytes({
    required List<int> source,
    required List<int> destination,
  }) async {
    return await gpxSha256Hex(source) == await gpxSha256Hex(destination);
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
