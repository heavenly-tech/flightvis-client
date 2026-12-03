// GPX import checks use synthetic coordinates only.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flight_vis/api/flight_vis_client.dart';
import 'package:flight_vis/l10n/app_localizations_en.dart';
import 'package:flight_vis/l10n/app_localizations_es.dart';
import 'package:flight_vis/models/import_flight_result.dart';
import 'package:flight_vis/services/gpx_document_check.dart';
import 'package:flight_vis/services/gpx_document_picker.dart';
import 'package:flight_vis/services/gpx_import_limits.dart';
import 'package:flight_vis/services/gpx_import_messages.dart';
import 'package:flight_vis/services/gpx_user_import.dart';
import 'package:flight_vis/storage/gpx_import_idempotency_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  final es = AppLocalizationsEs();
  final en = AppLocalizationsEn();

  const valid = '''
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="flightvis-test">
  <trk><name>synthetic &amp; demo</name>
    <trkseg>
      <trkpt lat="-33.4000" lon="-70.6000"><ele>120</ele></trkpt>
    </trkseg>
  </trk>
</gpx>
''';

  test('GPX validation accepts a synthetic track and a route point', () {
    expect(GpxDocumentCheck.validate(utf8.encode(valid)), isNull);
    expect(
      GpxDocumentCheck.validate(
        utf8.encode(
          '<gpx xmlns="http://www.topografix.com/GPX/1/1">'
          '<rte><rtept lat="0" lon="0"/></rte></gpx>',
        ),
      ),
      isNull,
    );
    expect(
      GpxDocumentCheck.validate(
        utf8.encode('<ns:gpx><ns:trkpt lat="1" lon="2" desc="a>b"/></ns:gpx>'),
      ),
      isNull,
    );
  });

  test(
    'GPX validation rejects non-XML, the wrong root, and tracks with no points',
    () {
      expect(
        GpxDocumentCheck.validate(utf8.encode('this is not xml')),
        GpxCheckFailure.notXml,
      );
      expect(
        GpxDocumentCheck.validate(utf8.encode('<gpx><trkpt></gpx>')),
        GpxCheckFailure.notXml,
      );
      expect(
        GpxDocumentCheck.validate(
          utf8.encode(
            '<!DOCTYPE gpx [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>'
            '<gpx>&xxe;<trkpt lat="0" lon="0"/></gpx>',
          ),
        ),
        GpxCheckFailure.notXml,
      );
      expect(
        GpxDocumentCheck.validate(
          utf8.encode('<kml><trkpt lat="1" lon="2"/></kml>'),
        ),
        GpxCheckFailure.wrongRoot,
      );
      expect(
        GpxDocumentCheck.validate(
          utf8.encode('<gpx><trk><name>empty</name></trk></gpx>'),
        ),
        GpxCheckFailure.noPoints,
      );
      expect(
        GpxDocumentCheck.validate(
          utf8.encode('<gpx><!-- <trkpt lat="1" lon="2"/> --></gpx>'),
        ),
        GpxCheckFailure.noPoints,
      );
      expect(
        gpxImportMessageForCheck(es, GpxCheckFailure.notXml),
        'El archivo no es un GPX válido',
      );
      expect(
        gpxImportMessageForCheck(es, GpxCheckFailure.wrongRoot),
        es.importGpxInvalid,
      );
      expect(
        gpxImportMessageForCheck(es, GpxCheckFailure.noPoints),
        es.importGpxInvalid,
      );
    },
  );

  test('GPX validation rejects payloads over the 25 MiB cap', () {
    expect(GpxImportLimits.maxBytes, 25 * 1024 * 1024);
    expect(GpxImportLimits.maxBytes, 26214400);
    expect(GpxImportLimits.maxMegabytes, 25);
    expect(
      GpxDocumentCheck.validate(utf8.encode(valid), maxBytes: valid.length - 1),
      GpxCheckFailure.oversize,
    );
    expect(
      GpxDocumentCheck.validate(Uint8List(GpxImportLimits.maxBytes + 1)),
      GpxCheckFailure.oversize,
    );
    expect(
      gpxImportMessageForCheck(es, GpxCheckFailure.oversize),
      'El archivo es demasiado grande (máx. 25 MB)',
    );
    expect(
      gpxImportMessageForCheck(en, GpxCheckFailure.oversize),
      'The file is too large (max 25 MB)',
    );
  });

  test('bounded read stops at the 25 MiB cap', () async {
    final outcome = await readBoundedGpxStream(
      Stream<List<int>>.value(Uint8List(64)),
      declaredSize: GpxImportLimits.maxBytes + 1,
    );
    expect(outcome, isA<GpxPickTooLarge>());
  });

  test('idempotency reuses a UUID v4 for the same bytes and account', () async {
    final store = _memoryStore();
    final a = utf8.encode(valid);
    final b = utf8.encode(valid.replaceAll('-33.4000', '-33.4100'));
    final first = await store.uuidFor(accountId: 'acct-1', bytes: a);
    final again = await store.uuidFor(accountId: 'acct-1', bytes: a);
    final otherFile = await store.uuidFor(accountId: 'acct-1', bytes: b);
    final otherAccount = await store.uuidFor(accountId: 'acct-2', bytes: a);
    expect(again, first);
    expect(otherFile, isNot(first));
    expect(otherAccount, isNot(first));
    expect(first[14], '4');
    expect(
      RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ).hasMatch(first),
      isTrue,
    );
  });

  test('idempotency map drops the oldest entry past the cap', () async {
    var clock = 0;
    final store = _memoryStore(maxEntries: 2, nowMs: () => clock++);
    final first = await store.uuidFor(accountId: 'acct', bytes: [1]);
    await store.uuidFor(accountId: 'acct', bytes: [2]);
    await store.uuidFor(accountId: 'acct', bytes: [3]);
    final reused = await store.uuidFor(accountId: 'acct', bytes: [1]);
    expect(reused, isNot(first));
  });

  test('status codes map to es-CL tú copy and English strings', () {
    expect(
      gpxImportMessageForStatus(es, 400),
      'El archivo no es un GPX válido',
    );
    expect(
      gpxImportMessageForStatus(es, 401),
      'Tu sesión expiró, vuelve a iniciar sesión',
    );
    expect(
      gpxImportMessageForStatus(es, 409),
      'No se pudo importar el archivo: ese identificador ya está en uso. Inténtalo de nuevo.',
    );
    expect(
      gpxImportMessageForStatus(es, 403),
      'No tienes permiso para importar este archivo.',
    );
    expect(
      gpxImportMessageForStatus(es, 429),
      'Estás enviando archivos demasiado rápido. Espera un momento e inténtalo de nuevo.',
    );
    expect(
      gpxImportMessageForStatus(es, 413),
      'El archivo es demasiado grande (máx. 25 MB)',
    );
    expect(
      gpxImportMessageForStatus(es, null, network: true),
      'No se pudo subir el archivo. Revisa tu conexión e inténtalo de nuevo.',
    );
    expect(gpxImportMessageForStatus(en, 400), 'The file is not a valid GPX');
    expect(gpxImportMessageForStatus(en, 401), contains('session expired'));
    expect(gpxImportMessageForStatus(en, 409), contains('already in use'));
    expect(gpxImportMessageForStatus(en, 403), contains('permission'));
    expect(gpxImportMessageForStatus(en, 429), contains('too quickly'));
    expect(gpxImportMessageForStatus(en, 413), contains('25 MB'));
    expect(
      gpxImportMessageForStatus(en, null, network: true),
      contains('connection'),
    );
  });

  test('signed-out import copy is saved on the phone', () {
    expect(es.importGpxSavedOnDevice, 'Vuelo guardado en este teléfono.');
    expect(en.importGpxSavedOnDevice, 'Flight saved on this phone.');
    expect(
      es.importGpxSaveFailed,
      'No se pudo guardar el vuelo en este teléfono. Inténtalo de nuevo.',
    );
    expect(
      es.localFlightsGuestBannerBody,
      'Si los guardas en tu cuenta, se suben a esa cuenta. Si los dejas en este teléfono, siguen solo en este dispositivo.',
    );
    expect(es.importGpxGuestQuota(200, 500), contains('200'));
    expect(es.importGpxGuestQuota(200, 500), contains('500'));
    expect(en.importGpxGuestQuota(200, 500), contains('500'));
  });

  test('409 uuid_conflict is an error and drops the stale UUID', () async {
    final bytes = utf8.encode(valid);
    var n = 0;
    final store = _memoryStore(
      newUuid: () {
        n++;
        return n == 1
            ? '11111111-1111-4111-8111-111111111111'
            : '22222222-2222-4222-8222-222222222222';
      },
    );
    String? sent;
    final importer = GpxUserImporter(
      baseUrl: 'https://example.test',
      accountId: 'acct-1',
      store: store,
      upload: ({
        required List<int> gpxBytes,
        required String flightUuid,
        void Function(int sent, int total)? onUploadProgress,
      }) async {
        sent = flightUuid;
        throw FlightVisException(
          'uuid_conflict',
          statusCode: 409,
          body: {'error': 'uuid_conflict', 'flightId': 'abc123'},
        );
      },
    );
    final result = await importer.importBytes(bytes, es);
    expect(result.success, isFalse);
    expect(result.alreadyImported, isFalse);
    expect(result.keepLocalCopy, isFalse);
    expect(result.flightId, isNull);
    expect(result.libraryUri, isNull);
    expect(result.deferUpload, isFalse);
    expect(result.flightUuid, isNull);
    expect(result.message, es.importGpxUuidConflict);
    expect(result.message, isNot(contains('ya estaba importado')));
    final retry = await store.uuidFor(accountId: 'acct-1', bytes: bytes);
    expect(sent, '11111111-1111-4111-8111-111111111111');
    expect(retry, '22222222-2222-4222-8222-222222222222');
  });

  test('429 and 503 defer the upload and keep the UUID', () async {
    expect(
      es.importGpxServerBusy,
      'Servidor ocupado. El vuelo se subirá automáticamente.',
    );
    expect(
      en.importGpxServerBusy,
      'Server busy. The flight will upload automatically.',
    );
    for (final status in [429, 503]) {
      String? sent;
      final store = _memoryStore(
        newUuid: () => 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
      );
      final bytes = utf8.encode(valid);
      final result = await GpxUserImporter(
        baseUrl: 'https://example.test',
        accountId: 'acct-1',
        store: store,
        upload: ({
          required List<int> gpxBytes,
          required String flightUuid,
          void Function(int sent, int total)? onUploadProgress,
        }) async {
          sent = flightUuid;
          throw FlightVisException(
            'busy',
            statusCode: status,
            body: {'error': 'busy'},
            retryAfterRaw: '9',
          );
        },
      ).importBytes(bytes, es);
      expect(result.success, isFalse);
      expect(result.deferUpload, isTrue);
      expect(result.keepLocalCopy, isFalse);
      expect(result.flightId, isNull);
      expect(result.flightUuid, 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee');
      expect(result.flightUuid, sent);
      expect(result.message, es.importGpxServerBusy);
      expect(await store.uuidFor(accountId: 'acct-1', bytes: bytes), sent);
    }
  });

  test('403 stays an error and persists nothing', () async {
    final result = await GpxUserImporter(
      baseUrl: 'https://example.test',
      accountId: 'acct-1',
      store: _memoryStore(),
      upload: ({
        required List<int> gpxBytes,
        required String flightUuid,
        void Function(int sent, int total)? onUploadProgress,
      }) async {
        throw FlightVisException('no', statusCode: 403);
      },
    ).importBytes(utf8.encode(valid), es);
    expect(result.success, isFalse);
    expect(result.deferUpload, isFalse);
    expect(result.keepLocalCopy, isFalse);
    expect(result.flightId, isNull);
    expect(result.flightUuid, isNull);
    expect(result.message, gpxImportMessageForStatus(es, 403));
  });

  test('socket and client exceptions defer when the UUID exists', () async {
    final bytes = utf8.encode(valid);
    for (final error in [
      const SocketException('reset'),
      http.ClientException('closed'),
    ]) {
      String? sent;
      final store = _memoryStore(
        newUuid: () => 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff',
      );
      final result = await GpxUserImporter(
        baseUrl: 'https://example.test',
        accountId: 'acct-1',
        store: store,
        upload: ({
          required List<int> gpxBytes,
          required String flightUuid,
          void Function(int sent, int total)? onUploadProgress,
        }) async {
          sent = flightUuid;
          throw error;
        },
      ).importBytes(bytes, es);
      expect(result.deferUpload, isTrue);
      expect(result.flightUuid, sent);
      expect(result.message, es.importGpxServerBusy);
      expect(result.keepLocalCopy, isFalse);
      expect(await store.uuidFor(accountId: 'acct-1', bytes: bytes), sent);
    }
  });

  test('handshake and timeout stay network errors', () async {
    for (final error in [
      const HandshakeException('tls'),
      TimeoutException('slow'),
    ]) {
      final result = await GpxUserImporter(
        baseUrl: 'https://example.test',
        accountId: 'acct-1',
        store: _memoryStore(),
        upload: ({
          required List<int> gpxBytes,
          required String flightUuid,
          void Function(int sent, int total)? onUploadProgress,
        }) async {
          throw error;
        },
      ).importBytes(utf8.encode(valid), es);
      expect(result.deferUpload, isFalse);
      expect(result.flightUuid, isNull);
      expect(result.message, es.importGpxNetwork);
    }
  });

  test('a created import links to the returned flight id', () async {
    final importer = GpxUserImporter(
      baseUrl: 'https://example.test',
      accountId: 'acct-1',
      store: _memoryStore(),
      upload: ({
        required List<int> gpxBytes,
        required String flightUuid,
        void Function(int sent, int total)? onUploadProgress,
      }) async {
        return const ImportFlightResult(flightId: 'deadbeef', created: true);
      },
    );
    final result = await importer.importBytes(utf8.encode(valid), es);
    expect(result.success, isTrue);
    expect(result.alreadyImported, isFalse);
    expect(result.message, 'Vuelo importado.');
    expect(result.libraryUri, Uri.parse('https://example.test/deadbeef'));
  });

  test('network failures stay off the file contents', () async {
    final importer = GpxUserImporter(
      baseUrl: 'https://example.test',
      accountId: 'acct-1',
      store: _memoryStore(),
      upload: ({
        required List<int> gpxBytes,
        required String flightUuid,
        void Function(int sent, int total)? onUploadProgress,
      }) async {
        throw http.ClientException('offline');
      },
    );
    final result = await importer.importBytes(utf8.encode(valid), es);
    expect(result.success, isFalse);
    expect(result.deferUpload, isTrue);
    expect(result.flightUuid, isNotNull);
    expect(result.message, es.importGpxServerBusy);
    expect(result.message, isNot(contains('-33.4000')));
  });
}

GpxImportIdempotencyStore _memoryStore({
  int maxEntries = 8,
  int Function()? nowMs,
  String Function()? newUuid,
}) {
  String? json;
  return GpxImportIdempotencyStore(
    readJson: () async => json,
    writeJson: (value) async {
      json = value;
    },
    maxEntries: maxEntries,
    nowMs: nowMs,
    newUuid: newUuid,
  );
}
