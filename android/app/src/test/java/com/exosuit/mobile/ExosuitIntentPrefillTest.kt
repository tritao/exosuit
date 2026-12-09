package com.exosuit.mobile

import android.content.Intent
import android.content.res.Configuration
import android.os.Build
import android.view.HapticFeedbackConstants
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ExosuitIntentPrefillTest {
    @Test
    fun deepLinkExtractsEncodedWssUrl() {
        val uri = "exosuit://pair?u=wss%3A%2F%2Frelay.example.com%2Fpair%3Fcode%3Dabc%26tok%3D123"
        val extracted = ExosuitActivity.extractPrefillText(
            action = Intent.ACTION_VIEW,
            dataUri = uri,
            extraText = null,
        )
        assertEquals("wss://relay.example.com/pair?code=abc&tok=123", extracted)
    }

    @Test
    fun deepLinkExtractsUnencodedWsUrlAmongOtherQueryParams() {
        val uri = "exosuit://pair/?source=qr&u=ws://10.0.2.2:8080/pair&v=1#ignored"
        val extracted = ExosuitActivity.extractPrefillText(
            action = Intent.ACTION_VIEW,
            dataUri = uri,
            extraText = null,
        )
        assertEquals("ws://10.0.2.2:8080/pair", extracted)
    }

    @Test
    fun deepLinkRejectsWrongSchemeHostOrMissingParam() {
        val invalidUris = listOf(
            null,
            "",
            "   ",
            "https://pair?u=wss://relay.example.com/pair",
            "exosuit://other?u=wss://relay.example.com/pair",
            "exosuit://pair",
            "exosuit://pair?other=wss://relay.example.com/pair",
            "exosuit://pair?u=",
            "exosuit://pair?u=%20%20",
            "exosuit://pair?u=https%3A%2F%2Frelay.example.com%2Fpair",
        )
        for (uri in invalidUris) {
            assertNull(
                "Expected null for URI: $uri",
                ExosuitActivity.extractPrefillText(
                    action = Intent.ACTION_VIEW,
                    dataUri = uri,
                    extraText = null,
                ),
            )
        }
    }

    @Test
    fun actionSendExtractsFirstWsOrWssLinkFromSharedText() {
        val shared = "Open https://example.com or join wss://relay.example.com/p?id=1 (backup ws://backup.local/p)"
        val extracted = ExosuitActivity.extractPrefillText(
            action = Intent.ACTION_SEND,
            dataUri = null,
            extraText = shared,
        )
        assertEquals("wss://relay.example.com/p?id=1", extracted)
    }

    @Test
    fun actionSendAcceptsExact4096CharLinkAndRejects4097Chars() {
        val prefix = "wss://relay.example.com/pair?t="
        val exactMax = prefix + "a".repeat(ExosuitActivity.MAX_PREFILL_CHARS - prefix.length)
        assertEquals(ExosuitActivity.MAX_PREFILL_CHARS, exactMax.length)
        assertEquals(
            exactMax,
            ExosuitActivity.extractPrefillText(
                action = Intent.ACTION_SEND,
                dataUri = null,
                extraText = "Invite: $exactMax",
            ),
        )

        val overMax = exactMax + "b"
        assertEquals(ExosuitActivity.MAX_PREFILL_CHARS + 1, overMax.length)
        assertNull(
            ExosuitActivity.extractPrefillText(
                action = Intent.ACTION_SEND,
                dataUri = null,
                extraText = overMax,
            ),
        )
    }

    @Test
    fun deepLinkAlsoEnforces4096CharCap() {
        val prefix = "wss://relay.example.com/pair?t="
        val overMax = prefix + "x".repeat(ExosuitActivity.MAX_PREFILL_CHARS - prefix.length + 1)
        assertNull(
            ExosuitActivity.extractPrefillText(
                action = Intent.ACTION_VIEW,
                dataUri = "exosuit://pair?u=$overMax",
                extraText = null,
            ),
        )
    }

    @Test
    fun deepLinkPreservesPlusSignsViaRfc3986PercentDecoding() {
        val literalPlusUri = "exosuit://pair?u=wss://relay.example.com/pair?sig=a+b+c&v=1"
        assertEquals(
            "wss://relay.example.com/pair?sig=a+b+c",
            ExosuitActivity.extractPrefillText(
                action = Intent.ACTION_VIEW,
                dataUri = literalPlusUri,
                extraText = null,
            ),
        )

        val encodedPlusUri = "exosuit://pair?u=wss%3A%2F%2Frelay.example.com%2Fpair%3Fsig%3Da%2Bb%2Fc%3D%3D"
        assertEquals(
            "wss://relay.example.com/pair?sig=a+b/c==",
            ExosuitActivity.extractPrefillText(
                action = Intent.ACTION_VIEW,
                dataUri = encodedPlusUri,
                extraText = null,
            ),
        )
    }

    @Test
    fun deepLinkRejectsUriExceedingScanLimit() {
        val pad = "p".repeat(ExosuitActivity.MAX_PREFILL_SCAN_CHARS)
        val oversizedUri = "exosuit://pair?pad=$pad&u=wss://relay.example.com/pair"
        assertTrue(oversizedUri.length > ExosuitActivity.MAX_PREFILL_SCAN_CHARS)
        assertNull(ExosuitActivity.parsePairDeepLinkParam(oversizedUri))
        assertNull(
            ExosuitActivity.extractPrefillText(
                action = Intent.ACTION_VIEW,
                dataUri = oversizedUri,
                extraText = null,
            ),
        )
    }

    @Test
    fun actionSendIgnoresLinkPastScanLimit() {
        val leadingChatter = "a ".repeat(ExosuitActivity.MAX_PREFILL_SCAN_CHARS / 2 + 10)
        val extracted = ExosuitActivity.extractPrefillText(
            action = Intent.ACTION_SEND,
            dataUri = null,
            extraText = leadingChatter + "wss://relay.example.com/pair",
        )
        assertNull(extracted)
    }

    @Test
    fun actionSendRejectsLinkTruncatedAtScanLimitBoundary() {
        val prefix = "wss://relay.example.com/pair?t="
        val leadLen = ExosuitActivity.MAX_PREFILL_SCAN_CHARS - prefix.length - 8
        val leading = "a ".repeat(leadLen / 2)
        val raw = leading + prefix + "z".repeat(64)
        assertTrue(raw.length > ExosuitActivity.MAX_PREFILL_SCAN_CHARS)
        assertNull(
            ExosuitActivity.extractPrefillText(
                action = Intent.ACTION_SEND,
                dataUri = null,
                extraText = raw,
            ),
        )
    }

    @Test
    fun actionSendAcceptsCompleteLinkBeforeScanLimitInLongMessage() {
        val link = "wss://relay.example.com/pair?t=ok"
        val raw = "Invite: $link " + "x".repeat(ExosuitActivity.MAX_PREFILL_SCAN_CHARS)
        assertEquals(
            link,
            ExosuitActivity.extractPrefillText(
                action = Intent.ACTION_SEND,
                dataUri = null,
                extraText = raw,
            ),
        )
    }

    @Test
    fun rejectsEmptyBlankNullAndNoLinkText() {
        val samples = listOf(null, "", "   ", "\n\t  ", "hello world", "https://not-websocket.example/pair")
        for (sample in samples) {
            assertNull(
                "Expected null for ACTION_SEND sample: $sample",
                ExosuitActivity.extractPrefillText(Intent.ACTION_SEND, null, sample),
            )
            assertNull(
                "Expected null for fallback prefill sample: $sample",
                ExosuitActivity.extractPrefillText(Intent.ACTION_MAIN, null, null, sample),
            )
        }
    }

    @Test
    fun fallbackActionUsesRestartCarriedPrefillExtra() {
        val extracted = ExosuitActivity.extractPrefillText(
            action = null,
            dataUri = null,
            extraText = null,
            prefillExtra = "wss://relay.example.com/restart?k=9",
        )
        assertEquals("wss://relay.example.com/restart?k=9", extracted)
    }

    @Test
    fun detectsSystemDarkModeFromUiModeBitmask() {
        assertTrue(ExosuitActivity.isDarkUiMode(Configuration.UI_MODE_NIGHT_YES))
        assertTrue(ExosuitActivity.isDarkUiMode(Configuration.UI_MODE_NIGHT_YES or Configuration.UI_MODE_TYPE_NORMAL))
        assertFalse(ExosuitActivity.isDarkUiMode(Configuration.UI_MODE_NIGHT_NO))
        assertFalse(ExosuitActivity.isDarkUiMode(Configuration.UI_MODE_NIGHT_NO or Configuration.UI_MODE_TYPE_NORMAL))
        assertFalse(ExosuitActivity.isDarkUiMode(Configuration.UI_MODE_NIGHT_UNDEFINED))
    }

    @Test
    fun resolvesHapticConstantsOnApi30AndFallbacks() {
        assertEquals(HapticFeedbackConstants.KEYBOARD_TAP, ExosuitActivity.resolveHapticConstant(ExosuitActivity.HAPTIC_TAP, Build.VERSION_CODES.R))
        assertEquals(HapticFeedbackConstants.CLOCK_TICK, ExosuitActivity.resolveHapticConstant(ExosuitActivity.HAPTIC_TICK, Build.VERSION_CODES.R))
        assertEquals(HapticFeedbackConstants.LONG_PRESS, ExosuitActivity.resolveHapticConstant(ExosuitActivity.HAPTIC_LONG_PRESS, Build.VERSION_CODES.R))
        assertEquals(HapticFeedbackConstants.CONFIRM, ExosuitActivity.resolveHapticConstant(ExosuitActivity.HAPTIC_CONFIRM, Build.VERSION_CODES.R))
        assertEquals(HapticFeedbackConstants.REJECT, ExosuitActivity.resolveHapticConstant(ExosuitActivity.HAPTIC_REJECT, Build.VERSION_CODES.R))
        assertEquals(HapticFeedbackConstants.KEYBOARD_TAP, ExosuitActivity.resolveHapticConstant(ExosuitActivity.HAPTIC_CONFIRM, Build.VERSION_CODES.Q))
        assertEquals(HapticFeedbackConstants.LONG_PRESS, ExosuitActivity.resolveHapticConstant(ExosuitActivity.HAPTIC_REJECT, Build.VERSION_CODES.Q))
        assertNull(ExosuitActivity.resolveHapticConstant(-1, Build.VERSION_CODES.R))
        assertNull(ExosuitActivity.resolveHapticConstant(99, Build.VERSION_CODES.R))
    }
}
