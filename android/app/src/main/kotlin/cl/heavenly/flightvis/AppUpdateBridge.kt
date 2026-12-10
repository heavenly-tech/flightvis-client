package cl.heavenly.flightvis

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Method channel used by the in-app update screen: installer permission checks and
 * launching the system package installer for an APK already verified by Dart.
 */
class AppUpdateBridge(private val activity: Activity) {
    private val TAG = "AppUpdateBridge"

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "canRequestPackageInstalls" -> {
                    val canInstall = if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                        true
                    } else {
                        activity.packageManager.canRequestPackageInstalls()
                    }
                    result.success(canInstall)
                }
                "openUnknownSourcesSettings" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        try {
                            val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES)
                                .setData(Uri.parse("package:${activity.packageName}"))
                            activity.startActivity(intent)
                            result.success(null)
                        } catch (e: ActivityNotFoundException) {
                            result.error("no_settings", "No settings activity found", null)
                        }
                    } else {
                        result.success(null)
                    }
                }
                "installApk" -> {
                    val path = call.argument<String>("path")
                    val expectedVersionCode = call.argument<Number>("expectedVersionCode")?.toLong()
                    if (path.isNullOrBlank() || expectedVersionCode == null || expectedVersionCode <= 0) {
                        result.error("invalid_args", "Missing or invalid install arguments", null)
                        return@setMethodCallHandler
                    }

                    val updatesDir = File(activity.cacheDir, UPDATES_DIR)
                    val file = File(path)
                    if (!isInsideUpdatesDir(updatesDir, file)) {
                        result.error("invalid_path", "Path is not inside updates directory", null)
                        return@setMethodCallHandler
                    }

                    if (!file.isFile) {
                        result.error("missing_file", "File does not exist or is not a regular file", null)
                        return@setMethodCallHandler
                    }

                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        !activity.packageManager.canRequestPackageInstalls()) {
                        result.error("install_permission_denied", "Install permission denied", null)
                        return@setMethodCallHandler
                    }

                    val pm = activity.packageManager
                    val applicationId = activity.packageName
                    val flags = ApkSigningDigest.packageInfoFlags()

                    val installedInfo = try {
                        pm.getPackageInfo(applicationId, flags)
                    } catch (e: PackageManager.NameNotFoundException) {
                        Log.w(TAG, "Installed package not found")
                        deleteUpdateApk(file)
                        result.error("verification_failed", "verification_failed", null)
                        return@setMethodCallHandler
                    }

                    val archiveInfo = pm.getPackageArchiveInfo(file.absolutePath, flags)
                    if (archiveInfo == null) {
                        Log.w(TAG, "Could not read archive package info")
                        deleteUpdateApk(file)
                        result.error("verification_failed", "verification_failed", null)
                        return@setMethodCallHandler
                    }
                    archiveInfo.applicationInfo?.sourceDir = file.absolutePath
                    archiveInfo.applicationInfo?.publicSourceDir = file.absolutePath

                    val installedSigners = ApkSigningDigest.apkSignerSha256(installedInfo)
                    val trustedSigners = ApkSigningDigest.trustedSignerSha256(installedInfo)
                    val archiveSigners = ApkSigningDigest.apkSignerSha256(archiveInfo)

                    val verificationFailure = ApkInstallVerification.verify(
                        ApkInstallVerification.Params(
                            applicationId = applicationId,
                            expectedVersionCode = expectedVersionCode,
                            installedVersionCode = ApkSigningDigest.longVersionCode(installedInfo),
                            installedSignerSha256 = installedSigners,
                            trustedSignerSha256 = trustedSigners,
                            archivePackageName = archiveInfo.packageName,
                            archiveVersionCode = ApkSigningDigest.longVersionCode(archiveInfo),
                            archiveSignerSha256 = archiveSigners,
                        ),
                    )

                    if (verificationFailure != null) {
                        Log.w(TAG, "APK verification failed: $verificationFailure")
                        deleteUpdateApk(file)
                        result.error("verification_failed", "verification_failed", null)
                        return@setMethodCallHandler
                    }

                    try {
                        val uri = FileProvider.getUriForFile(
                            activity,
                            "${activity.packageName}.updates",
                            file,
                        )
                        val intent = Intent(Intent.ACTION_VIEW)
                            .setDataAndType(uri, "application/vnd.android.package-archive")
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        resolveSystemPackageInstaller(pm)?.let { installerPackage ->
                            intent.setPackage(installerPackage)
                        }
                        activity.startActivity(intent)
                        result.success(null)
                    } catch (e: Exception) {
                        Log.w(TAG, "Failed to start the installer: ${e.javaClass.simpleName}")
                        result.error("install_failed", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    companion object {
        const val CHANNEL = "cl.heavenly.flightvis/app_update"
        const val UPDATES_DIR = "updates"

        private val PREFERRED_INSTALLER_PACKAGES = listOf(
            "com.android.packageinstaller",
            "com.google.android.packageinstaller",
        )

        /**
         * True only for an existing regular `.apk` file whose canonical path is strictly
         * inside the canonical [updatesDir] (symlinks and `..` are resolved first).
         */
        internal fun isInsideUpdatesDir(updatesDir: File, candidate: File): Boolean {
            if (!candidate.isFile || !candidate.name.endsWith(".apk")) return false
            val root = updatesDir.canonicalPath + File.separator
            return candidate.canonicalPath.startsWith(root)
        }

        internal fun resolveSystemPackageInstaller(packageManager: PackageManager): String? {
            val probe = Intent(Intent.ACTION_VIEW)
                .setType("application/vnd.android.package-archive")
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PackageManager.MATCH_SYSTEM_ONLY
            } else {
                0
            }
            val matches = packageManager.queryIntentActivities(probe, flags)
            for (preferred in PREFERRED_INSTALLER_PACKAGES) {
                if (matches.any { it.activityInfo.packageName == preferred }) {
                    return preferred
                }
            }
            return matches.firstOrNull()?.activityInfo?.packageName
        }

        private fun deleteUpdateApk(file: File) {
            try {
                if (file.isFile) {
                    file.delete()
                }
            } catch (_: Exception) {
            }
        }
    }
}