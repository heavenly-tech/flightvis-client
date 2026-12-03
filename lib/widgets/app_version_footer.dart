import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../ci_test_keys.dart';

/// Small home-screen label read from the platform package info at runtime.
///
/// Renders nothing until [PackageInfo] is available, including when the
/// platform lookup fails.
class AppVersionFooter extends StatefulWidget {
  const AppVersionFooter({super.key});

  /// `v1.7.0 (10)` when both parts are present. Null when [version] is empty.
  @visibleForTesting
  static String? formatLabel({
    required String version,
    required String buildNumber,
  }) {
    final trimmedVersion = version.trim();
    if (trimmedVersion.isEmpty) return null;
    final trimmedBuild = buildNumber.trim();
    if (trimmedBuild.isEmpty) return 'v$trimmedVersion';
    return 'v$trimmedVersion ($trimmedBuild)';
  }

  @override
  State<AppVersionFooter> createState() => _AppVersionFooterState();
}

class _AppVersionFooterState extends State<AppVersionFooter> {
  late final Future<PackageInfo?> _info = _load();

  Future<PackageInfo?> _load() async {
    try {
      return await PackageInfo.fromPlatform();
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<PackageInfo?>(
      future: _info,
      builder: (context, snapshot) {
        final info = snapshot.data;
        if (info == null) return const SizedBox.shrink();
        final label = AppVersionFooter.formatLabel(
          version: info.version,
          buildNumber: info.buildNumber,
        );
        if (label == null) return const SizedBox.shrink();
        final theme = Theme.of(context);
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              label,
              key: FlightVisTestKeys.hubVersionFooter,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        );
      },
    );
  }
}
