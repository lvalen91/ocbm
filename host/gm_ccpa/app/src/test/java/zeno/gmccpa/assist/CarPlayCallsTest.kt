package zeno.gmccpa.assist

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The wheel Voice tap's "answer if an incoming call is ringing" state (owner, 2026-12-03). */
class CarPlayCallsTest {
    private var now = 1_000L
    private val calls = CarPlayCalls { now }

    @Test fun idleByDefault() = assertFalse(calls.incomingRinging())

    @Test fun incomingRingingThenAnsweredOrDeclined() {
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "A")
        assertTrue(calls.incomingRinging())
        calls.onCallState(4 /* Active */, CarPlayCalls.DIRECTION_INCOMING, "A")
        assertFalse(calls.incomingRinging())
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "B")
        calls.onCallState(CarPlayCalls.STATUS_DISCONNECTED, CarPlayCalls.DIRECTION_INCOMING, "B")
        assertFalse(calls.incomingRinging())
    }

    @Test fun outgoingRingOutIsNotAnIncomingCall() {
        calls.onCallState(CarPlayCalls.STATUS_RINGING, 2 /* Outgoing */, "A")
        assertFalse(calls.incomingRinging())
    }

    @Test fun secondCallWaitingWhileFirstIsActive() {
        calls.onCallState(4, CarPlayCalls.DIRECTION_INCOMING, "A")
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "B")
        assertTrue(calls.incomingRinging())
    }

    @Test fun idleSnapshotWithoutUuidClearsEverything() {
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "A")
        calls.onCallState(CarPlayCalls.STATUS_DISCONNECTED, 0, null)
        assertFalse(calls.incomingRinging())
    }

    @Test fun lostEndUpdateExpires() {
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "A")
        now += CarPlayCalls.STALE_MS + 1
        assertFalse(calls.incomingRinging())
    }

    @Test fun answerLatchHoldsOffASecondPressAndALateRing() {
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "A")
        calls.markAnswered()
        assertFalse(calls.incomingRinging())
        assertTrue(calls.answerLatched())
        // A late "still ringing" record for the answered call is not a new ring.
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "A")
        assertFalse(calls.incomingRinging())
        assertTrue(calls.wasAnswered("A"))
        now += CarPlayCalls.ANSWER_LATCH_MS
        assertFalse(calls.answerLatched())
        assertFalse(calls.wasAnswered("A"))
    }

    @Test fun answeredCallMovedOnClearsItsHold() {
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "A")
        calls.markAnswered()
        calls.onCallState(4 /* Active */, CarPlayCalls.DIRECTION_INCOMING, "A")
        assertFalse(calls.wasAnswered("A"))
    }

    @Test fun resetClearsRingingAndLatch() {
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "A")
        calls.onCallState(CarPlayCalls.STATUS_RINGING, CarPlayCalls.DIRECTION_INCOMING, "B")
        calls.markAnswered()
        calls.reset()
        assertFalse(calls.incomingRinging())
        assertFalse(calls.answerLatched())
    }

    @Test fun missingDirectionKeepsTheOneLastSeen() {
        assertEquals(CarPlayCalls.DIRECTION_INCOMING, calls.resolveDirection("A", CarPlayCalls.DIRECTION_INCOMING))
        assertEquals(CarPlayCalls.DIRECTION_INCOMING, calls.resolveDirection("A", null))
        assertEquals(0, calls.resolveDirection("B", null))
        calls.onCallState(CarPlayCalls.STATUS_DISCONNECTED, CarPlayCalls.DIRECTION_INCOMING, "A")
        assertEquals(0, calls.resolveDirection("A", null))
    }
}
