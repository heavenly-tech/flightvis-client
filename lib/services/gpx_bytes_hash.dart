import 'package:crypto/crypto.dart';

import 'off_ui.dart';

/// SHA-256 hex of [bytes], computed off the UI isolate.
///
/// A GPX at the import cap is 50 MiB. Hashing it on the UI isolate stalls
/// the frame that opened, moved, or uploaded the file.
Future<String> gpxSha256Hex(List<int> bytes) {
  return runOffUi(() => sha256.convert(bytes).toString());
}
