import '../app_config.dart';

/// Forgotten-password page on the flight_vis server (`GET /recuperar`).
///
/// The page reads `enviado` after a form post. It does not read `email`,
/// so this URL has no query.
abstract final class PasswordResetUrl {
  static const relativePath = '/recuperar';

  static Uri build({required String serverBaseUrl}) {
    final root = AppConfig.normalizeBaseUrl(serverBaseUrl);
    return Uri.parse('$root$relativePath');
  }
}
