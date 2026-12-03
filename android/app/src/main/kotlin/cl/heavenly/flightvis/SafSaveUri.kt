package cl.heavenly.flightvis

import android.net.Uri

/**
 * A document-picker result we will write.
 *
 * Only a `content://` URI whose host is not this application is accepted.
 * `file://`, `http://`, an empty host, and this app's own FileProvider
 * (anything equal to [applicationId] or starting with `applicationId.`)
 * are rejected. Matches `safSaveUriRejection` in `lib/services/saf_save_uri.dart`.
 */
internal fun safSaveUriRejection(uri: Uri, applicationId: String): String? {
    val scheme = uri.scheme?.trim()?.lowercase().orEmpty()
    if (scheme != "content") {
        return if (scheme.isEmpty()) "missing_scheme" else "unsupported_scheme"
    }
    val host = uri.host?.trim()?.lowercase().orEmpty()
    if (host.isEmpty()) return "missing_authority"
    val id = applicationId.trim().lowercase()
    if (id.isNotEmpty() && (host == id || host.startsWith("$id."))) {
        return "own_authority"
    }
    return null
}
