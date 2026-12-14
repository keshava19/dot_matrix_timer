package com.keshava.dotmatrix

import android.app.AlarmManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import androidx.core.app.NotificationCompat

/** What a fired completion alarm should do. */
enum class AlarmAction {
    /** Stale (cancelled/replaced) or no record: do nothing. */
    IGNORE,

    /** Fired too early (inexact alarm / clock skew): re-arm for the deadline. */
    RESCHEDULE,

    /** The timer genuinely completed. */
    DELIVER,
}

/**
 * Pure decision for a fired completion alarm. Extracted so the stale/early paths
 * can be unit-tested without an Android runtime.
 */
object AlarmGate {
    fun decide(
        record: TimerStore.Record?,
        generation: Long,
        bootId: String?,
        nowElapsedMs: Long,
    ): AlarmAction {
        if (record == null) return AlarmAction.IGNORE
        if (generation >= 0 && generation != record.generation) return AlarmAction.IGNORE
        if (bootId != null && bootId != record.bootId) return AlarmAction.IGNORE
        if (nowElapsedMs < record.deadlineElapsedMs) return AlarmAction.RESCHEDULE
        return AlarmAction.DELIVER
    }
}

object EndNotificationChannels {
    const val ID = "dot_matrix_timer_end_v4"

    private val legacyIds = listOf(
        "dot_matrix_timer_end",
        "dot_matrix_timer_end_v2",
        "dot_matrix_timer_end_v3",
    )

    fun soundUri(context: Context): Uri {
        // Referencing R.raw.end keeps it from being stripped by shrinkResources.
        // The URI stays name-based because notification channels persist it.
        val name = context.resources.getResourceEntryName(R.raw.end)
        return Uri.parse("android.resource://${context.packageName}/raw/$name")
    }

    fun ensure(context: Context, soundUri: Uri) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return

        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        cleanupLegacy(nm)

        val audioAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()

        val channel = NotificationChannel(
            ID,
            "Timer",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            setSound(soundUri, audioAttributes)
            enableVibration(true)
        }

        nm.createNotificationChannel(channel)
    }

    fun cleanupLegacy(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return

        cleanupLegacy(
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager,
        )
    }

    private fun cleanupLegacy(nm: NotificationManager) {
        legacyIds.forEach { nm.deleteNotificationChannel(it) }
    }
}

class EndNotificationReceiver : BroadcastReceiver() {

    companion object {
        const val EXTRA_GENERATION = "generation"
        const val EXTRA_BOOT_ID = "bootId"
        const val EXTRA_DEADLINE_ELAPSED = "deadlineElapsedMs"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val store = TimerStore(context)
        val record = store.reconcile()
        val nowElapsed = SystemClock.elapsedRealtime()

        // Remove any stale ongoing timer notification left from backgrounding.
        nm.cancel(1001)

        // A cancelled or replaced timer must not produce a notification.
        if (record == null) return

        val bootId = intent.getStringExtra(EXTRA_BOOT_ID)
        val gen = intent.getLongExtra(EXTRA_GENERATION, -1L)
        when (AlarmGate.decide(record, gen, bootId, nowElapsed)) {
            AlarmAction.IGNORE -> return
            AlarmAction.RESCHEDULE -> {
                // Early delivery (clock skew / inexact alarm): re-arm, do not fire.
                val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
                val pi = PendingIntent.getBroadcast(
                    context, 0,
                    Intent(context, EndNotificationReceiver::class.java).apply {
                        putExtra(EXTRA_GENERATION, record.generation)
                        putExtra(EXTRA_BOOT_ID, record.bootId)
                        putExtra(EXTRA_DEADLINE_ELAPSED, record.deadlineElapsedMs)
                    },
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
                try {
                    am.setExactAndAllowWhileIdle(
                        AlarmManager.ELAPSED_REALTIME_WAKEUP,
                        record.deadlineElapsedMs,
                        pi,
                    )
                } catch (_: Exception) {
                }
                return
            }
            AlarmAction.DELIVER -> Unit
        }

        // The timer has genuinely completed: clear the record so this is
        // idempotent even if the alarm is redelivered.
        store.clear()

        // The foreground Flutter UI owns completion (chime + done animation).
        // Hand off to Dart when an engine is alive so sound/notification cannot
        // double-fire; otherwise post the notification ourselves.
        val channel = MainActivity.engineChannel
        if (channel != null && MainActivity.isForeground) {
            try {
                channel.invokeMethod("timerCompleted", mapOf("total" to record.total))
                return
            } catch (_: Exception) {
                // Fall through to the notification path.
            }
        }

        val soundUri = EndNotificationChannels.soundUri(context)
        EndNotificationChannels.ensure(context, soundUri)

        val contentIntent = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val notification = NotificationCompat.Builder(context, EndNotificationChannels.ID)
            .setSmallIcon(R.drawable.ic_stat_dot_timer)
            .setColor(0xFF1B7F0E.toInt())
            .setContentTitle("Dot Matrix")
            .setContentText("Timer finished")
            .setSound(soundUri)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setContentIntent(contentIntent)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .build()

        nm.notify(1002, notification)
    }
}

/**
 * Re-derives an active timer's elapsed deadline after a reboot and reschedules
 * the completion alarm. Alarms do not survive reboot; the persisted wall-clock
 * deadline is the only available fallback (documented limitation).
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED &&
            intent.action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            return
        }
        val store = TimerStore(context)
        // reconcile() rewrites the elapsed deadline for this boot, or clears the
        // record when the wall deadline already passed while the device was down.
        val record = store.reconcile() ?: return

        val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pi = PendingIntent.getBroadcast(
            context, 0,
            Intent(context, EndNotificationReceiver::class.java).apply {
                putExtra(EndNotificationReceiver.EXTRA_GENERATION, record.generation)
                putExtra(EndNotificationReceiver.EXTRA_BOOT_ID, record.bootId)
                putExtra(EndNotificationReceiver.EXTRA_DEADLINE_ELAPSED, record.deadlineElapsedMs)
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !am.canScheduleExactAlarms()) {
                am.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, record.deadlineElapsedMs, pi)
            } else {
                am.setExactAndAllowWhileIdle(
                    AlarmManager.ELAPSED_REALTIME_WAKEUP, record.deadlineElapsedMs, pi
                )
            }
        } catch (_: Exception) {
        }
    }
}
