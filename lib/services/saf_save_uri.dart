/// Why a document-picker result must not be opened for writing.
///
/// Null when the URI is a `content://` document whose host is not this app.
/// The Android save path in `MainActivity` applies the same rules before
/// `openOutputStream`.
String? safSaveUriRejection(Uri uri, {required String applicationId}) {
  final scheme = uri.scheme.trim().toLowerCase();
  if (scheme != 'content') {
    return scheme.isEmpty ? 'missing_scheme' : 'unsupported_scheme';
  }
  final host = uri.host.trim().toLowerCase();
  if (host.isEmpty) return 'missing_authority';
  final id = applicationId.trim().toLowerCase();
  if (id.isNotEmpty && (host == id || host.startsWith('$id.'))) {
    return 'own_authority';
  }
  return null;
}
