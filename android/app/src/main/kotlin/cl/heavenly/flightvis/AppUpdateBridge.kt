package cl.heavenly.flightvis

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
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
                    if (path.isNullOrBlank()) {
                        result.error("invalid_args", "Missing or blank path", null)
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

                    try {
                        val uri = FileProvider.getUriForFile(
                            activity,
                            "${activity.packageName}.updates",
                            file
                        )
                        val intent = Intent(Intent.ACTION_VIEW)
                            .setDataAndType(uri, "application/vnd.android.package-archive")
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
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

        /**
         * True only for an existing regular `.apk` file whose canonical path is strictly
         * inside the canonical [updatesDir] (symlinks and `..` are resolved first).
         */
        internal fun isInsideUpdatesDir(updatesDir: File, candidate: File): Boolean {
            if (!candidate.isFile || !candidate.name.endsWith(".apk")) return false
            val root = updatesDir.canonicalPath + File.separator
            return candidate.canonicalPath.startsWith(root)
        }
    }
}
