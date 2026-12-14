package com.keshava.dotmatrix

import android.app.AlarmManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.res.AssetFileDescriptor
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.view.WindowManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import android.Manifest
import android.content.pm.PackageManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        @Volatile
        var isForeground = false

        /** Live channel to the Dart isolate, if the engine is alive. */
        @Volatile
        var engineChannel: MethodChannel? = null

        // Temporary perf instrumentation; stripped before release (Phase 6).
        private const val PERF = true
        fun perfK(tag: String) {
            if (PERF) android.util.Log.d("PERF_K", tag)
        }
    }

    private lateinit var timerStore: TimerStore

    override fun onCreate(savedInstanceState: Bundle?) {
        perfK("onCreate")
        super.onCreate(savedInstanceState)
        timerStore = TimerStore(this)
        // Prepare both chimes off the main thread at startup so the first
        // timer start never stalls the UI.
        ensureAudioThread()
        // Route hardware volume keys to the alarm stream.
        setVolumeControlStream(AudioManager.STREAM_ALARM)
        EndNotificationChannels.cleanupLegacy(this)
        try {
            val attrs = window.attributes
            attrs.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
            perfK("windowAttrs")
            window.attributes = attrs
        } catch (_: Exception) {
        }
    }
    override fun onResume() {
        super.onResume()
        isForeground = true
    }

    override fun onPause() {
        isForeground = false
        super.onPause()
    }

    override fun onDestroy() {
        engineChannel = null
        val handler = audioHandler
        if (handler != null) {
            handler.post {
                try {
                    startPlayer?.release()
                } catch (_: Exception) {
                }
                startPlayer = null
                try {
                    endPlayer?.release()
                } catch (_: Exception) {
                }
                endPlayer = null
            }
        }
        audioThread?.quitSafely()
        audioThread = null
        audioHandler = null
        super.onDestroy()
    }

    private val channelName = "dot_matrix_timer/screen"
    private val timerNotificationId = 1001
    private val timerNotificationChannel = "dot_matrix_timer_timer"

    private var startPlayer: MediaPlayer? = null
    private var endPlayer: MediaPlayer? = null

    // All MediaPlayer work runs on one dedicated thread: prepareAsync is
    // started there, play/stop are serialized there, and the main thread never
    // blocks on audio I/O.
    private var audioThread: HandlerThread? = null
    private var audioHandler: Handler? = null
    private var startReady = false
    private var endReady = false

    // A play request that arrives before its player is prepared. Latest wins,
    // and it is dropped on reset/stop so a stale chime never fires.
    @Volatile
    private var pendingSfx: String? = null
    private var fadeInFlight = false

    private fun ensureAudioThread(): Handler {
        audioHandler?.let { return it }
        val thread = HandlerThread("dotmatrix-audio").apply { start() }
        val handler = Handler(thread.looper)
        audioThread = thread
        audioHandler = handler
        handler.post {
            preparePlayerAsync("start.ogg") { p ->
                startPlayer = p
                startReady = p != null
                if (startReady && pendingSfx == "start") {
                    pendingSfx = null
                    startPlayer?.let { play(it) }
                }
            }
            preparePlayerAsync("end.ogg") { p ->
                endPlayer = p
                endReady = p != null
                if (endReady && pendingSfx == "end") {
                    pendingSfx = null
                    endPlayer?.let { play(it) }
                }
            }
        }
        return handler
    }

    // Tracks what the window actually shows; onCreate sets BRIGHTNESS_OVERRIDE_NONE.
    private var appliedBrightness: Float = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        engineChannel = channel
        channel
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setKeepScreenOn" -> {
                        val on = call.argument<Boolean>("on") ?: false
                        if (on) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                        result.success(null)
                    }
                    "setLowRefresh" -> {
                        val on = call.argument<Boolean>("on") ?: false
                        try {
                            val attrs = window.attributes
                            if (on) {
                                attrs.preferredRefreshRate = 1f
                            } else {
                                attrs.preferredRefreshRate = 0f
                            }
                            perfK("windowAttrs")
                            window.attributes = attrs
                        } catch (_: Exception) {
                            // Best effort; ignore unsupported cases.
                            try {
                                val attrs = window.attributes
                                attrs.preferredRefreshRate = 0f
                                window.attributes = attrs
                            } catch (_: Exception) {
                                // ignore
                            }
                        }
                        result.success(null)
                    }
                    "setDimmed" -> {
                        val on = call.argument<Boolean>("on") ?: false
                        val level = (call.argument<Number>("level") ?: 0.15).toFloat()
                        val desired =
                            if (on) level
                            else WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                        // Only touch the window when the value actually changes;
                        // assigning window.attributes forces a native relayout.
                        if (desired != appliedBrightness) {
                            try {
                                val attrs = window.attributes
                                attrs.screenBrightness = desired
                                perfK("windowAttrs")
                                window.attributes = attrs
                                // Record only on success so a failed update is retried later.
                                appliedBrightness = desired
                            } catch (_: Exception) {
                                // best effort
                            }
                        }
                        result.success(null)
                    }
                    "showTimerNotification" -> {
                        val content = call.argument<String>("content") ?: ""
                        val total = call.argument<Int>("total")
                        val progress = call.argument<Int>("progress")
                        val endMs = call.argument<Number>("endMs")?.toLong()
                        showTimerNotification(content, total, progress, endMs)
                        result.success(null)
                    }
                    "cancelTimerNotification" -> {
                        cancelTimerNotification()
                        result.success(null)
                    }
                    "playSound" -> {
                        val sfx = call.argument<String>("sfx") ?: ""
                        playSound(sfx)
                        result.success(null)
                    }
                    "stopSound" -> {
                        stopSoundFade()
                        result.success(null)
                    }
                    "scheduleEndNotification" -> {
                        val endMs = call.argument<Number>("endMs")?.toLong()
                        if (endMs != null) scheduleEndNotification(endMs)
                        result.success(null)
                    }
                    "cancelEndNotification" -> {
                        cancelEndNotification()
                        result.success(null)
                    }
                    "timerStart" -> {
                        val durationMs = call.argument<Number>("durationMs")?.toLong() ?: 0L
                        val total = call.argument<Int>("total") ?: 0
                        val remainingMs =
                            call.argument<Number>("remainingMs")?.toLong() ?: durationMs
                        if (durationMs <= 0L || remainingMs <= 0L) {
                            result.error("bad_args", "durationMs/remainingMs must be > 0", null)
                        } else {
                            val record = timerStore.start(durationMs, total, remainingMs)
                            scheduleTimerAlarm(record)
                            result.success(timerStateMap(record))
                        }
                    }
                    "timerRestore" -> {
                        val record = timerStore.reconcile()
                        if (record == null ||
                            record.isDue(SystemClock.elapsedRealtime())
                        ) {
                            // Nothing live: an already-due record is treated as
                            // idle (D11), matching the pre-upgrade behavior.
                            if (record != null) timerStore.clear()
                            cancelTimerAlarm()
                            result.success(null)
                        } else {
                            scheduleTimerAlarm(record)
                            result.success(timerStateMap(record))
                        }
                    }
                    "timerClear" -> {
                        timerStore.clear()
                        cancelTimerAlarm()
                        result.success(null)
                    }
                    "clockSync" -> {
                        result.success(SystemClock.elapsedRealtime())
                    }
                    "requestNotificationPermission" -> {
                        val granted = requestNotificationPermission()
                        result.success(granted)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private var pendingNotificationContent: String? = null

    private fun showTimerNotification(content: String, total: Int? = null, progress: Int? = null, endMs: Long? = null) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                pendingNotificationContent = content
                pendingTotal = total
                pendingProgress = progress
                pendingEndMs = endMs
                ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001)
                return
            }
        }
        postTimerNotification(content, total, progress, endMs)
    }

    private var pendingTotal: Int? = null
    private var pendingProgress: Int? = null
    private var pendingEndMs: Long? = null

    private fun postTimerNotification(content: String, total: Int? = null, progress: Int? = null, endMs: Long? = null) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                timerNotificationChannel,
                "Timer",
                NotificationManager.IMPORTANCE_LOW
            )
            nm.createNotificationChannel(channel)
        }
        val intent = Intent(this, MainActivity::class.java)
        val pi = PendingIntent.getActivity(
            this, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = NotificationCompat.Builder(this, timerNotificationChannel)
            .setSmallIcon(R.drawable.ic_stat_dot_timer)
            .setColor(0xFF1B7F0E.toInt())
            .setContentTitle("Dot Matrix")
            .setContentText(content)
            .setContentIntent(pi)
            .setOngoing(true)
            .setAutoCancel(false)
            .setPriority(NotificationCompat.PRIORITY_LOW)
        if (endMs != null) {
            builder.setWhen(endMs)
                .setUsesChronometer(true)
            try {
                builder.setChronometerCountDown(true)
            } catch (_: Exception) {
                // Older platform/compat variants may not support countdown.
            }
        }
        if (total != null && progress != null && total > 0) {
            builder.setProgress(total, progress, false)
        }
        nm.notify(timerNotificationId, builder.build())
    }

    private fun cancelTimerNotification() {
        (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(timerNotificationId)
        pendingNotificationContent = null
    }

    private fun requestNotificationPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return true
        }
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
            return true
        }
        ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), 2001)
        return false
    }

    private fun notifyDartPermissionResult(granted: Boolean) {
        flutterEngine?.let { engine ->
            MethodChannel(engine.dartExecutor.binaryMessenger, channelName).invokeMethod(
                "notificationPermissionResult", granted
            )
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1001) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            if (granted) {
                pendingNotificationContent?.let { content ->
                    postTimerNotification(content, pendingTotal, pendingProgress, pendingEndMs)
                    pendingNotificationContent = null
                    pendingTotal = null
                    pendingProgress = null
                    pendingEndMs = null
                }
            }
            notifyDartPermissionResult(granted)
        }

        if (requestCode == 2001) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            notifyDartPermissionResult(granted)
        }
    }

    private fun soundEnabled(): Boolean {
        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        return am.ringerMode == AudioManager.RINGER_MODE_NORMAL
    }

    /** Starts asynchronous preparation; [onReady] runs on the audio thread. */
    private fun preparePlayerAsync(assetName: String, onReady: (MediaPlayer?) -> Unit) {
        val mp = MediaPlayer()
        try {
            val resName = assetName.substringBeforeLast(".")
            val resId = resources.getIdentifier(resName, "raw", packageName)
            val afd: AssetFileDescriptor = if (resId != 0) {
                resources.openRawResourceFd(resId)
            } else {
                assets.openFd("flutter_assets/assets/sounds/$assetName")
            }
            try {
                mp.setDataSource(afd.fileDescriptor, afd.startOffset, afd.length)
            } finally {
                afd.close()
            }
            mp.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                    .build()
            )
            mp.setOnPreparedListener { onReady(it) }
            mp.setOnErrorListener { _, _, _ ->
                onReady(null)
                true
            }
            mp.prepareAsync()
        } catch (e: Exception) {
            android.util.Log.e("DotMatrixTimerAudio", "prepare failed for $assetName", e)
            try {
                mp.release()
            } catch (_: Exception) {
            }
            onReady(null)
        }
    }

    private fun play(p: MediaPlayer) {
        try {
            p.seekTo(0)
            p.start()
        } catch (_: Exception) {
        }
    }

    /**
     * Enqueues a chime. The request is executed on the audio thread, and if the
     * player is still preparing it is remembered as the pending sound instead of
     * blocking the caller.
     */
    private fun playSound(sfx: String) {
        val handler = ensureAudioThread()
        handler.post {
            if (!soundEnabled()) {
                android.util.Log.w("DotMatrixTimerAudio", "playSound skipped: ringer not normal")
                return@post
            }
            when (sfx) {
                "start" -> {
                    val p = startPlayer
                    if (p != null && startReady) play(p) else pendingSfx = "start"
                }
                "end" -> {
                    val p = endPlayer
                    if (p != null && endReady) play(p) else pendingSfx = "end"
                }
            }
        }
    }

    private fun stopSoundFade() {
        val handler = ensureAudioThread()
        handler.post {
            // Drop any not-yet-played chime so a reset never produces a late one.
            pendingSfx = null
            val p = endPlayer ?: return@post
            if (fadeInFlight) return@post
            val playing = try {
                p.isPlaying
            } catch (_: Exception) {
                false
            }
            if (!playing) return@post
            fadeInFlight = true
            try {
                for (i in 3 downTo 0) {
                    p.setVolume(i / 4f, i / 4f)
                    Thread.sleep(25)
                }
                p.stop()
                p.setVolume(1f, 1f)
            } catch (_: Exception) {
            } finally {
                fadeInFlight = false
            }
        }
    }

    private fun timerStateMap(record: TimerStore.Record): Map<String, Any?> {
        val nowElapsed = SystemClock.elapsedRealtime()
        return mapOf(
            "remainingMs" to record.remainingMs(nowElapsed),
            "durationMs" to record.durationMs,
            "total" to record.total,
            "generation" to record.generation,
            "endWallMs" to timerStore.displayEndWallMs(record),
            "nowElapsedMs" to nowElapsed,
        )
    }

    /**
     * Same-boot completion is scheduled on the elapsed clock so wall-clock edits
     * cannot move it and Doze cannot stretch it beyond the platform's wakeup
     * allowance.
     */
    private fun scheduleTimerAlarm(record: TimerStore.Record) {
        val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val trigger = record.deadlineElapsedMs
        if (trigger <= SystemClock.elapsedRealtime()) {
            cancelTimerAlarm()
            return
        }
        val intent = Intent(this, EndNotificationReceiver::class.java).apply {
            putExtra(EndNotificationReceiver.EXTRA_GENERATION, record.generation)
            putExtra(EndNotificationReceiver.EXTRA_BOOT_ID, record.bootId)
            putExtra(EndNotificationReceiver.EXTRA_DEADLINE_ELAPSED, record.deadlineElapsedMs)
        }
        val pi = PendingIntent.getBroadcast(
            this, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !am.canScheduleExactAlarms()) {
                // Best effort; Doze/battery policy may delay delivery.
                am.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, trigger, pi)
            } else {
                am.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, trigger, pi)
            }
        } catch (_: Exception) {
            try {
                am.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, trigger, pi)
            } catch (_: Exception) {
            }
        }
    }

    private fun cancelTimerAlarm() {
        val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val intent = Intent(this, EndNotificationReceiver::class.java)
        val pi = PendingIntent.getBroadcast(
            this, 0, intent,
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE
        )
        if (pi != null) am.cancel(pi)
        (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .cancel(1002)
    }

    /** Kept for compatibility; timer completion now always uses the store. */
    private fun scheduleEndNotification(endMs: Long) {
        val record = timerStore.reconcile()
        if (record != null) {
            scheduleTimerAlarm(record)
        } else {
            val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val pi = PendingIntent.getBroadcast(
                this, 0, Intent(this, EndNotificationReceiver::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val trigger = SystemClock.elapsedRealtime() +
                (endMs - System.currentTimeMillis()).coerceAtLeast(0L)
            try {
                am.setExactAndAllowWhileIdle(
                    AlarmManager.ELAPSED_REALTIME_WAKEUP, trigger, pi
                )
            } catch (_: Exception) {
            }
        }
    }

    private fun cancelEndNotification() {
        cancelTimerAlarm()
    }
}
