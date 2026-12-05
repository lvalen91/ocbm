package zeno.gmccpa

import org.junit.Assert.assertEquals
import org.junit.Test
import zeno.gmccpa.RadioBootStart.Verdict

/** Radio mode boot-time Bluetooth start gate. Host JVM, no Android. */
class RadioBootStartTest {
    private fun d(
        stopped: Boolean = false,
        sessionLive: Boolean = false,
        controllerRunning: Boolean = false,
        credsSaved: Boolean = true,
        permissionsGranted: Boolean = true,
        signerPresent: Boolean = true,
        pairingRequested: Boolean = false,
        phoneRemembered: Boolean = true,
        btOn: Boolean = true,
        phoneBonded: Boolean = true,
    ) = RadioBootStart.decide(stopped, sessionLive, controllerRunning, credsSaved, permissionsGranted,
        signerPresent, pairingRequested, phoneRemembered, btOn, phoneBonded)

    @Test fun allConditions_start() = assertEquals(Verdict.START, d())

    @Test fun eachFailingCondition_refusesWithItsReason() {
        assertEquals(Verdict.STOPPED, d(stopped = true))
        assertEquals(Verdict.SESSION_LIVE, d(sessionLive = true))
        assertEquals(Verdict.ALREADY_RUNNING, d(controllerRunning = true))
        assertEquals(Verdict.NO_CREDS, d(credsSaved = false))
        assertEquals(Verdict.NO_PERMISSION, d(permissionsGranted = false))
        assertEquals(Verdict.NO_SIGNER, d(signerPresent = false))
        assertEquals(Verdict.PAIRING_REQUESTED, d(pairingRequested = true))
        assertEquals(Verdict.NO_PHONE, d(phoneRemembered = false, phoneBonded = false))
        assertEquals(Verdict.BT_OFF, d(btOn = false, phoneBonded = false))
        assertEquals(Verdict.NOT_BONDED, d(phoneBonded = false))
    }

    /** Every case that would need a dialog (credentials, discoverable) is a refusal, never START. */
    @Test fun dialogCases_neverStart() {
        for (creds in listOf(true, false)) for (pair in listOf(true, false))
            for (rem in listOf(true, false)) for (bonded in listOf(true, false)) {
                val v = d(credsSaved = creds, pairingRequested = pair, phoneRemembered = rem, phoneBonded = bonded)
                val needsDialog = !creds || pair || !rem || !bonded
                assertEquals("creds=$creds pair=$pair rem=$rem bonded=$bonded", !needsDialog, v == Verdict.START)
            }
    }

    @Test fun stopBeatsEverything() =
        assertEquals(Verdict.STOPPED, d(stopped = true, sessionLive = true, controllerRunning = true, credsSaved = false))

    @Test fun runningController_isIdempotent_evenWithoutPhone() =
        assertEquals(Verdict.ALREADY_RUNNING, d(controllerRunning = true, phoneRemembered = false, btOn = false))
}
