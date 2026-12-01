import 'dart:async';

import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../l10n/app_localizations.dart';
import '../l10n/pilot_l10n.dart';
import '../services/distress_controller.dart';
import '../services/distress_failure_reason.dart';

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
  final Future<DistressRaiseResult> Function() onConfirmRaise;
  final Duration holdDuration;

  @override
  State<DistressButton> createState() => _DistressButtonState();
}

class _DistressButtonState extends State<DistressButton> {
  static const _holdTickMs = 50;

  Timer? _holdTimer;
  int _holdTicks = 0;
  double _holdProgress = 0;

  void _onHoldStart() {
    if (widget.controller.isActive) return;
    if (!widget.signedIn || !widget.controller.canNotifyClub) return;
    _holdTicks = 0;
    _holdTimer?.cancel();
    _holdTimer = Timer.periodic(const Duration(milliseconds: _holdTickMs), (_) {
      _holdTicks++;
      final elapsedMs = _holdTicks * _holdTickMs;
      final p = elapsedMs / widget.holdDuration.inMilliseconds;
      if (p >= 1.0) {
        _holdTimer?.cancel();
        _holdTimer = null;
        setState(() => _holdProgress = 1.0);
        unawaited(_openConfirm());
        return;
      }
      setState(() => _holdProgress = p.clamp(0.0, 1.0));
    });
  }

  String _failureMessage(String code, AppLocalizations l10n) {
    return switch (code) {
      DistressFailureReason.raiseNoClub => l10n.distressFailureRaiseNoClub,
      DistressFailureReason.raiseNoFix => l10n.distressFailureRaiseNoFix,
      DistressFailureReason.sessionExpired =>
        l10n.distressFailureSessionExpired,
      _ => l10n.distressFailureRaiseRejected,
    };
  }

  Future<void> _openConfirm() async {
    if (!mounted) return;
    setState(() => _holdProgress = 0);
    if (!widget.signedIn || !widget.controller.canNotifyClub) return;
    final l10n = context.pilotL10n;
    if (widget.controller.needsFirstUseDisclaimer()) {
      final ack = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(l10n.distressFirstUseTitle),
          content: Text(
            widget.controller.disclaimerSentence,
            key: FlightVisTestKeys.distressFirstUseDisclaimer,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l10n.cancelButton),
            ),
            FilledButton(
              key: FlightVisTestKeys.distressFirstUseAck,
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l10n.distressFirstUseAck),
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
          final result = await widget.onConfirmRaise();
          if (!ctx.mounted) return;
          final messenger = ScaffoldMessenger.maybeOf(ctx);
          if (messenger == null) return;
          switch (result.status) {
            case DistressRaiseStatus.raised:
              break;
            case DistressRaiseStatus.existingAlert:
              messenger.showSnackBar(
                SnackBar(
                  content: Text(l10n.distressRaiseExistingAlertNotice),
                ),
              );
            case DistressRaiseStatus.failed:
              final code = result.failureCode;
              if (code != null) {
                messenger.showSnackBar(
                  SnackBar(
                    content: Text(_failureMessage(code, l10n)),
                  ),
                );
              }
          }
        },
      ),
    );
  }

  void _onHoldEnd() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdTicks = 0;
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
    final l10n = context.pilotL10n;
    final disclaimer = widget.controller.disclaimerSentence;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.signedIn) ...[
          Text(
            l10n.distressSignedOutExplain,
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
                child: SizedBox(
                  width: 72,
                  height: 72,
                  child: Center(
                    child: Text(
                      l10n.distressSosLabel,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: theme.colorScheme.onErrorContainer,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Text(
          !widget.signedIn
              ? l10n.distressHoldHintSignedOut
              : widget.controller.canNotifyClub
                  ? l10n.distressHoldHintSignedIn
                  : l10n.distressNoClubHint,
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
    final l10n = context.pilotL10n;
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
            l10n.distressConfirmTitle,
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
            child: Text(l10n.distressConfirmAction),
          ),
          TextButton(
            key: FlightVisTestKeys.distressConfirmCancel,
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.cancelButton),
          ),
        ],
      ),
    );
  }
}