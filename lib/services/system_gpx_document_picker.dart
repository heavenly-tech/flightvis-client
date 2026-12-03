import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';

import 'gpx_document_picker.dart';
import 'gpx_import_limits.dart';

/// System document picker (Android `ACTION_OPEN_DOCUMENT` via file_picker).
///
/// Requests no storage permission. `*.gpx` has no Android MIME mapping, so the
/// picker falls back to all openable documents, which includes
/// `application/gpx+xml` and `application/octet-stream`. The bytes are read
/// with [PlatformFile.readAsByteStream] and rejected unless they are GPX.
/// File paths and names are not logged.
class SystemGpxDocumentPicker extends GpxDocumentPicker {
  const SystemGpxDocumentPicker();

  @override
  Future<GpxPickOutcome> pick() async {
    final PlatformFile? file;
    try {
      file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: const ['gpx'],
      );
    } catch (_) {
      return const GpxPickUnreadable();
    }
    if (file == null) return const GpxPickCancelled();
    int? knownLength;
    try {
      knownLength = file.lengthSync();
    } catch (_) {
      knownLength = null;
    }
    if (knownLength != null && knownLength > GpxImportLimits.maxBytes) {
      return const GpxPickTooLarge();
    }
    try {
      final outcome = await readBoundedGpxStream(
        file.readAsByteStream(),
        declaredSize: knownLength,
      );
      if (outcome is! GpxPickReady) return outcome;
      final cache = await _appCacheCopy(file.path);
      if (cache == null) return outcome;
      return GpxPickReady(outcome.bytes, cacheFile: cache);
    } catch (_) {
      return const GpxPickUnreadable();
    }
  }
}

/// The system picker sometimes leaves a copy under the app cache. Only that
/// copy is eligible for deletion. A user-chosen document path is never one.
Future<File?> _appCacheCopy(String? path) async {
  if (path == null || path.isEmpty) return null;
  try {
    final file = File(path);
    final temp = await getTemporaryDirectory();
    final cache = await getApplicationCacheDirectory();
    final absolute = file.absolute.path;
    bool under(Directory dir) {
      final root = dir.absolute.path;
      return absolute == root ||
          absolute.startsWith('$root${Platform.pathSeparator}');
    }

    if (under(temp) || under(cache)) return file;
  } catch (_) {}
  return null;
}
