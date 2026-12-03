// Synthetic coordinates only. No real flights.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/models/import_flight_result.dart';
import 'package:flight_vis/models/local_flight.dart';
import 'package:flight_vis/models/local_flight_cloud_sync.dart';
import 'package:flight_vis/services/imported_gpx_library.dart';
import 'package:flight_vis/storage/imported_gpx_quota.dart';
import 'package:flight_vis/storage/gpx_import_idempotency_store.dart';
import 'package:flight_vis/storage/local_flight_migration.dart';
import 'package:flight_vis/storage/local_flight_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/sample_local_flight.dart';

const _uuid = '11111111-1111-4111-8111-111111111111';
const _uuid2 = '22222222-2222-4222-8222-222222222222';

const _gpx = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-example">
  <metadata><time>2024-06-01T12:00:00Z</time></metadata>
  <trk><name>CC-DEMO</name><trkseg>
    <trkpt lat="1.5000" lon="2.5000"><ele>10</ele><time>2024-06-01T12:00:00Z</time></trkpt>
    <trkpt lat="1.5100" lon="2.5100"><ele>12</ele><time>2024-06-01T12:05:00Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';

const _gpxOther = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-example">
  <metadata><time>2024-06-02T12:00:00Z</time></metadata>
  <trk><name>CC-KEEP</name><trkseg>
    <trkpt lat="1.6000" lon="2.6000"><ele>20</ele><time>2024-06-02T12:00:00Z</time></trkpt>
    <trkpt lat="1.6100" lon="2.6100"><ele>22</ele><time>2024-06-02T12:05:00Z</time></trkpt>
  </trkseg></trk>
</gpx>
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final pilot = PilotProfile(
    id: 'pilot-m52',
    name: 'Ana',
    email: 'ana@example.test',
    status: 'approved',
    role: 'pilot',
  );
  final bucket = LocalFlightStore.bucketForPilot(pilot);

  for (final step in LocalFlightMoveStep.values) {
    test('M-52 imported GPX crash at ${step.name} recovers on next open', () {
      return _crashWindow(step: step, bucket: bucket, imported: true);
    });
    test('M-52 recording crash at ${step.name} recovers on next open', () {
      return _crashWindow(step: step, bucket: bucket, imported: false);
    });
  }

  test('M-52 same-id collision keeps the destination bytes', () async {
    final temp = await Directory.systemTemp.createTemp('m52_collide_');
    addTearDown(() => temp.delete(recursive: true));
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpx),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpxOther),
        bucket: bucket,
      ),
      ImportedGpxWrite.saved,
    );
    final collision = await store.moveFlights(
      fromBucket: LocalFlightStore.guestBucket,
      toBucket: bucket,
      flightIds: {_uuid},
    );
    expect(collision.moved, 0);
    expect(collision.skipped.single.reason, LocalFlightMoveSkipReason.differentCopy);
    expect(await store.readGpxXml(_uuid, bucket: bucket), _gpxOther);
    expect(
      await store.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
      _gpx,
    );

    final memory = InMemoryLocalFlightStore();
    await memory.save(
      sampleLocalFlight('same', 'CC-SRC', 1000),
      bucket: LocalFlightStore.guestBucket,
    );
    await memory.save(
      sampleLocalFlight('same', 'CC-DST', 2000),
      bucket: bucket,
    );
    await memory.save(
      sampleLocalFlight('other', 'CC-NEW', 3000),
      bucket: LocalFlightStore.guestBucket,
    );
    final memoryMove = await memory.moveFlights(
      fromBucket: LocalFlightStore.guestBucket,
      toBucket: bucket,
    );
    expect(memoryMove.moved, 1);
    expect(memoryMove.skipped.single.id, 'same');
    expect(
      memoryMove.skipped.single.reason,
      LocalFlightMoveSkipReason.differentCopy,
    );
    expect((await memory.getFlight('same', bucket: bucket))!.tail, 'CC-DST');
    expect(
      (await memory.getFlight('same', bucket: LocalFlightStore.guestBucket))!
          .tail,
      'CC-SRC',
    );
    expect((await memory.getFlight('other', bucket: bucket))!.tail, 'CC-NEW');
    expect(
      await memory.getFlight('other', bucket: LocalFlightStore.guestBucket),
      isNull,
    );
  });

  test('M-52 collision marker keeps a different source on the next open', () async {
    final temp = await Directory.systemTemp.createTemp('m52_marker_');
    addTearDown(() => temp.delete(recursive: true));
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpx),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpxOther),
        bucket: bucket,
      ),
      ImportedGpxWrite.saved,
    );
    final kept = utf8.encode(_gpxOther);
    final dir = Directory(
      '${temp.path}${Platform.pathSeparator}local_flights${Platform.pathSeparator}$bucket',
    );
    // Hyphens are filename-safe, so the on-disk stem is the id itself.
    final stem = _uuid;
    await File('${dir.path}${Platform.pathSeparator}$stem.move.pending')
        .writeAsString(
          jsonEncode({
            'v': 1,
            'sourceBucket': LocalFlightStore.guestBucket,
            'bytes': kept.length,
            'sha256': sha256.convert(kept).toString(),
            'sidecar': true,
            'collision': true,
          }),
          flush: true,
        );

    final next = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(await next.readGpxXml(_uuid, bucket: bucket), _gpxOther);
    expect(
      await next.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
      _gpx,
    );
    expect(await _artifactNames(temp), isNot(contains('$stem.move.pending')));
  });

  test('M-52 a reserved source bucket in a marker does not delete guest', () async {
    final temp = await Directory.systemTemp.createTemp('m52_reserved_');
    addTearDown(() => temp.delete(recursive: true));
    final store = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      await persistImportedGpx(
        store: store,
        flightId: _uuid,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpx),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    expect(
      await persistImportedGpx(
        store: store,
        flightId: 'acct-only',
        flightUuid: _uuid2,
        bytes: utf8.encode(_gpxOther),
        bucket: bucket,
      ),
      ImportedGpxWrite.saved,
    );
    final dir = Directory(
      '${temp.path}${Platform.pathSeparator}local_flights${Platform.pathSeparator}$bucket',
    );
    final stem = _uuid;
    final decoy = utf8.encode(_gpxOther);
    await File('${dir.path}${Platform.pathSeparator}$stem.gpx')
        .writeAsBytes(decoy, flush: true);
    await File('${dir.path}${Platform.pathSeparator}$stem.move.pending')
        .writeAsString(
          jsonEncode({
            'v': 1,
            'sourceBucket': 'legacy',
            'bytes': decoy.length,
            'sha256': sha256.convert(decoy).toString(),
            'sidecar': false,
            'collision': true,
          }),
          flush: true,
        );

    final next = FileLocalFlightStore(directoryProvider: () async => temp);
    expect(
      await next.readGpxXml(_uuid, bucket: LocalFlightStore.guestBucket),
      _gpx,
    );
  });

  test(
    'L-159 adopting a guest flight clears its guest idempotency row',
    () async {
      String? json;
      final idempotency = GpxImportIdempotencyStore(
        readJson: () async => json,
        writeJson: (value) async => json = value,
        newUuid: () => _uuid,
      );
      final bytes = utf8.encode(_gpx);
      final other = utf8.encode(_gpxOther);
      await idempotency.uuidFor(
        accountId: GpxImportIdempotencyStore.guestAccountScope,
        bytes: bytes,
      );
      await idempotency.uuidFor(accountId: 'acct-keep', bytes: other);
      await idempotency.uuidFor(accountId: bucket, bytes: bytes);

      final store = InMemoryLocalFlightStore();
      expect(
        await persistImportedGpx(
          store: store,
          flightId: _uuid,
          flightUuid: _uuid,
          bytes: bytes,
          onDeviceOnly: true,
        ),
        ImportedGpxWrite.saved,
      );

      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: LocalFlightStore.guestBucket,
        flightIds: {_uuid},
        guestIdempotency: idempotency,
        uploadBytes: _unusedUpload,
      );
      expect(
        _accounts(json),
        contains(GpxImportIdempotencyStore.guestAccountScope),
      );

      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: bucket,
        flightIds: {_uuid},
        activeAccountBucket: () => 'someone-else',
        guestIdempotency: idempotency,
        uploadBytes: _unusedUpload,
      );
      expect(
        _accounts(json),
        contains(GpxImportIdempotencyStore.guestAccountScope),
      );
      expect(
        await store.getFlight(_uuid, bucket: LocalFlightStore.guestBucket),
        isNotNull,
      );

      await LocalFlightMigration.moveGuestFlightsToAccount(
        store: store,
        accountBucket: bucket,
        flightIds: {_uuid},
        guestIdempotency: idempotency,
        uploadBytes:
            ({
              required List<int> gpxBytes,
              required String flightUuid,
              String? tail,
            }) async {
              throw FlightVisException('down', statusCode: 500);
            },
      );
      final accounts = _accounts(json);
      expect(
        accounts,
        isNot(contains(GpxImportIdempotencyStore.guestAccountScope)),
      );
      expect(accounts, containsAll(['acct-keep', bucket]));
      expect(await store.getFlight(_uuid, bucket: bucket), isNotNull);
      expect(
        await store.getFlight(_uuid, bucket: LocalFlightStore.guestBucket),
        isNull,
      );
    },
  );

  test('L-160 a changed account stops the upload loop', () async {
    final store = InMemoryLocalFlightStore();
    final bytes = utf8.encode(_gpx);
    for (final id in [_uuid, _uuid2]) {
      expect(
        await persistImportedGpx(
          store: store,
          flightId: id,
          flightUuid: id,
          bytes: bytes,
          onDeviceOnly: true,
        ),
        ImportedGpxWrite.saved,
      );
    }
    var active = bucket;
    final posts = <String>[];
    await LocalFlightMigration.moveGuestFlightsToAccount(
      store: store,
      accountBucket: bucket,
      flightIds: {_uuid, _uuid2},
      activeAccountBucket: () => active,
      uploadBytes:
          ({
            required List<int> gpxBytes,
            required String flightUuid,
            String? tail,
          }) async {
            posts.add(flightUuid);
            active = 'acct-switched';
            return const ImportFlightResult(
              flightId: 'remote-1',
              created: true,
            );
          },
    );
    expect(posts, hasLength(1));
    final uploaded = await store.getFlight(posts.single, bucket: bucket);
    expect(uploaded!.cloudSyncState, LocalFlightCloudSyncState.cloudSaved);
    final otherId = posts.single == _uuid ? _uuid2 : _uuid;
    final held = await store.getFlight(otherId, bucket: bucket);
    expect(held!.cloudSyncState, LocalFlightCloudSyncState.localOnly);
    expect(held.uploaded, isFalse);
    expect(
      await store.listFlights(bucket: LocalFlightStore.guestBucket),
      isEmpty,
    );
  });

  test('L-160 re-checks the account after the pre-upload await', () async {
    final store = _FlipOnStatus();
    final bytes = utf8.encode(_gpx);
    for (final id in [_uuid, _uuid2]) {
      expect(
        await persistImportedGpx(
          store: store,
          flightId: id,
          flightUuid: id,
          bytes: bytes,
          onDeviceOnly: true,
        ),
        ImportedGpxWrite.saved,
      );
    }
    var active = bucket;
    store.flip = () => active = 'acct-switched';
    var posts = 0;
    await LocalFlightMigration.moveGuestFlightsToAccount(
      store: store,
      accountBucket: bucket,
      flightIds: {_uuid, _uuid2},
      activeAccountBucket: () => active,
      uploadBytes:
          ({
            required List<int> gpxBytes,
            required String flightUuid,
            String? tail,
          }) async {
            posts++;
            return const ImportFlightResult(
              flightId: 'remote-1',
              created: true,
            );
          },
    );
    expect(posts, 0);
    final states = [
      (await store.getFlight(_uuid, bucket: bucket))!.cloudSyncState,
      (await store.getFlight(_uuid2, bucket: bucket))!.cloudSyncState,
    ];
    expect(
      states.where((state) => state == LocalFlightCloudSyncState.pending),
      hasLength(1),
    );
    expect(
      states.where((state) => state == LocalFlightCloudSyncState.localOnly),
      hasLength(1),
    );
    expect(states, isNot(contains(LocalFlightCloudSyncState.cloudSaved)));
  });

  test('wakelock_plus is pinned to 1.8.2', () {
    final spec = File('pubspec.yaml').readAsStringSync();
    expect(
      RegExp(
        r'^\s*wakelock_plus:\s*1\.8\.2\s*$',
        multiLine: true,
      ).hasMatch(spec),
      isTrue,
    );
    expect(spec, isNot(contains('wakelock_plus: ^')));
    final lock = File('pubspec.lock').readAsStringSync();
    expect(
      RegExp(r'wakelock_plus:\n(?:.*\n)*?    version: "1\.8\.2"')
          .hasMatch(lock),
      isTrue,
    );
  });
}

Future<ImportFlightResult> _unusedUpload({
  required List<int> gpxBytes,
  required String flightUuid,
  String? tail,
}) {
  throw StateError('upload should not run');
}

List<String> _accounts(String? json) {
  final decoded = jsonDecode(json!) as List<dynamic>;
  return [
    for (final row in decoded)
      if (row is Map) row['a'].toString(),
  ];
}

Future<void> _crashWindow({
  required LocalFlightMoveStep step,
  required String bucket,
  required bool imported,
}) async {
  final temp = await Directory.systemTemp.createTemp('m52_${step.name}_');
  addTearDown(() => temp.delete(recursive: true));
  final crashing = FileLocalFlightStore(
    directoryProvider: () async => temp,
    moveFault: (hit) {
      if (hit == step) throw const LocalFlightMoveCrash();
    },
  );
  const id = 'synth-m52';
  late final String original;
  if (imported) {
    expect(
      await persistImportedGpx(
        store: crashing,
        flightId: id,
        flightUuid: _uuid,
        bytes: utf8.encode(_gpx),
        onDeviceOnly: true,
      ),
      ImportedGpxWrite.saved,
    );
    original = (await crashing.readGpxXml(
      id,
      bucket: LocalFlightStore.guestBucket,
    ))!;
  } else {
    await crashing.save(
      sampleLocalFlight(id, 'CC-M52', 1_700_000_000_000),
      bucket: LocalFlightStore.guestBucket,
    );
    original = (await crashing.readGpxXml(
      id,
      bucket: LocalFlightStore.guestBucket,
    ))!;
  }

  await expectLater(
    crashing.moveFlights(
      fromBucket: LocalFlightStore.guestBucket,
      toBucket: bucket,
      flightIds: {id},
    ),
    throwsA(isA<LocalFlightMoveCrash>()),
  );

  final next = FileLocalFlightStore(directoryProvider: () async => temp);
  final guestXml = await next.readGpxXml(
    id,
    bucket: LocalFlightStore.guestBucket,
  );
  final accountXml = await next.readGpxXml(id, bucket: bucket);
  final copies = [guestXml, accountXml].whereType<String>().toList();
  expect(copies, hasLength(1), reason: '${step.name} imported=$imported');
  expect(copies.single, original, reason: step.name);
  expect(
    await _artifactNames(temp),
    isNot(contains(endsWith('.move.pending'))),
  );
  expect(await _artifactNames(temp), isNot(contains(endsWith('.moving'))));
  expect(await _artifactNames(temp), isNot(contains(endsWith('.moving.tmp'))));

  if (guestXml != null) {
    expect(
      (await next.moveFlights(
        fromBucket: LocalFlightStore.guestBucket,
        toBucket: bucket,
        flightIds: {id},
      )).moved,
      1,
    );
  }
  expect(await next.readGpxXml(id, bucket: bucket), original);
  expect(
    await next.getFlight(id, bucket: LocalFlightStore.guestBucket),
    isNull,
  );
  expect(copies.single == original, isTrue);
}

Future<List<String>> _artifactNames(Directory root) async {
  final names = <String>[];
  if (!await root.exists()) return names;
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    if (entity is File) {
      names.add(entity.path.split(Platform.pathSeparator).last);
    }
  }
  return names;
}

class _FlipOnStatus extends InMemoryLocalFlightStore {
  void Function()? flip;

  @override
  Future<void> updateFlightStatus(LocalFlight flight, {String? bucket}) async {
    await super.updateFlightStatus(flight, bucket: bucket);
    final hook = flip;
    flip = null;
    hook?.call();
  }
}
