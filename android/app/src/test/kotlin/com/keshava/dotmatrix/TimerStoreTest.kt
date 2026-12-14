package com.keshava.dotmatrix

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** In-memory TimerStorage so the store can be tested without SharedPreferences. */
private class FakeStorage : TimerStorage {
    val values = mutableMapOf<String, Any?>()

    override fun bool(key: String, def: Boolean): Boolean = values[key] as? Boolean ?: def
    override fun long(key: String, def: Long): Long = values[key] as? Long ?: def
    override fun int(key: String, def: Int): Int = values[key] as? Int ?: def
    override fun text(key: String): String? = values[key] as? String

    override fun write(values: Map<String, Any?>) {
        values.forEach { (k, v) -> if (v == null) this.values.remove(k) else this.values[k] = v }
    }
}

/** Controllable clock + boot identity. */
private class FakeTime(
    var elapsed: Long = 1_000L,
    var wall: Long = 1_700_000_000_000L,
    var boot: String = "bc:1",
) : TimeSource {
    override fun elapsedMs() = elapsed
    override fun wallMs() = wall
    override fun bootId() = boot
}

class TimerStoreTest {

    private fun store(storage: FakeStorage = FakeStorage(), time: FakeTime = FakeTime()) =
        TimerStore(storage, time) to storage to time

    @Test
    fun `start persists a record with an elapsed deadline`() {
        val storage = FakeStorage()
        val time = FakeTime(elapsed = 1_000, wall = 5_000)
        val store = TimerStore(storage, time)

        val record = store.start(durationMs = 60_000, total = 1)

        assertEquals(61_000L, record.deadlineElapsedMs)
        assertEquals(65_000L, record.wallDeadlineMs)
        assertEquals("bc:1", record.bootId)
        assertEquals(1L, record.generation)
        assertEquals(record, store.read())
        assertTrue(storage.values["active"] as Boolean)
    }

    @Test
    fun `start adopts a partially elapsed timer via remainingMs`() {
        val time = FakeTime(elapsed = 1_000, wall = 5_000)
        val store = TimerStore(FakeStorage(), time)

        // Migration path: full duration is 1 min, 15 s already elapsed.
        val record = store.start(durationMs = 60_000, total = 1, remainingMs = 45_000)

        assertEquals(60_000L, record.durationMs)
        assertEquals(46_000L, record.deadlineElapsedMs)
        assertEquals(50_000L, record.wallDeadlineMs)
    }

    @Test
    fun `every start bumps the generation so stale alarms are rejectable`() {
        val store = TimerStore(FakeStorage(), FakeTime())
        val first = store.start(60_000, 1)
        val second = store.start(60_000, 2)
        assertEquals(1L, first.generation)
        assertEquals(2L, second.generation)
    }

    @Test
    fun `reconcile on the same boot keeps the elapsed deadline`() {
        val time = FakeTime(elapsed = 1_000)
        val store = TimerStore(FakeStorage(), time)
        val record = store.start(60_000, 1)

        time.elapsed = 30_000 // 29 s later
        val reconciled = store.reconcile()

        assertEquals(record, reconciled)
        assertEquals(31_000L, reconciled!!.remainingMs(time.elapsed))
    }

    @Test
    fun `reconcile after a reboot re-derives from the wall fallback`() {
        val storage = FakeStorage()
        val time = FakeTime(elapsed = 1_000, wall = 1_700_000_000_000, boot = "bc:1")
        val store = TimerStore(storage, time)
        store.start(durationMs = 60_000, total = 1)

        // Reboot: elapsed resets, wall advanced by 20 s, boot id changed.
        time.boot = "bc:2"
        time.elapsed = 500
        time.wall += 20_000

        val migrated = store.reconcile()

        assertEquals("bc:2", migrated!!.bootId)
        assertEquals(40_000L, migrated.remainingMs(time.elapsed))
        assertEquals("bc:2", store.read()!!.bootId)
    }

    @Test
    fun `reconcile after a reboot clears a timer that expired while down`() {
        val storage = FakeStorage()
        val time = FakeTime(elapsed = 1_000, wall = 1_700_000_000_000, boot = "bc:1")
        val store = TimerStore(storage, time)
        store.start(durationMs = 60_000, total = 1)

        time.boot = "bc:2"
        time.elapsed = 500
        time.wall += 90_000 // past the deadline

        assertNull(store.reconcile())
        assertNull(store.read())
        assertFalse(storage.values["active"] as Boolean)
    }

    @Test
    fun `clear removes every field`() {
        val storage = FakeStorage()
        val store = TimerStore(storage, FakeTime())
        store.start(60_000, 1)
        store.clear()

        assertNull(store.read())
        assertFalse(storage.values["active"] as Boolean)
    }

    @Test
    fun `display end tracks the current wall clock but remaining stays elapsed-based`() {
        val storage = FakeStorage()
        val time = FakeTime(elapsed = 1_000, wall = 1_700_000_000_000)
        val store = TimerStore(storage, time)
        val record = store.start(60_000, 1)

        // The wall clock jumps forward ten minutes. The remaining time is
        // unchanged (it is elapsed-based), so the *display* deadline is rebuilt
        // from the new wall clock: newWall + remaining.
        time.wall += 600_000
        time.elapsed += 1_000

        assertEquals(59_000L, record.remainingMs(time.elapsed))
        assertEquals(time.wallMs() + 59_000, store.displayEndWallMs(record))
        // The authoritative elapsed deadline did not move.
        assertEquals(61_000L, record.deadlineElapsedMs)
    }
}

class AlarmGateTest {

    private val record = TimerStore.Record(
        durationMs = 60_000,
        total = 1,
        deadlineElapsedMs = 100_000,
        bootId = "bc:1",
        wallDeadlineMs = 0,
        generation = 7,
    )

    @Test
    fun `no record means ignore`() {
        assertEquals(AlarmAction.IGNORE, AlarmGate.decide(null, 7, "bc:1", 100_000))
    }

    @Test
    fun `a stale generation is ignored`() {
        assertEquals(AlarmAction.IGNORE, AlarmGate.decide(record, 6, "bc:1", 100_000))
    }

    @Test
    fun `a stale boot identity is ignored`() {
        assertEquals(AlarmAction.IGNORE, AlarmGate.decide(record, 7, "bc:0", 100_000))
    }

    @Test
    fun `an early alarm reschedules instead of firing`() {
        assertEquals(AlarmAction.RESCHEDULE, AlarmGate.decide(record, 7, "bc:1", 99_999))
    }

    @Test
    fun `a due alarm delivers`() {
        assertEquals(AlarmAction.DELIVER, AlarmGate.decide(record, 7, "bc:1", 100_000))
        assertEquals(AlarmAction.DELIVER, AlarmGate.decide(record, 7, "bc:1", 100_500))
    }

    @Test
    fun `missing extras still deliver a due alarm`() {
        assertEquals(AlarmAction.DELIVER, AlarmGate.decide(record, -1, null, 100_000))
    }
}
