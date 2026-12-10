import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

enum AppUpdateFailure {
  offline,
  httpError,
  malformedMetadata,
  invalidApkUrl,
  missingSha256,
  sha256Mismatch,
  sizeMismatch,
  cancelled,
  storage
}

class AppUpdateException implements Exception {
  const AppUpdateException(this.failure, {this.statusCode});
  final AppUpdateFailure failure;
  final int? statusCode;

  @override
  String toString() {
    final buffer = StringBuffer('AppUpdateException($failure');
    if (statusCode != null) {
      buffer.write(', statusCode=$statusCode');
    }
    buffer.write(')');
    return buffer.toString();
  }
}

class AppRelease {
  const AppRelease({
    required this.available,
    required this.version,
    required this.versionCode,
    required this.apkUrl,
    this.sha256,
    this.size,
    this.message,
  });

  final bool available;
  final String version;
  final int versionCode;
  final Uri apkUrl;
  final String? sha256;
  final int? size;
  final String? message;

  factory AppRelease.parse(String body, {required Uri origin}) {
    final Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }
    if (json is! Map<String, dynamic>) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }

    final available = json['available'];
    if (available is! bool) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }

    final version = json['version'];
    if (version is! String || version.isEmpty) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }

    final versionCode = json['versionCode'];
    if (versionCode is! num || versionCode <= 0 || versionCode is! int && versionCode != versionCode.toInt()) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }

    final apkUrl = json['apkUrl'];
    if (available && (apkUrl is! String || apkUrl.isEmpty || Uri.tryParse(apkUrl) == null)) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }

    final sha256 = json['sha256'];
    if (sha256 != null && (sha256 is! String || !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(sha256))) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }

    final size = json['size'];
    if (size != null && (size is! num || size <= 0 || size is! int && size != size.toInt())) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }

    final message = json['message'];
    if (message != null && message is! String) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }

    final parsedApkUrl = available ? origin.resolve(apkUrl as String) : origin;
    if (!_isSameHttpsOrigin(parsedApkUrl, origin)) {
      throw const AppUpdateException(AppUpdateFailure.invalidApkUrl);
    }

    return AppRelease(
      available: available,
      version: version,
      versionCode: versionCode.toInt(),
      apkUrl: parsedApkUrl,
      sha256: (sha256 as String?)?.toLowerCase(),
      size: (size as num?)?.toInt(),
      message: message as String?,
    );
  }
}

int? parseInstalledBuild(String buildNumber) {
  final parsed = int.tryParse(buildNumber);
  if (parsed != null && parsed > 0) {
    return parsed;
  }
  return null;
}

bool isNewerRelease({required int installedBuild, required AppRelease release}) {
  return release.available && release.versionCode > installedBuild;
}

class UpdateCancelToken {
  bool _isCancelled = false;

  bool get isCancelled => _isCancelled;

  void cancel() {
    _isCancelled = true;
  }
}

class AppUpdateService {
  AppUpdateService({
    required String baseUrl,
    http.Client? httpClient,
    Future<Directory> Function()? cacheDirectory,
    this.requestTimeout = const Duration(seconds: 20),
    this.maxApkBytes = defaultMaxApkBytes,
  })  : _httpClient = httpClient ?? http.Client(),
        _cacheDirectory = cacheDirectory ?? getTemporaryDirectory,
        _ownsClient = httpClient == null,
        _validOrigin = _parseHttpsOrigin(baseUrl);

  final http.Client _httpClient;
  final Future<Directory> Function() _cacheDirectory;
  final Duration requestTimeout;
  final int maxApkBytes;
  final bool _ownsClient;
  final Uri? _validOrigin;

  /// Server origin (scheme, host, port only), or an empty [Uri] when the
  /// configured base URL is not https; every network call then throws
  /// [AppUpdateFailure.invalidApkUrl].
  Uri get origin => _validOrigin ?? Uri();

  /// Release metadata location on the configured origin.
  Uri get metadataUrl => origin.resolve(metadataPath);

  static const String metadataPath = '/app/app-release.json';
  static const int maxMetadataBytes = 64 * 1024;
  static const int defaultMaxApkBytes = 300 * 1024 * 1024;

  Future<AppRelease> fetchRelease() async {
    if (_validOrigin == null) {
      throw const AppUpdateException(AppUpdateFailure.invalidApkUrl);
    }
    try {
      final request = http.Request('GET', metadataUrl)
        ..followRedirects = false;
      final response = await _httpClient.send(request).timeout(requestTimeout);
      if (response.statusCode >= 300 && response.statusCode < 400) {
        await response.stream.drain<Object?>();
        throw AppUpdateException(AppUpdateFailure.httpError, statusCode: response.statusCode);
      }
      if (response.statusCode != 200) {
        await response.stream.drain<Object?>();
        throw AppUpdateException(AppUpdateFailure.httpError, statusCode: response.statusCode);
      }
      final body = await _readLimitedUtf8(response.stream, maxMetadataBytes);
      return AppRelease.parse(body, origin: origin);
    } on SocketException catch (_) {
      throw const AppUpdateException(AppUpdateFailure.offline);
    } on TimeoutException catch (_) {
      throw const AppUpdateException(AppUpdateFailure.offline);
    } on http.ClientException catch (_) {
      throw const AppUpdateException(AppUpdateFailure.offline);
    } on FormatException catch (_) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    } on AppUpdateException {
      rethrow;
    } catch (_) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }
  }

  Future<File> downloadAndVerify(
    AppRelease release, {
    void Function(int received, int? total)? onProgress,
    UpdateCancelToken? cancelToken,
  }) async {
    if (release.sha256 == null) {
      throw const AppUpdateException(AppUpdateFailure.missingSha256);
    }

    if (_validOrigin == null || !_isSameHttpsOrigin(release.apkUrl, origin)) {
      throw const AppUpdateException(AppUpdateFailure.invalidApkUrl);
    }

    if (cancelToken?.isCancelled ?? false) {
      throw const AppUpdateException(AppUpdateFailure.cancelled);
    }

    final Directory updatesDir;
    try {
      final cacheDir = await _cacheDirectory();
      updatesDir = Directory('${cacheDir.path}/updates');
      await updatesDir.create(recursive: true);
      await updatesDir.delete(recursive: true);
      await updatesDir.create(recursive: true);
    } on Exception catch (_) {
      throw const AppUpdateException(AppUpdateFailure.storage);
    }

    final partFile = File('${updatesDir.path}/flightvis-${release.versionCode}.apk.part');
    final finalFile = File('${updatesDir.path}/flightvis-${release.versionCode}.apk');

    bool success = false;
    bool sinkClosed = false;
    IOSink? sink;
    try {
      final request = http.Request('GET', release.apkUrl)
        ..followRedirects = false;
      final response = await _httpClient.send(request).timeout(requestTimeout);
      if (response.statusCode >= 300 && response.statusCode < 400) {
        await response.stream.drain<Object?>();
        throw AppUpdateException(AppUpdateFailure.invalidApkUrl, statusCode: response.statusCode);
      }
      if (response.statusCode != 200) {
        await response.stream.drain<Object?>();
        throw AppUpdateException(AppUpdateFailure.httpError, statusCode: response.statusCode);
      }

      final contentLength = response.contentLength;
      final total = release.size ?? contentLength;
      final maxSize = effectiveApkDownloadCap(
        declaredSize: release.size,
        maxApkBytes: maxApkBytes,
      );
      sink = partFile.openWrite();
      final digestSink = _DigestSink();
      final sha256Converter = sha256.startChunkedConversion(digestSink);

      int received = 0;
      await for (final chunk in response.stream.timeout(requestTimeout)) {
        if (cancelToken?.isCancelled ?? false) {
          await sink.close();
          sinkClosed = true;
          await _deleteQuietly(partFile);
          throw const AppUpdateException(AppUpdateFailure.cancelled);
        }

        received += chunk.length;
        if (received > maxSize) {
          await sink.close();
          sinkClosed = true;
          await _deleteQuietly(partFile);
          throw const AppUpdateException(AppUpdateFailure.sizeMismatch);
        }

        sink.add(chunk);
        sha256Converter.add(chunk);
        onProgress?.call(received, total);
      }

      if (cancelToken?.isCancelled ?? false) {
        await sink.close();
        sinkClosed = true;
        await _deleteQuietly(partFile);
        throw const AppUpdateException(AppUpdateFailure.cancelled);
      }

      await sink.close();
      sinkClosed = true;
      sha256Converter.close();

      if (release.size != null && received != release.size!) {
        await _deleteQuietly(partFile);
        throw const AppUpdateException(AppUpdateFailure.sizeMismatch);
      }

      final digest = digestSink.digest.toString();
      if (digest != release.sha256) {
        await _deleteQuietly(partFile);
        throw const AppUpdateException(AppUpdateFailure.sha256Mismatch);
      }

      await partFile.rename(finalFile.path);
      success = true;
      return finalFile;
    } on SocketException catch (_) {
      if (!sinkClosed && sink != null) await sink.close();
      await _deleteQuietly(partFile);
      throw const AppUpdateException(AppUpdateFailure.offline);
    } on TimeoutException catch (_) {
      if (!sinkClosed && sink != null) await sink.close();
      await _deleteQuietly(partFile);
      throw const AppUpdateException(AppUpdateFailure.offline);
    } on http.ClientException catch (_) {
      if (!sinkClosed && sink != null) await sink.close();
      await _deleteQuietly(partFile);
      throw const AppUpdateException(AppUpdateFailure.offline);
    } on IOException catch (_) {
      if (!sinkClosed && sink != null) await sink.close();
      await _deleteQuietly(partFile);
      throw const AppUpdateException(AppUpdateFailure.storage);
    } on AppUpdateException {
      rethrow;
    } catch (_) {
      if (!sinkClosed && sink != null) await sink.close();
      await _deleteQuietly(partFile);
      throw const AppUpdateException(AppUpdateFailure.storage);
    } finally {
      if (!success) {
        await _deleteQuietly(partFile);
      }
    }
  }

  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? _digest;

  Digest get digest => _digest!;

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}

bool _isSameHttpsOrigin(Uri url, Uri origin) {
  return url.scheme == 'https' &&
      url.userInfo.isEmpty &&
      url.host.toLowerCase() == origin.host.toLowerCase() &&
      url.port == origin.port;
}

Future<void> _deleteQuietly(File f) async {
  try {
    if (await f.exists()) {
      await f.delete();
    }
  } catch (_) {}
}

/// Origin of an https [baseUrl], or null when it is not https or has no host.
/// Hard download cap: never exceed [maxApkBytes], even when metadata claims a larger [declaredSize].
int effectiveApkDownloadCap({int? declaredSize, required int maxApkBytes}) {
  return math.min(declaredSize ?? maxApkBytes, maxApkBytes);
}

Future<String> _readLimitedUtf8(Stream<List<int>> stream, int maxBytes) async {
  final bytes = <int>[];
  await for (final chunk in stream) {
    if (bytes.length + chunk.length > maxBytes) {
      throw const AppUpdateException(AppUpdateFailure.malformedMetadata);
    }
    bytes.addAll(chunk);
  }
  return utf8.decode(bytes);
}

Uri? _parseHttpsOrigin(String baseUrl) {
  final uri = Uri.tryParse(baseUrl.trim());
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return null;
  if (uri.userInfo.isNotEmpty) return null;
  return Uri(scheme: 'https', host: uri.host, port: uri.hasPort ? uri.port : null);
}
