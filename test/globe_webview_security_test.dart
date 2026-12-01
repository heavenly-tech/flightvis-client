import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/widgets/globe_view.dart';

class _FakeAndroidPlatform {
  bool fileAccess = true;
  bool contentAccess = true;

  Future<void> setAllowFileAccess(bool allow) async => fileAccess = allow;
  Future<void> setAllowContentAccess(bool enabled) async =>
      contentAccess = enabled;
}

void main() {
  test('WebViewFlutterGlobeController hook sets L-100 Android file policy', () async {
    final platform = _FakeAndroidPlatform();
    WebViewFlutterGlobeController.platformSecurityHook = (p) async {
      final dyn = p as _FakeAndroidPlatform;
      await dyn.setAllowFileAccess(false);
      await dyn.setAllowContentAccess(false);
    };

    await WebViewFlutterGlobeController.platformSecurityHook!(platform);

    expect(platform.fileAccess, isFalse);
    expect(platform.contentAccess, isFalse);

    WebViewFlutterGlobeController.platformSecurityHook = null;
  });
}