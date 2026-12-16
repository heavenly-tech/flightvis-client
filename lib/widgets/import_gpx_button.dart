import 'dart:io';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api/flight_vis_client.dart';
import '../ci_test_keys.dart';
import '../l10n/app_localizations.dart';
import '../l10n/pilot_l10n.dart';
import '../services/gpx_document_check.dart';
import '../services/gpx_document_picker.dart';
import '../services/gpx_flight_upload_worker.dart';
import '../services/gpx_import_limits.dart';
import '../services/gpx_import_messages.dart';
import '../services/gpx_user_import.dart';
import '../services/imported_gpx_library.dart';
import '../storage/gpx_import_idempotency_store.dart';
import '../storage/imported_gpx_quota.dart';
import '../storage/local_flight_store.dart';

/// "Importar GPX" action. Signed-out pilots save the file on this phone.
/// Signed-in pilots upload it, then see a link into the globe library.
class ImportGpxButton extends StatefulWidget {
  const ImportGpxButton({
    super.key,
    required this.signedIn,
    required this.accountId,
    required this.client,
    required this.baseUrl,
    required this.store,
    required this.picker,
    this.onRequestLogin,
    this.openLibrary,
    this.localFlights,
    this.localFlightBucket,
    this.onLocalFlightsChanged,
    this.uploadWorker,
  });

  final bool signedIn;
  final String accountId;
  final FlightVisClient client;
  final String baseUrl;
  final GpxImportIdempotencyStore store;
  final GpxDocumentPicker picker;
  final VoidCallback? onRequestLogin;

  /// Test hook. Production opens the library URL in the browser.
  final Future<void> Function(Uri uri)? openLibrary;

  /// On-device library. A 200 or 201 with a flight id is written here.
  final LocalFlightStore? localFlights;
  final String? localFlightBucket;
  final Future<void> Function()? onLocalFlightsChanged;

  /// Queues a pending copy when the import server is busy or the socket drops.
  final GpxFlightUploadWorker? uploadWorker;

  @override
  State<ImportGpxButton> createState() => _ImportGpxButtonState();
}

class _ImportGpxButtonState extends State<ImportGpxButton> {
  bool _busy = false;
  ValueNotifier<double>? _progress;

  @override
  void dispose() {
    _progress?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    return OutlinedButton.icon(
      key: FlightVisTestKeys.importGpxButton,
      onPressed: _busy ? null : _onPressed,
      icon: const Icon(Icons.file_upload_outlined),
      label: Text(l10n.importGpxButton),
    );
  }

  Future<void> _onPressed() async {
    final picked = await widget.picker.pick();
    try {
      if (!mounted) return;
      switch (picked) {
        case GpxPickCancelled():
          return;
        case GpxPickTooLarge():
          await _showMessage(
            context.pilotL10n.importGpxTooLarge(GpxImportLimits.maxMegabytes),
          );
          return;
        case GpxPickUnreadable():
          await _showMessage(context.pilotL10n.importGpxInvalid);
          return;
        case GpxPickReady(:final bytes):
          final failure = await GpxDocumentCheck.validateAwayFromUi(bytes);
          if (failure != null) {
            if (!mounted) return;
            await _showMessage(
              gpxImportMessageForCheck(context.pilotL10n, failure),
            );
            return;
          }
          if (!widget.signedIn) {
            await _saveOnDevice(bytes);
            return;
          }
          await _upload(bytes);
      }
    } finally {
      _deletePickerCache(gpxPickCacheFile(picked));
    }
  }

  void _deletePickerCache(File? cacheFile) {
    if (cacheFile == null) return;
    try {
      if (cacheFile.existsSync()) cacheFile.deleteSync();
    } catch (_) {}
  }

  Future<void> _saveOnDevice(List<int> bytes) async {
    final l10n = context.pilotL10n;
    final library = widget.localFlights;
    if (library == null) {
      await _showMessage(l10n.importGpxSaveFailed);
      return;
    }
    setState(() => _busy = true);
    try {
      final uuid = await widget.store.uuidFor(
        accountId: GpxImportIdempotencyStore.guestAccountScope,
        bytes: bytes,
      );
      final saved = await persistImportedGpx(
        store: library,
        flightId: uuid,
        flightUuid: uuid,
        bytes: bytes,
        bucket: LocalFlightStore.guestBucket,
        onDeviceOnly: true,
      );
      if (!mounted) return;
      if (saved == ImportedGpxWrite.saved) {
        await widget.onLocalFlightsChanged?.call();
      }
      if (!mounted) return;
      await _showMessage(_guestSaveMessage(l10n, saved));
    } catch (_) {
      if (!mounted) return;
      await _showMessage(l10n.importGpxSaveFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _guestSaveMessage(AppLocalizations l10n, ImportedGpxWrite saved) {
    switch (saved) {
      case ImportedGpxWrite.saved:
        return l10n.importGpxSavedOnDevice;
      case ImportedGpxWrite.overQuota:
        return l10n.importGpxGuestQuota(
          ImportedGpxQuota.maxMegabytes,
          ImportedGpxQuota.maxFlightsPerBucket,
        );
      case ImportedGpxWrite.rejected:
      case ImportedGpxWrite.unsafeId:
        return l10n.importGpxSaveFailed;
    }
  }

  Future<void> _upload(List<int> bytes) async {
    final l10n = context.pilotL10n;
    final progress = ValueNotifier<double>(0);
    _progress?.dispose();
    _progress = progress;
    var dialogOpen = true;
    setState(() => _busy = true);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder:
          (ctx) => AlertDialog(
            key: FlightVisTestKeys.importGpxProgress,
            content: ValueListenableBuilder<double>(
              valueListenable: progress,
              builder:
                  (_, value, _) => Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(l10n.importGpxUploading),
                      const SizedBox(height: 12),
                      LinearProgressIndicator(value: value <= 0 ? null : value),
                    ],
                  ),
            ),
          ),
    ).whenComplete(() => dialogOpen = false);

    final importer = GpxUserImporter(
      baseUrl: widget.baseUrl,
      accountId: widget.accountId,
      store: widget.store,
      upload:
          ({
            required List<int> gpxBytes,
            required String flightUuid,
            void Function(int sent, int total)? onUploadProgress,
          }) => widget.client.importMeFlightBytes(
            gpxBytes: gpxBytes,
            flightUuid: flightUuid,
            onUploadProgress: onUploadProgress,
          ),
    );

    late GpxUserImportResult result;
    try {
      result = await importer.importBytes(
        bytes,
        l10n,
        onUploadProgress: (sent, total) {
          if (total <= 0) return;
          progress.value = sent / total;
        },
      );
      final library = widget.localFlights;
      final flightId = result.flightId;
      final flightUuid = result.flightUuid;
      if (result.keepLocalCopy &&
          library != null &&
          flightId != null &&
          flightUuid != null) {
        try {
          final saved = await persistImportedGpx(
            store: library,
            flightId: flightId,
            flightUuid: flightUuid,
            bytes: bytes,
            bucket: widget.localFlightBucket,
          );
          final note = importLocalCopyMessage(l10n, saved);
          if (note.isEmpty) {
            await widget.onLocalFlightsChanged?.call();
          } else {
            result = result.withMessage('${result.message} $note');
          }
        } catch (_) {
          // The account already has the flight. A disk failure must not crash.
          result = result.withMessage(
            '${result.message} ${l10n.importGpxLocalSaveFailed}',
          );
        }
      }
      final deferredUuid = result.flightUuid;
      if (result.deferUpload && library != null && deferredUuid != null) {
        final bucket = widget.localFlightBucket;
        if (bucket != null) {
          try {
            final saved = await persistImportedGpx(
              store: library,
              flightId: deferredUuid,
              flightUuid: deferredUuid,
              bytes: bytes,
              bucket: bucket,
              awaitingUpload: true,
            );
            if (saved == ImportedGpxWrite.saved) {
              final stored = await library.getFlight(
                deferredUuid,
                bucket: bucket,
              );
              final worker = widget.uploadWorker;
              if (stored != null && worker != null) {
                await worker.enqueueAfterLocalSave(stored, bucket);
              }
              await widget.onLocalFlightsChanged?.call();
            }
          } catch (_) {
            // The busy message still stands. A disk failure must not crash.
          }
        }
      }
    } finally {
      if (dialogOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    await _showResult(result);
  }

  Future<void> _showResult(GpxUserImportResult result) {
    final l10n = context.pilotL10n;
    return showDialog<void>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            key: FlightVisTestKeys.importGpxResult,
            content: Text(result.message),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(l10n.okButton),
              ),
              if (result.libraryUri != null)
                FilledButton(
                  key: FlightVisTestKeys.importGpxOpenLibrary,
                  onPressed: () async {
                    Navigator.pop(ctx);
                    await _openLibrary(result.libraryUri!);
                  },
                  child: Text(l10n.importGpxOpenLibrary),
                ),
            ],
          ),
    );
  }

  Future<void> _showMessage(String message) {
    return showDialog<void>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            key: FlightVisTestKeys.importGpxResult,
            content: Text(message),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(context.pilotL10n.okButton),
              ),
            ],
          ),
    );
  }

  Future<void> _openLibrary(Uri uri) async {
    final opener = widget.openLibrary;
    if (opener != null) {
      await opener(uri);
      return;
    }
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && mounted) {
      await _showMessage(context.pilotL10n.importGpxOpenFailed);
    }
  }
}
