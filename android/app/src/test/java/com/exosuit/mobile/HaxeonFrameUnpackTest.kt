package com.exosuit.mobile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HaxeonFrameUnpackTest {
    @Test
    fun idleMinusOneDecodesAsIdleWithoutRequestFlag() {
        // -1 in 32-bit two's complement (0xFFFFFFFF) has bit 30 set in raw bits; negative codes must never report a request.
        assertEquals(-1L, ExosuitActivity.unpackFrameWakeMs(-1))
        assertFalse(ExosuitActivity.hasFrameRequest(-1))
    }

    @Test
    fun immediateZeroDecodesWithAndWithoutRequestBit() {
        assertEquals(0L, ExosuitActivity.unpackFrameWakeMs(0))
        assertFalse(ExosuitActivity.hasFrameRequest(0))

        val immediateWithRequest = ExosuitActivity.FRAME_HAS_REQUEST_BIT
        assertEquals(0L, ExosuitActivity.unpackFrameWakeMs(immediateWithRequest))
        assertTrue(ExosuitActivity.hasFrameRequest(immediateWithRequest))
    }

    @Test
    fun delayedWakeDecodesLower30BitsIndependentlyOfRequestBit() {
        val delays = listOf(1, 16, 250, 60_000, ExosuitActivity.FRAME_WAKE_MASK)
        for (delay in delays) {
            assertEquals(delay.toLong(), ExosuitActivity.unpackFrameWakeMs(delay))
            assertFalse("Bit 30 not set for $delay", ExosuitActivity.hasFrameRequest(delay))

            val packed = delay or ExosuitActivity.FRAME_HAS_REQUEST_BIT
            assertEquals(delay.toLong(), ExosuitActivity.unpackFrameWakeMs(packed))
            assertTrue("Bit 30 set for $delay", ExosuitActivity.hasFrameRequest(packed))
        }
        assertEquals(ExosuitActivity.FRAME_WAKE_MASK.toLong(), ExosuitActivity.unpackFrameWakeMs(Int.MAX_VALUE))
        assertTrue(ExosuitActivity.hasFrameRequest(Int.MAX_VALUE))
    }

    @Test
    fun errorCodesDecodeToFrameErrorSentinelWithoutRequestFlag() {
        assertEquals(Long.MIN_VALUE, HaxeonRuntime.FRAME_ERROR)
        for (code in listOf(-2, -3, -42, Int.MIN_VALUE)) {
            assertEquals(HaxeonRuntime.FRAME_ERROR, ExosuitActivity.unpackFrameWakeMs(code))
            assertFalse(ExosuitActivity.hasFrameRequest(code))
        }
    }

    @Test
    fun wakeDelayClampRespectsMinAndMaxBounds() {
        assertEquals(16L, ExosuitActivity.clampWakeDelayMs(1L))
        assertEquals(16L, ExosuitActivity.clampWakeDelayMs(16L))
        assertEquals(250L, ExosuitActivity.clampWakeDelayMs(250L))
        assertEquals(60_000L, ExosuitActivity.clampWakeDelayMs(60_000L))
        assertEquals(60_000L, ExosuitActivity.clampWakeDelayMs(120_000L))
    }
}
