package com.exosuit.mobile

import android.content.res.AssetManager

/** JNI to native/exosuit_jni.c. The Haxe module (ui.hl) owns application behavior and rendering. */
object HaxeonRuntime {
    /** Sentinel returned by [frame] when the runtime or module failed. */
    const val FRAME_ERROR = Long.MIN_VALUE

    init {
        System.loadLibrary("nativekit")
        System.loadLibrary("nativekit_gpu")
        System.loadLibrary("nativekit_ui")
        System.loadLibrary("haxeon")
    }

    /**
     * Loads ui.hl, ui.hli and ui.entries into the HashLink runtime; 0 on success. A file in [overrideDirectory]
     * (debug builds only, null otherwise) replaces the APK asset of the same name. Once a module is loaded, later calls in
     * the same process return 0 without loading or initialising it again.
     */
    external fun load(assets: AssetManager, overrideDirectory: String?): Int

    /**
     * Fast-path primitive frame call (UiBridge.frame) with zero per-frame JSON or UTF-8 allocation.
     * Returns next wake delay in milliseconds: 0 = next vsync, > 0 = postDelayed, -1 = idle until event,
     * [FRAME_ERROR] = runtime/module failure (see [lastError]).
     */
    external fun frame(nowSeconds: Double): Long

    /** Sends one JSON command to UiBridge.commandJSON; 1 when it was accepted. */
    external fun command(json: ByteArray): Int

    /**
     * The next request the Haxe module has for the host (one frame: kind, 4-byte id, payload), or null. The caller wipes it.
     * Call it on the UI thread after each frame or command.
     */
    external fun takeRequest(): ByteArray?

    /** Human-readable detail of the most recent JNI/HashLink failure or exception, or null. */
    external fun lastError(): String?

    /** Debug builds: applies a live patch (HLP bytes) to the running module; 0 when applied. Disabled in Release builds. */
    external fun patch(hlp: ByteArray): Int

    external fun dispose(): Int

    /** Creates a GLES 3 NativeKit surface on NativeKitHost.handle(); 0 on failure. */
    external fun createSurface(host: Long, width: Int, height: Int): Long
    external fun resizeSurface(surface: Long, width: Int, height: Int): Int
}
