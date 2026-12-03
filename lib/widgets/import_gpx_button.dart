import 'dart:io';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api/flight_vis_client.dart';
import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../services/gpx_document_check.dart';
import '../services/gpx_document_picker.dart';
import '../services/gpx_import_limits.dart';
import '../services/gpx_import_messages.dart';
import '../services/gpx_user_import.dart';
import '../services/imported_gpx_library.dart';
import '../storage/gpx_import_idempotency_store.dart';
import '../storage/local_flight_store.dart';

/// "Importar GPX" action. Guests are sent to sign-in; signed-in pilots pick a
/// file, see upload progress, then a link into the globe library.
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
    if (gpxImportRequiresSignIn(signedIn: widget.signedIn)) {
      await _promptSignIn();
      return;
    }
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

  Future<void> _promptSignIn() async {
    final l10n = context.pilotL10n;
    final go = await showDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            key: FlightVisTestKeys.importGpxGuestDialog,
            content: Text(l10n.importGpxGuestPrompt),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l10n.cancelButton),
              ),
              FilledButton(
                key: FlightVisTestKeys.importGpxGuestSignIn,
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(l10n.pilotSignInButton),
              ),
            ],
          ),
    );
    if (go == true) widget.onRequestLogin?.call();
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
