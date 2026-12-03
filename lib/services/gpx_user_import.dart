import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../api/flight_vis_client.dart';
import '../l10n/app_localizations.dart';
import '../models/import_flight_result.dart';
import '../storage/gpx_import_idempotency_store.dart';
import 'gpx_document_check.dart';
import 'gpx_import_messages.dart';
import 'gpx_library_link.dart';

typedef GpxBytesUpload =
    Future<ImportFlightResult> Function({
      required List<int> gpxBytes,
      required String flightUuid,
      void Function(int sent, int total)? onUploadProgress,
    });

/// Outcome of a user-picked GPX upload.
class GpxUserImportResult {
  const GpxUserImportResult._({
    required this.success,
    required this.alreadyImported,
    required this.message,
    this.libraryUri,
    this.flightId,
    this.flightUuid,
    this.keepLocalCopy = false,
  });

  final bool success;

  /// True for an idempotent retry (`200 created: false`) or a 409 the server
  /// describes as an existing import.
  final bool alreadyImported;
  final String message;

  /// Set on success. Points at `/{flightId}` when the response includes a
  /// library slug, otherwise the globe root (library list).
  final Uri? libraryUri;

  /// Server flight id from a 200 or 201 body. Null on errors and on 409.
  final String? flightId;

  /// `X-Flight-Uuid` sent with a 200 or 201. Null when nothing should be stored.
  final String? flightUuid;

  /// True only for HTTP 200 or 201 that include [flightId].
  final bool keepLocalCopy;

  bool get opensSpecificFlight {
    final uri = libraryUri;
    if (uri == null) return false;
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    return segs.length == 1;
  }
}

/// Uploads one GPX document with a stable UUID v4 for the file bytes.
class GpxUserImporter {
  GpxUserImporter({
    required this.baseUrl,
    required this.accountId,
    required this.store,
    required this.upload,
  });

  final String baseUrl;
  final String accountId;
  final GpxImportIdempotencyStore store;
  final GpxBytesUpload upload;

  Future<GpxUserImportResult> importBytes(
    List<int> bytes,
    AppLocalizations l10n, {
    void Function(int sent, int total)? onUploadProgress,
  }) async {
    final failure = GpxDocumentCheck.validate(bytes);
    if (failure != null) {
      return GpxUserImportResult._(
        success: false,
        alreadyImported: false,
        message: gpxImportMessageForCheck(l10n, failure),
      );
    }
    try {
      final uuid = await store.uuidFor(accountId: accountId, bytes: bytes);
      final result = await upload(
        gpxBytes: bytes,
        flightUuid: uuid,
        onUploadProgress: onUploadProgress,
      );
      final flightId =
          result.flightId.trim().isEmpty ? null : result.flightId.trim();
      final already = !result.created;
      return GpxUserImportResult._(
        success: true,
        alreadyImported: already,
        message:
            already ? l10n.importGpxAlreadyImported : l10n.importGpxSuccess,
        libraryUri: gpxLibraryUri(baseUrl: baseUrl, flightId: flightId),
        flightId: flightId,
        flightUuid: uuid,
        keepLocalCopy: flightId != null,
      );
    } on FlightVisException catch (error) {
      if (error.statusCode == 409) {
        return GpxUserImportResult._(
          success: true,
          alreadyImported: true,
          message: l10n.importGpxAlreadyImported,
          libraryUri: gpxLibraryUri(
            baseUrl: baseUrl,
            flightId: flightIdFromImportBody(error.body),
          ),
        );
      }
      return GpxUserImportResult._(
        success: false,
        alreadyImported: false,
        message: gpxImportMessageForStatus(l10n, error.statusCode),
      );
    } on SocketException {
      return _network(l10n);
    } on http.ClientException {
      return _network(l10n);
    } on HandshakeException {
      return _network(l10n);
    } on TimeoutException {
      return _network(l10n);
    } catch (_) {
      return GpxUserImportResult._(
        success: false,
        alreadyImported: false,
        message: l10n.importGpxFailed,
      );
    }
  }

  GpxUserImportResult _network(AppLocalizations l10n) {
    return GpxUserImportResult._(
      success: false,
      alreadyImported: false,
      message: gpxImportMessageForStatus(l10n, null, network: true),
    );
  }
}

/// Reads a flight id from an import error body when the server includes one.
String? flightIdFromImportBody(Map<String, dynamic>? body) {
  if (body == null) return null;
  for (final key in const ['flightId', 'flight_id', 'slug', 'id']) {
    final value = body[key];
    if (value is String && value.trim().isNotEmpty) return value.trim();
  }
  return null;
}
