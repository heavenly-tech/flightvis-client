import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../map/flight_replay_track.dart';
import '../map/globe_bridge.dart';
import '../map/live_trails_source.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../services/gpx_document_picker.dart';
import '../services/gpx_flight_upload_worker.dart';
import '../services/local_gpx_export.dart';
import '../services/system_gpx_document_picker.dart';
import '../storage/gpx_import_idempotency_store.dart';
import '../widgets/import_gpx_button.dart';
import '../util/local_flight_sync_labels.dart';
import '../services/app_repository.dart';
import '../storage/local_flight_migration.dart';
import '../storage/local_flight_store.dart';
import '../widgets/globe_view.dart';
import '../widgets/gpx_export_sheet.dart';
import '../widgets/tracking_map_card.dart';
import 'flight_replay_screen.dart';

/// Displays flights recorded locally on the device for [accountBucket] only,
/// lets the pilot view any saved track statically on the map (own trail only),
/// delete individual flights with confirmation, and (when signed in) handle:
/// - the one-time adopt-or-delete choice for migrated pre-#11 legacy flights
///   (visible only to the first signed-in account / claimant, never to guests),
/// - moving unacknowledged guest-recorded flights into the signed-in account
///   or persistently leaving them on the phone.
class LocalFlightsListScreen extends StatefulWidget {
  const LocalFlightsListScreen({
    super.key,
    required this.repo,
    required this.store,
    this.accountBucket = LocalFlightStore.guestBucket,
    this.tileProvider,
    this.gpxUploadWorker,
    this.gpxExporter,
    this.accountId,
    this.onRequestLogin,
    this.gpxPicker,
    this.gpxIdempotencyStore,
    this.activeAccountBucket,
    this.openImportedLibrary,
    this.replayGlobeControllerFactory,
    this.replayIsOnline,
    this.globeThrottleInterval = globeBridgeThrottleInterval,
  });

  final AppRepository repo;
  final LocalFlightStore store;
  final String accountBucket;
  final TileProvider? tileProvider;
  final GpxFlightUploadWorker? gpxUploadWorker;
  final GpxExporter? gpxExporter;

  /// Account id used as the idempotency scope. Falls back to [accountBucket].
  final String? accountId;
  final VoidCallback? onRequestLogin;
  final GpxDocumentPicker? gpxPicker;
  final GpxImportIdempotencyStore? gpxIdempotencyStore;

  /// Live signed-in bucket. Guest adoption reads this before every upload.
  final String? Function()? activeAccountBucket;
  final Future<void> Function(Uri uri)? openImportedLibrary;

  /// Test hook: 3D replay uses this WebView instead of a platform view.
  final GlobeViewControllerFactory? replayGlobeControllerFactory;

  /// Test hook: skips the embed-host lookup when replaying.
  final Future<bool> Function()? replayIsOnline;

  /// Outbound 3D bridge interval. Production uses the 1 s bridge default.
  /// Tests inject [Duration.zero] here; the screen never hard-codes zero.
  final Duration globeThrottleInterval;

  @override
  State<LocalFlightsListScreen> createState() => _LocalFlightsListScreenState();
}

class _LocalFlightsListScreenState extends State<LocalFlightsListScreen> {
  List<LocalFlight> _flights = const [];
  int _legacyCount = 0;
  Set<String> _unacknowledgedGuestIds = const {};
  bool _busy = false;
  bool _loading = true;
  bool _openingFlight = false;

  bool get _isSignedInBucket =>
      !LocalFlightStore.isReservedBucket(widget.accountBucket) &&
      LocalFlightStore.sanitizeBucket(widget.accountBucket) !=
          LocalFlightStore.guestBucket;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant LocalFlightsListScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accountBucket != widget.accountBucket ||
        oldWidget.store != widget.store) {
      _load();
    }
  }

  Future<void> _retryCloudSync(LocalFlight flight) async {
    if (_busy || widget.gpxUploadWorker == null) return;
    if (flight.cloudUploadPermanentFailure) return;
    var updated = flight;
    if (flight.lastUploadRejectReason == 'invalid_tail') {
      final edited = await _showEditTailForRetry(flight);
      if (edited == null) return;
      final sanitized = LocalFlight.sanitizeTail(edited);
      if (sanitized == null) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.pilotL10n.errorInvalidTail)),
        );
        return;
      }
      updated = flight.copyWith(
        tail: sanitized,
        clearLastUploadRejectReason: true,
      );
      await widget.store.updateFlightStatus(
        updated,
        bucket: widget.accountBucket,
      );
    }
    setState(() => _busy = true);
    try {
      await widget.gpxUploadWorker!.retryFlight(updated, widget.accountBucket);
      await _load();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _showEditTailForRetry(LocalFlight flight) {
    final l10n = context.pilotL10n;
    final controller = TextEditingController(text: flight.tail ?? '');
    return showDialog<String>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: Text(l10n.localFlightSyncRetry),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(l10n.errorInvalidTail),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  autofocus: true,
                  textCapitalization: TextCapitalization.characters,
                  maxLength: LocalFlight.maxTailLength,
                  decoration: InputDecoration(
                    labelText: l10n.localFlightTailLabel,
                    hintText: l10n.localFlightTailHint,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(l10n.cancelButton),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, controller.text),
                child: Text(l10n.localFlightSyncRetry),
              ),
            ],
          ),
    ).whenComplete(controller.dispose);
  }

  bool _beginOpen() {
    if (_openingFlight) return false;
    _openingFlight = true;
    return true;
  }

  Future<void> _openReplay(LocalFlight flight) async {
    if (!_beginOpen()) return;
    try {
      await _openReplayBody(flight);
    } finally {
      _openingFlight = false;
    }
  }

  Future<void> _openReplayBody(LocalFlight flight) async {
    final opened = await widget.store.loadFlightForOpen(
      flight.id,
      bucket: widget.accountBucket,
    );
    if (!mounted) return;
    final trackFlight = opened ?? flight;
    final l10n = context.pilotL10n;
    await pushFlightReplay(
      context,
      track: FlightReplayTrack.fromLocalFlight(trackFlight),
      title: trackFlight.tail ?? l10n.localFlightNoTail,
      baseUrl: widget.repo.prefs.baseUrl(),
      tileProvider: widget.tileProvider,
      globeControllerFactory: widget.replayGlobeControllerFactory,
      isOnline: widget.replayIsOnline,
      globeThrottleInterval: widget.globeThrottleInterval,
    );
  }

  Future<void> _openDetail(LocalFlight flight) async {
    if (!_beginOpen()) return;
    try {
      await _openDetailBody(flight);
    } finally {
      _openingFlight = false;
    }
  }

  Future<void> _openDetailBody(LocalFlight flight) async {
    final opened = await widget.store.loadFlightForOpen(
      flight.id,
      bucket: widget.accountBucket,
    );
    if (!mounted || opened == null) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder:
            (_) => _LocalFlightDetailScreen(
              repo: widget.repo,
              store: widget.store,
              storageBucket: widget.accountBucket,
              flight: opened,
              dateLabel: _dateLabel(opened),
              tileProvider: widget.tileProvider,
              gpxExporter: widget.gpxExporter,
              globeThrottleInterval: widget.globeThrottleInterval,
              replayGlobeControllerFactory: widget.replayGlobeControllerFactory,
              replayIsOnline: widget.replayIsOnline,
            ),
      ),
    );
  }

  Future<void> _load() async {
    final items = await widget.store.listFlights(bucket: widget.accountBucket);
    var legacyCount = 0;
    var guestIds = const <String>{};
    if (_isSignedInBucket) {
      legacyCount = await LocalFlightMigration.claimOrCheckLegacyFlights(
        store: widget.store,
        prefs: widget.repo.prefs,
        accountBucket: widget.accountBucket,
      );
      final guestItems = await LocalFlightMigration.unacknowledgedGuestFlights(
        store: widget.store,
        prefs: widget.repo.prefs,
        accountBucket: widget.accountBucket,
      );
      guestIds = guestItems.map((f) => f.id).toSet();
    }
    if (!mounted) return;
    setState(() {
      _flights = items;
      _legacyCount = legacyCount;
      _unacknowledgedGuestIds = guestIds;
      _loading = false;
    });
  }

  Future<void> _adoptLegacyFlights() async {
    if (_busy || !_isSignedInBucket || _legacyCount <= 0) return;
    setState(() => _busy = true);
    try {
      await LocalFlightMigration.adoptClaimedLegacyFlights(
        store: widget.store,
        prefs: widget.repo.prefs,
        accountBucket: widget.accountBucket,
      );
      await _load();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _confirmDeleteLegacyFlights() async {
    if (_busy || !_isSignedInBucket || _legacyCount <= 0) return;
    final l10n = context.pilotL10n;
    final count = _legacyCount;
    final confirmed = await showDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            key: FlightVisTestKeys.localFlightsLegacyDeleteConfirmDialog,
            title: Text(l10n.localFlightsLegacyDeleteConfirmTitle(count)),
            content: Text(l10n.localFlightsLegacyDeleteConfirmBody(count)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l10n.cancelButton),
              ),
              FilledButton(
                key: FlightVisTestKeys.localFlightsLegacyDeleteConfirm,
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                  foregroundColor: Theme.of(ctx).colorScheme.onError,
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(l10n.localFlightDeleteConfirmAction),
              ),
            ],
          ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await LocalFlightMigration.deleteClaimedLegacyFlights(
        store: widget.store,
        prefs: widget.repo.prefs,
        accountBucket: widget.accountBucket,
      );
      await _load();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  GpxImportIdempotencyStore _guestIdempotency() {
    return widget.gpxIdempotencyStore ??
        GpxImportIdempotencyStore(
          readJson: () async => widget.repo.prefs.gpxImportIdempotencyJson(),
          writeJson: widget.repo.prefs.setGpxImportIdempotencyJson,
        );
  }

  Future<void> _enqueueMovedGuestUpload(
    LocalFlight flight,
    String storageBucket,
  ) {
    final worker = widget.gpxUploadWorker;
    if (worker == null) return Future<void>.value();
    return worker.enqueueAfterLocalSave(flight, storageBucket);
  }

  Future<void> _moveGuestFlightsToAccount() async {
    if (_busy || !_isSignedInBucket || _unacknowledgedGuestIds.isEmpty) return;
    setState(() => _busy = true);
    try {
      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: widget.store,
        accountBucket: widget.accountBucket,
        flightIds: _unacknowledgedGuestIds,
        activeAccountBucket:
            widget.activeAccountBucket ?? () => widget.accountBucket,
        guestIdempotency: _guestIdempotency(),
        uploadBytes: ({
          required List<int> gpxBytes,
          required String flightUuid,
          String? tail,
        }) => widget.repo.client.importMeFlightBytes(
          gpxBytes: gpxBytes,
          flightUuid: flightUuid,
          tail: tail,
        ),
        enqueuePendingUpload: _enqueueMovedGuestUpload,
      );
      await _load();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _keepGuestFlightsOnPhone() async {
    if (_busy || !_isSignedInBucket || _unacknowledgedGuestIds.isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.repo.prefs.markGuestFlightsKeptOnPhone(
        widget.accountBucket,
        _unacknowledgedGuestIds,
      );
      await _load();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _confirmDelete(LocalFlight flight) async {
    final l10n = context.pilotL10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            key: FlightVisTestKeys.localFlightDeleteDialog,
            title: Text(l10n.localFlightDeleteConfirmTitle),
            content: Text(l10n.localFlightDeleteConfirmBody),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l10n.cancelButton),
              ),
              FilledButton(
                key: FlightVisTestKeys.localFlightDeleteConfirm,
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                  foregroundColor: Theme.of(ctx).colorScheme.onError,
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(l10n.localFlightDeleteConfirmAction),
              ),
            ],
          ),
    );
    if (confirmed != true || !mounted) return;
    await widget.store.deleteFlight(flight.id, bucket: widget.accountBucket);
    await _load();
  }

  String _dateLabel(LocalFlight flight) {
    if (!flight.summaryTimeKnown ||
        !LocalFlight.epochMsFitsDateTime(flight.startedAtMs)) {
      return context.pilotL10n.localFlightDateUnavailable;
    }
    return _formatDate(flight.startedAtMs);
  }

  int _durationMinutes(LocalFlight flight) => _durationMinutesOf(flight);

  String _formatDate(int epochMs) {
    if (!LocalFlight.epochMsFitsDateTime(epochMs)) {
      return context.pilotL10n.localFlightDateUnavailable;
    }
    try {
      final dt = DateTime.fromMillisecondsSinceEpoch(epochMs).toLocal();
      String two(int v) => v.toString().padLeft(2, '0');
      return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
    } on ArgumentError {
      return context.pilotL10n.localFlightDateUnavailable;
    }
  }

  Widget _buildLegacyChoiceBanner(BuildContext context) {
    final l10n = context.pilotL10n;
    final theme = Theme.of(context);
    return Card(
      key: FlightVisTestKeys.localFlightsLegacyBanner,
      color: theme.colorScheme.tertiaryContainer,
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.history,
                  color: theme.colorScheme.onTertiaryContainer,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.localFlightsLegacyTitle(_legacyCount),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onTertiaryContainer,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        l10n.localFlightsLegacyBody(_legacyCount),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onTertiaryContainer,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  key: FlightVisTestKeys.localFlightsLegacyAdopt,
                  onPressed: _busy ? null : _adoptLegacyFlights,
                  child: Text(l10n.localFlightsMoveToAccountAction),
                ),
                OutlinedButton(
                  key: FlightVisTestKeys.localFlightsLegacyDelete,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: theme.colorScheme.error,
                  ),
                  onPressed: _busy ? null : _confirmDeleteLegacyFlights,
                  child: Text(l10n.localFlightDeleteConfirmAction),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGuestChoiceBanner(BuildContext context) {
    final l10n = context.pilotL10n;
    final theme = Theme.of(context);
    final guestCount = _unacknowledgedGuestIds.length;
    return Card(
      key: FlightVisTestKeys.localFlightsGuestBanner,
      color: theme.colorScheme.secondaryContainer,
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.phone_android,
                  color: theme.colorScheme.onSecondaryContainer,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.localFlightsGuestBannerTitle(guestCount),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSecondaryContainer,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        l10n.localFlightsGuestBannerBody,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSecondaryContainer,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  key: FlightVisTestKeys.localFlightsMoveToAccount,
                  onPressed: _busy ? null : _moveGuestFlightsToAccount,
                  child: Text(l10n.localFlightsMoveToAccountAction),
                ),
                OutlinedButton(
                  key: FlightVisTestKeys.localFlightsKeepOnPhone,
                  onPressed: _busy ? null : _keepGuestFlightsOnPhone,
                  child: Text(l10n.localFlightsKeepOnPhoneAction),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    final showLegacyBanner = _isSignedInBucket && _legacyCount > 0;
    final showGuestBanner =
        _isSignedInBucket && _unacknowledgedGuestIds.isNotEmpty;

    final idempotencyAccount =
        widget.accountId?.trim().isNotEmpty == true
            ? widget.accountId!.trim()
            : widget.accountBucket;
    return Scaffold(
      key: FlightVisTestKeys.localFlightsListScreen,
      appBar: AppBar(title: Text(l10n.pilotHubLocalFlightsTitle)),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: ImportGpxButton(
                signedIn: _isSignedInBucket,
                accountId: idempotencyAccount,
                client: widget.repo.client,
                baseUrl: widget.repo.client.baseUrl,
                store: _guestIdempotency(),
                picker: widget.gpxPicker ?? const SystemGpxDocumentPicker(),
                onRequestLogin: widget.onRequestLogin,
                openLibrary: widget.openImportedLibrary,
                localFlights: widget.store,
                localFlightBucket: widget.accountBucket,
                onLocalFlightsChanged: _load,
                uploadWorker: widget.gpxUploadWorker,
              ),
            ),
          ),
          Expanded(
            child:
                _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _flights.isEmpty && !showLegacyBanner && !showGuestBanner
                    ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          l10n.localFlightsEmpty,
                          textAlign: TextAlign.center,
                        ),
                      ),
                    )
                    : ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        if (showLegacyBanner) _buildLegacyChoiceBanner(context),
                        if (showGuestBanner) _buildGuestChoiceBanner(context),
                        if (_flights.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 32,
                            ),
                            child: Text(
                              l10n.localFlightsEmpty,
                              textAlign: TextAlign.center,
                            ),
                          )
                        else
                          for (final flight in _flights)
                            Card(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  ListTile(
                                    leading: const Icon(Icons.route),
                                    title: Text(
                                      flight.tail ?? l10n.localFlightNoTail,
                                    ),
                                    subtitle: Text(
                                      '${_dateLabel(flight)} · ${l10n.localFlightDurationMinutes(_durationMinutes(flight))} · ${l10n.localFlightPointsCount(flight.pointCount)} · ${flight.syncStatusLabel(l10n)}',
                                    ),
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (flight.cloudSyncState ==
                                                LocalFlightCloudSyncState
                                                    .failed &&
                                            !flight
                                                .cloudUploadPermanentFailure &&
                                            widget.gpxUploadWorker != null)
                                          TextButton(
                                            onPressed:
                                                _busy
                                                    ? null
                                                    : () =>
                                                        _retryCloudSync(flight),
                                            child: Text(
                                              l10n.localFlightSyncRetry,
                                            ),
                                          ),
                                        if (_isSignedInBucket &&
                                            flight.cloudSyncState ==
                                                LocalFlightCloudSyncState
                                                    .localOnly &&
                                            widget.gpxUploadWorker != null)
                                          TextButton(
                                            onPressed:
                                                _busy
                                                    ? null
                                                    : () => widget
                                                        .gpxUploadWorker!
                                                        .enqueueManual(
                                                          flight,
                                                          widget.accountBucket,
                                                        )
                                                        .then((_) => _load()),
                                            child: Text(
                                              l10n.localFlightUploadToAccount,
                                            ),
                                          ),
                                        IconButton(
                                          key:
                                              FlightVisTestKeys.localFlightDelete(
                                                flight.id,
                                              ),
                                          icon: const Icon(
                                            Icons.delete_outline,
                                          ),
                                          tooltip:
                                              l10n.localFlightDeleteTooltip,
                                          onPressed:
                                              () => _confirmDelete(flight),
                                        ),
                                        PopupMenuButton<String>(
                                          key:
                                              FlightVisTestKeys.localFlightItemMenu(
                                                flight.id,
                                              ),
                                          tooltip:
                                              l10n.localFlightExportGpxAction,
                                          icon: const Icon(Icons.ios_share),
                                          onSelected: (value) {
                                            if (value == 'replay') {
                                              unawaited(_openReplay(flight));
                                            } else if (value == 'export') {
                                              unawaited(_exportFlight(flight));
                                            }
                                          },
                                          itemBuilder:
                                              (ctx) => [
                                                PopupMenuItem<String>(
                                                  value: 'replay',
                                                  child: Text(
                                                    ctx
                                                        .pilotL10n
                                                        .localFlightViewReplay,
                                                  ),
                                                ),
                                                PopupMenuItem<String>(
                                                  value: 'export',
                                                  child: Text(
                                                    ctx
                                                        .pilotL10n
                                                        .localFlightExportGpxAction,
                                                  ),
                                                ),
                                              ],
                                        ),
                                        const Icon(Icons.chevron_right),
                                      ],
                                    ),
                                    onTap: () => unawaited(_openDetail(flight)),
                                  ),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: TextButton.icon(
                                      key: FlightVisTestKeys.localFlightReplay(
                                        flight.id,
                                      ),
                                      onPressed: () => _openReplay(flight),
                                      icon: const Icon(
                                        Icons.play_circle_outline,
                                      ),
                                      label: Text(l10n.localFlightViewReplay),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                      ],
                    ),
          ),
        ],
      ),
    );
  }

  Future<void> _exportFlight(LocalFlight flight) {
    return promptLocalFlightGpxExport(
      context: context,
      flight: flight,
      store: widget.store,
      storageBucket: widget.accountBucket,
      exporter: widget.gpxExporter,
    );
  }
}

int _durationMinutesOf(LocalFlight flight) {
  if (!flight.summaryTimeKnown ||
      !LocalFlight.epochMsFitsDateTime(flight.startedAtMs) ||
      !LocalFlight.epochMsFitsDateTime(flight.endedAtMs)) {
    return 0;
  }
  try {
    return flight.duration.inMinutes;
  } catch (_) {
    return 0;
  }
}

class _LocalFlightDetailScreen extends StatelessWidget {
  const _LocalFlightDetailScreen({
    required this.repo,
    required this.store,
    required this.storageBucket,
    required this.flight,
    required this.dateLabel,
    this.tileProvider,
    this.gpxExporter,
    this.globeThrottleInterval = globeBridgeThrottleInterval,
    this.replayGlobeControllerFactory,
    this.replayIsOnline,
  });

  final AppRepository repo;
  final LocalFlightStore store;
  final String storageBucket;
  final LocalFlight flight;
  final String dateLabel;
  final TileProvider? tileProvider;
  final GpxExporter? gpxExporter;
  final Duration globeThrottleInterval;
  final GlobeViewControllerFactory? replayGlobeControllerFactory;
  final Future<bool> Function()? replayIsOnline;

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    final theme = Theme.of(context);
    final title = flight.tail ?? l10n.localFlightNoTail;
    final exportBlocked = localFlightExportBlocked(flight);
    final minutes = _durationMinutesOf(flight);
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '$dateLabel · ${l10n.localFlightDurationMinutes(minutes)} · ${l10n.localFlightPointsCount(flight.pointCount)}',
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 8),
              TrackingMapCard(
                client: repo.client,
                prefs: repo.prefs,
                ownTail: flight.tail,
                trailMinutesOverride: -1,
                clubDefaultMinutes: null,
                fixSource: null,
                trailsSource: const StaticLiveTrailsSource(),
                showLayerControls: false,
                enablePolling: false,
                mapHeight: 360,
                tileProvider: tileProvider,
                initialOwnFixes: flight.fixes,
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                key: FlightVisTestKeys.localFlightReplay(flight.id),
                onPressed:
                    () => pushFlightReplay(
                      context,
                      track: FlightReplayTrack.fromLocalFlight(flight),
                      title: title,
                      baseUrl: repo.prefs.baseUrl(),
                      tileProvider: tileProvider,
                      globeControllerFactory: replayGlobeControllerFactory,
                      isOnline: replayIsOnline,
                      globeThrottleInterval: globeThrottleInterval,
                    ),
                icon: const Icon(Icons.play_circle_outline),
                label: Text(l10n.localFlightViewReplay),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: FlightVisTestKeys.localFlightExportGpx,
                onPressed:
                    exportBlocked
                        ? null
                        : () => promptLocalFlightGpxExport(
                          context: context,
                          flight: flight,
                          store: store,
                          storageBucket: storageBucket,
                          exporter: gpxExporter,
                        ),
                icon: const Icon(Icons.ios_share),
                label: Text(l10n.localFlightExportGpxAction),
              ),
              if (exportBlocked) ...[
                const SizedBox(height: 8),
                Text(
                  l10n.localFlightExportNoSyncedTrack,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Text(
                l10n.localFlightUploadSoon,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
