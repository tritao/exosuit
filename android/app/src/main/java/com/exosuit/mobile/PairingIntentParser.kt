package com.exosuit.mobile

import android.content.Intent
import android.util.Log

/**
 * Pure URI/deep-link and share-text prefill parser for pairing invitations (`exosuit://pair?u=...`,
 * `ACTION_SEND` shared text, and restart-carried prefill extras).
 */
internal object PairingIntentParser {
    private const val TAG = "Exosuit"
    internal const val MAX_PREFILL_CHARS = 4096
    internal const val MAX_PREFILL_SCAN_CHARS = 16384

    private val PAIRING_LINK_REGEX = Regex("""wss?://\S+""")

    private fun hexDigit(c: Char): Int = when (c) {
        in '0'..'9' -> c - '0'
        in 'a'..'f' -> c - 'a' + 10
        in 'A'..'F' -> c - 'A' + 10
        else -> -1
    }

    /** RFC 3986 percent-decoding: decodes `%HH` UTF-8 sequences without turning `+` into a space. */
    internal fun percentDecodeRfc3986(input: String): String {
        if (input.indexOf('%') < 0) return input
        val out = StringBuilder(input.length)
        val bytes = ByteArray(input.length / 3)
        var i = 0
        while (i < input.length) {
            if (input[i] == '%' && i + 2 < input.length) {
                val hi = hexDigit(input[i + 1])
                val lo = hexDigit(input[i + 2])
                if (hi >= 0 && lo >= 0) {
                    var byteCount = 0
                    while (i + 2 < input.length && input[i] == '%') {
                        val h = hexDigit(input[i + 1])
                        val l = hexDigit(input[i + 2])
                        if (h < 0 || l < 0) break
                        bytes[byteCount++] = ((h shl 4) or l).toByte()
                        i += 3
                    }
                    out.append(String(bytes, 0, byteCount, Charsets.UTF_8))
                    continue
                }
            }
            out.append(input[i])
            i++
        }
        return out.toString()
    }

    /** Extracts the RFC 3986 percent-decoded `u` query parameter from an `exosuit://pair?u=...` deep-link URI string. */
    internal fun parsePairDeepLinkParam(uriString: String?): String? {
        if (uriString.isNullOrBlank() || uriString.length > MAX_PREFILL_SCAN_CHARS) return null
        val schemeEnd = uriString.indexOf("://")
        if (schemeEnd <= 0) return null
        if (uriString.substring(0, schemeEnd) != "exosuit") return null
        val rest = uriString.substring(schemeEnd + 3)
        val hash = rest.indexOf('#')
        val withoutFragment = if (hash >= 0) rest.substring(0, hash) else rest
        val queryIdx = withoutFragment.indexOf('?')
        val authorityAndPath = if (queryIdx >= 0) withoutFragment.substring(0, queryIdx) else withoutFragment
        val slashIdx = authorityAndPath.indexOf('/')
        val authority = if (slashIdx >= 0) authorityAndPath.substring(0, slashIdx) else authorityAndPath
        val host = authority.substringAfter('@').substringBefore(':')
        if (host != "pair") return null
        if (queryIdx < 0) return null
        val rawQuery = withoutFragment.substring(queryIdx + 1)
        for (part in rawQuery.split('&')) {
            if (part.isEmpty()) continue
            val eq = part.indexOf('=')
            val rawKey = if (eq >= 0) part.substring(0, eq) else part
            val key = percentDecodeRfc3986(rawKey)
            if (key == "u") {
                if (eq < 0) return ""
                val rawVal = part.substring(eq + 1)
                return percentDecodeRfc3986(rawVal)
            }
        }
        return null
    }

    /**
     * Pure intent-prefill extractor: resolves `ACTION_SEND` text, `ACTION_VIEW` `exosuit://pair?u=...` deep-link,
     * or restart-carried `prefillExtra`, scans at most [MAX_PREFILL_SCAN_CHARS], and caps links to [MAX_PREFILL_CHARS].
     */
    internal fun extractPrefillText(
        action: String?,
        dataUri: String?,
        extraText: String?,
        prefillExtra: String? = null,
    ): String? {
        val raw = when (action) {
            Intent.ACTION_SEND -> extraText
            Intent.ACTION_VIEW -> parsePairDeepLinkParam(dataUri)
            else -> prefillExtra
        }
        if (raw.isNullOrBlank()) return null
        val truncated = raw.length > MAX_PREFILL_SCAN_CHARS
        val bounded = if (truncated) raw.substring(0, MAX_PREFILL_SCAN_CHARS) else raw
        val match = PAIRING_LINK_REGEX.find(bounded)
        if (match == null) {
            Log.w(TAG, "exosuit-prefill: the shared text holds no pairing link and was ignored")
            return null
        }
        if (truncated && match.range.last + 1 >= MAX_PREFILL_SCAN_CHARS) {
            Log.w(TAG, "exosuit-prefill: shared link was truncated at scan limit ($MAX_PREFILL_SCAN_CHARS chars) and was ignored")
            return null
        }
        val link = match.value
        if (link.length > MAX_PREFILL_CHARS) {
            Log.w(TAG, "exosuit-prefill: shared link exceeds $MAX_PREFILL_CHARS chars (${link.length}) and was ignored")
            return null
        }
        return link
    }
}
