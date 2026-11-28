package zeno.gmccpa

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class PortStatusTest {
    private var now = 10_000L
    private val realClock = PortStatus.clock

    @Before fun setUp() { PortStatus.resetForTest(); PortStatus.clock = { now } }
    @After fun tearDown() { PortStatus.resetForTest(); PortStatus.clock = realClock }

    @Test fun `reports state, count, last connection and age`() {
        PortStatus.state(PortStatus.CONTROL, "open :7011, accepting")
        now += 2_500
        PortStatus.connection(PortStatus.CONTROL, "from peer-a")
        now += 1_000
        val line = PortStatus.report("test").single { it.startsWith("  control tcp:") }
        assertEquals("  control tcp: open :7011, accepting (3.5s ago) | count=1 last=from peer-a (1.0s ago)", line)
    }

    @Test fun `an error survives a later state change and connection`() {
        PortStatus.error(PortStatus.NUDGE, "connect timed out")
        PortStatus.state(PortStatus.NUDGE, "replied")
        PortStatus.connection(PortStatus.NUDGE, "sent")
        assertTrue(PortStatus.report("test").any { it.contains("last error=connect timed out") })
    }

    @Test fun `steps are oldest first and bounded`() {
        repeat(100) { PortStatus.step("step-$it"); now += 10 }
        val steps = PortStatus.report("test").filter { it.contains("step-") }
        assertEquals(80, steps.size)
        assertTrue(steps.first().endsWith("step-20"))
        assertTrue(steps.last().endsWith("step-99"))
    }

    @Test fun `an empty report still has its header`() {
        val r = PortStatus.report("why")
        assertEquals("==== PORT STATUS (why) ====", r.first())
        assertEquals("  (none)", r.last())
    }
}
