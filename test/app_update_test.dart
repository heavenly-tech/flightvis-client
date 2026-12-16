import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:flight_vis/services/app_update.dart';

const _absent = Object();

class _FakeClient extends http.BaseClient {
  _FakeClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _handler;
  final List<Uri> _requests = [];

  List<Uri> get requests => List.unmodifiable(_requests);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    _requests.add(request.url);
    return _handler(request);
  }
}

http.StreamedResponse _resp(int statusCode, {Uint8List? bytes, String? body, Map<String, String>? headers}) {
  final stream = bytes != null ? Stream.value(bytes) : Stream.value(utf8.encode(body ?? ''));
  return http.StreamedResponse(stream, statusCode, headers: headers ?? const <String, String>{});
}

Matcher _throwsFailure(AppUpdateFailure f) => throwsA(isA<AppUpdateException>().having((e) => e.failure, 'failure', f));

Matcher _throwsFailureWithStatus(AppUpdateFailure f, int statusCode) =>
    throwsA(isA<AppUpdateException>().having((e) => e.failure, 'failure', f).having((e) => e.statusCode, 'statusCode', statusCode));

final String _defaultSha = sha256.convert(utf8.encode('test')).toString();

String _json({Object? available, Object? version, Object? versionCode, Object? apkUrl, Object? sha256, Object? size, Object? message}) {
  final json = <String, Object?>{
    'available': available ?? true,
    'version': version ?? '1.7.2+12',
    'versionCode': versionCode ?? 12,
    'apkUrl': apkUrl ?? '/app/flightvis.apk',
    'sha256': sha256 ?? _defaultSha,
    'size': size ?? 1024,
    'message': message ?? 'Test message',
  };
  if (available == _absent) json.remove('available');
  if (version == _absent) json.remove('version');
  if (versionCode == _absent) json.remove('versionCode');
  if (apkUrl == _absent) json.remove('apkUrl');
  if (sha256 == _absent) json.remove('sha256');
  if (size == _absent) json.remove('size');
  if (message == _absent) json.remove('message');
  return jsonEncode(json);
}

void main() {
  late _FakeClient client;
  late Directory tmpDir;
  late AppUpdateService service;

  setUp(() async {
    client = _FakeClient((request) async {
      if (request.url.path == AppUpdateService.metadataPath) {
        return _resp(200, body: _json());
      } else if (request.url.path == '/app/flightvis.apk') {
        return _resp(200, bytes: utf8.encode('test'));
      }
      return _resp(404);
    });
    tmpDir = await Directory.systemTemp.createTemp();
    service = AppUpdateService(
      baseUrl: 'https://flight.heavenly.cl',
      httpClient: client,
      cacheDirectory: () async => tmpDir,
    );
  });

  tearDown(() async {
    await tmpDir.delete(recursive: true);
    service.close();
  });

  group('download caps', () {
    test('effectiveApkDownloadCap respects 300 MiB hard ceiling', () {
      const cap = AppUpdateService.defaultMaxApkBytes;
      expect(effectiveApkDownloadCap(declaredSize: 1024, maxApkBytes: cap), 1024);
      expect(effectiveApkDownloadCap(declaredSize: cap + 1, maxApkBytes: cap), cap);
      expect(effectiveApkDownloadCap(maxApkBytes: cap), cap);
    });
  });

  group('version comparison', () {
    test('parseInstalledBuild', () {
      expect(parseInstalledBuild('12'), 12);
      expect(parseInstalledBuild(''), isNull);
      expect(parseInstalledBuild('abc'), isNull);
      expect(parseInstalledBuild('0'), isNull);
      expect(parseInstalledBuild('-3'), isNull);
    });

    test('isNewerRelease', () {
      final release = AppRelease.parse(_json(), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(isNewerRelease(installedBuild: 12, release: release), isFalse);
      expect(isNewerRelease(installedBuild: 11, release: release), isTrue);
      expect(isNewerRelease(installedBuild: 13, release: release), isFalse);
      final unavailableRelease = AppRelease.parse(_json(available: false), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(isNewerRelease(installedBuild: 11, release: unavailableRelease), isFalse);
    });

    test('AppRelease.parse', () {
      final release = AppRelease.parse(_json(), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.available, isTrue);
      expect(release.version, '1.7.2+12');
      expect(release.versionCode, 12);
      expect(release.apkUrl, Uri.parse('https://flight.heavenly.cl/app/flightvis.apk'));
      expect(release.sha256, sha256.convert(utf8.encode('test')).toString());
      expect(release.size, 1024);
      expect(release.message, 'Test message');
    });
  });

  group('metadata parsing', () {
    test('valid metadata', () {
      final release = AppRelease.parse(_json(), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.available, isTrue);
      expect(release.version, '1.7.2+12');
      expect(release.versionCode, 12);
      expect(release.apkUrl, Uri.parse('https://flight.heavenly.cl/app/flightvis.apk'));
      expect(release.sha256, sha256.convert(utf8.encode('test')).toString());
      expect(release.size, 1024);
      expect(release.message, 'Test message');
    });

    test('relative apkUrl', () {
      final release = AppRelease.parse(_json(apkUrl: '/app/flightvis.apk'), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.apkUrl, Uri.parse('https://flight.heavenly.cl/app/flightvis.apk'));
    });

    test('uppercase sha256', () {
      final release = AppRelease.parse(_json(sha256: sha256.convert(utf8.encode('test')).toString().toUpperCase()), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.sha256, sha256.convert(utf8.encode('test')).toString());
    });

    test('missing sha256', () {
      final release = AppRelease.parse(_json(sha256: _absent), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.sha256, isNull);
    });

    test('missing size', () {
      final release = AppRelease.parse(_json(size: _absent), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.size, isNull);
    });

    test('missing message', () {
      final release = AppRelease.parse(_json(message: _absent), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.message, isNull);
    });

    test('available false', () {
      final release = AppRelease.parse(_json(available: false, apkUrl: _absent), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.available, isFalse);
      expect(release.apkUrl, Uri.parse('https://flight.heavenly.cl'));
    });

    test('not JSON', () {
      expect(() => AppRelease.parse('not json', origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('JSON array', () {
      expect(() => AppRelease.parse('[]', origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('missing versionCode', () {
      expect(() => AppRelease.parse(_json(versionCode: _absent), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('versionCode as string', () {
      expect(() => AppRelease.parse(_json(versionCode: '12'), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('versionCode 0', () {
      expect(() => AppRelease.parse(_json(versionCode: 0), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('versionCode 12.5', () {
      expect(() => AppRelease.parse(_json(versionCode: 12.5), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('available as string', () {
      expect(() => AppRelease.parse(_json(available: 'true'), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('empty version', () {
      expect(() => AppRelease.parse(_json(version: ''), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('sha256 too short', () {
      expect(() => AppRelease.parse(_json(sha256: 'a' * 63), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('sha256 non-hex', () {
      expect(() => AppRelease.parse(_json(sha256: 'g' * 64), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('size negative', () {
      expect(() => AppRelease.parse(_json(size: -1), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('apkUrl missing while available true', () {
      expect(() => AppRelease.parse(_json(apkUrl: _absent), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('apkUrl number', () {
      expect(() => AppRelease.parse(_json(apkUrl: 123), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });

    test('fetchRelease 200', () async {
      final release = await service.fetchRelease();
      expect(release.available, isTrue);
      expect(release.version, '1.7.2+12');
      expect(release.versionCode, 12);
      expect(release.apkUrl, Uri.parse('https://flight.heavenly.cl/app/flightvis.apk'));
      expect(release.sha256, sha256.convert(utf8.encode('test')).toString());
      expect(release.size, 1024);
      expect(release.message, 'Test message');
      expect(client.requests, [service.metadataUrl]);
    });

    test('fetchRelease 404', () async {
      client = _FakeClient((request) async => _resp(404));
      service = AppUpdateService(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: client,
        cacheDirectory: () async => tmpDir,
      );
      await expectLater(service.fetchRelease(), _throwsFailureWithStatus(AppUpdateFailure.httpError, 404));
    });

    test('fetchRelease 302', () async {
      client = _FakeClient((request) async => _resp(302));
      service = AppUpdateService(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: client,
        cacheDirectory: () async => tmpDir,
      );
      await expectLater(service.fetchRelease(), _throwsFailureWithStatus(AppUpdateFailure.httpError, 302));
    });

    test('fetchRelease SocketException', () async {
      client = _FakeClient((request) async => throw SocketException('test'));
      service = AppUpdateService(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: client,
        cacheDirectory: () async => tmpDir,
      );
      await expectLater(service.fetchRelease(), _throwsFailure(AppUpdateFailure.offline));
    });

    test('fetchRelease http.ClientException', () async {
      client = _FakeClient((request) async => throw http.ClientException('test'));
      service = AppUpdateService(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: client,
        cacheDirectory: () async => tmpDir,
      );
      await expectLater(service.fetchRelease(), _throwsFailure(AppUpdateFailure.offline));
    });

    test('fetchRelease oversized body', () async {
      client = _FakeClient((request) async => _resp(200, body: 'a' * 65 * 1024));
      service = AppUpdateService(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: client,
        cacheDirectory: () async => tmpDir,
      );
      await expectLater(service.fetchRelease(), _throwsFailure(AppUpdateFailure.malformedMetadata));
    });
  });

  group('same-origin APK URL', () {
    test('cross-origin apkUrl', () {
      expect(() => AppRelease.parse(_json(apkUrl: 'https://evil.example/app/flightvis.apk'), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.invalidApkUrl));
    });

    test('http apkUrl', () {
      expect(() => AppRelease.parse(_json(apkUrl: 'http://flight.heavenly.cl/app/flightvis.apk'), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.invalidApkUrl));
    });

    test('relative cross-origin apkUrl', () {
      expect(() => AppRelease.parse(_json(apkUrl: '//evil.example/x.apk'), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.invalidApkUrl));
    });

    test('subdomain apkUrl', () {
      expect(() => AppRelease.parse(_json(apkUrl: 'https://flight.heavenly.cl.evil.example/x.apk'), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.invalidApkUrl));
    });

    test('userinfo apkUrl', () {
      expect(() => AppRelease.parse(_json(apkUrl: 'https://user:pw@flight.heavenly.cl/x.apk'), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.invalidApkUrl));
    });

    test('port apkUrl', () {
      expect(() => AppRelease.parse(_json(apkUrl: 'https://flight.heavenly.cl:8443/x.apk'), origin: Uri.parse('https://flight.heavenly.cl')), _throwsFailure(AppUpdateFailure.invalidApkUrl));
    });

    test('same-origin apkUrl', () {
      final release = AppRelease.parse(_json(apkUrl: 'https://flight.heavenly.cl/app/flightvis.apk'), origin: Uri.parse('https://flight.heavenly.cl'));
      expect(release.apkUrl, Uri.parse('https://flight.heavenly.cl/app/flightvis.apk'));
    });

    test('downloadAndVerify cross-origin', () async {
      final release = AppRelease(
        available: true,
        version: '9.9.9+99',
        versionCode: 99,
        apkUrl: Uri.parse('https://evil.example/app/flightvis.apk'),
        sha256: _defaultSha,
        size: 4,
      );
      await expectLater(service.downloadAndVerify(release), _throwsFailure(AppUpdateFailure.invalidApkUrl));
      expect(client.requests, isEmpty);
    });

    test('fetchRelease with http baseUrl', () async {
      service = AppUpdateService(
        baseUrl: 'http://flight.heavenly.cl',
        httpClient: client,
        cacheDirectory: () async => tmpDir,
      );
      await expectLater(service.fetchRelease(), _throwsFailure(AppUpdateFailure.invalidApkUrl));
    });
  });

  group('download and verify', () {
    final origin = Uri.parse('https://flight.heavenly.cl');
    final apkBytes = utf8.encode('test');
    late AppRelease release;
    late Directory updatesDir;

    AppUpdateService serviceFor(_FakeClient fake) => AppUpdateService(
          baseUrl: 'https://flight.heavenly.cl',
          httpClient: fake,
          cacheDirectory: () async => tmpDir,
        );

    Future<List<String>> updateFiles() async {
      if (!await updatesDir.exists()) return <String>[];
      return [
        for (final e in updatesDir.listSync(recursive: true)) e.path.split('/').last,
      ];
    }

    setUp(() {
      updatesDir = Directory('${tmpDir.path}/updates');
      release = AppRelease.parse(
        _json(versionCode: 13, size: apkBytes.length),
        origin: origin,
      );
    });

    test('success writes the verified APK and leaves no .part file', () async {
      final fake = _FakeClient((request) async => http.StreamedResponse(
            Stream.fromIterable([apkBytes.sublist(0, 2), apkBytes.sublist(2)]),
            200,
          ));
      final progress = <int>[];
      final file = await serviceFor(fake).downloadAndVerify(
        release,
        onProgress: (received, total) => progress.add(received),
      );
      expect(file.path, '${tmpDir.path}/updates/flightvis-13.apk');
      expect(await file.readAsBytes(), apkBytes);
      expect(progress, [2, 4]);
      expect(await updateFiles(), ['flightvis-13.apk']);
      expect(fake.requests, [release.apkUrl]);
    });

    test('sha256 mismatch is rejected and the file deleted', () async {
      final wrong = AppRelease.parse(
        _json(
          versionCode: 13,
          size: apkBytes.length,
          sha256: sha256.convert(utf8.encode('wrong')).toString(),
        ),
        origin: origin,
      );
      await expectLater(
        service.downloadAndVerify(wrong),
        _throwsFailure(AppUpdateFailure.sha256Mismatch),
      );
      expect(await updateFiles(), isEmpty);
    });

    test('missing sha256 is reported, not skipped, with zero requests', () async {
      final noHash = AppRelease.parse(
        _json(versionCode: 13, sha256: _absent),
        origin: origin,
      );
      expect(noHash.sha256, isNull);
      await expectLater(
        service.downloadAndVerify(noHash),
        _throwsFailure(AppUpdateFailure.missingSha256),
      );
      expect(client.requests, isEmpty);
      expect(await updateFiles(), isEmpty);
    });

    test('size shorter than declared is rejected', () async {
      final bigger = AppRelease.parse(
        _json(versionCode: 13, size: 1025),
        origin: origin,
      );
      await expectLater(
        service.downloadAndVerify(bigger),
        _throwsFailure(AppUpdateFailure.sizeMismatch),
      );
      expect(await updateFiles(), isEmpty);
    });

    test('download exceeds hard cap even when metadata claims more', () async {
      const smallCap = 1024;
      final hugeRelease = AppRelease.parse(
        _json(
          versionCode: 13,
          size: smallCap + 512,
          sha256: sha256.convert(Uint8List.fromList(List.filled(smallCap + 512, 9))).toString(),
        ),
        origin: origin,
      );
      final oversized = Uint8List.fromList(List<int>.filled(smallCap + 1, 9));
      final fake = _FakeClient((request) async => _resp(200, bytes: oversized));
      final capped = AppUpdateService(
        baseUrl: 'https://flight.heavenly.cl',
        httpClient: fake,
        cacheDirectory: () async => tmpDir,
        maxApkBytes: smallCap,
      );
      await expectLater(
        capped.downloadAndVerify(hugeRelease),
        _throwsFailure(AppUpdateFailure.sizeMismatch),
      );
      capped.close();
      expect(await updateFiles(), isEmpty);
    });

    test('body bigger than declared size is rejected', () async {
      final fake = _FakeClient((request) async => _resp(
            200,
            bytes: Uint8List.fromList(List<int>.filled(2048, 7)),
          ));
      final small = AppRelease.parse(
        _json(versionCode: 13, size: 1024),
        origin: origin,
      );
      await expectLater(
        serviceFor(fake).downloadAndVerify(small),
        _throwsFailure(AppUpdateFailure.sizeMismatch),
      );
      expect(await updateFiles(), isEmpty);
    });

    test('a redirect on the APK request is refused', () async {
      final fake = _FakeClient((request) async => _resp(
            302,
            headers: {'location': 'https://evil.example/flightvis.apk'},
          ));
      await expectLater(
        serviceFor(fake).downloadAndVerify(release),
        _throwsFailure(AppUpdateFailure.invalidApkUrl),
      );
      expect(fake.requests, hasLength(1));
      expect(await updateFiles(), isEmpty);
    });

    test('HTTP error status is reported', () async {
      final fake = _FakeClient((request) async => _resp(500));
      await expectLater(
        serviceFor(fake).downloadAndVerify(release),
        _throwsFailureWithStatus(AppUpdateFailure.httpError, 500),
      );
      expect(await updateFiles(), isEmpty);
    });

    test('network failure mid-download is offline and cleans up', () async {
      Stream<List<int>> broken() async* {
        yield apkBytes.sublist(0, 2);
        throw const SocketException('connection reset');
      }

      final fake = _FakeClient((request) async => http.StreamedResponse(broken(), 200));
      await expectLater(
        serviceFor(fake).downloadAndVerify(release),
        _throwsFailure(AppUpdateFailure.offline),
      );
      expect(await updateFiles(), isEmpty);
    });

    test('cancel mid-stream stops, deletes the partial file', () async {
      final token = UpdateCancelToken();
      final fake = _FakeClient((request) async => http.StreamedResponse(
            Stream.fromIterable([apkBytes.sublist(0, 2), apkBytes.sublist(2)]),
            200,
          ));
      await expectLater(
        serviceFor(fake).downloadAndVerify(
          release,
          cancelToken: token,
          onProgress: (received, total) => token.cancel(),
        ),
        _throwsFailure(AppUpdateFailure.cancelled),
      );
      expect(await updateFiles(), isEmpty);
    });

    test('cancel before start makes no request', () async {
      final token = UpdateCancelToken()..cancel();
      await expectLater(
        service.downloadAndVerify(release, cancelToken: token),
        _throwsFailure(AppUpdateFailure.cancelled),
      );
      expect(client.requests, isEmpty);
    });

    test('stale files in the updates dir are removed first', () async {
      await updatesDir.create(recursive: true);
      await File('${updatesDir.path}/old.apk').writeAsString('stale');
      await Directory('${updatesDir.path}/sub').create();
      final fake = _FakeClient((request) async => _resp(200, bytes: Uint8List.fromList(apkBytes)));
      await serviceFor(fake).downloadAndVerify(release);
      expect(await updateFiles(), ['flightvis-13.apk']);
    });
  });
}
