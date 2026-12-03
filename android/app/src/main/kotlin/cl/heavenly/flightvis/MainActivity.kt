package cl.heavenly.flightvis

import android.Manifest
import android.app.AlarmManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import androidx.annotation.RequiresApi
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var launchUri: String? = null
    private var pendingGpxResult: MethodChannel.Result? = null
    private var pendingGpxBytes: ByteArray? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        captureLaunchIntent(intent)
        LocalPositionRecorder.init(applicationContext)
        super.onCreate(savedInstanceState)
    }

    override fun onStart() {
        super.onStart()
        LocalPositionRecorder.setAppForeground(true)
    }

    override fun onStop() {
        LocalPositionRecorder.setAppForeground(false)
        super.onStop()
    }

    override fun onDestroy() {
        val pending = pendingGpxResult
        pendingGpxResult = null
        pendingGpxBytes = null
        if (pending != null) {
            try {
                pending.error("cancelled", "Activity destroyed", null)
            } catch (_: Exception) {
            }
        }
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureLaunchIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cl.heavenly.flightvis/deeplink")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getLaunchDeepLink" -> {
                        result.success(
                            mapOf(
                                "uri" to (launchUri ?: ""),
                                "extras" to emptyMap<String, String>(),
                            ),
                        )
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cl.heavenly.flightvis/tracking")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "scheduleCheckinExpiryStop" -> {
                        val expiresAtMs = (call.arguments as Number).toLong()
                        try {
                            scheduleCheckinExpiryStop(expiresAtMs)
                        } catch (e: Exception) {
                            Log.w(TAG, "scheduleCheckinExpiryStop failed", e)
                        }
                        result.success(null)
                    }
                    "cancelCheckinExpiryStop" -> {
                        cancelCheckinExpiryStop()
                        result.success(null)
                    }
                    "startLocalFixRecorder" -> {
                        LocalPositionRecorder.init(applicationContext)
                        LocalPositionRecorder.startObserving()
                        result.success(null)
                    }
                    "getRecentPositions" -> {
                        result.success(LocalPositionRecorder.snapshot())
                    }
                    "clearRecentPositions" -> {
                        LocalPositionRecorder.clear()
                        result.success(null)
                    }
                    "setActiveNativeFlight" -> {
                        LocalPositionRecorder.init(applicationContext)
                        val args = call.arguments as? Map<*, *>
                        val flightId = (args?.get("flightId") as? String)?.trim()
                        val flightMode = (args?.get("flightMode") as? String)?.trim() ?: "club"
                        val startedAtMs = (args?.get("startedAtMs") as? Number)?.toLong()
                        if (!flightId.isNullOrEmpty()) {
                            NativeFixQueueStore.setActiveFlight(
                                applicationContext,
                                flightId,
                                flightMode,
                                startedAtMs,
                            )
                        } else {
                            NativeFixQueueStore.clearActiveFlight(applicationContext)
                        }
                        result.success(null)
                    }
                    "clearActiveNativeFlight" -> {
                        NativeFixQueueStore.clearActiveFlight(applicationContext)
                        result.success(null)
                    }
                    "clearNativeFixQueue" -> {
                        NativeFixQueueStore.clearQueue(applicationContext)
                        result.success(null)
                    }
                    "readNativeFixQueue" -> {
                        result.success(NativeFixQueueStore.readAllAsMaps(applicationContext))
                    }
                    "truncateNativeFixQueue" -> {
                        val args = call.arguments as? Map<*, *>
                        val rawKeys = args?.get("keys") as? List<*>
                        val keys = rawKeys?.mapNotNull { it as? String }?.toSet()
                        NativeFixQueueStore.truncateImported(applicationContext, keys)
                        result.success(null)
                    }
                    "isIgnoringBatteryOptimizations" -> {
                        result.success(isIgnoringBatteryOptimizations())
                    }
                    "openBatteryOptimizationSettings" -> {
                        result.success(openBatteryOptimizationSettings())
                    }
                    "getLastKnownLocation" -> {
                        result.success(getLastKnownLocationMap())
                    }
                    "startLocalFlightRecording" -> {
                        startLocalFlightRecording(result)
                    }
                    "stopLocalFlightRecording" -> {
                        result.success(stopLocalFlightRecording())
                    }
                    "isLocalFlightRecording" -> {
                        result.success(LocalFlightRecorderService.isRecording)
                    }
                    "getLocalFlightPositions" -> {
                        result.success(LocalFlightRecorderService.snapshotFixes())
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cl.heavenly.flightvis/gpx_export")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "listDownloadFileNames" -> {
                        try {
                            result.success(listDownloadFileNames())
                        } catch (e: Exception) {
                            Log.w(TAG, "listDownloadFileNames failed", e)
                            result.success(emptyList<String>())
                        }
                    }
                    "saveGpxToDownloads" -> {
                        val args = call.arguments as? Map<*, *>
                        val fileName = args?.get("fileName") as? String
                        val gpxXml = args?.get("gpxXml") as? String
                        if (fileName.isNullOrBlank() || gpxXml == null) {
                            result.error("invalid_args", "Missing fileName or gpxXml", null)
                            return@setMethodCallHandler
                        }
                        saveGpxToDownloads(fileName, gpxXml, result)
                    }
                    else -> result.notImplemented()
                }
            }
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "cl.heavenly.flightvis/tracking_positions",
        ).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(
                    arguments: Any?,
                    events: EventChannel.EventSink?,
                ) {
                    LocalPositionRecorder.setSink(events)
                    if (!LocalFlightRecorderService.isRecording) {
                        LocalPositionRecorder.startObserving()
                    }
                }

                override fun onCancel(arguments: Any?) {
                    LocalPositionRecorder.setSink(null)
                }
            },
        )
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return try {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
            pm?.isIgnoringBatteryOptimizations(packageName) ?: false
        } catch (e: Exception) {
            Log.w(TAG, "isIgnoringBatteryOptimizations failed", e)
            false
        }
    }

    private fun openBatteryOptimizationSettings(): String {
        val packageUri = Uri.parse("package:$packageName")

        // 1. Direct per-app exemption dialog (requires REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val requestIntent =
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, packageUri)
            if (tryStartActivity(requestIntent, "request_ignore_battery_optimizations")) {
                return "request_ignore_battery_optimizations"
            }

            // 2. General battery optimization list settings.
            val listIntent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            if (tryStartActivity(listIntent, "ignore_battery_optimization_settings")) {
                return "ignore_battery_optimization_settings"
            }
        }

        // 3. App details settings screen.
        val detailsIntent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri)
        if (tryStartActivity(detailsIntent, "application_details_settings")) {
            return "application_details_settings"
        }

        return "none"
    }

    private fun tryStartActivity(intent: Intent, label: String): Boolean {
        return try {
            if (intent.resolveActivity(packageManager) == null) {
                Log.w(TAG, "No activity resolved for $label")
                return false
            }
            startActivity(intent)
            true
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "ActivityNotFoundException for $label", e)
            false
        } catch (e: SecurityException) {
            Log.w(TAG, "SecurityException for $label", e)
            false
        } catch (e: Exception) {
            Log.w(TAG, "Unexpected exception for $label", e)
            false
        }
    }

    private fun hasAnyLocationPermission(): Boolean {
        val fine =
            checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
                PackageManager.PERMISSION_GRANTED
        val coarse =
            checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) ==
                PackageManager.PERMISSION_GRANTED
        return fine || coarse
    }

    private fun getLastKnownLocationMap(): Map<String, Any?>? {
        if (!hasAnyLocationPermission()) return null
        val lm = getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return null

        val providers = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            providers.add(LocationManager.FUSED_PROVIDER)
        }
        providers.add(LocationManager.GPS_PROVIDER)
        providers.add(LocationManager.NETWORK_PROVIDER)

        var best: Location? = null
        for (provider in providers) {
            val loc =
                try {
                    if (lm.allProviders.contains(provider)) {
                        lm.getLastKnownLocation(provider)
                    } else {
                        null
                    }
                } catch (_: SecurityException) {
                    null
                } catch (_: IllegalArgumentException) {
                    null
                } catch (_: Exception) {
                    null
                } ?: continue

            if (!loc.latitude.isFinite() || !loc.longitude.isFinite()) continue
            if (loc.latitude < -90.0 || loc.latitude > 90.0 ||
                loc.longitude < -180.0 || loc.longitude > 180.0
            ) {
                continue
            }

            if (best == null || isBetterLocation(loc, best)) {
                best = loc
            }
        }

        val chosen = best ?: return null
        return mapOf(
            "timeMs" to (if (chosen.time > 0L) chosen.time else System.currentTimeMillis()),
            "lat" to chosen.latitude,
            "lon" to chosen.longitude,
            "alt" to (if (chosen.hasAltitude() && chosen.altitude.isFinite()) chosen.altitude else null),
            "bearing" to (if (chosen.hasBearing() && chosen.bearing.isFinite()) chosen.bearing.toDouble() else null),
            "speed" to (if (chosen.hasSpeed() && chosen.speed.isFinite()) chosen.speed.toDouble() else null),
        )
    }

    private fun isBetterLocation(candidate: Location, current: Location): Boolean {
        val timeDelta = candidate.time - current.time
        if (timeDelta > 60_000L) return true
        if (timeDelta < -60_000L) return false
        val candidateAcc = if (candidate.hasAccuracy()) candidate.accuracy else Float.MAX_VALUE
        val currentAcc = if (current.hasAccuracy()) current.accuracy else Float.MAX_VALUE
        return candidateAcc < currentAcc
    }

    private fun startLocalFlightRecording(result: MethodChannel.Result) {
        if (!hasAnyLocationPermission()) {
            result.error("permission_denied", "Location permission required", null)
            return
        }
        LocalPositionRecorder.clear()
        LocalFlightRecorderService.clearFixes()
        val intent =
            Intent(this, LocalFlightRecorderService::class.java).apply {
                action = LocalFlightRecorderService.ACTION_START
            }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            result.success(true)
        } catch (e: Exception) {
            Log.w(TAG, "startLocalFlightRecording failed", e)
            result.success(false)
        }
    }

    private fun stopLocalFlightRecording(): List<Map<String, Any?>> {
        val snapshot = LocalFlightRecorderService.snapshotFixes()
        try {
            val stopIntent =
                Intent(this, LocalFlightRecorderService::class.java).apply {
                    action = LocalFlightRecorderService.ACTION_STOP
                }
            stopService(stopIntent)
        } catch (e: Exception) {
            Log.w(TAG, "stopLocalFlightRecording failed", e)
        }
        LocalFlightRecorderService.clearFixes()
        LocalPositionRecorder.clear()
        return snapshot
    }

    private fun scheduleCheckinExpiryStop(expiresAtMs: Long) {
        val alarmManager = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val intent =
            Intent(this, CheckinExpiryStopReceiver::class.java).apply {
                action = CheckinExpiryStopReceiver.ACTION_STOP
            }
        val pending =
            PendingIntent.getBroadcast(
                this,
                CHECKIN_EXPIRY_ALARM_REQUEST,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        try {
            val useExact =
                Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                    alarmManager.canScheduleExactAlarms()
            if (useExact) {
                alarmManager.setExactAndAllowWhileIdle(
                    AlarmManager.RTC_WAKEUP,
                    expiresAtMs,
                    pending,
                )
            } else {
                alarmManager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, expiresAtMs, pending)
            }
        } catch (e: SecurityException) {
            Log.w(TAG, "exact alarm denied; falling back to inexact", e)
            alarmManager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, expiresAtMs, pending)
        }
    }

    private fun cancelCheckinExpiryStop() {
        val alarmManager = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val intent =
            Intent(this, CheckinExpiryStopReceiver::class.java).apply {
                action = CheckinExpiryStopReceiver.ACTION_STOP
            }
        val pending =
            PendingIntent.getBroadcast(
                this,
                CHECKIN_EXPIRY_ALARM_REQUEST,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        alarmManager.cancel(pending)
    }

    /**
     * Writes a GPX into Download/FlightVis.
     *
     * API 29+ uses MediaStore, which does not need a storage permission for an
     * app's own insert. If that insert fails, or the device is older than API
     * 29, the system document picker (SAF, ACTION_CREATE_DOCUMENT) is used.
     * Display names that already exist get ` (1)`, ` (2)`, and so on.
     */
    private fun saveGpxToDownloads(
        fileName: String,
        gpxXml: String,
        result: MethodChannel.Result,
    ) {
        val requested = sanitizeDownloadName(fileName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                val unique = uniqueDownloadName(requested, listDownloadFileNames())
                val saved = insertIntoDownloads(unique, gpxXml)
                result.success(saved)
                return
            } catch (e: Exception) {
                Log.w(TAG, "MediaStore save failed; using document picker", e)
            }
        }
        launchSafSave(requested, gpxXml.toByteArray(Charsets.UTF_8), result)
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun listDownloadFileNames(): List<String> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return emptyList()
        val names = mutableListOf<String>()
        val projection = arrayOf(MediaStore.Downloads.DISPLAY_NAME)
        val selection = "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?"
        val args = arrayOf("Download/FlightVis%")
        applicationContext.contentResolver.query(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            projection,
            selection,
            args,
            null,
        )?.use { cursor ->
            val index = cursor.getColumnIndex(MediaStore.Downloads.DISPLAY_NAME)
            while (cursor.moveToNext()) {
                if (index >= 0) {
                    val name = cursor.getString(index)
                    if (!name.isNullOrBlank()) names.add(name)
                }
            }
        }
        return names
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun insertIntoDownloads(displayName: String, gpxXml: String): String {
        val mimeTypes = listOf("application/gpx+xml", "application/octet-stream")
        var last: Exception? = null
        for (mime in mimeTypes) {
            try {
                return insertWithMime(displayName, gpxXml, mime)
            } catch (e: Exception) {
                last = e
            }
        }
        throw last ?: IllegalStateException("MediaStore insert failed")
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun insertWithMime(displayName: String, gpxXml: String, mime: String): String {
        val resolver = applicationContext.contentResolver
        val values =
            ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, displayName)
                put(MediaStore.Downloads.MIME_TYPE, mime)
                put(MediaStore.Downloads.RELATIVE_PATH, "Download/FlightVis")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
        val uri =
            resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("MediaStore insert failed")
        try {
            resolver.openOutputStream(uri)?.use { stream ->
                stream.write(gpxXml.toByteArray(Charsets.UTF_8))
            } ?: throw IllegalStateException("MediaStore openOutputStream failed")
            val published =
                ContentValues().apply {
                    put(MediaStore.Downloads.IS_PENDING, 0)
                }
            resolver.update(uri, published, null, null)
            return displayName
        } catch (e: Exception) {
            try {
                resolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            throw e
        }
    }

    @Suppress("DEPRECATION")
    private fun launchSafSave(fileName: String, bytes: ByteArray, result: MethodChannel.Result) {
        if (pendingGpxResult != null) {
            result.error("busy", "Another save is in progress", null)
            return
        }
        val intent =
            Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "application/gpx+xml"
                putExtra(Intent.EXTRA_TITLE, fileName)
                addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            }
        pendingGpxResult = result
        pendingGpxBytes = bytes
        try {
            startActivityForResult(intent, REQUEST_SAVE_GPX)
        } catch (e: Exception) {
            pendingGpxResult = null
            pendingGpxBytes = null
            Log.w(TAG, "SAF save could not start", e)
            result.error("save_failed", e.message, null)
        }
    }

    @Deprecated("Activity result API")
    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQUEST_SAVE_GPX) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val pending = pendingGpxResult
        val bytes = pendingGpxBytes
        pendingGpxResult = null
        pendingGpxBytes = null
        if (pending == null) return
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null || bytes == null) {
            pending.error("cancelled", "Save cancelled", null)
            return
        }
        try {
            contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: throw IllegalStateException("openOutputStream failed")
            pending.success(queryDisplayName(uri) ?: fileNameFromUri(uri))
        } catch (e: Exception) {
            Log.w(TAG, "SAF save failed", e)
            pending.error("save_failed", e.message, null)
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (index >= 0) return cursor.getString(index)
                }
            }
        return null
    }

    private fun fileNameFromUri(uri: Uri): String {
        val last = uri.lastPathSegment?.substringAfterLast('/')?.trim().orEmpty()
        return if (last.isEmpty()) "vuelo.gpx" else last
    }

    private fun sanitizeDownloadName(fileName: String): String {
        val base = fileName.substringAfterLast('/').substringAfterLast('\\').trim()
        var cleaned =
            base.replace(Regex("[^A-Za-z0-9._() -]"), "_").replace(Regex("_+"), "_")
        cleaned = cleaned.trim { it == '_' || it == ' ' || it == '.' }.toString()
        if (cleaned.isEmpty()) return "vuelo.gpx"
        val withExt =
            if (cleaned.endsWith(".gpx", ignoreCase = true)) cleaned else "$cleaned.gpx"
        return if (withExt.length > 120) withExt.take(120) else withExt
    }

    private fun uniqueDownloadName(desired: String, existing: List<String>): String {
        val taken = existing.map { it.lowercase() }.toSet()
        if (desired.lowercase() !in taken) return desired
        val dot =
            if (desired.lowercase().endsWith(".gpx")) {
                desired.length - 4
            } else {
                desired.lastIndexOf('.')
            }
        val stem = if (dot > 0) desired.substring(0, dot) else desired
        val ext = if (dot > 0) desired.substring(dot) else ""
        for (n in 1 until 10000) {
            val candidate = "$stem ($n)$ext"
            if (candidate.lowercase() !in taken) return candidate
        }
        throw IllegalStateException("No free GPX file name")
    }

    private fun captureLaunchIntent(intent: Intent?) {
        if (intent == null) return
        if (Intent.ACTION_VIEW != intent.action) return
        val data = intent.data ?: return
        val host = data.host?.lowercase() ?: return
        if (host != PRODUCTION_HOST && !host.endsWith(".$PRODUCTION_HOST")) return
        val scheme = data.scheme ?: return
        if (scheme != "https" && scheme != "http") return
        launchUri = data.toString()
    }

    companion object {
        private const val PRODUCTION_HOST = "flight.heavenly.cl"
        private const val CHECKIN_EXPIRY_ALARM_REQUEST = 41001
        private const val REQUEST_SAVE_GPX = 41022
        private const val TAG = "FlightVisMainActivity"
    }
}
