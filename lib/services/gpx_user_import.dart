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
    this.deferUpload = false,
  });

  final bool success;

  /// True for an idempotent retry (`200 created: false`).
  final bool alreadyImported;
  final String message;

  /// Set on success. Points at `/{flightId}` when the response includes a
  /// library slug, otherwise the globe root (library list).
  final Uri? libraryUri;

  /// Server flight id from a 200 or 201 body. Null on errors, including 409.
  final String? flightId;

  /// `X-Flight-Uuid` sent with a 200 or 201. Null when nothing should be stored.
  final String? flightUuid;

  /// True only for HTTP 200 or 201 that include [flightId].
  final bool keepLocalCopy;

  /// The server was busy or the connection dropped after a UUID was chosen.
  ///
  /// The bytes stay on the device as a pending flight and the same
  /// [flightUuid] is the upload idempotency key. A 409 does not set this.
  final bool deferUpload;

  GpxUserImportResult withMessage(String message) {
    return GpxUserImportResult._(
      success: success,
      alreadyImported: alreadyImported,
      message: message,
      libraryUri: libraryUri,
      flightId: flightId,
      flightUuid: flightUuid,
      keepLocalCopy: keepLocalCopy,
      deferUpload: deferUpload,
    );
  }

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
    final failure = await GpxDocumentCheck.validateAwayFromUi(bytes);
    if (failure != null) {
      return GpxUserImportResult._(
        success: false,
        alreadyImported: false,
        message: gpxImportMessageForCheck(l10n, failure),
      );
    }
    String? uuid;
    try {
      uuid = await store.uuidFor(accountId: accountId, bytes: bytes);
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
        try {
          await store.drop(accountId: accountId, bytes: bytes);
        } catch (_) {}
        return GpxUserImportResult._(
          success: false,
          alreadyImported: false,
          message: gpxImportMessageForStatus(l10n, 409),
        );
      }
      final busyKey = uuid;
      if ((error.statusCode == 429 || error.statusCode == 503) &&
          busyKey != null) {
        return _defer(l10n, busyKey);
      }
      return GpxUserImportResult._(
        success: false,
        alreadyImported: false,
        message: gpxImportMessageForStatus(l10n, error.statusCode),
      );
    } on SocketException {
      final busyKey = uuid;
      if (busyKey != null) return _defer(l10n, busyKey);
      return _network(l10n);
    } on http.ClientException {
      final busyKey = uuid;
      if (busyKey != null) return _defer(l10n, busyKey);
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

  GpxUserImportResult _defer(AppLocalizations l10n, String flightUuid) {
    return GpxUserImportResult._(
      success: false,
      alreadyImported: false,
      message: l10n.importGpxServerBusy,
      flightUuid: flightUuid,
      deferUpload: true,
    );
  }

  GpxUserImportResult _network(AppLocalizations l10n) {
    return GpxUserImportResult._(
      success: false,
      alreadyImported: false,
      message: gpxImportMessageForStatus(l10n, null, network: true),
    );
  }
}
