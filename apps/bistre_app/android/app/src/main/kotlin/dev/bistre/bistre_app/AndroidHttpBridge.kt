package dev.bistre.bistre_app

import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.net.URI
import java.net.URL
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

/**
 * Thread-safe cancellation token shared between the blocking JNI call thread and
 * Rust drop/cancel hooks. Safe to call [cancel] from any thread before, during, or
 * after `openConnection` attaches sockets, `HttpURLConnection`, and `InputStream`.
 */
class AndroidHttpCall {
    private val lock = Any()
    private var cancelled = false
    private var connection: HttpURLConnection? = null
    private var stream: InputStream? = null
    private val sockets = ArrayList<Socket>(2)

    fun isCancelled(): Boolean = synchronized(lock) { cancelled }

    internal fun attachedSocketCountForTest(): Int = synchronized(lock) { sockets.size }

    internal fun attachConnection(conn: HttpURLConnection): Boolean {
        val shouldDisconnect = synchronized(lock) {
            if (cancelled) {
                true
            } else {
                connection = conn
                false
            }
        }
        if (shouldDisconnect) {
            runCatching { conn.disconnect() }
            return false
        }
        return true
    }

    internal fun attachStream(input: InputStream?): Boolean {
        val shouldClose = synchronized(lock) {
            if (cancelled) {
                true
            } else {
                stream = input
                false
            }
        }
        if (shouldClose) {
            runCatching { input?.close() }
            return false
        }
        return true
    }

    internal fun attachSocket(raw: Socket): Boolean {
        val shouldClose = synchronized(lock) {
            if (cancelled) {
                true
            } else {
                sockets.add(raw)
                false
            }
        }
        if (shouldClose) {
            runCatching { raw.close() }
            return false
        }
        return true
    }

    fun cancel() {
        val socketsToClose: List<Socket>
        val connToDisconnect: HttpURLConnection?
        val streamToClose: InputStream?
        synchronized(lock) {
            cancelled = true
            socketsToClose = if (sockets.isEmpty()) emptyList() else ArrayList(sockets)
            sockets.clear()
            connToDisconnect = connection
            streamToClose = stream
            connection = null
            stream = null
        }
        // Close all attached sockets first so any thread blocked in connect(),
        // getResponseCode(), or InputStream.read() unblocks immediately.
        for (sock in socketsToClose) {
            runCatching { sock.close() }
        }
        runCatching { connToDisconnect?.disconnect() }
        runCatching { streamToClose?.close() }
    }
}

/** Streaming handle returned to Rust over JNI for an open HTTP response. */
class AndroidHttpResponseHandle(
    private val call: AndroidHttpCall,
    private val connection: HttpURLConnection?,
    val statusCode: Int,
    val headerNames: Array<String>,
    val headerValues: Array<String>,
    private val stream: InputStream?,
) {
    private val closed = AtomicBoolean(false)

    fun readChunk(maxBytes: Int): ByteArray? {
        if (closed.get() || call.isCancelled()) return null
        val input = stream ?: return null
        val cap = maxBytes.coerceIn(1, 65_536)
        val buf = ByteArray(cap)
        val n = try {
            input.read(buf)
        } catch (err: IOException) {
            if (closed.get() || call.isCancelled()) return null
            throw err
        }
        if (n <= 0) return null
        return if (n == cap) buf else buf.copyOf(n)
    }

    fun close() {
        if (!closed.compareAndSet(false, true)) return
        call.cancel()
        runCatching { connection?.disconnect() }
        runCatching { stream?.close() }
    }
}

/** Blocking TLS socket handle returned to Rust over JNI for `live_voice.rs`. */
class AndroidTlsSocketHandle(
    private val socket: SSLSocket,
) {
    private val closed = AtomicBoolean(false)
    private val input = socket.inputStream
    private val output = socket.outputStream

    fun read(maxBytes: Int): ByteArray? {
        if (closed.get()) return null
        val cap = maxBytes.coerceIn(1, 65_536)
        val buf = ByteArray(cap)
        val n = try {
            input.read(buf)
        } catch (err: IOException) {
            if (closed.get()) return null
            throw err
        }
        if (n <= 0) return null
        return if (n == cap) buf else buf.copyOf(n)
    }

    fun write(data: ByteArray) {
        if (closed.get()) {
            throw IOException("TLS socket write failed: Socket is already closed. Reconnect the session.")
        }
        output.write(data)
        output.flush()
    }

    fun close() {
        if (!closed.compareAndSet(false, true)) return
        runCatching { input.close() }
        runCatching { output.close() }
        runCatching { socket.close() }
    }
}

/**
 * OS-native Android HTTP and TLS bridge invoked by `bistre-core` over JNI.
 * Uses platform `HttpsURLConnection` and `SSLSocketFactory` with OS certificate verification
 * for HTTPS, direct cancellable `Socket` HTTP/1.1 for cleartext HTTP, disabled automatic
 * redirects, and SSRF IP pinning with preserved SNI/hostname verification.
 */
object AndroidHttpBridge {
    @JvmStatic
    fun createCall(): AndroidHttpCall = AndroidHttpCall()

    @JvmStatic
    fun openConnection(
        call: AndroidHttpCall,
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
        if (call.isCancelled()) {
            throw IOException("HTTP request cancelled: Call was cancelled before start. Retry if needed.")
        }
        val parsed = try {
            URI.create(rawUrl).toURL()
        } catch (err: Throwable) {
            throw IOException(
                "HTTP request failed: Invalid URL '$rawUrl' (${err.message}). Provide an http or https URL.",
                err,
            )
        }
        val scheme = parsed.protocol.lowercase()
        if (scheme != "http" && scheme != "https") {
            throw IOException(
                "HTTP request failed: Unsupported URL scheme '$scheme'. Use http or https.",
            )
        }
        if (proxyHost.isNotEmpty() && proxyPort > 0 && pinnedIp.isNotEmpty()) {
            throw IOException(
                "HTTP request failed: Proxy routing and pinned IP cannot be combined safely.",
            )
        }
        if (scheme == "http") {
            return PlainHttpTransport.openPlainHttpConnection(
                call = call,
                parsed = parsed,
                method = method,
                headerNames = headerNames,
                headerValues = headerValues,
                body = body,
                connectTimeoutMs = connectTimeoutMs,
                readTimeoutMs = readTimeoutMs,
                proxyHost = proxyHost,
                proxyPort = proxyPort,
                pinnedIp = pinnedIp,
            )
        }
        return openHttpsConnection(
            call = call,
            parsed = parsed,
            method = method,
            headerNames = headerNames,
            headerValues = headerValues,
            body = body,
            connectTimeoutMs = connectTimeoutMs,
            readTimeoutMs = readTimeoutMs,
            proxyHost = proxyHost,
            proxyPort = proxyPort,
            pinnedIp = pinnedIp,
        )
    }

    private fun openHttpsConnection(
        call: AndroidHttpCall,
        parsed: URL,
        method: String,
        headerNames: Array<String>,
        headerValues: Array<String>,
        body: ByteArray,
        connectTimeoutMs: Int,
        readTimeoutMs: Int,
        proxyHost: String,
        proxyPort: Int,
        pinnedIp: String,
    ): AndroidHttpResponseHandle {
        val conn = if (proxyHost.isNotEmpty() && proxyPort > 0) {
            val proxy = Proxy(Proxy.Type.HTTP, InetSocketAddress(proxyHost, proxyPort))
            parsed.openConnection(proxy) as HttpURLConnection
        } else {
            parsed.openConnection(Proxy.NO_PROXY) as HttpURLConnection
        }
        if (!call.attachConnection(conn)) {
            throw IOException("HTTP request cancelled: Cancelled before HTTPS connect. Retry if needed.")
        }
        try {
            conn.requestMethod = method
            conn.instanceFollowRedirects = false
            conn.connectTimeout = connectTimeoutMs.coerceAtLeast(1)
            conn.readTimeout = readTimeoutMs.coerceAtLeast(0)
            if (conn is HttpsURLConnection) {
                val port = if (parsed.port > 0) parsed.port else 443
                conn.sslSocketFactory = CancellableSslSocketFactory(
                    delegate = SSLSocketFactory.getDefault() as SSLSocketFactory,
                    originalHost = parsed.host,
                    pinnedIp = pinnedIp,
                    pinnedPort = port,
                    connectTimeoutMs = connectTimeoutMs.coerceAtLeast(1),
                    call = call,
                )
            }
            val count = minOf(headerNames.size, headerValues.size)
            for (i in 0 until count) {
                conn.addRequestProperty(headerNames[i], headerValues[i])
            }
            if (body.isNotEmpty()) {
                if (call.isCancelled()) {
                    throw IOException("HTTP request cancelled: Cancelled before body write. Retry if needed.")
                }
                conn.doOutput = true
                conn.setFixedLengthStreamingMode(body.size)
                conn.outputStream.use { out ->
                    out.write(body)
                    out.flush()
                }
            }
            if (call.isCancelled()) {
                throw IOException("HTTP request cancelled: Cancelled before reading status. Retry if needed.")
            }
            val status = conn.responseCode
            if (call.isCancelled()) {
                throw IOException("HTTP request cancelled: Cancelled after reading status. Retry if needed.")
            }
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
            if (!call.attachStream(stream)) {
                throw IOException("HTTP request cancelled: Cancelled before attaching stream. Retry if needed.")
            }
            return AndroidHttpResponseHandle(
                call = call,
                connection = conn,
                statusCode = status,
                headerNames = respNames.toTypedArray(),
                headerValues = respValues.toTypedArray(),
                stream = stream,
            )
        } catch (err: Throwable) {
            call.cancel()
            runCatching { conn.disconnect() }
            throw err
        }
    }

    @JvmStatic
    fun openTlsSocket(host: String, port: Int, connectTimeoutMs: Int): AndroidTlsSocketHandle {
        val cleanHost = host.trim()
        if (cleanHost.isEmpty() || cleanHost.any { it.code <= 0x20 || it.code >= 0x7F }) {
            throw IOException("TLS connection failed: Invalid target host.")
        }
        if (port !in 1..65535) {
            throw IOException("TLS connection failed: Invalid target port $port.")
        }
        val timeout = connectTimeoutMs.coerceAtLeast(1)
        val raw = Socket()
        var ssl: SSLSocket? = null
        try {
            raw.connect(InetSocketAddress(cleanHost, port), timeout)
            raw.soTimeout = timeout
            val factory = SSLSocketFactory.getDefault() as SSLSocketFactory
            ssl = factory.createSocket(raw, cleanHost, port, true) as SSLSocket
            ssl.soTimeout = timeout
            ssl.startHandshake()
            val verified = HttpsURLConnection.getDefaultHostnameVerifier().verify(cleanHost, ssl.session)
            if (!verified) {
                throw IOException(
                    "TLS connection failed: Hostname verification failed for $cleanHost. " +
                        "Check the server certificate and hostname.",
                )
            }
            ssl.soTimeout = 0
            return AndroidTlsSocketHandle(ssl)
        } catch (err: Throwable) {
            runCatching { ssl?.close() }
            runCatching { raw.close() }
            throw err
        }
    }
}
