// GPX import checks use synthetic coordinates only.
import 'dart:convert';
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

  test('GPX validation rejects payloads over the server 413 limit', () {
    expect(GpxImportLimits.maxBytes, 10 * 1024 * 1024);
    expect(GpxImportLimits.maxMegabytes, 10);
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
      'El archivo es demasiado grande (máx. 10 MB)',
    );
    expect(
      gpxImportMessageForCheck(en, GpxCheckFailure.oversize),
      'The file is too large (max 10 MB)',
    );
  });

  test('bounded read stops at the server size cap', () async {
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
      'Este vuelo ya estaba importado',
    );
    expect(
      gpxImportMessageForStatus(es, 413),
      'El archivo es demasiado grande (máx. 10 MB)',
    );
    expect(
      gpxImportMessageForStatus(es, null, network: true),
      'No se pudo subir el archivo. Revisa tu conexión e inténtalo de nuevo.',
    );
    expect(gpxImportMessageForStatus(en, 400), 'The file is not a valid GPX');
    expect(gpxImportMessageForStatus(en, 401), contains('session expired'));
    expect(gpxImportMessageForStatus(en, 409), contains('already imported'));
    expect(gpxImportMessageForStatus(en, 413), contains('10 MB'));
    expect(
      gpxImportMessageForStatus(en, null, network: true),
      contains('connection'),
    );
  });

  test('guest gate blocks import until the pilot is signed in', () {
    expect(gpxImportRequiresSignIn(signedIn: false), isTrue);
    expect(gpxImportRequiresSignIn(signedIn: true), isFalse);
    expect(es.importGpxGuestPrompt, 'Inicia sesión para importar vuelos');
    expect(en.importGpxGuestPrompt, 'Sign in to import flights');
  });

  test('409 without a flight id opens the library list', () async {
    final store = _memoryStore();
    final importer = GpxUserImporter(
      baseUrl: 'https://example.test',
      accountId: 'acct-1',
      store: store,
      upload: ({
        required List<int> gpxBytes,
        required String flightUuid,
        void Function(int sent, int total)? onUploadProgress,
      }) async {
        throw FlightVisException(
          'uuid_conflict',
          statusCode: 409,
          body: {'error': 'uuid_conflict'},
        );
      },
    );
    final result = await importer.importBytes(utf8.encode(valid), es);
    expect(result.success, isTrue);
    expect(result.alreadyImported, isTrue);
    expect(result.message, 'Este vuelo ya estaba importado');
    expect(result.libraryUri, Uri.parse('https://example.test/'));
    expect(result.opensSpecificFlight, isFalse);
  });

  test('409 with a flight id links to that library slug', () async {
    final importer = GpxUserImporter(
      baseUrl: 'https://flight.heavenly.cl/',
      accountId: 'acct-1',
      store: _memoryStore(),
      upload: ({
        required List<int> gpxBytes,
        required String flightUuid,
        void Function(int sent, int total)? onUploadProgress,
      }) async {
        throw FlightVisException(
          'uuid_conflict',
          statusCode: 409,
          body: {'error': 'uuid_conflict', 'flightId': 'abc123'},
        );
      },
    );
    final result = await importer.importBytes(utf8.encode(valid), es);
    expect(result.libraryUri, Uri.parse('https://flight.heavenly.cl/abc123'));
    expect(result.libraryUri.toString(), isNot(contains('token')));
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
    expect(result.message, es.importGpxNetwork);
    expect(result.message, isNot(contains('-33.4000')));
  });
}

GpxImportIdempotencyStore _memoryStore({
  int maxEntries = 8,
  int Function()? nowMs,
}) {
  String? json;
  return GpxImportIdempotencyStore(
    readJson: () async => json,
    writeJson: (value) async {
      json = value;
    },
    maxEntries: maxEntries,
    nowMs: nowMs,
  );
}
