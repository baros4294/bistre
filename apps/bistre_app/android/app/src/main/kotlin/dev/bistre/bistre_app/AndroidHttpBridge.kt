package dev.bistre.bistre_app

import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.net.URL
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

/** Streaming handle returned to Rust over JNI for an open `HttpURLConnection`. */
class AndroidHttpResponseHandle(
    private val connection: HttpURLConnection,
    val statusCode: Int,
    val headerNames: Array<String>,
    val headerValues: Array<String>,
    private val stream: InputStream?,
) {
    fun readChunk(maxBytes: Int): ByteArray? {
        val input = stream ?: return null
        val cap = maxBytes.coerceIn(1, 65_536)
        val buf = ByteArray(cap)
        val n = input.read(buf)
        if (n <= 0) return null
        return if (n == cap) buf else buf.copyOf(n)
    }

    fun close() {
        runCatching { stream?.close() }
        runCatching { connection.disconnect() }
    }
}

/** Blocking TLS socket handle returned to Rust over JNI for `live_voice.rs`. */
class AndroidTlsSocketHandle(
    private val socket: SSLSocket,
) {
    private val input = socket.inputStream
    private val output = socket.outputStream

    fun read(maxBytes: Int): ByteArray? {
        val cap = maxBytes.coerceIn(1, 65_536)
        val buf = ByteArray(cap)
        val n = input.read(buf)
        if (n <= 0) return null
        return if (n == cap) buf else buf.copyOf(n)
    }

    fun write(data: ByteArray) {
        output.write(data)
        output.flush()
    }

    fun close() {
        runCatching { socket.close() }
    }
}

/**
 * OS-native Android HTTP and TLS bridge invoked by `bistre-core` over JNI.
 * Uses platform `HttpURLConnection` and `SSLSocketFactory` with OS certificate verification,
 * disabled automatic redirects, and SSRF IP pinning with preserved SNI/hostname verification.
 */
object AndroidHttpBridge {
    @JvmStatic
    fun openConnection(
        method: String,
        rawUrl: String,
        headerNames: Array<String>,
        headerValues: Array<String>,
        body: ByteArray,
        connectTimeoutMs: Int,
        readTimeoutMs: Int,
        proxyHost: String,
        proxyPort: Int,
        pinnedIp: String,
    ): AndroidHttpResponseHandle {
        val parsed = URL(rawUrl)
        val isHttps = parsed.protocol.equals("https", ignoreCase = true)
        val targetUrl = if (!isHttps && pinnedIp.isNotEmpty()) {
            val port = if (parsed.port > 0) parsed.port else 80
            val hostPart = if (pinnedIp.contains(':')) "[$pinnedIp]" else pinnedIp
            URL("http://$hostPart:$port${parsed.file}")
        } else {
            parsed
        }
        val conn = if (proxyHost.isNotEmpty() && proxyPort > 0) {
            val proxy = Proxy(Proxy.Type.HTTP, InetSocketAddress(proxyHost, proxyPort))
            targetUrl.openConnection(proxy) as HttpURLConnection
        } else {
            targetUrl.openConnection(Proxy.NO_PROXY) as HttpURLConnection
        }
        conn.requestMethod = method
        conn.instanceFollowRedirects = false
        conn.connectTimeout = connectTimeoutMs.coerceAtLeast(1)
        conn.readTimeout = readTimeoutMs.coerceAtLeast(0)
        if (isHttps && pinnedIp.isNotEmpty() && conn is HttpsURLConnection) {
            val port = if (parsed.port > 0) parsed.port else 443
            conn.sslSocketFactory = PinnedIpSslSocketFactory(
                delegate = SSLSocketFactory.getDefault() as SSLSocketFactory,
                originalHost = parsed.host,
                pinnedIp = pinnedIp,
                pinnedPort = port,
                connectTimeoutMs = connectTimeoutMs.coerceAtLeast(1),
            )
        }
        var hasHostHeader = false
        val count = minOf(headerNames.size, headerValues.size)
        for (i in 0 until count) {
            val name = headerNames[i]
            if (name.equals("Host", ignoreCase = true)) hasHostHeader = true
            conn.addRequestProperty(name, headerValues[i])
        }
        if (!isHttps && pinnedIp.isNotEmpty() && !hasHostHeader) {
            conn.setRequestProperty("Host", parsed.authority)
        }
        if (body.isNotEmpty()) {
            conn.doOutput = true
            conn.setFixedLengthStreamingMode(body.size)
            conn.outputStream.use { out ->
                out.write(body)
                out.flush()
            }
        }
        val status = conn.responseCode
        val respNames = ArrayList<String>()
        val respValues = ArrayList<String>()
        var idx = 0
        while (true) {
            val value = conn.getHeaderField(idx) ?: break
            val key = conn.getHeaderFieldKey(idx)
            if (key != null) {
                respNames.add(key)
                respValues.add(value)
            }
            idx += 1
        }
        val stream = try {
            if (status >= 400) conn.errorStream else conn.inputStream
        } catch (_: IOException) {
            conn.errorStream
        }
        return AndroidHttpResponseHandle(
            connection = conn,
            statusCode = status,
            headerNames = respNames.toTypedArray(),
            headerValues = respValues.toTypedArray(),
            stream = stream,
        )
    }

    @JvmStatic
    fun openTlsSocket(host: String, port: Int, connectTimeoutMs: Int): AndroidTlsSocketHandle {
        val raw = Socket()
        raw.connect(InetSocketAddress(host, port), connectTimeoutMs.coerceAtLeast(1))
        val factory = SSLSocketFactory.getDefault() as SSLSocketFactory
        val ssl = factory.createSocket(raw, host, port, true) as SSLSocket
        ssl.startHandshake()
        val verified = HttpsURLConnection.getDefaultHostnameVerifier().verify(host, ssl.session)
        if (!verified) {
            runCatching { ssl.close() }
            throw IOException("TLS hostname verification failed for $host")
        }
        return AndroidTlsSocketHandle(ssl)
    }
}

private class PinnedIpSslSocketFactory(
    private val delegate: SSLSocketFactory,
    private val originalHost: String,
    private val pinnedIp: String,
    private val pinnedPort: Int,
    private val connectTimeoutMs: Int,
) : SSLSocketFactory() {
    override fun getDefaultCipherSuites(): Array<String> = delegate.defaultCipherSuites
    override fun getSupportedCipherSuites(): Array<String> = delegate.supportedCipherSuites

    private fun openPinned(): Socket {
        val raw = Socket()
        raw.connect(InetSocketAddress(InetAddress.getByName(pinnedIp), pinnedPort), connectTimeoutMs)
        return delegate.createSocket(raw, originalHost, pinnedPort, true)
    }

    override fun createSocket(s: Socket?, host: String?, port: Int, autoClose: Boolean): Socket =
        openPinned()

    override fun createSocket(host: String?, port: Int): Socket = openPinned()

    override fun createSocket(
        host: String?,
        port: Int,
        localHost: InetAddress?,
        localPort: Int,
    ): Socket = openPinned()

    override fun createSocket(host: InetAddress?, port: Int): Socket = openPinned()

    override fun createSocket(
        address: InetAddress?,
        port: Int,
        localAddress: InetAddress?,
        localPort: Int,
    ): Socket = openPinned()
}
