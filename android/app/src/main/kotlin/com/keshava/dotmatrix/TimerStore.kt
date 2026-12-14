package com.keshava.dotmatrix

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import java.io.File

/** Minimal persistence surface so the store can run in plain JVM unit tests. */
interface TimerStorage {
    fun bool(key: String, def: Boolean): Boolean
    fun long(key: String, def: Long): Long
    fun int(key: String, def: Int): Int
    fun text(key: String): String?

    /** Writes every entry in one commit; a `null` value removes the key. */
    fun write(values: Map<String, Any?>)
}

/** Clock + boot identity, injectable so boot transitions can be tested. */
interface TimeSource {
    fun elapsedMs(): Long
    fun wallMs(): Long
    fun bootId(): String
}

class SharedPrefsStorage(private val prefs: SharedPreferences) : TimerStorage {
    override fun bool(key: String, def: Boolean): Boolean = prefs.getBoolean(key, def)
    override fun long(key: String, def: Long): Long = prefs.getLong(key, def)
    override fun int(key: String, def: Int): Int = prefs.getInt(key, def)
    override fun text(key: String): String? = prefs.getString(key, null)

    override fun write(values: Map<String, Any?>) {
        val editor = prefs.edit()
        values.forEach { (key, value) ->
            when (value) {
                null -> editor.remove(key)
                is Boolean -> editor.putBoolean(key, value)
                is Long -> editor.putLong(key, value)
                is Int -> editor.putInt(key, value)
                is String -> editor.putString(key, value)
                else -> error("unsupported pref type for $key")
            }
        }
        editor.commit()
    }
}

class AndroidTimeSource(context: Context) : TimeSource {
    private val appContext = context.applicationContext
    override fun elapsedMs(): Long = SystemClock.elapsedRealtime()
    override fun wallMs(): Long = System.currentTimeMillis()
    override fun bootId(): String = TimerStore.currentBootId(appContext)
}

/**
 * Native timer record: the source of truth for an active countdown on Android.
 *
 * Timing is based on elapsed-realtime so it is immune to wall-clock changes
 * (NTP, manual set, timezone) and keeps advancing through suspend.
 *
 * `bootId` guards the elapsed deadline: an elapsed timestamp is only meaningful
 * within the boot that produced it. Across a reboot the record is re-derived from
 * `wallDeadlineMs`, which is the same wall-clock semantics the app shipped before.
 */
class TimerStore(
    private val storage: TimerStorage,
    private val time: TimeSource,
) {

    constructor(context: Context) : this(
        SharedPrefsStorage(
            context.applicationContext.getSharedPreferences(
                PREFS_NAME,
                Context.MODE_PRIVATE,
            ),
        ),
        AndroidTimeSource(context.applicationContext),
    )

    companion object {
        const val SCHEMA_VERSION = 1
        const val PREFS_NAME = "dot_matrix_native_timer"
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
        if (!storage.bool(K_ACTIVE, false)) return null
        return Record(
            durationMs = storage.long(K_DURATION, 0L),
            total = storage.int(K_TOTAL, 0),
            deadlineElapsedMs = storage.long(K_DEADLINE_ELAPSED, 0L),
            bootId = storage.text(K_BOOT_ID) ?: "",
            wallDeadlineMs = storage.long(K_WALL_DEADLINE, 0L),
            generation = storage.long(K_GENERATION, 0L),
        )
    }

    /**
     * Start (or replace) the active timer. Persisted atomically before the caller
     * schedules the alarm, so a crash can never leave an alarm pointing at a
     * record that was never written.
     *
     * [remainingMs] defaults to the full [durationMs]; it is shorter when a
     * pre-upgrade timer is adopted mid-flight.
     */
    fun start(durationMs: Long, total: Int, remainingMs: Long = durationMs): Record {
        val nowElapsed = time.elapsedMs()
        val nowWall = time.wallMs()
        val generation = storage.long(K_GENERATION, 0L) + 1L
        val record = Record(
            durationMs = durationMs,
            total = total,
            deadlineElapsedMs = nowElapsed + remainingMs,
            bootId = time.bootId(),
            wallDeadlineMs = nowWall + remainingMs,
            generation = generation,
        )
        write(record)
        return record
    }

    /**
     * Resolve the stored record against the current boot.
     *
     * - Same boot: the elapsed deadline is authoritative.
     * - New boot: re-derive from `wallDeadlineMs` and rewrite the elapsed deadline
     *   for this boot. Returns null (and clears) if the timer expired while down.
     */
    fun reconcile(): Record? {
        val record = read() ?: return null
        val bootId = time.bootId()
        if (record.bootId == bootId) return record

        val remaining = record.wallDeadlineMs - time.wallMs()
        if (remaining <= 0L) {
            clear()
            return null
        }
        val migrated = record.copy(
            deadlineElapsedMs = time.elapsedMs() + remaining,
            bootId = bootId,
        )
        write(migrated)
        return migrated
    }

    private fun write(record: Record) {
        storage.write(
            mapOf(
                K_SCHEMA to SCHEMA_VERSION,
                K_ACTIVE to true,
                K_DURATION to record.durationMs,
                K_TOTAL to record.total,
                K_DEADLINE_ELAPSED to record.deadlineElapsedMs,
                K_BOOT_ID to record.bootId,
                K_WALL_DEADLINE to record.wallDeadlineMs,
                K_GENERATION to record.generation,
            ),
        )
    }

    fun clear() {
        storage.write(
            mapOf(
                K_ACTIVE to false,
                K_DURATION to null,
                K_TOTAL to null,
                K_DEADLINE_ELAPSED to null,
                K_BOOT_ID to null,
                K_WALL_DEADLINE to null,
            ),
        )
    }

    /** Wall deadline for display (notification chronometer) only. */
    fun displayEndWallMs(record: Record): Long =
        time.wallMs() + record.remainingMs(time.elapsedMs())
}
