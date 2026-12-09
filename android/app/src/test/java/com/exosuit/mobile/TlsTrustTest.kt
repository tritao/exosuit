package com.exosuit.mobile

import android.content.ContextWrapper
import android.content.pm.ApplicationInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext

class TlsTrustTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private class FakeContext(
        private val filesDirectory: File,
        debuggable: Boolean,
    ) : ContextWrapper(null) {
        private val appInfo = ApplicationInfo().apply {
            flags = if (debuggable) ApplicationInfo.FLAG_DEBUGGABLE else 0
        }

        override fun getApplicationInfo(): ApplicationInfo = appInfo
        override fun getFilesDir(): File = filesDirectory
    }

    @Test
    fun installIsNoOpAndNeverWritesCaFileWhenDevCaPemAbsentInDebugBuild() {
        val filesDir = tempFolder.newFolder()
        val beforeSslContext = SSLContext.getDefault()
        val beforeSocketFactory = HttpsURLConnection.getDefaultSSLSocketFactory()

        TlsTrust.install(FakeContext(filesDir, debuggable = true))

        assertSame(beforeSslContext, SSLContext.getDefault())
        assertSame(beforeSocketFactory, HttpsURLConnection.getDefaultSSLSocketFactory())
        assertFalse(File(filesDir, "dev-ca.pem").exists())
        assertTrue(filesDir.listFiles().orEmpty().isEmpty())
    }

    @Test
    fun installIsNoOpInReleaseBuildEvenWhenDevCaPemExists() {
        val filesDir = tempFolder.newFolder()
        val devCa = File(filesDir, "dev-ca.pem")
        // Non-PEM content would throw CertificateException if TlsTrust ever opened it in a release build.
        val sentinel = "not-a-valid-certificate"
        devCa.writeText(sentinel)
        val beforeSslContext = SSLContext.getDefault()
        val beforeSocketFactory = HttpsURLConnection.getDefaultSSLSocketFactory()

        TlsTrust.install(FakeContext(filesDir, debuggable = false))

        assertSame(beforeSslContext, SSLContext.getDefault())
        assertSame(beforeSocketFactory, HttpsURLConnection.getDefaultSSLSocketFactory())
        assertEquals(sentinel, devCa.readText())
    }

    @Test
    fun installIsNoOpWhenDevCaPemIsDirectoryOrEmptyInDebugBuild() {
        val dirCase = tempFolder.newFolder()
        assertTrue(File(dirCase, "dev-ca.pem").mkdirs())
        val emptyCase = tempFolder.newFolder()
        File(emptyCase, "dev-ca.pem").writeBytes(ByteArray(0))

        val beforeSslContext = SSLContext.getDefault()
        val beforeSocketFactory = HttpsURLConnection.getDefaultSSLSocketFactory()

        TlsTrust.install(FakeContext(dirCase, debuggable = true))
        TlsTrust.install(FakeContext(emptyCase, debuggable = true))

        assertSame(beforeSslContext, SSLContext.getDefault())
        assertSame(beforeSocketFactory, HttpsURLConnection.getDefaultSSLSocketFactory())
    }
}
