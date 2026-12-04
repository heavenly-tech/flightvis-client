import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final manifest =
      File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
  final paths =
      File('android/app/src/main/res/xml/update_file_paths.xml')
          .readAsStringSync();

  test('in-app update declares REQUEST_INSTALL_PACKAGES', () {
    expect(
      manifest,
      contains('android.permission.REQUEST_INSTALL_PACKAGES'),
    );
  });

  test('update FileProvider is private and grants URI permissions only', () {
    final provider = RegExp(
      r'<provider[^>]*androidx\.core\.content\.FileProvider[\s\S]*?</provider>',
    ).firstMatch(manifest);
    expect(provider, isNotNull);
    final block = provider!.group(0)!;
    expect(block, contains(r'android:authorities="${applicationId}.updates"'));
    expect(block, contains('android:exported="false"'));
    expect(block, contains('android:grantUriPermissions="true"'));
    expect(block, contains('@xml/update_file_paths'));
  });

  test('update FileProvider paths expose only the cache updates/ directory', () {
    expect(RegExp('<cache-path ').allMatches(paths), hasLength(1));
    expect(paths, contains('path="updates/"'));
    expect(paths, isNot(contains('root-path')));
    expect(paths, isNot(contains('external')));
    expect(paths, isNot(contains('<files-path')));
  });
}
