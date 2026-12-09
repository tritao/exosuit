package com.exosuit.mobile

import android.content.Context
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import android.util.Log
import java.io.File
import java.io.OutputStream
import java.security.KeyStore
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal interface VaultFile {
    val baseFile: File
    fun readFully(): ByteArray
    fun writeAtomically(writer: (OutputStream) -> Unit)
}

private class AndroidAtomicVaultFile(base: File) : VaultFile {
    private val atomic = AtomicFile(base)
    override val baseFile: File get() = atomic.baseFile
    override fun readFully(): ByteArray = atomic.readFully()
    override fun writeAtomically(writer: (OutputStream) -> Unit) {
        val out = atomic.startWrite()
        try {
            writer(out)
            atomic.finishWrite(out)
        } catch (error: Exception) {
            atomic.failWrite(out)
            throw error
        }
    }
}

/**
 * The phone's paired-workspace credentials, encrypted at rest. The AES-GCM key is generated inside the Android Keystore
 * and never leaves it; the file holds only the IV and ciphertext. The Haxe module owns the document (a JSON list of
 * devices); the vault only stores and returns its bytes.
 *
 * Keystore encryption and AtomicFile fsync run off the UI thread on a single-thread background executor ([writeAsync])
 * so frame rendering is never stalled. Call [flush] on pause/stop to guarantee durability before backgrounding.
 * Every plaintext copy is a ByteArray wiped with [wipe]; nothing here logs or turns a secret into a String.
 */
class CredentialVault internal constructor(
    private val directory: File,
    private val owner: Thread,
    private val file: VaultFile,
    private val keyProvider: (create: Boolean) -> SecretKey?,
) {
    constructor(context: Context) : this(
        directory = context.filesDir,
        owner = Looper.getMainLooper().thread,
        file = AndroidAtomicVaultFile(File(context.filesDir, "credentials.bin")),
        keyProvider = { create -> androidKeystoreKey(create) },
    )

    private val ioLock = Any()
    private val writer = Executors.newSingleThreadExecutor { task ->
        Thread(task, "exosuit-vault").apply { isDaemon = true }
    }

    /**
     * The last [read] found a stored document it could not open (a missing or failing key, a damaged file), or the Haxe
     * module could not read what it held ([markUnreadable]). It is not the same as no document: the next [write] first
     * moves that file aside, so saving a new pairing never destroys it. A later start brings such a file back when it
     * opens again and no current file stands in its place ([restoreAside]).
     */
    @Volatile
    var unreadable = false
        private set

    private fun checkUiThread() = check(Thread.currentThread() === owner) { "Credential vault API called off the UI thread" }

    private fun logFailure(operation: String, error: Throwable) {
        // Log exception class and message only; never log plaintext, ciphertext, or keys.
        Log.e(TAG, "exosuit-credentials: $operation failed (${error.javaClass.name}: ${error.message})")
    }

    private fun key(create: Boolean): SecretKey? = keyProvider(create)

    /**
     * The stored document, or null when none is stored or it cannot be opened (a wiped key, a damaged file); [unreadable]
     * tells those two apart.
     */
    fun read(): ByteArray? {
        checkUiThread()
        flush()
        synchronized(ioLock) {
            unreadable = false
            val base = file.baseFile
            if (!base.exists() || base.length() == 0L) {
                restoreAside()?.let { return it }
                if (!base.exists()) return null
            }
            val document = try {
                open(file.readFully())
            } catch (error: Exception) {
                logFailure("read", error)
                null
            }
            unreadable = document == null
            return document
        }
    }

    /** The plaintext of a stored blob (IV, then ciphertext and tag); null when it is too short or there is no key. Throws when it does not open. */
    private fun open(data: ByteArray): ByteArray? {
        val secret = if (data.size <= IV_BYTES + TAG_BYTES) null else key(false)
        if (secret == null) return null
        val cipher = Cipher.getInstance(TRANSFORM)
        cipher.init(Cipher.DECRYPT_MODE, secret, GCMParameterSpec(TAG_BYTES * 8, data, 0, IV_BYTES))
        return cipher.doFinal(data, IV_BYTES, data.size - IV_BYTES)
    }

    /**
     * The way back for a document [write] moved aside: called only when there is no current file, or an empty one (nothing
     * to lose). The newest `credentials.unreadable-<time>.bin` that opens now (the Keystore failure that hid it has passed)
     * becomes `credentials.bin` again and its document is returned.
     */
    private fun restoreAside(): ByteArray? {
        val base = file.baseFile
        if (File(base.path + ".bak").exists() || File(base.path + ".new").exists()) return null
        val asides = directory.listFiles { candidate ->
            candidate.isFile && candidate.name.startsWith(ASIDE_PREFIX) && candidate.name.endsWith(ASIDE_SUFFIX)
        } ?: return null
        fun time(aside: File) = aside.name.removePrefix(ASIDE_PREFIX).removeSuffix(ASIDE_SUFFIX).toLongOrNull() ?: 0L
        for (aside in asides.sortedByDescending { time(it) }) {
            val document = try {
                open(aside.readBytes())
            } catch (error: Exception) {
                logFailure("restoreAside(${aside.name})", error)
                null
            } ?: continue
            val free = !base.exists() || (base.length() == 0L && base.delete())
            val moved = free && aside.renameTo(base)
            Log.i(TAG, "exosuit-credentials: saved pairings that were moved aside open again (${aside.name}); " +
                if (moved) "restored as the current file" else "used for this run, the file could not be moved back")
            return document
        }
        return null
    }

    /**
     * The Haxe module could not read the document the last [read] returned (it opened, but is not a credentials
     * document this version understands). From here on it is treated like a file that did not open: the next [write]
     * moves it aside instead of replacing it.
     */
    fun markUnreadable() {
        checkUiThread()
        flush()
        synchronized(ioLock) {
            if (file.baseFile.exists()) unreadable = true
        }
    }

    /** Serializes [markUnreadable] on the background executor in FIFO order with queued writes. */
    fun markUnreadableAsync(onDone: () -> Unit) {
        checkUiThread()
        if (writer.isShutdown) {
            markUnreadable()
            onDone()
            return
        }
        writer.execute {
            synchronized(ioLock) {
                if (file.baseFile.exists()) unreadable = true
            }
            onDone()
        }
    }

    /** Synchronous write (encrypts with Keystore and atomically fsyncs). */
    fun write(document: ByteArray): Boolean {
        checkUiThread()
        flush()
        return writeInternal(document)
    }

    /**
     * Offloads Keystore encryption and AtomicFile fsync to the single-thread background executor.
     * Takes ownership of [document] and wipes it in a finally block once the write finishes.
     */
    fun writeAsync(document: ByteArray, onDone: (Boolean) -> Unit) {
        checkUiThread()
        if (writer.isShutdown) {
            val stored = try { writeInternal(document) } finally { wipe(document) }
            onDone(stored)
            return
        }
        writer.execute {
            val stored = try {
                writeInternal(document)
            } finally {
                wipe(document)
            }
            onDone(stored)
        }
    }

    private fun writeInternal(document: ByteArray): Boolean {
        synchronized(ioLock) {
            return try {
                val cipher = Cipher.getInstance(TRANSFORM)
                cipher.init(Cipher.ENCRYPT_MODE, key(true))
                val sealed = cipher.doFinal(document)
                if (unreadable) {
                    val aside = File(directory, "$ASIDE_PREFIX${System.currentTimeMillis()}$ASIDE_SUFFIX")
                    if (!file.baseFile.renameTo(aside)) {
                        Log.e(TAG, "exosuit-credentials: failed to move unreadable credentials file aside")
                        return false
                    }
                    unreadable = false
                }
                file.writeAtomically { out ->
                    out.write(cipher.iv)
                    out.write(sealed)
                }
                true
            } catch (error: Exception) {
                logFailure("write", error)
                false
            }
        }
    }

    /** Waits for all queued background credential writes to finish hitting disk (called in onPause/onStop). */
    fun flush(timeoutMs: Long = 3000L) {
        if (writer.isShutdown) return
        try {
            writer.submit { }.get(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (error: Exception) {
            logFailure("flush", error)
        }
    }

    /** Flushes pending writes and stops the background executor (called in onDestroy). */
    fun shutdown() {
        flush()
        writer.shutdown()
    }

    companion object {
        private const val TAG = "Exosuit"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val ALIAS = "exosuit-credentials-v1"
        private const val TRANSFORM = "AES/GCM/NoPadding"
        private const val IV_BYTES = 12
        private const val TAG_BYTES = 16
        private const val ASIDE_PREFIX = "credentials.unreadable-"
        private const val ASIDE_SUFFIX = ".bin"

        internal fun androidKeystoreKey(create: Boolean): SecretKey? {
            val store = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
            // A key that exists but did not come back is a failure, never a reason to generate one: a new key under the same
            // alias would make the stored document impossible to open.
            if (store.containsAlias(ALIAS)) throw IllegalStateException("The credential key exists but could not be read")
            if (!create) return null
            val spec = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
            return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE).apply { init(spec) }.generateKey()
        }

        fun wipe(bytes: ByteArray?) = bytes?.fill(0)
    }
}
