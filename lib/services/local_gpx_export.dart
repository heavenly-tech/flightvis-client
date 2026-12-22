import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/local_flight.dart';
import '../storage/gpx_flight_codec.dart';
import '../storage/local_flight_store.dart';
import 'stored_track.dart';

/// Android channel. MediaStore (API 29+) writes `Download/FlightVis`; older
/// platforms and a failed MediaStore insert fall back to the system document
/// picker (SAF). No storage permission is requested.
const String gpxExportChannelName = 'cl.heavenly.flightvis/gpx_export';

/// Relative path under the primary shared storage root. MediaStore wants
/// `Download/…` (not `Downloads`).
const String gpxDownloadsRelativePath = 'Download/FlightVis';

/// Subdirectory of the app temp dir for GPX files handed to the share sheet.
const String gpxExportTempFolderName = 'flightvis-gpx-export';

/// Cache folder share_plus copies into. The copy stays until it is older
/// than [gpxSharedFileSafeAge], then the next export or a cold start removes it.
const String gpxSharePlusCacheFolderName = 'share_plus';

/// How long a shared GPX must stay readable after the chooser returns.
///
/// The target app can open the content URI after [SharePlus] returns. Files
/// younger than this are left in place.
const Duration gpxSharedFileSafeAge = Duration(hours: 1);

/// Platform error when a document-picker URI is not a foreign `content://` URI.
const String gpxSaveRejectedUriCode = 'rejected_uri';

/// Thrown when share or save is asked for a flight with no local track.
class GpxExportNoTrack implements Exception {
  const GpxExportNoTrack();
}

/// Where a save attempt actually put the file.
enum GpxSaveKind {
  /// MediaStore insert into Download/FlightVis succeeded.
  downloads,

  /// The pilot picked a folder in the system document UI (SAF).
  pickedFolder,

  /// No Downloads writer on this platform; the share sheet was opened instead.
  shareSheet,

  /// The pilot dismissed the document picker.
  cancelled,

  /// The activity was recreated and the document-picker result never arrived.
  interrupted,
}

class GpxSaveOutcome {
  const GpxSaveOutcome(this.kind, {this.fileName});

  final GpxSaveKind kind;
  final String? fileName;

  bool get wroteFile =>
      kind == GpxSaveKind.downloads ||
      kind == GpxSaveKind.pickedFolder ||
      kind == GpxSaveKind.shareSheet;
}

typedef GpxFileShare =
    Future<void> Function(
      XFile file, {
      required String subject,
      Rect? sharePositionOrigin,
    });

/// Loads a [StoredTrack] and shares it or saves it to Downloads.
abstract class GpxExporter {
  Future<StoredTrack> loadTrack({
    required LocalFlight flight,
    required LocalFlightStore store,
    required String storageBucket,
  });

  Future<void> share(StoredTrack track, {Rect? sharePositionOrigin});

  /// Where the file went. [GpxSaveKind.downloads] is only a MediaStore write
  /// into Download/FlightVis.
  Future<GpxSaveOutcome> saveToDownloads(
    StoredTrack track, {
    Rect? sharePositionOrigin,
  });
}

/// Parses a platform save payload. A bare file name is a Downloads write from
/// an older channel reply.
GpxSaveOutcome? gpxSaveOutcomeFromChannel(dynamic raw) {
  if (raw == null) return null;
  if (raw is String) {
    if (raw.isEmpty) return const GpxSaveOutcome(GpxSaveKind.cancelled);
    return GpxSaveOutcome(GpxSaveKind.downloads, fileName: raw);
  }
  if (raw is! Map) return null;
  final location = raw['location']?.toString();
  final name = raw['fileName']?.toString();
  final fileName = (name == null || name.isEmpty) ? null : name;
  return switch (location) {
    'downloads' => GpxSaveOutcome(GpxSaveKind.downloads, fileName: fileName),
    'picked' => GpxSaveOutcome(GpxSaveKind.pickedFolder, fileName: fileName),
    'share' => GpxSaveOutcome(GpxSaveKind.shareSheet, fileName: fileName),
    'cancelled' => const GpxSaveOutcome(GpxSaveKind.cancelled),
    'lost' => const GpxSaveOutcome(GpxSaveKind.interrupted),
    _ => null,
  };
}

/// Default exporter: on-disk GPX when the store has one, otherwise a
/// re-serialization. Share writes a temp file and leaves it, plus the
/// share_plus copy, until [gpxSharedFileSafeAge] has passed. The next export
/// and a cold start remove only those stale files. Save asks the platform
/// channel for names already in [gpxDownloadsRelativePath], then writes a
/// non-colliding file.
class LocalGpxExport implements GpxExporter {
  LocalGpxExport({
    MethodChannel? channel,
    Future<Directory> Function()? tempDirectory,
    GpxFileShare? shareFile,
    DateTime Function(int epochMs)? localTime,
  }) : _channel = channel ?? const MethodChannel(gpxExportChannelName),
       _tempDirectory = tempDirectory ?? getTemporaryDirectory,
       _shareFile = shareFile ?? _defaultShare,
       _localTime = localTime;

  static final LocalGpxExport instance = LocalGpxExport();

  final MethodChannel _channel;
  final Future<Directory> Function() _tempDirectory;
  final GpxFileShare _shareFile;
  final DateTime Function(int epochMs)? _localTime;

  /// Deletes export temp files and share_plus GPX copies older than
  /// [gpxSharedFileSafeAge]. A share that just returned is still readable.
  ///
  /// [olderThan] of [Duration.zero] deletes every export temp file and every
  /// share-cache GPX, including files whose mtime is now or in the future.
  /// Logout uses that so a shared track does not stay in the cache.
  static Future<void> sweepStaleExportFiles({
    Future<Directory> Function()? tempDirectory,
    Duration? olderThan,
    DateTime Function()? now,
  }) async {
    final dir = await (tempDirectory ?? getTemporaryDirectory)();
    final clock = now ?? DateTime.now;
    final deleteAll = olderThan == Duration.zero;
    final cutoff = clock().subtract(olderThan ?? gpxSharedFileSafeAge);
    await _deleteStaleChildren(
      Directory(_child(dir, gpxExportTempFolderName)),
      cutoff,
      ignoreAge: deleteAll,
    );
    await _deleteStaleChildren(
      Directory(_child(dir, gpxSharePlusCacheFolderName)),
      cutoff,
      gpxOnly: true,
      ignoreAge: deleteAll,
    );
  }

  /// Deletes the SAF payload in app files. Logout, cancel, and a failed save
  /// call this so the track does not stay in `filesDir`.
  static Future<void> clearPendingSave({MethodChannel? channel}) async {
    final messenger = channel ?? const MethodChannel(gpxExportChannelName);
    try {
      // A test binding with no handler never answers. Logout must still finish.
      await messenger
          .invokeMethod<void>('clearPendingGpxSave')
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  /// Outcome stashed by Android when the activity was recreated and the
  /// original method-channel reply could not be completed. Null when there
  /// is nothing pending.
  static Future<GpxSaveOutcome?> consumePendingSave({
    MethodChannel? channel,
  }) async {
    final messenger = channel ?? const MethodChannel(gpxExportChannelName);
    try {
      final raw = await messenger.invokeMethod<dynamic>(
        'consumePendingGpxSave',
      );
      return gpxSaveOutcomeFromChannel(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<StoredTrack> loadTrack({
    required LocalFlight flight,
    required LocalFlightStore store,
    required String storageBucket,
  }) async {
    final stored = await store.readGpxXml(flight.id, bucket: storageBucket);
    final imported = await store.isImportedCopy(
      flight.id,
      bucket: storageBucket,
    );
    return StoredTrack.fromFlight(
      flight,
      originalGpxXml: imported ? stored : null,
      storedGpxXml: stored,
    );
  }

  @override
  Future<void> share(StoredTrack track, {Rect? sharePositionOrigin}) async {
    await track.prepareExport();
    final xml = _xmlOrThrow(track);
    final fileName = _fileName(track);
    final dir = await _tempDirectory();
    await LocalGpxExport.sweepStaleExportFiles(tempDirectory: () async => dir);
    final exportDir = Directory(_child(dir, gpxExportTempFolderName));
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final stampDir = Directory(_child(exportDir, '$stamp'));
    await stampDir.create(recursive: true);
    final file = File(_child(stampDir, fileName));
    await file.writeAsString(xml, flush: true);
    await _shareFile(
      XFile(file.path, mimeType: 'application/gpx+xml', name: fileName),
      subject: fileName,
      sharePositionOrigin: sharePositionOrigin,
    );
  }

  @override
  Future<GpxSaveOutcome> saveToDownloads(
    StoredTrack track, {
    Rect? sharePositionOrigin,
  }) async {
    await track.prepareExport();
    final xml = _xmlOrThrow(track);
    final fileName = _fileName(track);
    try {
      final dir = await _tempDirectory();
      await LocalGpxExport.sweepStaleExportFiles(
        tempDirectory: () async => dir,
      );
    } catch (_) {}
    try {
      final existing = await _existingDownloadNames();
      final unique = GpxFlightCodec.uniqueExportFileName(fileName, existing);
      final saved = await _channel.invokeMethod<dynamic>('saveGpxToDownloads', {
        'fileName': unique,
        'gpxXml': xml,
        'relativePath': gpxDownloadsRelativePath,
      });
      return gpxSaveOutcomeFromChannel(saved) ??
          GpxSaveOutcome(GpxSaveKind.downloads, fileName: unique);
    } on MissingPluginException {
      await share(track, sharePositionOrigin: sharePositionOrigin);
      return GpxSaveOutcome(GpxSaveKind.shareSheet, fileName: fileName);
    } on PlatformException catch (error) {
      await clearPendingSave(channel: _channel);
      if (error.code == 'cancelled') {
        return const GpxSaveOutcome(GpxSaveKind.cancelled);
      }
      if (error.code == 'lost') {
        return const GpxSaveOutcome(GpxSaveKind.interrupted);
      }
      rethrow;
    }
  }

  String _fileName(StoredTrack track) {
    return GpxFlightCodec.exportFileNameFor(
      startedAtMs: track.startedAtMs,
      callsignOrRegistration: track.callsignOrRegistration,
      localTime: _localTime,
    );
  }

  String _xmlOrThrow(StoredTrack track) {
    final xml = track.bytesForExport();
    if (xml == null) throw const GpxExportNoTrack();
    return xml;
  }

  Future<List<String>> _existingDownloadNames() async {
    final raw = await _channel.invokeMethod<dynamic>('listDownloadFileNames', {
      'relativePath': gpxDownloadsRelativePath,
    });
    if (raw is! List) return const [];
    return [for (final item in raw) item.toString()];
  }
}

Future<void> _defaultShare(
  XFile file, {
  required String subject,
  Rect? sharePositionOrigin,
}) {
  return SharePlus.instance.share(
    ShareParams(
      files: [file],
      subject: subject,
      title: subject,
      sharePositionOrigin: sharePositionOrigin,
    ),
  );
}

String _child(Directory parent, String name) =>
    '${parent.path}${Platform.pathSeparator}$name';

Future<void> _deleteStaleChildren(
  Directory dir,
  DateTime cutoff, {
  bool gpxOnly = false,
  bool ignoreAge = false,
}) async {
  if (!await dir.exists()) return;
  await for (final entity in dir.list(followLinks: false)) {
    if (entity is Directory) {
      await _deleteStaleChildren(
        entity,
        cutoff,
        gpxOnly: gpxOnly,
        ignoreAge: ignoreAge,
      );
      try {
        if (await entity.list(followLinks: false).isEmpty) {
          await entity.delete();
        }
      } catch (_) {}
      continue;
    }
    if (entity is! File) continue;
    final name = entity.path.split(Platform.pathSeparator).last.toLowerCase();
    if (gpxOnly && !name.endsWith('.gpx')) continue;
    try {
      if (!ignoreAge) {
        final modified = await entity.lastModified();
        if (!modified.isBefore(cutoff)) continue;
      }
      await entity.delete();
    } catch (_) {}
  }
}
