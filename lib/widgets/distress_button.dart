import 'dart:async';

import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../services/distress_controller.dart';

/// Hold-to-activate distress control (3 s from touch down); releasing early cancels.
class DistressButton extends StatefulWidget {
  const DistressButton({
    super.key,
    required this.controller,
    required this.signedIn,
    required this.onConfirmRaise,
    this.holdDuration = const Duration(seconds: 3),
  });

  final DistressController controller;
  final bool signedIn;
  final Future<void> Function() onConfirmRaise;
  final Duration holdDuration;

  @override
  State<DistressButton> createState() => _DistressButtonState();
}

class _DistressButtonState extends State<DistressButton> {
  Timer? _holdTimer;
  Stopwatch? _holdWatch;
  double _holdProgress = 0;

  void _onHoldStart() {
    if (widget.controller.isActive) return;
    _holdWatch = Stopwatch()..start();
    _holdTimer?.cancel();
    _holdTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      final elapsed = _holdWatch?.elapsed ?? Duration.zero;
      final p = elapsed.inMilliseconds / widget.holdDuration.inMilliseconds;
      if (p >= 1.0) {
        _holdTimer?.cancel();
        _holdTimer = null;
        _holdWatch?.stop();
        setState(() => _holdProgress = 1.0);
        unawaited(_openConfirm());
        return;
      }
      setState(() => _holdProgress = p.clamp(0.0, 1.0));
    });
  }

  Future<void> _openConfirm() async {
    if (!mounted) return;
    setState(() => _holdProgress = 0);
    if (!widget.signedIn) return;
    if (widget.controller.needsFirstUseDisclaimer()) {
      final ack = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Aviso importante'),
          content: Text(
            widget.controller.disclaimerSentence,
            key: FlightVisTestKeys.distressFirstUseDisclaimer,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Volver'),
            ),
            FilledButton(
              key: FlightVisTestKeys.distressFirstUseAck,
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Entiendo'),
            ),
          ],
        ),
      );
      if (ack != true) return;
      await widget.controller.acknowledgeDisclaimer();
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => _DistressConfirmSheet(
        disclaimer: widget.controller.disclaimerSentence,
        onConfirm: () async {
          Navigator.pop(ctx);
          await widget.onConfirmRaise();
        },
      ),
    );
  }

  void _onHoldEnd() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdWatch?.stop();
    _holdWatch = null;
    if (_holdProgress < 1.0) {
      setState(() => _holdProgress = 0);
    }
  }

  @override
  void dispose() {
    _holdTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final disclaimer = widget.controller.disclaimerSentence;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.signedIn) ...[
          Text(
            widget.controller.signedOutExplanation,
            key: FlightVisTestKeys.distressSignedOutNotice,
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Text(
            disclaimer,
            key: FlightVisTestKeys.distressDisclaimerText,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
        ],
        Listener(
          onPointerDown: (_) => _onHoldStart(),
          onPointerUp: (_) => _onHoldEnd(),
          onPointerCancel: (_) => _onHoldEnd(),
          child: Stack(
            key: FlightVisTestKeys.distressButton,
            alignment: Alignment.center,
            children: [
              SizedBox(
                width: 88,
                height: 88,
                child: CircularProgressIndicator(
                  key: FlightVisTestKeys.distressHoldProgress,
                  value: _holdProgress > 0 ? _holdProgress : null,
                  strokeWidth: 4,
                  color: theme.colorScheme.error,
                ),
              ),
              Material(
                color: theme.colorScheme.errorContainer,
                shape: const CircleBorder(),
                child: const SizedBox(
                  width: 72,
                  height: 72,
                  child: Center(
                    child: Text(
                      'SOS',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Text(
          widget.signedIn
              ? 'Mantén presionado 3 s para avisar emergencia al club.'
              : 'Inicia sesión para avisar al club (mantén 3 s).',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _DistressConfirmSheet extends StatelessWidget {
  const _DistressConfirmSheet({
    required this.disclaimer,
    required this.onConfirm,
  });

  final String disclaimer;
  final Future<void> Function() onConfirm;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        8,
        24,
        24 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Confirmar alerta de emergencia',
            style: theme.textTheme.titleLarge,
          ),
          const SizedBox(height: 12),
          Text(
            disclaimer,
            key: FlightVisTestKeys.distressConfirmDisclaimer,
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          FilledButton(
            key: FlightVisTestKeys.distressConfirmRaise,
            style: FilledButton.styleFrom(
              backgroundColor: theme.colorScheme.error,
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: () => unawaited(onConfirm()),
            child: const Text('Activar alerta'),
          ),
          TextButton(
            key: FlightVisTestKeys.distressConfirmCancel,
            onPressed: () => Navigator.pop(context),
            child: const Text('Volver'),
          ),
        ],
      ),
    );
  }
}