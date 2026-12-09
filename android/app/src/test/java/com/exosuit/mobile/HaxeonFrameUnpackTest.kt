package com.exosuit.mobile

import org.junit.Assert.assertEquals
import org.junit.Test

class HaxeonFrameUnpackTest {
    @Test
    fun frameErrorSentinelMatchesJniInt64Min() {
        assertEquals(Long.MIN_VALUE, HaxeonRuntime.FRAME_ERROR)
    }

    @Test
    fun wakeDelayClampRespectsMinAndMaxBounds() {
        assertEquals(ExosuitActivity.MIN_WAKE_DELAY_MS, ExosuitActivity.clampWakeDelayMs(0L))
        assertEquals(ExosuitActivity.MIN_WAKE_DELAY_MS, ExosuitActivity.clampWakeDelayMs(1L))
        assertEquals(ExosuitActivity.MIN_WAKE_DELAY_MS, ExosuitActivity.clampWakeDelayMs(16L))
        assertEquals(250L, ExosuitActivity.clampWakeDelayMs(250L))
        assertEquals(ExosuitActivity.MAX_WAKE_DELAY_MS, ExosuitActivity.clampWakeDelayMs(60_000L))
        assertEquals(ExosuitActivity.MAX_WAKE_DELAY_MS, ExosuitActivity.clampWakeDelayMs(120_000L))
        assertEquals(ExosuitActivity.MAX_WAKE_DELAY_MS, ExosuitActivity.clampWakeDelayMs(Long.MAX_VALUE))
    }
}
