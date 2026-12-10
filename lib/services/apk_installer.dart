import 'package:flutter/services.dart';

/// Android bridge to install a downloaded, already verified APK.
abstract class ApkInstaller {
  /// `PackageManager.canRequestPackageInstalls()` for this app.
  Future<bool> canRequestPackageInstalls();

  /// Opens the "install unknown apps" settings page for this package.
  Future<void> openUnknownSourcesSettings();

  /// Launches the system package installer for the verified APK at [path],
  /// which must live in the app cache `updates/` directory. [expectedVersionCode]
  /// must match the release metadata version code the APK was downloaded for.
  Future<void> installApk(String path, {required int expectedVersionCode});
}

/// Failure reported by the native installer bridge.
class ApkInstallException implements Exception {
  const ApkInstallException(this.code, [this.message]);

  final String code;
  final String? message;

  @override
  String toString() => 'ApkInstallException($code, $message)';
}

/// [ApkInstaller] backed by `MainActivity` over a [MethodChannel].
class MethodChannelApkInstaller implements ApkInstaller {
  static const MethodChannel _defaultChannel =
      MethodChannel('cl.heavenly.flightvis/app_update');

  final MethodChannel _channel;

  MethodChannelApkInstaller({MethodChannel? channel})
      : _channel = channel ?? _defaultChannel;

  @override
  Future<bool> canRequestPackageInstalls() async {
    try {
      final result = await _channel.invokeMethod<bool>('canRequestPackageInstalls');
      return result ?? false;
    } on PlatformException catch (e) {
      throw ApkInstallException(e.code, e.message);
    } on MissingPluginException {
      throw const ApkInstallException('unsupported');
    }
  }

  @override
  Future<void> openUnknownSourcesSettings() async {
    try {
      await _channel.invokeMethod('openUnknownSourcesSettings');
    } on PlatformException catch (e) {
      throw ApkInstallException(e.code, e.message);
    } on MissingPluginException {
      throw const ApkInstallException('unsupported');
    }
  }

  @override
  Future<void> installApk(String path, {required int expectedVersionCode}) async {
    try {
      await _channel.invokeMethod('installApk', {
        'path': path,
        'expectedVersionCode': expectedVersionCode,
      });
    } on PlatformException catch (e) {
      throw ApkInstallException(e.code, e.message);
    } on MissingPluginException {
      throw const ApkInstallException('unsupported');
    }
  }
}
