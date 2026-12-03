import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../util/flight_uuid.dart';

/// Remembers a UUID v4 per (account id, SHA-256 of the GPX bytes).
///
/// The server only accepts a version-4 `X-Flight-Uuid` (`normalize_client_uuid`
/// in `gpx_import_routes.rs` requires `Uuid::Version::Random`). A UUID v5 would
/// be rejected as `invalid_gpx`. Retrying the same file reuses the stored v4
/// so the server answers `200 {flightId, created: false}` instead of inserting
/// a second flight. The map is capped at [maxEntries] and stores hashes, not
/// file bytes or paths.
class GpxImportIdempotencyStore {
  GpxImportIdempotencyStore({
    required this.readJson,
    required this.writeJson,
    this.maxEntries = defaultMaxEntries,
    String Function()? newUuid,
    int Function()? nowMs,
  }) : _newUuid = newUuid ?? newFlightUuidV4,
       _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  static const int defaultMaxEntries = 64;

  /// Local UUID scope for GPX imported while signed out.
  ///
  /// Not an account id and never sent to the server. Logout drops account
  /// rows and keeps this scope, so the flight's UUID stays stable.
  static const String guestAccountScope = 'device-guest';

  final Future<String?> Function() readJson;
  final Future<void> Function(String json) writeJson;
  final int maxEntries;
  final String Function() _newUuid;
  final int Function() _nowMs;

  static final RegExp _uuidV4 = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  Future<String> uuidFor({
    required String accountId,
    required List<int> bytes,
  }) async {
    final account = accountId.trim();
    if (account.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId', 'must not be empty');
    }
    final hash = sha256.convert(_withoutUtf8Bom(bytes)).toString();
    final entries = _decode(await readJson());
    _Row? stale;
    for (final entry in entries) {
      if (entry.accountId == account && entry.hash == hash) {
        if (_uuidV4.hasMatch(entry.uuid)) {
          entry.savedAtMs = _nowMs();
          await writeJson(_encode(entries));
          return entry.uuid;
        }
        stale = entry;
        break;
      }
    }
    if (stale != null) entries.remove(stale);
    final uuid = _newUuid().trim().toLowerCase();
    if (!_uuidV4.hasMatch(uuid)) {
      throw StateError('flight import uuid must be version 4');
    }
    entries.add(_Row(account, hash, uuid, _nowMs()));
    entries.sort((a, b) => a.savedAtMs.compareTo(b.savedAtMs));
    while (entries.length > maxEntries) {
      entries.removeAt(0);
    }
    await writeJson(_encode(entries));
    return uuid;
  }

  /// Forgets the UUID stored for this account and these bytes.
  ///
  /// A 409 `uuid_conflict` means that UUID cannot be reused. The next
  /// [uuidFor] for the same file mints a new one.
  Future<void> drop({
    required String accountId,
    required List<int> bytes,
  }) async {
    final account = accountId.trim();
    final hash = sha256.convert(_withoutUtf8Bom(bytes)).toString();
    final entries = _decode(await readJson());
    final before = entries.length;
    entries.removeWhere(
      (entry) => entry.accountId == account && entry.hash == hash,
    );
    if (entries.length == before) return;
    await writeJson(_encode(entries));
  }

  /// Drops every remembered import UUID.
  Future<void> clear() async {
    await writeJson('[]');
  }

  /// Drops account rows and keeps [guestAccountScope].
  ///
  /// Logout, session expiry, and account switch use this so a guest flight's
  /// UUID is not forgotten and is not replaced with an account's UUID.
  Future<void> clearAccounts() async {
    final kept = withoutAccountRows(await readJson());
    await writeJson(kept ?? '[]');
  }

  /// JSON containing only [guestAccountScope] rows, or null when none remain.
  static String? withoutAccountRows(String? raw) {
    final entries = _decode(raw);
    entries.removeWhere((entry) => entry.accountId != guestAccountScope);
    if (entries.isEmpty) return null;
    return _encode(entries);
  }

  static List<_Row> _decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final rows = <_Row>[];
      for (final item in decoded) {
        if (item is! Map) continue;
        final account = item['a']?.toString().trim() ?? '';
        final hash = item['h']?.toString().trim() ?? '';
        final uuid = item['u']?.toString().trim().toLowerCase() ?? '';
        final saved = item['t'];
        if (account.isEmpty || hash.isEmpty || uuid.isEmpty) continue;
        final savedAt = saved is num ? saved.toInt() : 0;
        rows.add(_Row(account, hash, uuid, savedAt));
      }
      return rows;
    } catch (_) {
      return [];
    }
  }

  /// UTF-8 BOM (EF BB BF). A guest import and a later drop must hash the same
  /// bytes whether or not the file was saved with that prefix.
  static List<int> _withoutUtf8Bom(List<int> bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return bytes.sublist(3);
    }
    return bytes;
  }

  static String _encode(List<_Row> entries) {
    return jsonEncode([
      for (final entry in entries)
        {
          'a': entry.accountId,
          'h': entry.hash,
          'u': entry.uuid,
          't': entry.savedAtMs,
        },
    ]);
  }
}

class _Row {
  _Row(this.accountId, this.hash, this.uuid, this.savedAtMs);

  final String accountId;
  final String hash;
  final String uuid;
  int savedAtMs;
}
