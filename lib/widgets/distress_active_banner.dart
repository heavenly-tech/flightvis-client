import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../l10n/app_localizations.dart';
import '../l10n/pilot_l10n.dart';
import '../services/distress_controller.dart';

class DistressActiveBanner extends StatelessWidget {
  const DistressActiveBanner({
    super.key,
    required this.controller,
    required this.onCancelConfirmed,
  });

  final DistressController controller;
  final Future<void> Function() onCancelConfirmed;

  String _statusLabel(DistressSendStatus status, AppLocalizations l10n) {
    return switch (status) {
      DistressSendStatus.sent => l10n.distressStatusSent,
      DistressSendStatus.queued => l10n.distressStatusQueued,
      DistressSendStatus.retrying => l10n.distressStatusRetrying,
      DistressSendStatus.failed => l10n.distressStatusFailed,
      DistressSendStatus.idle => '',
    };
  }

  Future<void> _confirmCancel(BuildContext context) async {
    final l10n = context.pilotL10n;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.distressCancelDialogTitle),
        content: Text(l10n.distressCancelDialogBody),
        actions: [
          TextButton(
            key: FlightVisTestKeys.distressCancelDialogDismiss,
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.cancelButton),
          ),
          FilledButton(
            key: FlightVisTestKeys.distressCancelDialogConfirm,
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.distressCancelAlertAction),
          ),
        ],
      ),
    );
    if (ok == true) {
      await onCancelConfirmed();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!controller.isActive) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final l10n = context.pilotL10n;
    final status = _statusLabel(controller.sendStatus, l10n);
    final resolved = controller.resolvedBy;

    return Material(
      key: FlightVisTestKeys.distressActiveBanner,
      color: theme.colorScheme.error,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.distressActiveBannerTitle,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.onError,
                  fontWeight: FontWeight.bold,
                ),
              ),
              if (status.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  status,
                  key: FlightVisTestKeys.distressSendStatus,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onError,
                  ),
                ),
              ],
              if (resolved != null && resolved.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  l10n.distressResolvedByLine(resolved),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onError,
                  ),
                ),
              ],
              const SizedBox(height: 8),
              OutlinedButton(
                key: FlightVisTestKeys.distressCancelButton,
                style: OutlinedButton.styleFrom(
                  foregroundColor: theme.colorScheme.onError,
                  side: BorderSide(color: theme.colorScheme.onError),
                ),
                onPressed: () => _confirmCancel(context),
                child: Text(l10n.distressCancelAlertAction),
              ),
            ],
          ),
        ),
      ),
    );
  }
}