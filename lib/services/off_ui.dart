import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Runs [body] off the UI isolate.
///
/// Widget tests sit in a fake-async zone that never delivers isolate replies,
/// so those tests run [body] inline. The app and plain unit tests use
/// [Isolate.run].
Future<T> runOffUi<T>(T Function() body) {
  if (_widgetTestInProgress) return Future<T>.sync(body);
  return Isolate.run(body);
}

bool get _widgetTestInProgress {
  final type = BindingBase.debugBindingType();
  if (type == null || !'$type'.contains('TestWidgets')) return false;
  try {
    final dynamic binding = WidgetsBinding.instance;
    return binding.inTest == true;
  } catch (_) {
    return false;
  }
}
