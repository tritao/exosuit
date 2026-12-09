package com.exosuit.mobile

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.OutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

class CredentialVaultTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private class TempVaultFile(override val baseFile: File) : VaultFile {
        override fun readFully(): ByteArray = baseFile.readBytes()

        override fun writeAtomically(writer: (OutputStream) -> Unit) {
            val tmp = File(baseFile.parentFile, "${baseFile.name}.tmp")
            try {
                tmp.outputStream().use { out ->
                    writer(out)
                    out.flush()
                }
                Files.move(
                    tmp.toPath(),
                    baseFile.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                )
            } catch (error: Exception) {
                tmp.delete()
                throw error
            }
        }
    }

    private fun generateAes256Key(): SecretKey =
        KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()

    private fun newVault(
        dir: File = tempFolder.newFolder(),
        keyProvider: (Boolean) -> SecretKey?,
    ): CredentialVault = CredentialVault(
        directory = dir,
        owner = Thread.currentThread(),
        file = TempVaultFile(File(dir, "credentials.bin")),
        keyProvider = keyProvider,
    )

    @Test
    fun readEmptyDirectoryReturnsNullAndIsNotUnreadable() {
        val key = generateAes256Key()
        val vault = newVault { key }
        try {
            assertNull(vault.read())
            assertFalse(vault.unreadable)
        } finally {
            vault.shutdown()
        }
    }

    @Test
    fun syncWriteAndReadRoundTripEncryptsAtRest() {
        val dir = tempFolder.newFolder()
        val key = generateAes256Key()
        val payload = """[{"workspace":"alpha","token":"secret-token-42"}]""".toByteArray(Charsets.UTF_8)
        val vault = newVault(dir) { key }
        try {
            assertTrue(vault.write(payload))
            val onDisk = File(dir, "credentials.bin").readBytes()
            // 12-byte IV + ciphertext + 16-byte GCM tag.
            assertEquals(12 + payload.size + 16, onDisk.size)
            assertFalse(
                "Ciphertext must not contain plaintext token",
                onDisk.toString(Charsets.ISO_8859_1).contains("secret-token-42"),
            )

            val restored = vault.read()
            assertNotNull(restored)
            assertArrayEquals(payload, restored)
            assertFalse(vault.unreadable)
        } finally {
            vault.shutdown()
        }
    }

    @Test
    fun writeAsyncPersistsAndWipesCallerBuffer() {
        val dir = tempFolder.newFolder()
        val key = generateAes256Key()
        val expected = """[{"workspace":"beta","token":"top-secret"}]""".toByteArray(Charsets.UTF_8)
        val callerBuffer = expected.copyOf()
        val vault = newVault(dir) { key }
        try {
            val done = CountDownLatch(1)
            val stored = AtomicBoolean(false)
            vault.writeAsync(callerBuffer) { ok ->
                stored.set(ok)
                done.countDown()
            }
            vault.flush()
            assertTrue(done.await(3, TimeUnit.SECONDS))
            assertTrue(stored.get())
            assertArrayEquals(ByteArray(callerBuffer.size), callerBuffer)
            assertArrayEquals(expected, vault.read())
        } finally {
            vault.shutdown()
        }
    }

    @Test
    fun keystoreUnavailableIsHandledGracefullyWithoutThrowing() {
        val dir = tempFolder.newFolder()
        // Desktop JVM has no "AndroidKeyStore" provider, exercising the real androidKeystoreKey failure path.
        val vault = newVault(dir) { create -> CredentialVault.androidKeystoreKey(create) }
        try {
            assertNull(vault.read())
            assertFalse(vault.unreadable)

            assertFalse(vault.write("""[{"id":"1"}]""".toByteArray(Charsets.UTF_8)))
            assertFalse(File(dir, "credentials.bin").exists())

            // Existing opaque blob + unavailable Keystore -> null + unreadable sentinel set.
            File(dir, "credentials.bin").writeBytes(ByteArray(64) { 0x5A })
            assertNull(vault.read())
            assertTrue(vault.unreadable)
        } finally {
            vault.shutdown()
        }
    }

    @Test
    fun truncatedOrCorruptedFileSetsUnreadableAndNextWriteMovesItAside() {
        val dir = tempFolder.newFolder()
        val key = generateAes256Key()
        val damagedBytes = ByteArray(28) { 0x11 } // <= IV_BYTES (12) + TAG_BYTES (16)
        File(dir, "credentials.bin").writeBytes(damagedBytes)

        val vault = newVault(dir) { key }
        try {
            assertNull(vault.read())
            assertTrue(vault.unreadable)

            val fresh = """[{"workspace":"new"}]""".toByteArray(Charsets.UTF_8)
            assertTrue(vault.write(fresh))
            assertFalse(vault.unreadable)
            assertArrayEquals(fresh, vault.read())

            val asides = dir.listFiles { f ->
                f.name.startsWith("credentials.unreadable-") && f.name.endsWith(".bin")
            }.orEmpty()
            assertEquals(1, asides.size)
            assertArrayEquals(damagedBytes, asides[0].readBytes())
        } finally {
            vault.shutdown()
        }
    }

    @Test
    fun markUnreadableAsyncMovesAsideAndRestoreAsideRecovers() {
        val dir = tempFolder.newFolder()
        val key = generateAes256Key()
        val original = """[{"workspace":"original"}]""".toByteArray(Charsets.UTF_8)
        val replacement = """[{"workspace":"replacement"}]""".toByteArray(Charsets.UTF_8)

        val vault = newVault(dir) { key }
        try {
            // markUnreadable when no file exists must leave unreadable = false.
            vault.markUnreadable()
            assertFalse(vault.unreadable)

            assertTrue(vault.write(original))
            val marked = CountDownLatch(1)
            vault.markUnreadableAsync { marked.countDown() }
            vault.flush()
            assertTrue(marked.await(3, TimeUnit.SECONDS))
            assertTrue(vault.unreadable)

            // Writing a new document moves the original aside rather than destroying it.
            assertTrue(vault.write(replacement))
            assertFalse(vault.unreadable)
            assertArrayEquals(replacement, vault.read())

            val asides = dir.listFiles { f ->
                f.name.startsWith("credentials.unreadable-") && f.name.endsWith(".bin")
            }.orEmpty()
            assertEquals(1, asides.size)

            // If the current file is absent (or 0 bytes), read() restores the newest decryptable aside.
            assertTrue(File(dir, "credentials.bin").delete())
            val restored = vault.read()
            assertArrayEquals(original, restored)
            assertFalse(vault.unreadable)
            assertTrue(File(dir, "credentials.bin").isFile)
        } finally {
            vault.shutdown()
        }
    }

    @Test
    fun syncOperationsAreStrictlyOrderedAfterQueuedWriteAsync() {
        val dir = tempFolder.newFolder()
        val key = generateAes256Key()
        val v1 = """[{"workspace":"v1"}]""".toByteArray(Charsets.UTF_8)
        val v2 = """[{"workspace":"v2"}]""".toByteArray(Charsets.UTF_8)
        val firstWriteSlow = AtomicBoolean(true)
        val delayedFile = object : VaultFile {
            private val delegate = TempVaultFile(File(dir, "credentials.bin"))
            override val baseFile: File get() = delegate.baseFile
            override fun readFully(): ByteArray = delegate.readFully()
            override fun writeAtomically(writer: (OutputStream) -> Unit) {
                if (firstWriteSlow.compareAndSet(true, false)) {
                    Thread.sleep(100)
                }
                delegate.writeAtomically(writer)
            }
        }
        val vault = CredentialVault(
            directory = dir,
            owner = Thread.currentThread(),
            file = delayedFile,
            keyProvider = { key },
        )
        try {
            // writeAsync(v1) followed immediately by read() must flush and observe v1.
            vault.writeAsync(v1.copyOf()) { }
            assertArrayEquals(v1, vault.read())

            // writeAsync(v1) followed immediately by write(v2) must flush v1 first so v2 wins on disk.
            firstWriteSlow.set(true)
            vault.writeAsync(v1.copyOf()) { }
            assertTrue(vault.write(v2))
            assertArrayEquals(v2, vault.read())

            // writeAsync(v1) on an empty vault followed immediately by markUnreadable() must see the written file.
            assertTrue(File(dir, "credentials.bin").delete())
            firstWriteSlow.set(true)
            vault.writeAsync(v1.copyOf()) { }
            vault.markUnreadable()
            assertTrue(vault.unreadable)
        } finally {
            vault.shutdown()
        }
    }

    @Test
    fun offUiThreadCallsAreRejected() {
        val key = generateAes256Key()
        val vault = newVault { key }
        try {
            val readFailure = AtomicReference<Throwable?>()
            val writeFailure = AtomicReference<Throwable?>()
            val worker = Thread {
                try {
                    vault.read()
                } catch (t: Throwable) {
                    readFailure.set(t)
                }
                try {
                    vault.write("""[{"id":"off-thread"}]""".toByteArray(Charsets.UTF_8))
                } catch (t: Throwable) {
                    writeFailure.set(t)
                }
            }
            worker.start()
            worker.join(3000)
            assertTrue(
                "Expected IllegalStateException on off-UI read(), got ${readFailure.get()}",
                readFailure.get() is IllegalStateException,
            )
            assertTrue(
                "Expected IllegalStateException on off-UI write(), got ${writeFailure.get()}",
                writeFailure.get() is IllegalStateException,
            )
        } finally {
            vault.shutdown()
        }
    }

    @Test
    fun wipeZeroesByteArrayAndAcceptsNull() {
        CredentialVault.wipe(null)
        val secret = byteArrayOf(1, 2, 3, 4, 5)
        CredentialVault.wipe(secret)
        assertArrayEquals(ByteArray(5), secret)
    }
}
