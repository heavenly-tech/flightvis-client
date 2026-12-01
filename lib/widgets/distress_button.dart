import 'dart:async';

import 'package:flutter/material.dart';
import '../ci_test_keys.dart';
import '../l10n/app_localizations.dart';
import '../l10n/pilot_l10n.dart';
import '../services/distress_controller.dart';
import '../services/distress_failure_reason.dart';

/// Layout for the in-flight SOS control.
enum DistressButtonLayout {
  /// Full-width block with hint copy below (signed-out disclaimers).
  inline,

  /// Compact control for a map corner overlay while recording.
  mapOverlay,
}

/// Hold-to-activate distress control (3 s from touch down); releasing early cancels.
class DistressButton extends StatefulWidget {
  const DistressButton({
    super.key,
    required this.controller,
    required this.signedIn,
    required this.onConfirmRaise,
    this.holdDuration = const Duration(seconds: 3),
    this.layout = DistressButtonLayout.inline,
  });

  final DistressController controller;
  final bool signedIn;
  final Future<DistressRaiseResult> Function() onConfirmRaise;
  final Duration holdDuration;
  final DistressButtonLayout layout;

  @override
  State<DistressButton> createState() => _DistressButtonState();
}

class _DistressButtonState extends State<DistressButton> {
  static const _holdTickMs = 50;
  static const _tapSize = 48.0;
  static const _holdRingSize = 56.0;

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

  String _semanticLabel(AppLocalizations l10n, DistressController controller) {
    if (controller.isActive) return l10n.distressSosSemanticActive;
    if (!widget.signedIn) return l10n.distressSosSemanticSignedOut;
    if (!controller.canNotifyClub) return l10n.distressSosSemanticNoClub;
    return l10n.distressSosSemanticSignedIn;
  }

  Future<void> _openConfirm() async {
    if (!mounted) return;
    setState(() => _holdProgress = 0);
    if (!widget.signedIn || !widget.controller.canNotifyClub) return;
    final l10n = context.pilotL10n;
    if (widget.controller.needsFirstUseDisclaimer()) {
      final ack = await showDialog<bool>(
        context: context,
        builder:
            (ctx) => AlertDialog(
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
      builder:
          (ctx) => _DistressConfirmSheet(
            disclaimer: widget.controller.disclaimerSentence,
            onConfirm: () async {
              final messenger = ScaffoldMessenger.of(context);
              Navigator.pop(ctx);
              final result = await widget.onConfirmRaise();
              if (!mounted) return;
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
                      SnackBar(content: Text(_failureMessage(code, l10n))),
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

  Widget _buildControl({
    required ThemeData theme,
    required AppLocalizations l10n,
    required bool activeDistress,
    required bool holding,
  }) {
    final error = theme.colorScheme.error;
    final showHoldRing = holding && _holdProgress > 0;
    final ringSize = showHoldRing || activeDistress ? _holdRingSize : _tapSize;

    return DecoratedBox(
      decoration:
          widget.layout == DistressButtonLayout.mapOverlay
              ? BoxDecoration(
                color: theme.colorScheme.surface.withValues(alpha: 0.92),
                borderRadius: BorderRadius.circular(ringSize / 2 + 4),
                border: Border.all(color: theme.colorScheme.outlineVariant),
              )
              : const BoxDecoration(),
      child: Padding(
        padding:
            widget.layout == DistressButtonLayout.mapOverlay
                ? const EdgeInsets.all(4)
                : EdgeInsets.zero,
        child: Listener(
          onPointerDown: (_) => _onHoldStart(),
          onPointerUp: (_) => _onHoldEnd(),
          onPointerCancel: (_) => _onHoldEnd(),
          child: SizedBox(
            key: FlightVisTestKeys.distressButton,
            width: ringSize,
            height: ringSize,
            child: Stack(
              alignment: Alignment.center,
              children: [
                if (showHoldRing)
                  SizedBox(
                    width: _holdRingSize,
                    height: _holdRingSize,
                    child: CircularProgressIndicator(
                      key: FlightVisTestKeys.distressHoldProgress,
                      value: _holdProgress,
                      strokeWidth: 3,
                      color: error,
                    ),
                  ),
                if (activeDistress && !showHoldRing)
                  SizedBox(
                    width: _holdRingSize,
                    height: _holdRingSize,
                    child: CircularProgressIndicator(
                      key: FlightVisTestKeys.distressHoldProgress,
                      strokeWidth: 3,
                      color: error,
                    ),
                  ),
                Material(
                  color:
                      activeDistress
                          ? error.withValues(alpha: 0.16)
                          : Colors.transparent,
                  shape: CircleBorder(
                    side: BorderSide(
                      color:
                          activeDistress
                              ? error
                              : error.withValues(alpha: 0.55),
                      width: activeDistress ? 2 : 1.5,
                    ),
                  ),
                  child: SizedBox(
                    width: _tapSize,
                    height: _tapSize,
                    child: Center(
                      child: Text(
                        l10n.distressSosLabel,
                        key: FlightVisTestKeys.distressSosLabel,
                        semanticsLabel: '',
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: error.withValues(
                            alpha: activeDistress ? 1.0 : 0.85,
                          ),
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.pilotL10n;
    final disclaimer = widget.controller.disclaimerSentence;
    final overlay = widget.layout == DistressButtonLayout.mapOverlay;

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final activeDistress = widget.controller.isActive;
        final holding = _holdProgress > 0;
        final semantic = _semanticLabel(l10n, widget.controller);
        final control = Semantics(
          button: true,
          label: semantic,
          child: _buildControl(
            theme: theme,
            l10n: l10n,
            activeDistress: activeDistress,
            holding: holding,
          ),
        );

        if (overlay) {
          return control;
        }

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
            Align(alignment: Alignment.centerRight, child: control),
            const SizedBox(height: 6),
            Text(
              !widget.signedIn
                  ? l10n.distressHoldHintSignedOut
                  : widget.controller.canNotifyClub
                  ? l10n.distressHoldHintSignedIn
                  : l10n.distressNoClubHint,
              textAlign: TextAlign.right,
              style: theme.textTheme.bodySmall,
            ),
          ],
        );
      },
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
          Text(l10n.distressConfirmTitle, style: theme.textTheme.titleLarge),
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
