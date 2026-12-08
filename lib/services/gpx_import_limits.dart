/// Byte cap for a GPX this app will pick, parse, store, and upload.
///
/// 50 MiB (52_428_800 bytes). A real file of that size is on the order of
/// 400_000 track points. Picker, document check, parser, library save, and
/// `POST /api/me/flights/import` all use [maxBytes]. The on-device bucket
/// quota (200 MiB, 500 files) is a separate limit and is not this cap.
abstract final class GpxImportLimits {
  static const int maxBytes = 50 * 1024 * 1024;

  static int get maxMegabytes => maxBytes ~/ (1024 * 1024);
}
