import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../l10n/app_localizations.dart';
import '../l10n/pilot_l10n.dart';
import '../services/distress_controller.dart';
import '../services/distress_failure_reason.dart';

class DistressFailureBanner extends StatelessWidget {
  const DistressFailureBanner({
    super.key,
    required this.controller,
    required this.onDismiss,
  });

  final DistressController controller;
  final VoidCallback onDismiss;

  String _messageForReason(String code, AppLocalizations l10n) {
    return switch (code) {
      DistressFailureReason.raiseNoClub => l10n.distressFailureRaiseNoClub,
      DistressFailureReason.raiseNoFix => l10n.distressFailureRaiseNoFix,
      DistressFailureReason.raiseNoMembership =>
        l10n.distressFailureRaiseNoMembership,
      DistressFailureReason.raiseNoRecipients =>
        l10n.distressFailureRaiseNoRecipients,
      DistressFailureReason.sessionExpired => l10n.distressFailureSessionExpired,
      DistressFailureReason.raiseForbidden => l10n.distressFailureRaiseForbidden,
      DistressFailureReason.raiseNotFound => l10n.distressFailureRaiseNotFound,
      DistressFailureReason.raiseConflict => l10n.distressFailureRaiseConflict,
      DistressFailureReason.cancelNoFix => l10n.distressFailureCancelNoFix,
      DistressFailureReason.cancelFailed => l10n.distressFailureCancelFailed,
      DistressFailureReason.sessionPausedUpdates =>
        l10n.distressFailureSessionPausedUpdates,
      _ => l10n.distressFailureRaiseRejected,
    };
  }

  @override
  Widget build(BuildContext context) {
    final code = controller.failureReasonCode ??
        (controller.showSessionWarning
            ? DistressFailureReason.sessionPausedUpdates
            : null);
    if (code == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final l10n = context.pilotL10n;
    final emergencyLine = controller.emergencyNumbers.distressDisclaimerSentence();

    return Material(
      key: FlightVisTestKeys.distressFailureBanner,
      color: theme.colorScheme.errorContainer,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.distressFailureBannerTitle,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.onErrorContainer,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _messageForReason(code, l10n),
                key: FlightVisTestKeys.distressFailureReason,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onErrorContainer,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                emergencyLine,
                key: FlightVisTestKeys.distressFailureEmergencyLine,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onErrorContainer,
                ),
              ),
              const SizedBox(height: 8),
              FilledButton(
                key: FlightVisTestKeys.distressFailureDismiss,
                onPressed: onDismiss,
                child: Text(l10n.distressFailureDismiss),
              ),
            ],
          ),
        ),
      ),
    );
  }
}