import 'package:wakelock_plus/wakelock_plus.dart';

/// Screen-on lock used while a replay is playing.
///
/// The replay screen catches failures from [enable] and [disable] so a
/// missing plugin never stops playback. Tests pass a fake.
abstract class ScreenWakelock {
  const ScreenWakelock();

  Future<void> enable();

  Future<void> disable();
}

/// [wakelock_plus] implementation. Does not touch `MainActivity`.
class WakelockPlusScreenWakelock implements ScreenWakelock {
  const WakelockPlusScreenWakelock();

  @override
  Future<void> enable() => WakelockPlus.enable();

  @override
  Future<void> disable() => WakelockPlus.disable();
}
