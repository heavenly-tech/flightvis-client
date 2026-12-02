import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../services/distress_controller.dart';

/// Shown while a cancel request is queued (H-16); SOS can still raise a new alert.
class DistressCancellingBanner extends StatelessWidget {
  const DistressCancellingBanner({super.key, required this.controller});

  final DistressController controller;

  @override
  Widget build(BuildContext context) {
    if (!controller.isCancelling || controller.isActive) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final l10n = context.pilotL10n;

    return Material(
      key: FlightVisTestKeys.distressCancellingBanner,
      color: theme.colorScheme.tertiaryContainer,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.distressCancellingBannerTitle,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.onTertiaryContainer,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                l10n.distressStatusCancelling,
                key: FlightVisTestKeys.distressCancellingStatus,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onTertiaryContainer,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}