import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../services/distress_controller.dart';

class DistressActiveBanner extends StatelessWidget {
  const DistressActiveBanner({
    super.key,
    required this.controller,
    required this.onCancelConfirmed,
  });

  final DistressController controller;
  final Future<void> Function() onCancelConfirmed;

  String _statusLabel(DistressSendStatus status) {
    return switch (status) {
      DistressSendStatus.sent => 'Enviada',
      DistressSendStatus.queued => 'En cola',
      DistressSendStatus.retrying => 'Reintentando',
      DistressSendStatus.idle => '',
    };
  }

  Future<void> _confirmCancel(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('¿Cancelar alerta?'),
        content: const Text(
          'Confirma que ya no necesitas ayuda del club. Si sigues en peligro, '
          'usa 121.5 MHz o los números de emergencia.',
        ),
        actions: [
          TextButton(
            key: FlightVisTestKeys.distressCancelDialogDismiss,
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Volver'),
          ),
          FilledButton(
            key: FlightVisTestKeys.distressCancelDialogConfirm,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Cancelar alerta'),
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
    final status = _statusLabel(controller.sendStatus);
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
                'Alerta de emergencia activa',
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
                  'Resuelta por: $resolved',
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
                child: const Text('Cancelar alerta'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}