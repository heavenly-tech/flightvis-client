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
import java.io.File

class MainActivity : FlutterActivity() {
    private var launchUri: String? = null

    /**
     * True only after a configuration-preserving recreation while a SAF save
     * is outstanding. Cleared in [onActivityResult] before [onResume], so a
     * resume that still sees it means the picker result was lost.
     */
    private var awaitingRestoredSafResult = false

    override fun onCreate(savedInstanceState: Bundle?) {
        val restoreSaf = savedInstanceState?.getBoolean(STATE_GPX_PENDING) == true
        // Set before super so a result delivered inside onCreate clears it
        // instead of looking like a lost picker on the following resume.
        if (restoreSaf) awaitingRestoredSafResult = true
        captureLaunchIntent(intent)
        LocalPositionRecorder.init(applicationContext)
        super.onCreate(savedInstanceState)
        // A crash between the temp write and rename leaves pending.gpx.tmp
        // with no committed payload. Drop it on every start.
        deletePendingTemps()
        if (awaitingRestoredSafResult) {
            if (pendingGpxBytes == null) {
                pendingGpxBytes = readPendingBytes()
                pendingGpxName = readPendingName()
            }
        } else if (!restoreSaf && pendingGpxResult == null && pendingGpxFile().exists()) {
            // Process started clean. A leftover file cannot be written: the
            // document picker result does not come back to a new task.
            clearPendingFiles()
            pendingGpxBytes = null
            pendingGpxName = null
            queueGpxOutcome(mapOf("location" to "lost"))
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        if (safSavePending()) {
            outState.putBoolean(STATE_GPX_PENDING, true)
        }
        super.onSaveInstanceState(outState)
    }

    override fun onResume() {
        super.onResume()
        if (!awaitingRestoredSafResult) return
        awaitingRestoredSafResult = false
        Log.w(TAG, "SAF save result was not delivered after recreation")
        clearSafPayload()
        deliverGpxOutcome(mapOf("location" to "lost"), errorCode = null)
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
        // A recreation delivers the document-picker result to the new
        // instance. Failing the channel here drops the bytes and the file.
        if (isFinishing && !isChangingConfigurations) {
            val pending = pendingGpxResult
            pendingGpxResult = null
            clearSafPayload()
            if (pending != null) {
                try {
                    pending.success(mapOf("location" to "cancelled"))
                } catch (_: Exception) {
                }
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
                    "consumePendingGpxSave" -> {
                        val outcome = queuedGpxOutcome
                        queuedGpxOutcome = null
                        result.success(outcome)
                    }
                    "clearPendingGpxSave" -> {
                        discardPendingSafSave(reportCancelled = true)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        AppUpdateBridge(this).register(flutterEngine.dartExecutor.binaryMessenger)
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
                result.success(
                    mapOf(
                        "location" to "downloads",
                        "fileName" to saved,
                    ),
                )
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
            }
        pendingGpxResult = result
        pendingGpxBytes = bytes
        pendingGpxName = fileName
        try {
            writePendingPayload(fileName, bytes)
            startActivityForResult(intent, REQUEST_SAVE_GPX)
        } catch (e: Exception) {
            pendingGpxResult = null
            clearSafPayload()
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
        awaitingRestoredSafResult = false
        val bytes = pendingGpxBytes ?: readPendingBytes()
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null || bytes == null) {
            clearSafPayload()
            deliverGpxOutcome(mapOf("location" to "cancelled"), errorCode = null)
            return
        }
        val rejection = safSaveUriRejection(uri, applicationContext.packageName)
        if (rejection != null) {
            Log.w(TAG, "SAF result URI rejected: $rejection")
            clearSafPayload()
            deliverGpxOutcome(
                null,
                errorCode = "rejected_uri",
                errorMessage = rejection,
            )
            return
        }
        try {
            contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: throw IllegalStateException("openOutputStream failed")
            val name = queryDisplayName(uri) ?: pendingGpxName ?: fileNameFromUri(uri)
            clearSafPayload()
            deliverGpxOutcome(
                mapOf(
                    "location" to "picked",
                    "fileName" to name,
                ),
                errorCode = null,
            )
        } catch (e: Exception) {
            Log.w(TAG, "SAF save failed", e)
            clearSafPayload()
            deliverGpxOutcome(null, errorCode = "save_failed", errorMessage = e.message)
        }
    }

    private fun safSavePending(): Boolean {
        return pendingGpxResult != null || pendingGpxBytes != null || pendingGpxFile().exists()
    }

    private fun deliverGpxOutcome(
        payload: Map<String, Any?>?,
        errorCode: String?,
        errorMessage: String? = null,
    ) {
        val pending = pendingGpxResult
        pendingGpxResult = null
        if (pending != null) {
            try {
                if (errorCode != null) {
                    pending.error(errorCode, errorMessage, null)
                } else if (payload != null) {
                    pending.success(payload)
                } else {
                    pending.success(mapOf("location" to "lost"))
                }
                return
            } catch (e: Exception) {
                Log.w(TAG, "GPX save channel was already closed; keeping the outcome", e)
            }
        }
        if (errorCode != null) {
            queueGpxOutcome(
                mapOf(
                    "location" to "lost",
                    "error" to errorCode,
                ),
            )
        } else if (payload != null) {
            queueGpxOutcome(payload)
        }
    }

    private fun discardPendingSafSave(reportCancelled: Boolean) {
        val pending = pendingGpxResult
        pendingGpxResult = null
        clearSafPayload()
        if (!reportCancelled || pending == null) return
        try {
            pending.success(mapOf("location" to "cancelled"))
        } catch (_: Exception) {
        }
    }

    private fun clearSafPayload() {
        pendingGpxBytes = null
        pendingGpxName = null
        clearPendingFiles()
    }

    private fun pendingDir(): File {
        return File(applicationContext.filesDir, "flightvis-gpx-saf").apply { mkdirs() }
    }

    private fun pendingGpxFile(): File = File(pendingDir(), "pending.gpx")

    private fun pendingNameFile(): File = File(pendingDir(), "name.txt")

    private fun writePendingPayload(fileName: String, bytes: ByteArray) {
        writeBytesAtomically(pendingGpxFile(), bytes)
        writeBytesAtomically(
            pendingNameFile(),
            fileName.toByteArray(Charsets.UTF_8),
        )
    }

    /** Writes [bytes] to a temp file in the same directory, then renames it over [target]. */
    private fun writeBytesAtomically(target: File, bytes: ByteArray) {
        val parent = target.parentFile ?: pendingDir()
        val tmp = File(parent, "${target.name}.tmp")
        try {
            tmp.writeBytes(bytes)
            // Same-directory rename replaces the destination. Delete only if
            // that replace is refused, so a crash does not drop both copies.
            if (tmp.renameTo(target)) return
            if (target.exists() && !target.delete()) {
                throw IllegalStateException("could not replace ${target.name}")
            }
            if (!tmp.renameTo(target)) {
                throw IllegalStateException("could not commit ${target.name}")
            }
        } catch (e: Exception) {
            try {
                tmp.delete()
            } catch (_: Exception) {
            }
            throw e
        }
    }

    private fun readPendingBytes(): ByteArray? {
        val file = pendingGpxFile()
        if (!file.exists() || file.length() <= 0L) return null
        return try {
            file.readBytes()
        } catch (e: Exception) {
            Log.w(TAG, "pending GPX could not be read", e)
            null
        }
    }

    private fun readPendingName(): String? {
        val file = pendingNameFile()
        if (!file.exists()) return null
        return try {
            file.readText(Charsets.UTF_8).trim().ifEmpty { null }
        } catch (_: Exception) {
            null
        }
    }

    private fun deletePendingTemps() {
        val dir = File(applicationContext.filesDir, "flightvis-gpx-saf")
        if (!dir.isDirectory) return
        for (name in listOf("pending.gpx.tmp", "name.txt.tmp")) {
            try {
                File(dir, name).delete()
            } catch (_: Exception) {
            }
        }
    }

    private fun clearPendingFiles() {
        val dir = pendingDir()
        for (file in listOf(
            pendingGpxFile(),
            pendingNameFile(),
            File(dir, "${pendingGpxFile().name}.tmp"),
            File(dir, "${pendingNameFile().name}.tmp"),
        )) {
            try {
                file.delete()
            } catch (_: Exception) {
            }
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
        private const val STATE_GPX_PENDING = "flightvis.gpxSavePending"
        private const val TAG = "FlightVisMainActivity"

        // Survives activity recreation in the same process. The bytes are also
        // on disk so a new instance can still write the file the pilot picked.
        private var pendingGpxResult: MethodChannel.Result? = null
        private var pendingGpxBytes: ByteArray? = null
        private var pendingGpxName: String? = null
        private var queuedGpxOutcome: Map<String, Any?>? = null

        private fun queueGpxOutcome(payload: Map<String, Any?>) {
            queuedGpxOutcome = payload
        }
    }
}
