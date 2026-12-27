package dev.bistre.bistre_app

import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.net.URI
import java.net.URL
import java.nio.charset.StandardCharsets
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

/**
 * Thread-safe cancellation token shared between the blocking JNI call thread and
 * Rust drop/cancel hooks. Safe to call [cancel] from any thread before, during, or
 * after `openConnection` attaches the active `Socket`, `HttpURLConnection`, and `InputStream`.
 */
class AndroidHttpCall {
    private val lock = Any()
    private var cancelled = false
    private var connection: HttpURLConnection? = null
    private var stream: InputStream? = null
    private var socket: Socket? = null

    fun isCancelled(): Boolean = synchronized(lock) { cancelled }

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
                socket = raw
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
        val socketToClose: Socket?
        val connToDisconnect: HttpURLConnection?
        val streamToClose: InputStream?
        synchronized(lock) {
            cancelled = true
            socketToClose = socket
            connToDisconnect = connection
            streamToClose = stream
            socket = null
            connection = null
            stream = null
        }
        // Close the underlying Socket first so any thread blocked in connect(),
        // getResponseCode(), or InputStream.read() unblocks immediately without
        // contending on synchronized stream monitors.
        runCatching { socketToClose?.close() }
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
    fun readChunk(maxBytes: Int): ByteArray? {
        if (call.isCancelled()) return null
        val input = stream ?: return null
        val cap = maxBytes.coerceIn(1, 65_536)
        val buf = ByteArray(cap)
        val n = try {
            input.read(buf)
        } catch (err: IOException) {
            if (call.isCancelled()) return null
            throw err
        }
        if (n <= 0) return null
        return if (n == cap) buf else buf.copyOf(n)
    }

    fun close() {
        call.cancel()
        runCatching { connection?.disconnect() }
        runCatching { stream?.close() }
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
            throw IOException("HTTP request cancelled")
        }
        val parsed = URI.create(rawUrl).toURL()
        val isHttps = parsed.protocol.equals("https", ignoreCase = true)
        if (!isHttps) {
            return openPlainHttpConnection(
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
            throw IOException("HTTP request cancelled")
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
                if (call.isCancelled()) throw IOException("HTTP request cancelled")
                conn.doOutput = true
                conn.setFixedLengthStreamingMode(body.size)
                conn.outputStream.use { out ->
                    out.write(body)
                    out.flush()
                }
            }
            if (call.isCancelled()) throw IOException("HTTP request cancelled")
            val status = conn.responseCode
            if (call.isCancelled()) throw IOException("HTTP request cancelled")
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
                throw IOException("HTTP request cancelled")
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
            runCatching { conn.disconnect() }
            throw err
        }
    }

    private fun openPlainHttpConnection(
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
        val useProxy = proxyHost.isNotEmpty() && proxyPort > 0
        val targetPort = if (parsed.port > 0) parsed.port else 80
        val connectHost = when {
            useProxy -> proxyHost
            pinnedIp.isNotEmpty() -> pinnedIp
            else -> parsed.host
        }
        val connectPort = if (useProxy) proxyPort else targetPort
        val socket = Socket()
        if (!call.attachSocket(socket)) {
            throw IOException("HTTP request cancelled")
        }
        try {
            socket.connect(
                InetSocketAddress(InetAddress.getByName(connectHost), connectPort),
                connectTimeoutMs.coerceAtLeast(1),
            )
            socket.soTimeout = readTimeoutMs.coerceAtLeast(0)
            if (call.isCancelled()) throw IOException("HTTP request cancelled")

            val pathAndQuery = parsed.file.ifEmpty { "/" }
            val requestTarget = if (useProxy) parsed.toExternalForm() else pathAndQuery
            writePlainHttpRequest(socket, method, requestTarget, parsed.authority, headerNames, headerValues, body)
            if (call.isCancelled()) throw IOException("HTTP request cancelled")

            val buffered = BufferedInputStream(socket.getInputStream(), 8 * 1024)
            val (status, respNames, respValues) = readPlainHttpHead(buffered)
            if (call.isCancelled()) throw IOException("HTTP request cancelled")

            val bodyStream = buildPlainBodyStream(method, status, respNames, respValues, buffered)
            if (!call.attachStream(bodyStream)) {
                throw IOException("HTTP request cancelled")
            }
            return AndroidHttpResponseHandle(
                call = call,
                connection = null,
                statusCode = status,
                headerNames = respNames.toTypedArray(),
                headerValues = respValues.toTypedArray(),
                stream = bodyStream,
            )
        } catch (err: Throwable) {
            runCatching { socket.close() }
            throw err
        }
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

private const val MAX_HEADER_LINE_BYTES = 16 * 1024

private fun writePlainHttpRequest(
    socket: Socket,
    method: String,
    requestTarget: String,
    authority: String,
    headerNames: Array<String>,
    headerValues: Array<String>,
    body: ByteArray,
) {
    var hasHost = false
    var hasConnection = false
    var hasContentLength = false
    val count = minOf(headerNames.size, headerValues.size)
    val head = StringBuilder(256)
    head.append(method).append(' ').append(requestTarget).append(" HTTP/1.1\r\n")
    for (i in 0 until count) {
        val name = headerNames[i]
        if (name.equals("Host", ignoreCase = true)) hasHost = true
        if (name.equals("Connection", ignoreCase = true)) hasConnection = true
        if (name.equals("Content-Length", ignoreCase = true)) hasContentLength = true
        head.append(name).append(": ").append(headerValues[i]).append("\r\n")
    }
    if (!hasHost) head.append("Host: ").append(authority).append("\r\n")
    if (!hasConnection) head.append("Connection: close\r\n")
    if (body.isNotEmpty() && !hasContentLength) {
        head.append("Content-Length: ").append(body.size).append("\r\n")
    }
    head.append("\r\n")
    val out = socket.getOutputStream()
    out.write(head.toString().toByteArray(StandardCharsets.US_ASCII))
    if (body.isNotEmpty()) {
        out.write(body)
    }
    out.flush()
}

private fun readPlainHttpHead(
    input: InputStream,
): Triple<Int, ArrayList<String>, ArrayList<String>> {
    while (true) {
        val statusLine = readAsciiLine(input)
            ?: throw IOException("Unexpected EOF while reading HTTP status line")
        val parts = statusLine.split(' ', limit = 3)
        if (parts.size < 2) throw IOException("Malformed HTTP status line: $statusLine")
        val status = parts[1].toIntOrNull()
            ?: throw IOException("Invalid HTTP status code: $statusLine")
        val names = ArrayList<String>()
        val values = ArrayList<String>()
        while (true) {
            val line = readAsciiLine(input)
                ?: throw IOException("Unexpected EOF while reading HTTP headers")
            if (line.isEmpty()) break
            val colon = line.indexOf(':')
            if (colon > 0) {
                names.add(line.substring(0, colon).trim())
                values.add(line.substring(colon + 1).trim())
            }
        }
        if (status in 100..199 && status != 101) {
            continue
        }
        return Triple(status, names, values)
    }
}

private fun buildPlainBodyStream(
    method: String,
    status: Int,
    headerNames: List<String>,
    headerValues: List<String>,
    buffered: BufferedInputStream,
): InputStream? {
    if (method.equals("HEAD", ignoreCase = true) || status == 204 || status == 304) {
        return null
    }
    var isChunked = false
    var contentLength: Long? = null
    for (i in headerNames.indices) {
        val name = headerNames[i]
        val value = headerValues[i]
        if (name.equals("Transfer-Encoding", ignoreCase = true) &&
            value.contains("chunked", ignoreCase = true)
        ) {
            isChunked = true
        } else if (name.equals("Content-Length", ignoreCase = true)) {
            contentLength = value.trim().toLongOrNull()
        }
    }
    return when {
        isChunked -> ChunkedBodyInputStream(buffered)
        contentLength != null -> FixedLengthInputStream(buffered, contentLength)
        else -> buffered
    }
}

private fun readAsciiLine(input: InputStream): String? {
    val out = ByteArrayOutputStream(64)
    while (true) {
        val b = input.read()
        if (b == -1) {
            return if (out.size() == 0) null else out.toString(StandardCharsets.US_ASCII.name())
        }
        if (b == '\n'.code) {
            val bytes = out.toByteArray()
            val len = if (bytes.isNotEmpty() && bytes[bytes.size - 1] == '\r'.code.toByte()) {
                bytes.size - 1
            } else {
                bytes.size
            }
            return String(bytes, 0, len, StandardCharsets.US_ASCII)
        }
        if (out.size() >= MAX_HEADER_LINE_BYTES) {
            throw IOException("HTTP header line exceeded $MAX_HEADER_LINE_BYTES bytes")
        }
        out.write(b)
    }
}

private class FixedLengthInputStream(
    private val input: InputStream,
    private var remaining: Long,
) : InputStream() {
    override fun read(): Int {
        if (remaining <= 0L) return -1
        val b = input.read()
        if (b != -1) remaining -= 1L
        return b
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (remaining <= 0L) return -1
        val toRead = minOf(len.toLong(), remaining).toInt()
        val n = input.read(b, off, toRead)
        if (n > 0) remaining -= n.toLong()
        return n
    }

    override fun close() {
        input.close()
    }
}

private class ChunkedBodyInputStream(
    private val input: InputStream,
) : InputStream() {
    private var remainingInChunk = 0
    private var needTrailingCrlf = false
    private var eof = false

    override fun read(): Int {
        val one = ByteArray(1)
        val n = read(one, 0, 1)
        return if (n <= 0) -1 else one[0].toInt() and 0xFF
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (eof) return -1
        if (len == 0) return 0
        if (remainingInChunk == 0) {
            if (needTrailingCrlf) {
                readAsciiLine(input) ?: run {
                    eof = true
                    return -1
                }
                needTrailingCrlf = false
            }
            val sizeLine = readAsciiLine(input) ?: run {
                eof = true
                return -1
            }
            val hexPart = sizeLine.substringBefore(';').trim()
            val chunkSize = hexPart.toIntOrNull(16)
                ?: throw IOException("Invalid HTTP chunk size: $sizeLine")
            if (chunkSize == 0) {
                while (true) {
                    val trailer = readAsciiLine(input)
                    if (trailer.isNullOrEmpty()) break
                }
                eof = true
                return -1
            }
            remainingInChunk = chunkSize
        }
        val toRead = minOf(len, remainingInChunk)
        val n = input.read(b, off, toRead)
        if (n == -1) {
            eof = true
            return -1
        }
        remainingInChunk -= n
        if (remainingInChunk == 0) {
            needTrailingCrlf = true
        }
        return n
    }

    override fun close() {
        input.close()
    }
}

private class CancellableSslSocketFactory(
    private val delegate: SSLSocketFactory,
    private val originalHost: String,
    private val pinnedIp: String,
    private val pinnedPort: Int,
    private val connectTimeoutMs: Int,
    private val call: AndroidHttpCall,
) : SSLSocketFactory() {
    override fun getDefaultCipherSuites(): Array<String> = delegate.defaultCipherSuites
    override fun getSupportedCipherSuites(): Array<String> = delegate.supportedCipherSuites

    private fun attachOrCancel(socket: Socket): Socket {
        if (!call.attachSocket(socket)) {
            throw IOException("HTTP request cancelled")
        }
        return socket
    }

    private fun openPinned(): Socket {
        val raw = attachOrCancel(Socket())
        raw.connect(InetSocketAddress(InetAddress.getByName(pinnedIp), pinnedPort), connectTimeoutMs)
        return attachOrCancel(delegate.createSocket(raw, originalHost, pinnedPort, true))
    }

    override fun createSocket(s: Socket?, host: String?, port: Int, autoClose: Boolean): Socket =
        if (pinnedIp.isNotEmpty()) openPinned() else attachOrCancel(delegate.createSocket(s, host, port, autoClose))

    override fun createSocket(host: String?, port: Int): Socket =
        if (pinnedIp.isNotEmpty()) openPinned() else attachOrCancel(delegate.createSocket(host, port))

    override fun createSocket(
        host: String?,
        port: Int,
        localHost: InetAddress?,
        localPort: Int,
    ): Socket = if (pinnedIp.isNotEmpty()) {
        openPinned()
    } else {
        attachOrCancel(delegate.createSocket(host, port, localHost, localPort))
    }

    override fun createSocket(host: InetAddress?, port: Int): Socket =
        if (pinnedIp.isNotEmpty()) openPinned() else attachOrCancel(delegate.createSocket(host, port))

    override fun createSocket(
        address: InetAddress?,
        port: Int,
        localAddress: InetAddress?,
        localPort: Int,
    ): Socket = if (pinnedIp.isNotEmpty()) {
        openPinned()
    } else {
        attachOrCancel(delegate.createSocket(address, port, localAddress, localPort))
    }
}
