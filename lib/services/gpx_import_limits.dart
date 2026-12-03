/// Byte cap for a GPX this app will pick, parse, store, and upload.
///
/// 25 MiB (26_214_400 bytes) fits an 8-hour track at 5 Hz with extra
/// extension fields on each point. Picker, document check, parser, library
/// save, and `POST /api/me/flights/import` all use [maxBytes]. The on-device
/// bucket quota (200 MiB, 500 files) is a separate limit and is not this cap.
abstract final class GpxImportLimits {
  static const int maxBytes = 25 * 1024 * 1024;

  static int get maxMegabytes => maxBytes ~/ (1024 * 1024);
}
