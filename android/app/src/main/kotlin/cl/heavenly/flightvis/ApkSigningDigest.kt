package cl.heavenly.flightvis

import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.content.pm.SigningInfo
import android.os.Build
import java.security.MessageDigest

/** SHA-256 certificate digests for installed and archive [PackageInfo]. */
internal object ApkSigningDigest {
    fun packageInfoFlags(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            @Suppress("DEPRECATION")
            PackageManager.GET_SIGNATURES
        }

    /**
     * Digests for certificates that must match between the installed app and an update APK.
     * Uses [SigningInfo.apkContentsSigners] on API 28+; pre-28 uses [PackageInfo.signatures].
     */
    fun apkSignerSha256(packageInfo: PackageInfo): Set<String> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = packageInfo.signingInfo ?: return emptySet()
            return sha256Set(apkSignerSignatures(signingInfo))
        }
        @Suppress("DEPRECATION")
        return sha256Set(packageInfo.signatures)
    }

    /**
     * All digests the platform associates with this package, including past rotation certs.
     */
    fun trustedSignerSha256(packageInfo: PackageInfo): Set<String> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = packageInfo.signingInfo ?: return emptySet()
            if (!signingInfo.hasMultipleSigners()) {
                val history = signingInfo.signingCertificateHistory
                if (history != null && history.isNotEmpty()) {
                    return sha256Set(history)
                }
            }
            return sha256Set(signingInfo.apkContentsSigners)
        }
        @Suppress("DEPRECATION")
        return sha256Set(packageInfo.signatures)
    }

    fun longVersionCode(packageInfo: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            packageInfo.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            packageInfo.versionCode.toLong()
        }

    private fun apkSignerSignatures(signingInfo: SigningInfo): Array<Signature> =
        signingInfo.apkContentsSigners

    private fun sha256Set(signatures: Array<Signature>?): Set<String> {
        if (signatures.isNullOrEmpty()) return emptySet()
        return signatures.map { signatureSha256Hex(it) }.toSortedSet()
    }

    fun signatureSha256Hex(signature: Signature): String {
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update(signature.toByteArray())
        return digest.digest().joinToString("") { byte -> "%02x".format(byte) }
    }
}