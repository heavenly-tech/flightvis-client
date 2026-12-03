import 'package:file_picker/file_picker.dart';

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
      return await readBoundedGpxStream(
        file.readAsByteStream(),
        declaredSize: knownLength,
      );
    } catch (_) {
      return const GpxPickUnreadable();
    }
  }
}
