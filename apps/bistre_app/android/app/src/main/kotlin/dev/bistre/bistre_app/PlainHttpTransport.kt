package dev.bistre.bistre_app

import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URL
import java.nio.charset.StandardCharsets

/**
 * Direct cancellable HTTP/1.1 cleartext transport used by [AndroidHttpBridge] for non-TLS
 * endpoints (including loopback servers and HTTP proxies) without automatic redirects.
 */
internal object PlainHttpTransport {
    private const val MAX_HEADER_LINE_BYTES = 16 * 1024
    private const val MAX_RESPONSE_HEADERS = 256

    fun openPlainHttpConnection(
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
            throw IOException(
                "HTTP request cancelled: The call was cancelled before socket connect. " +
                    "Retry the request if it is still needed.",
            )
        }
        try {
            socket.connect(
                InetSocketAddress(InetAddress.getByName(connectHost), connectPort),
                connectTimeoutMs.coerceAtLeast(1),
            )
            socket.soTimeout = readTimeoutMs.coerceAtLeast(0)
            if (call.isCancelled()) {
                throw IOException("HTTP request cancelled: Cancelled after connect. Retry if needed.")
            }

            val pathAndQuery = parsed.file.ifEmpty { "/" }
            val requestTarget = if (useProxy) parsed.toExternalForm() else pathAndQuery
            writePlainHttpRequest(
                socket = socket,
                method = method,
                requestTarget = requestTarget,
                authority = parsed.authority,
                headerNames = headerNames,
                headerValues = headerValues,
                body = body,
            )
            if (call.isCancelled()) {
                throw IOException("HTTP request cancelled: Cancelled after writing request. Retry if needed.")
            }

            val buffered = BufferedInputStream(socket.getInputStream(), 8 * 1024)
            val (status, respNames, respValues) = readPlainHttpHead(buffered)
            if (call.isCancelled()) {
                throw IOException("HTTP request cancelled: Cancelled after reading response headers. Retry if needed.")
            }

            val bodyStream = buildPlainBodyStream(method, status, respNames, respValues, buffered)
            if (!call.attachStream(bodyStream)) {
                throw IOException("HTTP request cancelled: Cancelled before attaching response stream. Retry if needed.")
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
            call.cancel()
            runCatching { socket.close() }
            throw err
        }
    }

    private fun isHttpTokenChar(c: Char): Boolean {
        val code = c.code
        if (code <= 0x20 || code >= 0x7F) return false
        return c.isLetterOrDigit() || c in "!#$%&'*+-.^_`|~"
    }

    private fun validateHttpToken(value: String, label: String) {
        if (value.isEmpty() || value.any { !isHttpTokenChar(it) }) {
            throw IOException(
                "HTTP request failed: Invalid $label. Remove control or delimiter characters and retry.",
            )
        }
    }

    private fun validateRequestTarget(value: String, label: String) {
        if (value.isEmpty() || value.any { it.code <= 0x20 || it.code >= 0x7F }) {
            throw IOException(
                "HTTP request failed: Invalid $label. Remove whitespace or control characters and retry.",
            )
        }
    }

    private fun validateHeaderValue(value: String) {
        if (value.any { ch ->
                val code = ch.code
                ch == '\r' || ch == '\n' || ch == '\u0000' || (code < 0x20 && ch != '\t') || code == 0x7F
            }
        ) {
            throw IOException(
                "HTTP request failed: Invalid header value containing control characters.",
            )
        }
    }

    internal fun serializePlainHttpHead(
        method: String,
        requestTarget: String,
        authority: String,
        headerNames: Array<String>,
        headerValues: Array<String>,
        bodySize: Int,
    ): String {
        validateHttpToken(method, "HTTP method")
        validateRequestTarget(requestTarget, "request target")
        validateRequestTarget(authority, "authority")
        var hasHost = false
        var hasConnection = false
        var hasContentLength = false
        val count = minOf(headerNames.size, headerValues.size)
        val head = StringBuilder(256)
        head.append(method).append(' ').append(requestTarget).append(" HTTP/1.1\r\n")
        for (i in 0 until count) {
            val name = headerNames[i]
            val value = headerValues[i]
            validateHttpToken(name, "header name")
            validateHeaderValue(value)
            if (name.equals("Host", ignoreCase = true)) hasHost = true
            if (name.equals("Connection", ignoreCase = true)) hasConnection = true
            if (name.equals("Content-Length", ignoreCase = true)) hasContentLength = true
            head.append(name).append(": ").append(value).append("\r\n")
        }
        if (!hasHost) head.append("Host: ").append(authority).append("\r\n")
        if (!hasConnection) head.append("Connection: close\r\n")
        if (bodySize > 0 && !hasContentLength) {
            head.append("Content-Length: ").append(bodySize).append("\r\n")
        }
        head.append("\r\n")
        return head.toString()
    }

    private fun writePlainHttpRequest(
        socket: Socket,
        method: String,
        requestTarget: String,
        authority: String,
        headerNames: Array<String>,
        headerValues: Array<String>,
        body: ByteArray,
    ) {
        val head = serializePlainHttpHead(
            method = method,
            requestTarget = requestTarget,
            authority = authority,
            headerNames = headerNames,
            headerValues = headerValues,
            bodySize = body.size,
        )
        val out = socket.getOutputStream()
        out.write(head.toByteArray(StandardCharsets.US_ASCII))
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
                ?: throw IOException(
                    "HTTP response failed: Unexpected EOF while reading status line. " +
                        "Check server availability and retry.",
                )
            val parts = statusLine.split(' ', limit = 3)
            if (parts.size < 2) {
                throw IOException(
                    "HTTP response failed: Malformed status line '$statusLine'. " +
                        "Verify the endpoint speaks HTTP/1.1.",
                )
            }
            val status = parts[1].toIntOrNull()
                ?: throw IOException(
                    "HTTP response failed: Invalid status code in '$statusLine'. " +
                        "Verify the endpoint speaks HTTP/1.1.",
                )
            val names = ArrayList<String>()
            val values = ArrayList<String>()
            while (true) {
                val line = readAsciiLine(input)
                    ?: throw IOException(
                        "HTTP response failed: Unexpected EOF while reading headers. " +
                            "Check server stability and retry.",
                    )
                if (line.isEmpty()) break
                if (names.size >= MAX_RESPONSE_HEADERS) {
                    throw IOException(
                        "HTTP response failed: Header count exceeded $MAX_RESPONSE_HEADERS. " +
                            "Inspect upstream proxy or server headers.",
                    )
                }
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

    internal fun buildPlainBodyStream(
        method: String,
        status: Int,
        headerNames: List<String>,
        headerValues: List<String>,
        buffered: BufferedInputStream,
    ): InputStream? {
        if (method.equals("HEAD", ignoreCase = true) || status == 204 || status == 304) {
            return null
        }
        var hasTransferEncoding = false
        var isChunked = false
        var contentLength: Long? = null
        for (i in headerNames.indices) {
            val name = headerNames[i]
            val value = headerValues[i]
            if (name.equals("Transfer-Encoding", ignoreCase = true)) {
                hasTransferEncoding = true
                if (value.contains("chunked", ignoreCase = true)) {
                    isChunked = true
                }
            } else if (name.equals("Content-Length", ignoreCase = true)) {
                for (part in value.split(',')) {
                    val trimmed = part.trim()
                    val parsedLen = if (trimmed.isNotEmpty() && trimmed.all { it.isDigit() }) {
                        trimmed.toLongOrNull()
                    } else {
                        null
                    }
                    if (parsedLen == null || parsedLen < 0L) {
                        throw IOException(
                            "HTTP response failed: Invalid Content-Length header '$value'. " +
                                "Fix the upstream server response framing.",
                        )
                    }
                    val existing = contentLength
                    if (existing != null && existing != parsedLen) {
                        throw IOException(
                            "HTTP response failed: Conflicting Content-Length headers ($existing vs $parsedLen).",
                        )
                    }
                    contentLength = parsedLen
                }
            }
        }
        if (hasTransferEncoding && contentLength != null) {
            throw IOException(
                "HTTP response failed: Ambiguous response with both Transfer-Encoding and Content-Length.",
            )
        }
        if (hasTransferEncoding && !isChunked) {
            throw IOException(
                "HTTP response failed: Unsupported Transfer-Encoding framing.",
            )
        }
        return when {
            isChunked -> ChunkedBodyInputStream(buffered)
            contentLength != null -> FixedLengthInputStream(buffered, contentLength)
            else -> buffered
        }
    }

    internal fun readAsciiLine(input: InputStream): String? {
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
                throw IOException(
                    "HTTP response failed: Header line exceeded $MAX_HEADER_LINE_BYTES bytes. " +
                        "Inspect upstream server headers.",
                )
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
                if (chunkSize == null || chunkSize < 0) {
                    throw IOException(
                        "HTTP chunk decode failed: Invalid chunk size '$sizeLine'. " +
                            "Check upstream chunked transfer encoding.",
                    )
                }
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
}
