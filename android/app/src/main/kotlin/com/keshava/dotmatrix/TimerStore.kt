package com.keshava.dotmatrix

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import java.io.File

/**
 * Native timer record: the source of truth for an active countdown on Android.
 *
 * Timing is based on [SystemClock.elapsedRealtime] so it is immune to wall-clock
 * changes (NTP, manual set, timezone) and keeps advancing through suspend.
 *
 * `bootId` guards the elapsed deadline: an elapsed timestamp is only meaningful
 * within the boot that produced it. Across a reboot the record is re-derived from
 * `wallDeadlineMs`, which is the same wall-clock semantics the app shipped before.
 */
class TimerStore(context: Context) {

    private val appContext: Context = context.applicationContext
    private val prefs: SharedPreferences =
        appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    companion object {
        const val SCHEMA_VERSION = 1
        private const val PREFS_NAME = "dot_matrix_native_timer"
        private const val K_SCHEMA = "schema"
        private const val K_ACTIVE = "active"
        private const val K_DURATION = "duration_ms"
        private const val K_TOTAL = "total"
        private const val K_DEADLINE_ELAPSED = "deadline_elapsed_ms"
        private const val K_BOOT_ID = "boot_id"
        private const val K_WALL_DEADLINE = "wall_deadline_ms"
        private const val K_GENERATION = "generation"

        /** Stable identity for the current boot; changes after every reboot. */
        fun currentBootId(context: Context): String {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                val count = Settings.Global.getInt(
                    context.contentResolver,
                    Settings.Global.BOOT_COUNT,
                    -1,
                )
                if (count >= 0) return "bc:$count"
            }
            val id = try {
                File("/proc/sys/kernel/random/boot_id").readText().trim()
            } catch (_: Exception) {
                ""
            }
            return if (id.isNotEmpty()) "bid:$id" else "unknown"
        }
    }

    /** Immutable snapshot of a persisted timer. */
    data class Record(
        val durationMs: Long,
        val total: Int,
        val deadlineElapsedMs: Long,
        val bootId: String,
        val wallDeadlineMs: Long,
        val generation: Long,
    ) {
        fun remainingMs(nowElapsed: Long): Long =
            (deadlineElapsedMs - nowElapsed).coerceAtLeast(0L)

        fun isDue(nowElapsed: Long): Boolean = nowElapsed >= deadlineElapsedMs
    }

    fun read(): Record? {
        if (!prefs.getBoolean(K_ACTIVE, false)) return null
        return Record(
            durationMs = prefs.getLong(K_DURATION, 0L),
            total = prefs.getInt(K_TOTAL, 0),
            deadlineElapsedMs = prefs.getLong(K_DEADLINE_ELAPSED, 0L),
            bootId = prefs.getString(K_BOOT_ID, "") ?: "",
            wallDeadlineMs = prefs.getLong(K_WALL_DEADLINE, 0L),
            generation = prefs.getLong(K_GENERATION, 0L),
        )
    }

    /**
     * Start (or replace) the active timer. Written atomically in one `commit()`
     * before the caller schedules the alarm, so a crash can never leave an alarm
     * pointing at a record that was never persisted.
     *
     * [remainingMs] defaults to the full [durationMs]; it is shorter when a
     * pre-upgrade timer is adopted mid-flight.
     */
    fun start(durationMs: Long, total: Int, remainingMs: Long = durationMs): Record {
        val nowElapsed = SystemClock.elapsedRealtime()
        val nowWall = System.currentTimeMillis()
        val generation = prefs.getLong(K_GENERATION, 0L) + 1L
        val record = Record(
            durationMs = durationMs,
            total = total,
            deadlineElapsedMs = nowElapsed + remainingMs,
            bootId = currentBootId(appContext),
            wallDeadlineMs = nowWall + remainingMs,
            generation = generation,
        )
        prefs.edit()
            .putInt(K_SCHEMA, SCHEMA_VERSION)
            .putBoolean(K_ACTIVE, true)
            .putLong(K_DURATION, record.durationMs)
            .putInt(K_TOTAL, record.total)
            .putLong(K_DEADLINE_ELAPSED, record.deadlineElapsedMs)
            .putString(K_BOOT_ID, record.bootId)
            .putLong(K_WALL_DEADLINE, record.wallDeadlineMs)
            .putLong(K_GENERATION, record.generation)
            .commit()
        return record
    }

    /**
     * Resolve the stored record against the current boot.
     *
     * - Same boot: the elapsed deadline is authoritative.
     * - New boot: re-derive from `wallDeadlineMs` and rewrite the elapsed deadline
     *   for this boot. Returns the migrated record, or null if already expired.
     */
    fun reconcile(): Record? {
        val record = read() ?: return null
        val bootId = currentBootId(appContext)
        if (record.bootId == bootId) return record

        val nowWall = System.currentTimeMillis()
        val remaining = record.wallDeadlineMs - nowWall
        if (remaining <= 0L) {
            clear()
            return null
        }
        val migrated = record.copy(
            deadlineElapsedMs = SystemClock.elapsedRealtime() + remaining,
            bootId = bootId,
        )
        writeDeadline(migrated)
        return migrated
    }

    private fun writeDeadline(record: Record) {
        prefs.edit()
            .putInt(K_SCHEMA, SCHEMA_VERSION)
            .putBoolean(K_ACTIVE, true)
            .putLong(K_DURATION, record.durationMs)
            .putInt(K_TOTAL, record.total)
            .putLong(K_DEADLINE_ELAPSED, record.deadlineElapsedMs)
            .putString(K_BOOT_ID, record.bootId)
            .putLong(K_WALL_DEADLINE, record.wallDeadlineMs)
            .putLong(K_GENERATION, record.generation)
            .commit()
    }

    fun clear() {
        prefs.edit()
            .putBoolean(K_ACTIVE, false)
            .remove(K_DURATION)
            .remove(K_TOTAL)
            .remove(K_DEADLINE_ELAPSED)
            .remove(K_BOOT_ID)
            .remove(K_WALL_DEADLINE)
            .commit()
    }

    /** Wall-clock deadline for display (notification chronometer) purposes only. */
    fun displayEndWallMs(record: Record): Long {
        val remaining = record.remainingMs(SystemClock.elapsedRealtime())
        return System.currentTimeMillis() + remaining
    }
}
