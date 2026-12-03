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

/// Thrown when share or save is asked for a flight with no local track.
class GpxExportNoTrack implements Exception {
  const GpxExportNoTrack();
}

typedef GpxFileShare = Future<void> Function(
  XFile file, {
  required String subject,
});

/// Loads a [StoredTrack] and shares it or saves it to Downloads.
abstract class GpxExporter {
  Future<StoredTrack> loadTrack({
    required LocalFlight flight,
    required LocalFlightStore store,
    required String storageBucket,
  });

  Future<void> share(StoredTrack track);

  /// Display name that was written, or null when the user cancels SAF.
  Future<String?> saveToDownloads(StoredTrack track);
}

/// Default exporter: on-disk GPX when the store has one, otherwise a
/// re-serialization. Share uses a temp file that is deleted after the sheet
/// finishes. Save asks the platform channel for names already in
/// [gpxDownloadsRelativePath], then writes a non-colliding file.
class LocalGpxExport implements GpxExporter {
  LocalGpxExport({
    MethodChannel? channel,
    Future<Directory> Function()? tempDirectory,
    GpxFileShare? shareFile,
    DateTime Function(int epochMs)? localTime,
  })  : _channel = channel ?? const MethodChannel(gpxExportChannelName),
        _tempDirectory = tempDirectory ?? getTemporaryDirectory,
        _shareFile = shareFile ?? _defaultShare,
        _localTime = localTime;

  static final LocalGpxExport instance = LocalGpxExport();

  final MethodChannel _channel;
  final Future<Directory> Function() _tempDirectory;
  final GpxFileShare _shareFile;
  final DateTime Function(int epochMs)? _localTime;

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
  Future<void> share(StoredTrack track) async {
    final xml = _xmlOrThrow(track);
    final fileName = _fileName(track);
    final dir = await _tempDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    try {
      await file.writeAsString(xml, flush: true);
      await _shareFile(
        XFile(
          file.path,
          mimeType: 'application/gpx+xml',
          name: fileName,
        ),
        subject: fileName,
      );
    } finally {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  @override
  Future<String?> saveToDownloads(StoredTrack track) async {
    final xml = _xmlOrThrow(track);
    final fileName = _fileName(track);
    try {
      final existing = await _existingDownloadNames();
      final unique = GpxFlightCodec.uniqueExportFileName(fileName, existing);
      final saved = await _channel.invokeMethod<String>('saveGpxToDownloads', {
        'fileName': unique,
        'gpxXml': xml,
        'relativePath': gpxDownloadsRelativePath,
      });
      if (saved == null || saved.isEmpty) return unique;
      return saved;
    } on MissingPluginException {
      await share(track);
      return fileName;
    } on PlatformException catch (error) {
      if (error.code == 'cancelled') return null;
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

Future<void> _defaultShare(XFile file, {required String subject}) {
  return SharePlus.instance.share(
    ShareParams(
      files: [file],
      subject: subject,
      title: subject,
    ),
  );
}
