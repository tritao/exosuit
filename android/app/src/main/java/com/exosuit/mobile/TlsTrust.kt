package com.exosuit.mobile

import android.content.Context
import android.content.pm.ApplicationInfo
import java.io.File
import java.security.KeyStore
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509TrustManager

/**
 * NativeKit's TLS and HTTPS on Android use the platform's javax.net.ssl system trust store directly.
 *
 * Debug builds only (FLAG_DEBUGGABLE): if `files/dev-ca.pem` exists (written by local test scripts via `adb run-as`),
 * those certificates are trusted in addition to system roots on the default SSLContext and HttpsURLConnection factory
 * so a local relay with a locally generated certificate works. Release builds perform no work here.
 */
object TlsTrust {
    fun install(context: Context) {
        val development = developmentAuthorities(context)
        if (development.isNotEmpty()) trustPlatformHttps(development)
    }

    private fun developmentAuthorities(context: Context): List<X509Certificate> {
        if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) return emptyList()
        val file = File(context.filesDir, "dev-ca.pem")
        if (!file.isFile) return emptyList()
        return file.inputStream().use {
            CertificateFactory.getInstance("X.509").generateCertificates(it)
        }.filterIsInstance<X509Certificate>()
    }

    /**
     * Installs system roots plus the development CA on the default SSLContext (used by NativeKit's Android TLS sockets)
     * and HttpsURLConnection (used by NativeKit's Android HTTP client).
     */
    private fun trustPlatformHttps(extra: List<X509Certificate>) {
        val store = KeyStore.getInstance(KeyStore.getDefaultType())
        store.load(null, null)
        val system = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
        system.init(null as KeyStore?)
        system.trustManagers.filterIsInstance<X509TrustManager>().flatMap { it.acceptedIssuers.toList() }
            .forEachIndexed { index, certificate -> store.setCertificateEntry("system-$index", certificate) }
        extra.forEachIndexed { index, certificate -> store.setCertificateEntry("development-$index", certificate) }
        val factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
        factory.init(store)
        val context = SSLContext.getInstance("TLS")
        context.init(null, factory.trustManagers, null)
        SSLContext.setDefault(context)
        HttpsURLConnection.setDefaultSSLSocketFactory(context.socketFactory)
    }
}
