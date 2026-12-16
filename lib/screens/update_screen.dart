import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_localizations.dart';
import '../l10n/pilot_l10n.dart';
import '../services/app_update.dart';
import '../services/apk_installer.dart';

abstract final class UpdateScreenKeys {
  static const check = Key('update-check-button');
  static const downloadApk = Key('update-download-apk-button');
  static const updateNow = Key('update-now-button');
  static const status = Key('update-status-text');
}

class UpdateScreen extends StatefulWidget {
  const UpdateScreen({
    super.key,
    required this.baseUrl,
    this.service,
    this.installer,
    this.installedVersionLoader,
    this.openUrl,
  });

  final String baseUrl;
  final AppUpdateService? service;
  final ApkInstaller? installer;
  final Future<({String version, String buildNumber})?> Function()? installedVersionLoader;
  final Future<bool> Function(Uri url)? openUrl;

  @override
  State<UpdateScreen> createState() => _UpdateScreenState();
}

class _UpdateScreenState extends State<UpdateScreen> {
  AppUpdateService? _service;
  ApkInstaller? _installer;
  AppRelease? _release;
  bool _isChecking = false;
  bool _isDownloading = false;
  int _received = 0;
  int? _total;
  UpdateCancelToken? _cancelToken;
  String? _installedVersion;
  String? _installedBuildNumber;
  String? _status;
  bool _statusIsError = false;

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? AppUpdateService(baseUrl: widget.baseUrl);
    _installer = widget.installer ?? MethodChannelApkInstaller();
    _loadInstalledVersion();
  }

  @override
  void dispose() {
    _cancelToken?.cancel();
    if (widget.service == null) {
      _service?.close();
    }
    super.dispose();
  }

  void _setStatus(String? text, {bool isError = true}) {
    if (!mounted) return;
    setState(() {
      _status = text;
      _statusIsError = isError;
    });
  }

  Future<void> _loadInstalledVersion() async {
    final installedVersion = await (widget.installedVersionLoader ?? _defaultInstalledVersionLoader)();
    if (mounted) {
      setState(() {
        _installedVersion = installedVersion?.version;
        _installedBuildNumber = installedVersion?.buildNumber;
      });
    }
  }

  Future<({String version, String buildNumber})?> _defaultInstalledVersionLoader() async {
    try {
      final info = await PackageInfo.fromPlatform();
      return (version: info.version, buildNumber: info.buildNumber);
    } catch (_) {
      return null;
    }
  }

  Future<void> _checkForUpdates() async {
    if (_isChecking || _isDownloading) return;

    setState(() {
      _isChecking = true;
      _release = null;
      _status = null;
    });

    try {
      final release = await _service!.fetchRelease();
      if (mounted) {
        setState(() {
          _release = release;
          _isChecking = false;
        });
      }
    } on AppUpdateException catch (e) {
      if (!mounted) return;
      setState(() => _isChecking = false);
      _setStatus(_failureText(context.pilotL10n, e));
    }
  }

  Future<void> _downloadAndUpdate() async {
    if (_release == null || _isDownloading) return;

    if (_release!.sha256 == null) {
      _setStatus(
        _failureText(
          context.pilotL10n,
          const AppUpdateException(AppUpdateFailure.missingSha256),
        ),
      );
      return;
    }

    final bool canInstall;
    try {
      canInstall = await _installer!.canRequestPackageInstalls();
    } on ApkInstallException {
      _setStatus(mounted ? context.pilotL10n.updateInstallFailed : null);
      return;
    }
    if (!mounted) return;
    if (!canInstall) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) {
          final dialogL10n = dialogContext.pilotL10n;
          return AlertDialog(
            title: Text(dialogL10n.updatePermissionDialogTitle),
            content: Text(dialogL10n.updatePermissionDialogBody),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(dialogL10n.updateCancelButton),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(dialogL10n.updatePermissionOpenSettings),
              ),
            ],
          );
        },
      );
      if (confirmed == true) {
        try {
          await _installer!.openUnknownSourcesSettings();
        } on ApkInstallException {
          _setStatus(mounted ? context.pilotL10n.updateInstallFailed : null);
        }
      }
      return;
    }

    setState(() {
      _isDownloading = true;
      _received = 0;
      _total = null;
      _cancelToken = UpdateCancelToken();
      _status = null;
    });

    try {
      final file = await _service!.downloadAndVerify(
        _release!,
        onProgress: (received, total) {
          if (mounted) {
            setState(() {
              _received = received;
              _total = total;
            });
          }
        },
        cancelToken: _cancelToken,
      );

      await _installer!.installApk(
        file.path,
        expectedVersionCode: _release!.versionCode,
      );
      if (mounted) {
        _setStatus(context.pilotL10n.updateInstallerLaunched, isError: false);
      }
    } on AppUpdateException catch (e) {
      if (mounted) {
        _setStatus(
          _failureText(context.pilotL10n, e),
          isError: e.failure != AppUpdateFailure.cancelled,
        );
      }
    } on ApkInstallException catch (e) {
      if (!mounted) return;
      if (e.code == 'verification_failed') {
        _setStatus(context.pilotL10n.updateVerificationFailed);
      } else {
        _setStatus(context.pilotL10n.updateInstallFailed);
      }
    } finally {
      if (mounted) {
        setState(() {
          _isDownloading = false;
          _cancelToken = null;
        });
      }
    }
  }

  Future<void> _downloadApk() async {
    if (_release == null) return;

    final success = await (widget.openUrl ?? _defaultOpenUrl)(_release!.apkUrl);
    if (!success && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.pilotL10n.updateOpenBrowserFailed)),
      );
    }
  }

  Future<bool> _defaultOpenUrl(Uri url) async {
    try {
      return await launchUrl(url, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  String _failureText(AppLocalizations l10n, AppUpdateException e) {
    switch (e.failure) {
      case AppUpdateFailure.offline:
        return l10n.updateErrorOffline;
      case AppUpdateFailure.httpError:
        return l10n.updateErrorHttp(e.statusCode ?? 0);
      case AppUpdateFailure.malformedMetadata:
        return l10n.updateErrorMalformed;
      case AppUpdateFailure.invalidApkUrl:
        return l10n.updateErrorInvalidUrl;
      case AppUpdateFailure.missingSha256:
        return l10n.updateErrorNoChecksum;
      case AppUpdateFailure.sha256Mismatch:
        return l10n.updateErrorChecksum;
      case AppUpdateFailure.sizeMismatch:
        return l10n.updateErrorSize;
      case AppUpdateFailure.cancelled:
        return l10n.updateCancelled;
      case AppUpdateFailure.storage:
        return l10n.updateErrorStorage;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    final installedBuild = parseInstalledBuild(_installedBuildNumber ?? '');

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.updateScreenTitle),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          ListTile(
            leading: const Icon(Icons.info_outline),
            title: Text(
              _installedVersion != null && _installedBuildNumber != null
                  ? l10n.updateInstalledVersion(_installedVersion!, _installedBuildNumber!)
                  : l10n.updateUnknownVersion,
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(
            key: UpdateScreenKeys.check,
            onPressed: _isChecking || _isDownloading ? null : _checkForUpdates,
            child: _isChecking
                ? const SizedBox(
                    height: 24,
                    width: 24,
                    child: CircularProgressIndicator(),
                  )
                : Text(l10n.updateCheckButton),
          ),
          if (_status != null) ...[
            const SizedBox(height: 16),
            Text(
              _status!,
              key: UpdateScreenKeys.status,
              style: TextStyle(
                color: _statusIsError ? Theme.of(context).colorScheme.error : null,
              ),
            ),
          ],
          if (_release != null) ...[
            const SizedBox(height: 16),
            if (installedBuild != null && !isNewerRelease(installedBuild: installedBuild, release: _release!))
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(l10n.updateUpToDate),
                ),
              )
            else
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.updateAvailableVersion(_release!.version),
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      if (_release!.message != null) ...[
                        const SizedBox(height: 8),
                        SelectableText(_release!.message!),
                      ],
                      if (_release!.size != null) ...[
                        const SizedBox(height: 8),
                        Text(l10n.updateSizeMiB((_release!.size! / (1024 * 1024)).toStringAsFixed(2))),
                      ],
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          OutlinedButton(
                            key: UpdateScreenKeys.downloadApk,
                            onPressed: _downloadApk,
                            child: Text(l10n.updateDownloadApkButton),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            key: UpdateScreenKeys.updateNow,
                            onPressed: _release!.sha256 == null || _isDownloading ? null : _downloadAndUpdate,
                            child: _isDownloading
                                ? const SizedBox(
                                    height: 24,
                                    width: 24,
                                    child: CircularProgressIndicator(),
                                  )
                                : Text(l10n.updateNowButton),
                          ),
                        ],
                      ),
                      if (_release!.sha256 == null) ...[
                        const SizedBox(height: 8),
                        Text(
                          l10n.updateNoChecksumHelper,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                      if (_isDownloading) ...[
                        const SizedBox(height: 16),
                        LinearProgressIndicator(
                          value: _total != null ? _received / _total! : null,
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                _total != null
                                    ? l10n.updateDownloadingPercent((_received / _total! * 100).round())
                                    : l10n.updateDownloadingMiB((_received / (1024 * 1024)).toStringAsFixed(2)),
                              ),
                            ),
                            TextButton(
                              onPressed: () => _cancelToken?.cancel(),
                              child: Text(l10n.updateCancelButton),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
