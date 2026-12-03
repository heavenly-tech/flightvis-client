import '../app_config.dart';

/// Globe library slugs, aligned with `src/track/slug.ts` `isValidSlug`.
///
/// Account GPX imports use the flight id as the library slug
/// (`server-rs/src/club/library_globe.rs`). The viewer opens `/{slug}`.
bool isGlobeLibrarySlug(String raw) {
  final slug = raw.trim().toLowerCase();
  if (slug.isEmpty || slug.length > 64) return false;
  const reserved = {
    'api',
    'assets',
    'cesiumstatic',
    'samples',
    'static',
    'health',
    'login',
    'logout',
    'favicon.ico',
  };
  if (reserved.contains(slug)) return false;
  return RegExp(r'^[a-z0-9]+(?:-[a-z0-9]+)*$').hasMatch(slug);
}

/// Library URL for an imported flight. When [flightId] is missing or not a
/// library slug, returns the globe root so the pilot can open the library list.
Uri gpxLibraryUri({required String baseUrl, String? flightId}) {
  final base = AppConfig.normalizeBaseUrl(baseUrl);
  final id = flightId?.trim() ?? '';
  if (id.isEmpty || !isGlobeLibrarySlug(id)) {
    return Uri.parse('$base/');
  }
  return Uri.parse('$base/${Uri.encodeComponent(id)}');
}
