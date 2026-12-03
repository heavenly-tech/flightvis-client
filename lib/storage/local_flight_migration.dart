import 'dart:convert';

import '../api/flight_vis_client.dart';
import '../models/import_flight_result.dart';
import '../models/local_flight.dart';
import '../models/local_flight_cloud_sync.dart';
import '../services/imported_gpx_library.dart';
import '../util/flight_uuid.dart';
import 'local_flight_store.dart';
import 'preferences_store.dart';

/// Enforces M-28 legacy-flight isolation and persisted guest-flight adoption
/// rules consistently across startup/sign-in prompts and `LocalFlightsListScreen`.
///
/// State machine for migrated pre-#11 legacy files (`local_flights/legacy/`):
/// - **Guest** (`bucket == 'guest'` or reserved): never claims, never sees,
///   never adopts, never deletes legacy files.
/// - **Unclaimed & unresolved** (`resolved == false`, `claimant == null`): the
///   FIRST approved signed-in account claims the legacy files by persisting its
///   hashed bucket ID in [PreferencesStore.legacyFlightsClaimantBucketKey],
///   then sees the one-time adopt-or-delete choice.
/// - **Dismissed without deciding** (`resolved == false`, `claimant == acct_A`):
///   legacy files remain in `legacy/` claimed exclusively by `acct_A`. Only
///   `acct_A` is offered the choice again; any other account (`acct_B`) and
///   guests see nothing.
/// - **Resolved** (`resolved == true`): the claimant adopted or deleted the
///   legacy files. Neither the claimant, any other account, nor guests are ever
///   offered legacy files again.
abstract final class LocalFlightMigration {
  static bool _isSignedInAccountBucket(String bucket) {
    if (LocalFlightStore.isReservedBucket(bucket)) return false;
    return LocalFlightStore.sanitizeBucket(bucket) !=
        LocalFlightStore.guestBucket;
  }

  /// Checks whether [accountBucket] is eligible to see migrated legacy flights,
  /// claiming them exclusively for [accountBucket] if no account has claimed
  /// them yet.
  ///
  /// Returns the count of legacy flights to offer, or `0` if [accountBucket] is
  /// guest/reserved, legacy flights were already resolved, none exist, or
  /// another account already claimed them.
  static Future<int> claimOrCheckLegacyFlights({
    required LocalFlightStore store,
    required PreferencesStore prefs,
    required String accountBucket,
  }) async {
    if (!_isSignedInAccountBucket(accountBucket)) return 0;
    if (prefs.legacyFlightsResolved()) return 0;
    final sanitized = LocalFlightStore.sanitizeBucket(accountBucket);

    final count = await store.countLegacyFlights();
    if (count <= 0) return 0;

    final claimant = prefs.legacyFlightsClaimantBucket();
    if (claimant == null) {
      await prefs.setLegacyFlightsClaimantBucket(sanitized);
      return count;
    }
    if (claimant != sanitized) return 0;
    return count;
  }

  /// Moves all claimed legacy flights into [accountBucket] and persists the
  /// one-time resolved marker so no other account (or guest) is ever offered
  /// them again.
  ///
  /// Refuses (returns `0`) if [accountBucket] is guest/reserved, legacy flights
  /// are already resolved, or another account holds the claim.
  static Future<int> adoptClaimedLegacyFlights({
    required LocalFlightStore store,
    required PreferencesStore prefs,
    required String accountBucket,
  }) async {
    if (!_isSignedInAccountBucket(accountBucket)) return 0;
    if (prefs.legacyFlightsResolved()) return 0;
    final sanitized = LocalFlightStore.sanitizeBucket(accountBucket);

    final claimant = prefs.legacyFlightsClaimantBucket();
    if (claimant != null && claimant != sanitized) return 0;
    if (claimant == null) {
      await prefs.setLegacyFlightsClaimantBucket(sanitized);
    }

    final moved = await store.adoptLegacyFlights(toBucket: sanitized);
    // L-84: clean up any leftover files in legacy/ that failed to parse or move
    // while keeping every successfully moved flight in `sanitized`.
    await store.deleteLegacyFlights();
    await prefs.setLegacyFlightsResolved(true);
    return moved;
  }

  /// Permanently deletes all claimed legacy flights and persists the one-time
  /// resolved marker so nobody is ever offered them again.
  ///
  /// Refuses (returns `0`) if [accountBucket] is guest/reserved, legacy flights
  /// are already resolved, or another account holds the claim.
  static Future<int> deleteClaimedLegacyFlights({
    required LocalFlightStore store,
    required PreferencesStore prefs,
    required String accountBucket,
  }) async {
    if (!_isSignedInAccountBucket(accountBucket)) return 0;
    if (prefs.legacyFlightsResolved()) return 0;
    final sanitized = LocalFlightStore.sanitizeBucket(accountBucket);

    final claimant = prefs.legacyFlightsClaimantBucket();
    if (claimant != null && claimant != sanitized) return 0;
    if (claimant == null) {
      await prefs.setLegacyFlightsClaimantBucket(sanitized);
    }

    final deleted = await store.deleteLegacyFlights();
    await prefs.setLegacyFlightsResolved(true);
    return deleted;
  }

  /// Returns guest-bucket flights that [accountBucket] has not explicitly
  /// chosen to leave on this phone ("Dejarlos en este teléfono").
  ///
  /// Returns an empty list for guests/reserved buckets and NEVER includes
  /// legacy flights.
  static Future<List<LocalFlight>> unacknowledgedGuestFlights({
    required LocalFlightStore store,
    required PreferencesStore prefs,
    required String accountBucket,
  }) async {
    if (!_isSignedInAccountBucket(accountBucket)) return const [];
    final sanitized = LocalFlightStore.sanitizeBucket(accountBucket);
    final guestFlights = await store.listFlights(
      bucket: LocalFlightStore.guestBucket,
    );
    if (guestFlights.isEmpty) return const [];
    final keptIds = prefs.keptOnPhoneGuestFlightIds(sanitized);
    if (keptIds.isEmpty) return guestFlights;
    return guestFlights.where((f) => !keptIds.contains(f.id)).toList();
  }

  /// Moves [flightIds] that are still in the guest bucket into [accountBucket],
  /// then uploads each moved flight with the UUID it already has.
  ///
  /// Nothing is uploaded when [accountBucket] is guest or reserved, when an id
  /// is not in the guest snapshot the caller accepted, or when the move does
  /// not land in [accountBucket]. A flight that already reached this account
  /// and is not cloud-saved is uploaded again with the same UUID and the same
  /// bytes. Declining is not this method: the caller only records the choice.
  static Future<int> moveGuestFlightsToAccount({
    required LocalFlightStore store,
    required String accountBucket,
    required Set<String> flightIds,
    required Future<ImportFlightResult> Function({
      required List<int> gpxBytes,
      required String flightUuid,
      String? tail,
    })
    uploadBytes,
  }) async {
    if (!_isSignedInAccountBucket(accountBucket) || flightIds.isEmpty) {
      return 0;
    }
    final target = LocalFlightStore.sanitizeBucket(accountBucket);
    final guestIds = <String>{};
    for (final id in flightIds) {
      final guest = await store.getFlight(
        id,
        bucket: LocalFlightStore.guestBucket,
      );
      if (guest != null) guestIds.add(id);
    }
    if (guestIds.isNotEmpty) {
      await store.moveFlights(
        fromBucket: LocalFlightStore.guestBucket,
        toBucket: target,
        flightIds: guestIds,
      );
    }
    var moved = 0;
    for (final id in flightIds) {
      final stillGuest = await store.getFlight(
        id,
        bucket: LocalFlightStore.guestBucket,
      );
      if (stillGuest != null) continue;
      final flight = await store.getFlight(id, bucket: target);
      if (flight == null) continue;
      final bound = flight.boundAccountBucket?.trim();
      if (bound != null && bound.isNotEmpty && bound != target) continue;
      moved++;
      if (flight.cloudSyncState == LocalFlightCloudSyncState.cloudSaved &&
          flight.uploaded) {
        continue;
      }
      if (flight.cloudUploadPermanentFailure) continue;
      await _uploadMovedGuestFlight(
        store: store,
        accountBucket: target,
        flight: flight,
        uploadBytes: uploadBytes,
      );
    }
    return moved;
  }

  static Future<void> _uploadMovedGuestFlight({
    required LocalFlightStore store,
    required String accountBucket,
    required LocalFlight flight,
    required Future<ImportFlightResult> Function({
      required List<int> gpxBytes,
      required String flightUuid,
      String? tail,
    })
    uploadBytes,
  }) async {
    final pending = flight.copyWith(
      cloudSyncState: LocalFlightCloudSyncState.pending,
      uploaded: false,
      clearRemoteFlightId: true,
      boundAccountBucket: accountBucket,
      cloudUploadPermanentFailure: false,
      clearLastUploadRejectReason: true,
    );
    await store.updateFlightStatus(pending, bucket: accountBucket);
    final uuid = pending.flightUuid.trim().toLowerCase();
    if (!isFlightUuidV4(uuid)) {
      await _markMovedUpload(
        store,
        accountBucket,
        pending,
        permanent: true,
        reason: 'invalid_gpx',
      );
      return;
    }
    final xml = await gpxXmlForAccountUpload(
      store: store,
      flight: pending,
      bucket: accountBucket,
    );
    if (xml == null) {
      await _markMovedUpload(
        store,
        accountBucket,
        pending,
        permanent: true,
        reason: 'invalid_gpx',
      );
      return;
    }
    try {
      final result = await uploadBytes(
        gpxBytes: utf8.encode(xml),
        flightUuid: uuid,
        tail: pending.tail,
      );
      final remote = result.flightId.trim();
      await store.updateFlightStatus(
        pending.copyWith(
          cloudSyncState: LocalFlightCloudSyncState.cloudSaved,
          uploaded: true,
          remoteFlightId: remote.isEmpty ? null : remote,
          clearRemoteFlightId: remote.isEmpty,
          boundAccountBucket: accountBucket,
          cloudUploadPermanentFailure: false,
          clearLastUploadRejectReason: true,
        ),
        bucket: accountBucket,
      );
    } on FlightVisException catch (error) {
      final code = _importErrorCode(error);
      await _markMovedUpload(
        store,
        accountBucket,
        pending,
        permanent: _permanentImportFailure(error),
        reason: code,
      );
    } catch (_) {
      await _markMovedUpload(
        store,
        accountBucket,
        pending,
        permanent: false,
        reason: null,
      );
    }
  }

  static Future<void> _markMovedUpload(
    LocalFlightStore store,
    String accountBucket,
    LocalFlight flight, {
    required bool permanent,
    required String? reason,
  }) {
    return store.updateFlightStatus(
      flight.copyWith(
        cloudSyncState: LocalFlightCloudSyncState.failed,
        uploaded: false,
        clearRemoteFlightId: true,
        boundAccountBucket: accountBucket,
        cloudUploadPermanentFailure: permanent,
        lastUploadRejectReason: reason,
        clearLastUploadRejectReason: reason == null || reason.isEmpty,
      ),
      bucket: accountBucket,
    );
  }

  static String? _importErrorCode(FlightVisException error) {
    final body = error.body;
    final fromBody = body?['error']?.toString().trim();
    if (fromBody != null && fromBody.isNotEmpty) return fromBody;
    final reason = error.reason?.trim();
    if (reason != null && reason.isNotEmpty) return reason;
    final fromReason = body?['reason']?.toString().trim();
    if (fromReason != null && fromReason.isNotEmpty) return fromReason;
    return null;
  }

  static bool _permanentImportFailure(FlightVisException error) {
    final code = _importErrorCode(error);
    switch (error.statusCode) {
      case 409:
      case 413:
      case 403:
        return true;
      case 400:
        return code == 'invalid_gpx';
      default:
        return false;
    }
  }
}
