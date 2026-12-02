/// Byte cap for `POST /api/me/flights/import`.
///
/// Matches `GPX_IMPORT_MAX_BYTES` in heavenly-tech/flight_vis
/// `server-rs/src/club/gpx_parse.rs` (`10 * 1024 * 1024`). The handler reads
/// the body with `to_bytes(body, GPX_IMPORT_MAX_BYTES)` and answers 413
/// `{error: "too_large"}` when the payload exceeds it. More than 200_000
/// points is the same 413, and the client uses this message for that status.
abstract final class GpxImportLimits {
  static const int maxBytes = 10 * 1024 * 1024;

  static int get maxMegabytes => maxBytes ~/ (1024 * 1024);
}
