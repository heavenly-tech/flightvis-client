import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../models/local_flight.dart';
import '../services/local_gpx_export.dart';
import '../services/stored_track.dart';
import '../storage/local_flight_store.dart';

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
  } catch (_) {
    if (!context.mounted) return;
    messenger.showSnackBar(
      SnackBar(content: Text(l10n.localFlightExportFailed)),
    );
    return;
  }
  if (!context.mounted) return;
  if (!track.hasLocalTrack) {
    final message = track.serverSynced
        ? l10n.localFlightExportNoSyncedTrack
        : l10n.localFlightExportNoTrack;
    messenger.showSnackBar(SnackBar(content: Text(message)));
    return;
  }

  final choice = await showModalBottomSheet<String>(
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
            ListTile(
              key: FlightVisTestKeys.localFlightExportShare,
              leading: const Icon(Icons.ios_share),
              title: Text(sheetL10n.localFlightShareAction),
              onTap: () => Navigator.pop(ctx, 'share'),
            ),
            ListTile(
              key: FlightVisTestKeys.localFlightExportSave,
              leading: const Icon(Icons.download),
              title: Text(sheetL10n.localFlightSaveDownloadsAction),
              onTap: () => Navigator.pop(ctx, 'save'),
            ),
          ],
        ),
      );
    },
  );
  if (choice == null || !context.mounted) return;

  try {
    if (choice == 'share') {
      await client.share(track);
      return;
    }
    if (choice == 'save') {
      final saved = await client.saveToDownloads(track);
      if (saved == null || !context.mounted) return;
      messenger.showSnackBar(
        SnackBar(content: Text(l10n.localFlightExportSavedDownloads)),
      );
    }
  } on GpxExportNoTrack {
    if (!context.mounted) return;
    final message = track.serverSynced
        ? l10n.localFlightExportNoSyncedTrack
        : l10n.localFlightExportNoTrack;
    messenger.showSnackBar(SnackBar(content: Text(message)));
  } catch (_) {
    if (!context.mounted) return;
    final message = choice == 'share'
        ? l10n.localFlightExportShareFailed
        : l10n.localFlightExportFailed;
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }
}
