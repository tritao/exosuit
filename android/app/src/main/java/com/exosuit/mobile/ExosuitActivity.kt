package com.exosuit.mobile

import android.app.Activity
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.res.Configuration
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import android.view.Choreographer
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceView
import android.widget.FrameLayout
import android.widget.TextView
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import androidx.annotation.RequiresApi
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.nativekit.NativeKitHost
import org.json.JSONObject
import java.io.File

/**
 * The whole Android host: a full-screen view that NativeKit draws into, an on-demand Choreographer frame loop, and lifecycle.
 * Everything else, including the UI, is Haxe (ExosuitApp) running in the HashLink runtime.
 */
class ExosuitActivity : Activity(), Choreographer.FrameCallback {
    private var host: NativeKitHost? = null
    private var surface = 0L
    private var loaded = false
    private var started = false
    private var active = false
    private var failed = false
    private var lastDarkMode: Boolean? = null
    // NativeKit observes insets on `content`; the Activity observes them on `root`, so neither replaces the other.
    private lateinit var root: FrameLayout
    private lateinit var content: FrameLayout
    private lateinit var vault: CredentialVault
    private val debuggable by lazy { applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0 }

    /**
     * A test rig drives this app: a debug build with `files/automation.on`, which only `adb run-as` can create (the
     * directory is private to the app). The activity is exported as the launcher, so its intent extras come from any app;
     * debuggable alone is no gate while debug APKs are the ones installed.
     */
    private fun automated() = debuggable && File(filesDir, "automation.on").exists()

    /** Test-rig and share commands from the launching intent, held until the module has started. */
    private val pendingCommands = ArrayDeque<JSONObject>()

    // On-demand Choreographer / delayed wake scheduling state (P0-23).
    private var frameScheduled = false
    private var wakeRunnableScheduled = false
    private val wakeRunnable = Runnable {
        wakeRunnableScheduled = false
        scheduleFrame()
    }

    // Stored as Any? to avoid referencing OnBackInvokedCallback on API 30-32 (NoClassDefFoundError).
    private var backCallback: Any? = null

    private var connectivityManager: ConnectivityManager? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    @Volatile
    private var firstNetworkSeen = false
    private var pausedAt = 0L
    private val networkSignal = Runnable { sendNetwork(changed = true) }
    private val networkLostSignal = Runnable {
        if (connectivityManager?.activeNetwork == null) {
            sendNetwork(changed = false, lost = true)
        }
    }

    private val focusKeyboardCheck = Runnable {
        if (!started || failed) return@Runnable
        val wanted = try {
            HaxeonRuntime.command(KEYBOARD_WANTED_COMMAND) == 1
        } catch (_: Throwable) { true }
        if (!wanted) WindowCompat.getInsetsController(window, root).hide(WindowInsetsCompat.Type.ime())
    }

    // Deferred out of View.layout() so NativeKit surface creation/resize never calls requestLayout() reentrantly during layout.
    private val layoutRunnable = Runnable {
        if (!failed && !isFinishing && !isDestroyed && ::content.isInitialized && content.width > 0 && content.height > 0) {
            onLayout(content.width, content.height)
        }
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        if (runtimeBound) {
            // An earlier instance of this Activity in this process already bound the runtime to its own views and surface
            // (Android recreated the Activity without ending the process). That binding cannot move, so start a fresh process.
            restartProcess()
            return
        }
        // Unconditional edge-to-edge on API 30-36 so API 30-34 matches Android 15/16 behavior (P1-6).
        WindowCompat.setDecorFitsSystemWindows(window, false)
        root = FrameLayout(this)
        content = FrameLayout(this)
        root.addView(content, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
        setContentView(root)
        applySystemBarAppearance(isSystemDarkMode())
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerBackCallbackApi33()
        }
        try {
            vault = CredentialVault(this)
            // Debug-only dev-ca.pem trust override; no-op in Release builds (P2-1).
            TlsTrust.install(this)
            // Debug builds: a test run that put `files/automation.on` there gets the app's labelled elements and state in
            // `files/automation/snapshot.json` (PhoneSnapshotFile), so it taps what the UI shows instead of fixed pixels.
            if (automated()) {
                android.system.Os.setenv("EXOSUIT_AUTOMATION_DIR", File(filesDir, "automation").path, true)
                android.system.Os.setenv("EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP", "1", true)
            }
            val loadCode = HaxeonRuntime.load(assets, if (debuggable) File(filesDir, "dev").path else null)
            check(loadCode == 0) {
                val detail = HaxeonRuntime.lastError()
                if (detail.isNullOrEmpty()) "Haxeon module load failed (code $loadCode)" else "Haxeon module load failed: $detail"
            }
            loaded = true
            queueIntentCommands(intent)
            runtimeBound = true
            host = NativeKitHost(content)
            observeInsets()
            watchNetwork()
            content.addOnLayoutChangeListener { _, left, top, right, bottom, _, _, _, _ ->
                if (right > left && bottom > top) {
                    content.removeCallbacks(layoutRunnable)
                    content.post(layoutRunnable)
                }
            }
        } catch (error: Throwable) {
            fail(error)
        }
    }

    private fun isSystemDarkMode(config: Configuration = resources.configuration): Boolean =
        isDarkUiMode(config.uiMode)

    private fun applySystemBarAppearance(dark: Boolean = isSystemDarkMode()) {
        if (::root.isInitialized) {
            root.setBackgroundColor(if (dark) DARK_GROUND_COLOR else LIGHT_GROUND_COLOR)
        }
        val controller = WindowInsetsControllerCompat(window, window.decorView)
        // Light mode needs dark charcoal icons on the light ground; dark mode needs crisp white icons on the dark surface.
        controller.isAppearanceLightStatusBars = !dark
        controller.isAppearanceLightNavigationBars = !dark
    }

    private fun syncSystemTheme(config: Configuration = resources.configuration) {
        val dark = isSystemDarkMode(config)
        applySystemBarAppearance(dark)
        if (!started || failed || dark == lastDarkMode) return
        try {
            command(JSONObject().put("type", "theme").put("dark", dark))
            lastDarkMode = dark
            scheduleFrame()
        } catch (error: Throwable) {
            fail(error)
        }
    }

    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun registerBackCallbackApi33() {
        if (backCallback != null) return
        val cb = OnBackInvokedCallback { handleBackPress() }
        backCallback = cb
        onBackInvokedDispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT, cb)
    }

    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun unregisterBackCallbackApi33() {
        val cb = backCallback as? OnBackInvokedCallback ?: return
        backCallback = null
        runCatching { onBackInvokedDispatcher.unregisterOnBackInvokedCallback(cb) }
    }

    private fun handleBackPress() {
        if (failed) {
            finish()
            return
        }
        val consumed = try {
            started && HaxeonRuntime.command(BACK_COMMAND) == 1
        } catch (_: Throwable) { false }
        if (consumed) {
            scheduleFrame()
            return
        }
        // Back at the root sends the app to the background like Home: the connections stay up, and the process (with its
        // GPU context) is never torn down and started again in place.
        moveTaskToBack(true)
    }

    @Suppress("DEPRECATION")
    @Deprecated("Fallback for API 30-32 where OnBackInvokedDispatcher is unavailable")
    override fun onBackPressed() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            handleBackPress()
        } else {
            super.onBackPressed()
        }
    }

    /**
     * Watches default network transitions and loss (P1-26). Unregistered in onDestroy().
     */
    private fun watchNetwork() {
        val manager = getSystemService(ConnectivityManager::class.java) ?: return
        connectivityManager = manager
        firstNetworkSeen = manager.activeNetwork == null
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (!firstNetworkSeen) { firstNetworkSeen = true; return }
                Log.i(TAG, "exosuit-network: default network available ($network)")
                root.removeCallbacks(networkLostSignal)
                root.removeCallbacks(networkSignal)
                root.postDelayed(networkSignal, 500)
            }

            override fun onLost(network: Network) {
                firstNetworkSeen = true
                Log.i(TAG, "exosuit-network: default network lost ($network)")
                root.removeCallbacks(networkSignal)
                root.removeCallbacks(networkLostSignal)
                // Brief debounce so seamless Wi-Fi <-> cellular handoffs don't flash offline before onAvailable fires.
                root.postDelayed(networkLostSignal, 300)
            }
        }
        networkCallback = cb
        runCatching {
            manager.registerDefaultNetworkCallback(cb)
        }.onFailure {
            networkCallback = null
            Log.w(TAG, "exosuit-network: cannot watch the network", it)
        }
    }

    /** Tells the module about network changes, loss, or post-pause liveness probes. */
    private fun sendNetwork(changed: Boolean, lost: Boolean = false, probe: Boolean = false) {
        if (!started || failed) return
        Log.i(TAG, "exosuit-network: sending network command (changed=$changed, lost=$lost, probe=$probe)")
        try {
            val payload = JSONObject().put("type", "network").put("changed", changed)
            if (lost) payload.put("lost", true)
            if (probe) payload.put("probe", true)
            command(payload)
            scheduleFrame()
        } catch (error: Throwable) {
            fail(error)
        }
    }

    /** System bars, display cutout and keyboard in dp; the UI keeps its content inside them. */
    private fun observeInsets() {
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets ->
            val density = resources.displayMetrics.density
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            val ime = insets.getInsets(WindowInsetsCompat.Type.ime()).bottom
            val bottom = maxOf(bars.bottom, ime)
            pendingInsets = JSONObject().put("type", "insets")
                .put("left", bars.left / density.toDouble()).put("top", bars.top / density.toDouble())
                .put("right", bars.right / density.toDouble()).put("bottom", bottom / density.toDouble())
                .put("keyboard", ime / density.toDouble())
            sendInsets()
            insets
        }
        ViewCompat.requestApplyInsets(root)
    }

    private var pendingInsets: JSONObject? = null

    private fun sendInsets() {
        val value = pendingInsets ?: return
        if (!started || failed) return
        try {
            command(value)
            scheduleFrame()
        } catch (error: Throwable) {
            fail(error)
        }
    }

    private var laidOutWidth = 0
    private var laidOutHeight = 0
    private var laidOutDensity = 0f

    /** Keeps NativeSurfaceView pinned to exact MATCH_PARENT pixels, eliminating fractional-DPI 1-2 px edge truncation (P1-5). */
    private fun enforceSurfaceMatchParent() {
        for (i in 0 until content.childCount) {
            val child = content.getChildAt(i)
            if (child is SurfaceView) {
                if (child.x != 0f) child.x = 0f
                if (child.y != 0f) child.y = 0f
                val lp = child.layoutParams
                if (lp == null || lp.width != FrameLayout.LayoutParams.MATCH_PARENT || lp.height != FrameLayout.LayoutParams.MATCH_PARENT) {
                    child.layoutParams = FrameLayout.LayoutParams(
                        FrameLayout.LayoutParams.MATCH_PARENT,
                        FrameLayout.LayoutParams.MATCH_PARENT
                    )
                }
            }
        }
    }

    private fun onLayout(pixelWidth: Int, pixelHeight: Int) {
        val scale = resources.displayMetrics.density
        // Resizing the surface lays the view out again; act only on a real pixel or density change.
        if (pixelWidth == laidOutWidth && pixelHeight == laidOutHeight && scale == laidOutDensity) return
        laidOutWidth = pixelWidth
        laidOutHeight = pixelHeight
        laidOutDensity = scale
        try {
            val width = Math.round(pixelWidth / scale).coerceAtLeast(1)
            val height = Math.round(pixelHeight / scale).coerceAtLeast(1)
            val geometry = JSONObject().put("width", width).put("height", height)
                .put("fbWidth", pixelWidth).put("fbHeight", pixelHeight).put("scale", scale.toDouble())
            if (surface == 0L) {
                surface = HaxeonRuntime.createSurface(requireNotNull(host).handle(), width, height)
                check(surface != 0L) { "NativeKit GLES3 surface creation failed" }
                enforceSurfaceMatchParent()
                val dark = isSystemDarkMode()
                applySystemBarAppearance(dark)
                startModule(
                    geometry.put("type", "start").put("surface", surface.toInt())
                        .put("appFilesRoot", filesDir.absolutePath)
                        .put("regular", unpackFont("IBMPlexSans-Regular.ttf"))
                        .put("mono", unpackFont("IBMPlexMono-Regular.ttf"))
                        .put("dark", dark)
                )
                started = true
                lastDarkMode = dark
                sendInsets()
                runRigCommands()
                scheduleFrame()
            } else {
                check(HaxeonRuntime.resizeSurface(surface, width, height) == 0) { "Surface resize failed" }
                enforceSurfaceMatchParent()
                command(geometry.put("type", "resize"))
                scheduleFrame()
            }
        } catch (error: Throwable) {
            fail(error)
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        syncSystemTheme(newConfig)
        if (!failed && loaded && ::content.isInitialized && content.width > 0 && content.height > 0) {
            content.removeCallbacks(layoutRunnable)
            content.post(layoutRunnable)
        }
        if (!failed && ::root.isInitialized) {
            ViewCompat.requestApplyInsets(root)
            scheduleFrame()
        }
    }

    /** UIKit loads fonts from files; skip redundant disk copy when the destination already matches (P2-10). */
    private fun unpackFont(name: String): String {
        val target = File(filesDir, name)
        val expectedLength = runCatching { assets.openFd("fonts/$name").use { it.length } }.getOrElse { -1L }
        if (expectedLength > 0L && target.isFile && target.length() == expectedLength) {
            return target.absolutePath
        }
        assets.open("fonts/$name").use { input ->
            val bytes = input.readBytes()
            if (target.isFile && target.length() == bytes.size.toLong()) {
                return target.absolutePath
            }
            target.writeBytes(bytes)
        }
        return target.absolutePath
    }

    /**
     * The start command carries the stored credentials as base64 text spliced in as bytes, so the secrets are never a
     * String; the arrays are wiped as soon as the call returns.
     */
    private fun startModule(value: JSONObject) {
        val document = vault.read()
        var encoded: ByteArray? = null
        var message: ByteArray? = null
        try {
            // Saved pairings exist but could not be opened: the app says so instead of showing an unpaired phone.
            if (vault.unreadable) value.put("credentialsUnreadable", true)
            val head = value.toString().toByteArray(Charsets.UTF_8)
            if (document == null) {
                message = head
            } else {
                encoded = android.util.Base64.encode(document, android.util.Base64.NO_WRAP)
                val prefix = ",\"credentials\":\"".toByteArray(Charsets.US_ASCII)
                // head ends with '}': keep everything before it, then add the field and close the object.
                val out = ByteArray(head.size - 1 + prefix.size + encoded.size + 2)
                System.arraycopy(head, 0, out, 0, head.size - 1)
                System.arraycopy(prefix, 0, out, head.size - 1, prefix.size)
                System.arraycopy(encoded, 0, out, head.size - 1 + prefix.size, encoded.size)
                out[out.size - 2] = '"'.code.toByte()
                out[out.size - 1] = '}'.code.toByte()
                message = out
            }
            val result = HaxeonRuntime.command(message)
            check(result == 1) {
                val detail = HaxeonRuntime.lastError()
                if (detail.isNullOrEmpty()) "Haxeon rejected the start command (code $result)"
                else "Haxeon rejected the start command (code $result): $detail"
            }
        } finally {
            CredentialVault.wipe(document)
            CredentialVault.wipe(encoded)
            CredentialVault.wipe(message)
        }
    }

    /** Answers what the Haxe module asked of the host; Keystore writes run off the UI thread (P1-9). */
    private fun serveRequests() {
        while (true) {
            val frame = HaxeonRuntime.takeRequest() ?: return
            try {
                check(frame.size >= 5) { "Short host request" }
                val kind = frame[0].toInt()
                val id = ((frame[1].toInt() and 0xff) shl 24) or ((frame[2].toInt() and 0xff) shl 16) or
                    ((frame[3].toInt() and 0xff) shl 8) or (frame[4].toInt() and 0xff)
                when (kind) {
                    REQUEST_SAVE_CREDENTIALS -> {
                        val payload = frame.copyOfRange(5, frame.size)
                        // vault.writeAsync takes ownership of payload and wipes it in finally on the vault thread.
                        vault.writeAsync(payload) { stored ->
                            root.post { deliverHostResult(id, stored) }
                        }
                    }
                    REQUEST_CREDENTIALS_UNREADABLE -> {
                        vault.markUnreadableAsync {
                            root.post { deliverHostResult(id, true) }
                        }
                    }
                    REQUEST_HAPTIC -> {
                        if (frame.size >= 6) {
                            val hapticKind = frame[5].toInt() and 0xff
                            resolveHapticConstant(hapticKind)?.let { constant ->
                                window.decorView.performHapticFeedback(constant)
                            }
                        }
                    }
                    else -> deliverHostResult(id, false)
                }
            } finally {
                CredentialVault.wipe(frame)
            }
        }
    }

    private fun deliverHostResult(id: Int, ok: Boolean) {
        if (!started || failed) return
        try {
            command(JSONObject().put("type", "hostResult").put("id", id).put("ok", if (ok) 1 else 0))
            scheduleFrame()
        } catch (error: Throwable) {
            fail(error)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        applyLivePatch(intent)
        queueIntentCommands(intent)
        if (started && !failed) runCatching { runRigCommands(); scheduleFrame() }.onFailure { fail(it) }
    }

    /**
     * Debug builds only: `--ez live_patch true` applies files/dev/patch.hlp (pushed by android/scripts/dev.ps1 -Live) to the
     * running module without restarting.
     */
    private fun applyLivePatch(source: Intent?) {
        if (!debuggable || source == null || !source.getBooleanExtra("live_patch", false) || !started) return
        val file = File(File(filesDir, "dev"), "patch.hlp")
        val began = System.nanoTime()
        val status = runCatching { HaxeonRuntime.patch(file.readBytes()) }.getOrDefault(-2)
        val millis = (System.nanoTime() - began) / 1_000_000
        Log.i("ExosuitLive", if (status == 0) "exosuit-live: patched in $millis ms" else "exosuit-live: refused (status $status)")
        if (status == 0) scheduleFrame()
    }

    private fun queueIntentCommands(source: Intent?) {
        queuePrefill(source)
        if (source == null || !automated()) return
        source.getStringExtra("pairing_url")?.let { pendingCommands.addLast(JSONObject().put("type", "pair").put("url", it)) }
        source.getStringExtra("clipboard_text")?.let {
            (getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager).setPrimaryClip(android.content.ClipData.newPlainText("test", it))
        }
    }

    private fun queuePrefill(source: Intent?) {
        val text = prefillText(source) ?: return
        pendingCommands.addLast(JSONObject().put("type", "prefill").put("url", text))
    }

    /**
     * The invitation URL an intent carries (the first ws:// or wss:// in shared text), capped to MAX_PREFILL_CHARS (P2-5),
     * or null when it carries none or exceeds bounds.
     */
    private fun prefillText(source: Intent?): String? {
        if (source == null) return null
        val action = source.action
        return extractPrefillText(
            action = action,
            dataUri = if (action == Intent.ACTION_VIEW) source.data?.toString() else null,
            extraText = if (action == Intent.ACTION_SEND) source.getStringExtra(Intent.EXTRA_TEXT) else null,
            prefillExtra = if (action != Intent.ACTION_SEND && action != Intent.ACTION_VIEW) source.getStringExtra(PREFILL_EXTRA) else null,
        )
    }

    private fun command(value: JSONObject) {
        val result = HaxeonRuntime.command(value.toString().toByteArray(Charsets.UTF_8))
        check(result == 1) {
            val detail = HaxeonRuntime.lastError()
            if (detail.isNullOrEmpty()) "Haxeon rejected the ${value.optString("type")} command (code $result)"
            else "Haxeon rejected the ${value.optString("type")} command (code $result): $detail"
        }
    }

    private fun runRigCommands() {
        while (pendingCommands.isNotEmpty()) {
            val value = pendingCommands.removeFirst()
            val type = value.optString("type")
            val result = HaxeonRuntime.command(value.toString().toByteArray(Charsets.UTF_8))
            if (result == COMMAND_REFUSED) {
                Log.w(TAG, "exosuit-rig: the $type command from the intent was refused and ignored")
                continue
            }
            // Untrusted external ACTION_SEND/ACTION_VIEW prefill intents must never crash the app to the fatal screen (P2-5).
            if (type == "prefill" && result != 1) {
                Log.w(TAG, "exosuit-prefill: prefill command rejected (code $result) and ignored")
                continue
            }
            check(result == 1) {
                val detail = HaxeonRuntime.lastError()
                if (detail.isNullOrEmpty()) "Haxeon rejected the $type command (code $result)"
                else "Haxeon rejected the $type command (code $result): $detail"
            }
        }
    }

    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        scheduleFrame()
        return super.dispatchTouchEvent(ev)
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        scheduleFrame()
        return super.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(ev: MotionEvent): Boolean {
        scheduleFrame()
        return super.dispatchGenericMotionEvent(ev)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        root.removeCallbacks(focusKeyboardCheck)
        if (hasFocus) applySystemBarAppearance(isSystemDarkMode())
        if (!hasFocus || !started || failed) return
        root.postDelayed(focusKeyboardCheck, 300)
        scheduleFrame()
    }

    private fun scheduleFrame() {
        if (!active || failed || frameScheduled) return
        if (wakeRunnableScheduled) {
            root.removeCallbacks(wakeRunnable)
            wakeRunnableScheduled = false
        }
        frameScheduled = true
        Choreographer.getInstance().postFrameCallback(this)
    }

    private fun scheduleWake(delayMs: Long) {
        if (!active || failed || frameScheduled) return
        if (delayMs <= 0L) {
            scheduleFrame()
            return
        }
        val clamped = clampWakeDelayMs(delayMs)
        if (wakeRunnableScheduled) root.removeCallbacks(wakeRunnable)
        wakeRunnableScheduled = true
        root.postDelayed(wakeRunnable, clamped)
    }

    private fun cancelScheduledFrames() {
        if (frameScheduled) {
            Choreographer.getInstance().removeFrameCallback(this)
            frameScheduled = false
        }
        if (wakeRunnableScheduled) {
            root.removeCallbacks(wakeRunnable)
            wakeRunnableScheduled = false
        }
    }

    override fun onResume() {
        super.onResume()
        host?.active()
        active = loaded && !failed
        syncSystemTheme()
        if (active) scheduleFrame()
        // Back from a pause of more than 5 seconds: probe for dead Doze sockets (P1-26).
        if (pausedAt != 0L && SystemClock.elapsedRealtime() - pausedAt > RESUME_RETRY_MILLIS) {
            sendNetwork(changed = false, probe = true)
        }
        pausedAt = 0L
    }

    override fun doFrame(frameTimeNanos: Long) {
        frameScheduled = false
        if (!active || failed) return
        var nextWakeMs = -1L
        try {
            if (started) {
                nextWakeMs = HaxeonRuntime.frame(frameTimeNanos / 1_000_000_000.0)
                if (nextWakeMs <= HaxeonRuntime.FRAME_ERROR) {
                    val detail = HaxeonRuntime.lastError()
                    throw IllegalStateException(
                        if (detail.isNullOrEmpty()) "Haxeon frame failed (code $nextWakeMs)"
                        else "Haxeon frame failed: $detail"
                    )
                }
                serveRequests()
            }
        } catch (error: Throwable) {
            fail(error)
            return
        }
        if (!active || failed) return
        when {
            nextWakeMs == 0L -> scheduleFrame()
            nextWakeMs > 0L -> scheduleWake(nextWakeMs)
            else -> {} // Idle until an event (touch/key/surface/network/request) wakes us via scheduleFrame().
        }
    }

    override fun onPause() {
        pausedAt = SystemClock.elapsedRealtime()
        active = false
        cancelScheduledFrames()
        root.removeCallbacks(focusKeyboardCheck)
        if (started && !failed) runCatching { serveRequests() }
        if (::vault.isInitialized) vault.flush()
        host?.inactive()
        super.onPause()
    }

    override fun onStop() {
        if (started && !failed) runCatching { serveRequests() }
        if (::vault.isInitialized) vault.flush()
        host?.background()
        super.onStop()
    }

    override fun onDestroy() {
        if (::content.isInitialized) {
            content.removeCallbacks(layoutRunnable)
        }
        if (::root.isInitialized) {
            root.removeCallbacks(networkSignal)
            root.removeCallbacks(networkLostSignal)
            root.removeCallbacks(focusKeyboardCheck)
            cancelScheduledFrames()
        }
        networkCallback?.let { cb ->
            runCatching { connectivityManager?.unregisterNetworkCallback(cb) }
        }
        networkCallback = null
        connectivityManager = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            unregisterBackCallbackApi33()
        }
        if (::vault.isInitialized) vault.shutdown()
        active = false
        if (!isChangingConfigurations) {
            android.os.Process.killProcess(android.os.Process.myPid())
        }
        super.onDestroy()
    }

    private fun restartProcess() {
        Log.i(TAG, "Activity recreated in a process whose runtime belongs to an earlier instance; restarting the process")
        val restart = Intent(this, RestartActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            .putExtra(RestartActivity.EXTRA_PID, android.os.Process.myPid())
        if (automated()) {
            val commands = Bundle()
            for (key in RIG_EXTRAS) intent?.getStringExtra(key)?.let { commands.putString(key, it) }
            if (!commands.isEmpty) restart.putExtra(RestartActivity.EXTRA_LAUNCH, commands)
        }
        prefillText(intent)?.let { link ->
            val launch = restart.getBundleExtra(RestartActivity.EXTRA_LAUNCH) ?: Bundle()
            launch.putString(PREFILL_EXTRA, link)
            restart.putExtra(RestartActivity.EXTRA_LAUNCH, launch)
        }
        startActivity(restart)
        android.os.Process.killProcess(android.os.Process.myPid())
    }

    private fun fail(error: Throwable) {
        failed = true
        active = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && backCallback == null) {
            runCatching { registerBackCallbackApi33() }
        }
        if (::content.isInitialized) {
            content.removeCallbacks(layoutRunnable)
        }
        if (::root.isInitialized) {
            cancelScheduledFrames()
            root.removeCallbacks(focusKeyboardCheck)
        }
        Log.e(TAG, "Exosuit host failed", error)
        val dark = isSystemDarkMode()
        applySystemBarAppearance(dark)
        val basePad = Math.round(24f * resources.displayMetrics.density)
        val errorView = TextView(this).apply {
            text = "Exosuit could not start: ${error.message}\n\nPress Back to close it, then open it again."
            setBackgroundColor(if (dark) DARK_GROUND_COLOR else LIGHT_GROUND_COLOR)
            setTextColor(if (dark) DARK_TEXT_COLOR else LIGHT_TEXT_COLOR)
            fitsSystemWindows = true
            setPadding(basePad, basePad, basePad, basePad)
        }
        ViewCompat.setOnApplyWindowInsetsListener(errorView) { view, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            view.setPadding(
                bars.left + basePad,
                bars.top + basePad,
                bars.right + basePad,
                bars.bottom + basePad,
            )
            insets
        }
        setContentView(errorView)
        ViewCompat.requestApplyInsets(errorView)
    }

    companion object {
        private const val TAG = "Exosuit"
        private const val RESUME_RETRY_MILLIS = 5000L
        internal const val MAX_PREFILL_CHARS = 4096
        internal const val MAX_PREFILL_SCAN_CHARS = 16384
        internal const val MIN_WAKE_DELAY_MS = 16L
        internal const val MAX_WAKE_DELAY_MS = 60_000L
        private const val REQUEST_SAVE_CREDENTIALS = 1
        private const val REQUEST_CREDENTIALS_UNREADABLE = 2
        private const val REQUEST_HAPTIC = 3
        private val DARK_GROUND_COLOR = 0xFF121316.toInt()
        private val LIGHT_GROUND_COLOR = 0xFFF4F5F7.toInt()
        private val DARK_TEXT_COLOR = 0xFFE8EAED.toInt()
        private val LIGHT_TEXT_COLOR = 0xFF1A1C1E.toInt()
        internal const val HAPTIC_TAP = 0
        internal const val HAPTIC_TICK = 1
        internal const val HAPTIC_LONG_PRESS = 2
        internal const val HAPTIC_CONFIRM = 3
        internal const val HAPTIC_REJECT = 4
        /** UiBridge's answer to a command it understood and turned down for its content (0 is a failure of the module). */
        private const val COMMAND_REFUSED = 2
        private val BACK_COMMAND = """{"type":"back"}""".toByteArray(Charsets.UTF_8)
        private val KEYBOARD_WANTED_COMMAND = """{"type":"keyboardWanted"}""".toByteArray(Charsets.UTF_8)
        /** Test-rig intent extras (queueIntentCommands) that a process restart carries to the new instance. */
        private val RIG_EXTRAS = listOf("pairing_url", "clipboard_text")
        /** The extra that carries a shared invitation across a process restart (the restarted launch has no SEND or VIEW action). */
        internal const val PREFILL_EXTRA = "prefill_url"
        /** The process's runtime is bound to an Activity instance's views (one per process; see restartProcess). */
        @Volatile private var runtimeBound = false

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

        /** Clamps a positive delayed wake interval to the host's [MIN_WAKE_DELAY_MS]..[MAX_WAKE_DELAY_MS] bounds. */
        internal fun clampWakeDelayMs(delayMs: Long): Long =
            delayMs.coerceIn(MIN_WAKE_DELAY_MS, MAX_WAKE_DELAY_MS)

        /** Reports whether an Android `Configuration.uiMode` bitmask is in night (dark) mode. */
        internal fun isDarkUiMode(uiMode: Int): Boolean =
            (uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES

        /** Maps a Haxe haptic kind (`HostBridge.haptic`) to an Android `HapticFeedbackConstants` value, or null if unknown. */
        internal fun resolveHapticConstant(kind: Int, sdkInt: Int = Build.VERSION.SDK_INT): Int? = when (kind) {
            HAPTIC_TAP -> HapticFeedbackConstants.KEYBOARD_TAP
            HAPTIC_TICK -> HapticFeedbackConstants.CLOCK_TICK
            HAPTIC_LONG_PRESS -> HapticFeedbackConstants.LONG_PRESS
            HAPTIC_CONFIRM -> if (sdkInt >= Build.VERSION_CODES.R) HapticFeedbackConstants.CONFIRM else HapticFeedbackConstants.KEYBOARD_TAP
            HAPTIC_REJECT -> if (sdkInt >= Build.VERSION_CODES.R) HapticFeedbackConstants.REJECT else HapticFeedbackConstants.LONG_PRESS
            else -> null
        }
    }
}
