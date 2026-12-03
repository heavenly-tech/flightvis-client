import 'dart:io';
import 'dart:typed_data';

import 'gpx_import_limits.dart';

/// Result of asking the system document picker for a GPX file.
sealed class GpxPickOutcome {
  const GpxPickOutcome();
}

class GpxPickCancelled extends GpxPickOutcome {
  const GpxPickCancelled();
}

class GpxPickTooLarge extends GpxPickOutcome {
  const GpxPickTooLarge({this.cacheFile});

  /// Picker temp file under the app cache. Deleted by the caller.
  final File? cacheFile;
}

class GpxPickUnreadable extends GpxPickOutcome {
  const GpxPickUnreadable({this.cacheFile});

  /// Picker temp file under the app cache. Deleted by the caller.
  final File? cacheFile;
}

class GpxPickReady extends GpxPickOutcome {
  const GpxPickReady(this.bytes, {this.cacheFile});
  final Uint8List bytes;

  /// Picker temp file under the app cache, deleted after the import attempt.
  final File? cacheFile;
}

/// Reads a picker stream without exceeding [GpxImportLimits.maxBytes].
Future<GpxPickOutcome> readBoundedGpxStream(
  Stream<List<int>> stream, {
  int? declaredSize,
}) async {
  if (declaredSize != null && declaredSize > GpxImportLimits.maxBytes) {
    return const GpxPickTooLarge();
  }
  final builder = BytesBuilder(copy: false);
  var total = 0;
  try {
    await for (final chunk in stream) {
      total += chunk.length;
      if (total > GpxImportLimits.maxBytes) {
        return const GpxPickTooLarge();
      }
      builder.add(chunk);
    }
  } catch (_) {
    return const GpxPickUnreadable();
  }
  if (total == 0) return const GpxPickUnreadable();
  return GpxPickReady(builder.takeBytes());
}

abstract class GpxDocumentPicker {
  const GpxDocumentPicker();

  Future<GpxPickOutcome> pick();
}

/// Cache file the system picker left behind, for every outcome that has one.
File? gpxPickCacheFile(GpxPickOutcome outcome) {
  return switch (outcome) {
    GpxPickReady(:final cacheFile) => cacheFile,
    GpxPickTooLarge(:final cacheFile) => cacheFile,
    GpxPickUnreadable(:final cacheFile) => cacheFile,
    GpxPickCancelled() => null,
  };
}

/// Attaches [cache] to a read result so TooLarge and Unreadable can delete it.
GpxPickOutcome gpxPickWithCache(GpxPickOutcome outcome, File? cache) {
  if (cache == null) return outcome;
  return switch (outcome) {
    GpxPickReady(:final bytes) => GpxPickReady(bytes, cacheFile: cache),
    GpxPickTooLarge() => GpxPickTooLarge(cacheFile: cache),
    GpxPickUnreadable() => GpxPickUnreadable(cacheFile: cache),
    GpxPickCancelled() => const GpxPickCancelled(),
  };
}
