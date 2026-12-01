import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/app_version.dart';

void main() {
  test('AppVersion.label matches pubspec.yaml version', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final match = RegExp(
      r'^version:\s*(\S+)\s*$',
      multiLine: true,
    ).firstMatch(pubspec);
    expect(match, isNotNull, reason: 'pubspec.yaml must declare version:');
    expect(AppVersion.label, match!.group(1));
  });
}