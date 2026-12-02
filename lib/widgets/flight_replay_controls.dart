import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../map/flight_kinematics.dart';
import '../map/flight_replay_controller.dart';

/// Play, skip, scrub, and speed controls bound to one [FlightReplayController].
class FlightReplayControls extends StatelessWidget {
  const FlightReplayControls({
    super.key,
    required this.controller,
    required this.onUserSeek,
  });

  final FlightReplayController controller;

  /// Called for play, skip, and scrub so the map can start following the
  /// playhead without resetting speed or position.
  final VoidCallback onUserSeek;

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    final theme = Theme.of(context);
    final playing = controller.playing;
    final total = controller.total;
    final maxMs =
        total.inMilliseconds <= 0 ? 1.0 : total.inMilliseconds.toDouble();
    final valueMs =
        controller.position.inMilliseconds.clamp(0, maxMs.round()).toDouble();
    final elapsed = formatFlightElapsed(controller.position);
    final totalLabel = formatFlightElapsed(total);

    return Semantics(
      container: true,
      label: l10n.flightReplayControlsSemantic,
      child: Column(
        key: FlightVisTestKeys.replayControls,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _skip(
                key: FlightVisTestKeys.replaySkipBack60,
                tooltip: l10n.flightReplayBackMinute,
                icon: Icons.keyboard_double_arrow_left,
                onPressed: () {
                  onUserSeek();
                  controller.skip(const Duration(minutes: -1));
                },
              ),
              _skip(
                key: FlightVisTestKeys.replaySkipBack10,
                tooltip: l10n.flightReplayBack10,
                icon: Icons.replay_10,
                onPressed: () {
                  onUserSeek();
                  controller.skip(const Duration(seconds: -10));
                },
              ),
              IconButton.filled(
                key: FlightVisTestKeys.replayPlayPause,
                tooltip:
                    playing ? l10n.flightReplayPause : l10n.flightReplayPlay,
                onPressed: () {
                  onUserSeek();
                  controller.togglePlay();
                },
                icon: Icon(playing ? Icons.pause : Icons.play_arrow),
              ),
              _skip(
                key: FlightVisTestKeys.replaySkipForward10,
                tooltip: l10n.flightReplayForward10,
                icon: Icons.forward_10,
                onPressed: () {
                  onUserSeek();
                  controller.skip(const Duration(seconds: 10));
                },
              ),
              _skip(
                key: FlightVisTestKeys.replaySkipForward60,
                tooltip: l10n.flightReplayForwardMinute,
                icon: Icons.keyboard_double_arrow_right,
                onPressed: () {
                  onUserSeek();
                  controller.skip(const Duration(minutes: 1));
                },
              ),
            ],
          ),
          Semantics(
            label: l10n.flightReplayScrubSemantic(elapsed, totalLabel),
            child: Slider(
              key: FlightVisTestKeys.replayScrub,
              value: valueMs,
              max: maxMs,
              onChanged:
                  total <= Duration.zero
                      ? null
                      : (value) {
                        onUserSeek();
                        controller.seek(Duration(milliseconds: value.round()));
                      },
            ),
          ),
          Text(
            l10n.flightReplayProgress(elapsed, totalLabel),
            key: FlightVisTestKeys.replayProgress,
            textAlign: TextAlign.center,
            style: theme.textTheme.labelMedium,
          ),
          const SizedBox(height: 6),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(l10n.flightReplaySpeed, style: theme.textTheme.labelMedium),
              for (final speed in FlightReplaySpeed.values)
                Tooltip(
                  message: l10n.flightReplaySpeedSemantic(speed.factor),
                  child: ChoiceChip(
                    key: FlightVisTestKeys.replaySpeed(speed.factor),
                    label: Text(l10n.flightReplaySpeedValue(speed.factor)),
                    selected: controller.speed == speed,
                    onSelected: (_) {
                      onUserSeek();
                      controller.setSpeed(speed);
                    },
                    visualDensity: VisualDensity.compact,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _skip({
    required Key key,
    required String tooltip,
    required IconData icon,
    required VoidCallback onPressed,
  }) {
    return IconButton(
      key: key,
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon),
    );
  }
}
