import 'package:flutter/material.dart';

import '../ci_test_keys.dart';
import '../l10n/pilot_l10n.dart';
import '../map/flight_kinematics.dart';

/// Shared time / speed / altitude strip for the live map and for replay.
///
/// The same widget is placed on the 2D map and the 3D globe. Callers feed it
/// [FlightInstrumentSnapshot] from [deriveFlightInstruments] so live GPS and
/// the replay playhead cannot drift apart.
class FlightReadoutBar extends StatelessWidget {
  const FlightReadoutBar({super.key, required this.snapshot});

  final FlightInstrumentSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final l10n = context.pilotL10n;
    final theme = Theme.of(context);
    final missing = l10n.flightReadoutValueUnavailable;
    final clock =
        snapshot.clockLocal == null
            ? missing
            : formatFlightClock(snapshot.clockLocal!);
    final elapsed =
        snapshot.elapsed == null
            ? missing
            : formatFlightElapsed(snapshot.elapsed!);
    final ground =
        snapshot.groundSpeedKt == null
            ? missing
            : l10n.flightReadoutKnots(
              formatFlightKnots(snapshot.groundSpeedKt!),
            );
    final vertical =
        snapshot.verticalSpeedFpm == null
            ? missing
            : l10n.flightReadoutFpm(
              formatFlightFpm(snapshot.verticalSpeedFpm!),
            );
    final altitude =
        snapshot.altitudeFt == null
            ? missing
            : l10n.flightReadoutFeet(formatFlightFeet(snapshot.altitudeFt!));

    final style = theme.textTheme.labelMedium?.copyWith(
      color: theme.colorScheme.onSurface,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final caption = theme.textTheme.labelSmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );

    Widget cell({
      required Key key,
      required String captionText,
      required String value,
      required String semantic,
    }) {
      return Semantics(
        label: semantic,
        child: Padding(
          padding: const EdgeInsets.only(right: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(captionText, style: caption),
              Text(value, key: key, style: style),
            ],
          ),
        ),
      );
    }

    return Semantics(
      container: true,
      child: DecoratedBox(
        key: FlightVisTestKeys.flightReadout,
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: theme.colorScheme.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                cell(
                  key: FlightVisTestKeys.flightReadoutClock,
                  captionText: l10n.flightReadoutClockLabel,
                  value: clock,
                  semantic: l10n.flightReadoutClockSemantic(clock),
                ),
                cell(
                  key: FlightVisTestKeys.flightReadoutElapsed,
                  captionText: l10n.flightReadoutElapsedLabel,
                  value: elapsed,
                  semantic: l10n.flightReadoutElapsedSemantic(elapsed),
                ),
                cell(
                  key: FlightVisTestKeys.flightReadoutGroundSpeed,
                  captionText: l10n.flightReadoutGroundSpeedLabel,
                  value: ground,
                  semantic: l10n.flightReadoutGroundSpeedSemantic(ground),
                ),
                cell(
                  key: FlightVisTestKeys.flightReadoutVerticalSpeed,
                  captionText: l10n.flightReadoutVerticalSpeedLabel,
                  value: vertical,
                  semantic: l10n.flightReadoutVerticalSpeedSemantic(vertical),
                ),
                cell(
                  key: FlightVisTestKeys.flightReadoutAltitude,
                  captionText: l10n.flightReadoutAltitudeLabel,
                  value: altitude,
                  semantic: l10n.flightReadoutAltitudeSemantic(altitude),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
