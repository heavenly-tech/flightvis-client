import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../l10n/app_localizations.dart';
import '../l10n/pilot_l10n.dart';
import '../models/local_flight.dart';
import '../services/local_gpx_export.dart';
import '../services/stored_track.dart';
import '../storage/local_flight_store.dart';

/// Global rect of [context]'s render box, for the iPad share popover.
Rect? shareOriginFor(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize) return null;
  final rect = box.localToGlobal(Offset.zero) & box.size;
  if (rect.width <= 0 || rect.height <= 0) return null;
  return rect;
}

/// Snackbar copy for a finished save. Downloads text is only for a real
/// MediaStore write into Download/FlightVis.
String localFlightGpxSaveMessage(
  AppLocalizations l10n,
  GpxSaveOutcome outcome,
) {
  return switch (outcome.kind) {
    GpxSaveKind.downloads => l10n.localFlightExportSavedDownloads,
    GpxSaveKind.pickedFolder => l10n.localFlightExportSavedChosenFolder,
    GpxSaveKind.shareSheet => l10n.localFlightExportOpenedShareSheet,
    GpxSaveKind.cancelled => l10n.localFlightExportSaveCancelled,
    GpxSaveKind.interrupted => l10n.localFlightExportSaveInterrupted,
  };
}

/// True when a server-synced flight has no points on the device.
///
/// The library row can show this before the store is read again. [promptLocalFlightGpxExport]
/// still checks the stored GPX, so a file that actually has points is exported.
bool localFlightExportBlocked(LocalFlight flight) {
  if (flight.trackDeferred) return false;
  return flight.fixes.isEmpty && flightIsServerSynced(flight);
}

/// "Exportar GPX" for one library flight: share sheet, or save under
/// Download/FlightVis. A synced flight with no local track shows an explanation
/// and does not call the network — the authenticated client has no historical
/// track download.
Future<void> promptLocalFlightGpxExport({
  required BuildContext context,
  required LocalFlight flight,
  required LocalFlightStore store,
  required String storageBucket,
  GpxExporter? exporter,
}) async {
  final l10n = context.pilotL10n;
  final messenger = ScaffoldMessenger.of(context);
  final client = exporter ?? LocalGpxExport.instance;
  late final StoredTrack track;
  try {
    track = await client.loadTrack(
      flight: flight,
      store: store,
      storageBucket: storageBucket,
    );
    await track.prepareExport();
  } catch (_) {
    if (!context.mounted) return;
    messenger.showSnackBar(
      SnackBar(content: Text(l10n.localFlightExportFailed)),
    );
    return;
  }
  if (!context.mounted) return;
  if (!track.hasLocalTrack) {
    final message =
        track.serverSynced
            ? l10n.localFlightExportNoSyncedTrack
            : l10n.localFlightExportNoTrack;
    messenger.showSnackBar(SnackBar(content: Text(message)));
    return;
  }

  final choice = await showModalBottomSheet<_ExportChoice>(
    context: context,
    showDragHandle: true,
    builder: (ctx) {
      final sheetL10n = ctx.pilotL10n;
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                sheetL10n.localFlightExportGpxAction,
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
            ),
            Builder(
              builder: (shareContext) {
                return ListTile(
                  key: FlightVisTestKeys.localFlightExportShare,
                  leading: const Icon(Icons.ios_share),
                  title: Text(sheetL10n.localFlightShareAction),
                  onTap:
                      () => Navigator.pop(
                        ctx,
                        _ExportChoice('share', shareOriginFor(shareContext)),
                      ),
                );
              },
            ),
            Builder(
              builder: (saveContext) {
                return ListTile(
                  key: FlightVisTestKeys.localFlightExportSave,
                  leading: const Icon(Icons.download),
                  title: Text(sheetL10n.localFlightSaveDownloadsAction),
                  onTap:
                      () => Navigator.pop(
                        ctx,
                        _ExportChoice('save', shareOriginFor(saveContext)),
                      ),
                );
              },
            ),
          ],
        ),
      );
    },
  );
  if (choice == null || !context.mounted) return;

  try {
    if (choice.action == 'share') {
      await client.share(track, sharePositionOrigin: choice.origin);
      return;
    }
    if (choice.action == 'save') {
      final saved = await client.saveToDownloads(
        track,
        sharePositionOrigin: choice.origin,
      );
      if (!context.mounted) return;
      messenger.showSnackBar(
        SnackBar(content: Text(localFlightGpxSaveMessage(l10n, saved))),
      );
    }
  } on GpxExportNoTrack {
    if (!context.mounted) return;
    final message =
        track.serverSynced
            ? l10n.localFlightExportNoSyncedTrack
            : l10n.localFlightExportNoTrack;
    messenger.showSnackBar(SnackBar(content: Text(message)));
  } catch (_) {
    if (!context.mounted) return;
    final message =
        choice.action == 'share'
            ? l10n.localFlightExportShareFailed
            : l10n.localFlightExportFailed;
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }
}

class _ExportChoice {
  const _ExportChoice(this.action, this.origin);

  final String action;
  final Rect? origin;
}
