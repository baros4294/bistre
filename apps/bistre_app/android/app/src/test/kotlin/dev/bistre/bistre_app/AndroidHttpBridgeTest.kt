package dev.bistre.bistre_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.charset.StandardCharsets
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class AndroidHttpBridgeTest {
    private fun loopbackServer(): ServerSocket =
        ServerSocket(0, 16, InetAddress.getLoopbackAddress())

    private fun readHttpRequestHeaders(socket: Socket) {
        val input = socket.getInputStream()
        val buf = ByteArray(1024)
        val seen = StringBuilder()
        while (!seen.contains("\r\n\r\n") && seen.length < 8192) {
            val n = input.read(buf)
            if (n <= 0) break
            seen.append(String(buf, 0, n, StandardCharsets.US_ASCII))
        }
    }

    private fun openLoopback(
        call: AndroidHttpCall,
        port: Int,
        path: String,
        readTimeoutMs: Int = 0,
    ): AndroidHttpResponseHandle = AndroidHttpBridge.openConnection(
        call = call,
        method = "GET",
        rawUrl = "http://127.0.0.1:$port$path",
        headerNames = emptyArray(),
        headerValues = emptyArray(),
        body = ByteArray(0),
        connectTimeoutMs = 5_000,
        readTimeoutMs = readTimeoutMs,
        proxyHost = "",
        proxyPort = 0,
        pinnedIp = "",
    )

    @Test
    fun cancelBeforeOpenConnectionFailsImmediatelyWithoutConnecting() {
        loopbackServer().use { server ->
            val call = AndroidHttpBridge.createCall()
            call.cancel()
            assertTrue(call.isCancelled())
            try {
                openLoopback(call, server.localPort, "/pre-cancelled", readTimeoutMs = 5_000)
                fail("Expected IOException for pre-cancelled call")
            } catch (err: IOException) {
                assertTrue(err.message.orEmpty().contains("cancelled"))
            }
        }
    }

    @Test
    fun cancelUnblocksOpenConnectionWaitingForHeaders() {
        val executor = Executors.newFixedThreadPool(2)
        loopbackServer().use { server ->
            val requestSeen = CountDownLatch(1)
            val releaseServer = CountDownLatch(1)
            val serverFuture = executor.submit {
                server.accept().use { client ->
                    readHttpRequestHeaders(client)
                    requestSeen.countDown()
                    releaseServer.await(5, TimeUnit.SECONDS)
                }
            }

            val call = AndroidHttpBridge.createCall()
            val openFuture = executor.submit<Throwable?> {
                try {
                    val handle = openLoopback(call, server.localPort, "/stall-headers", readTimeoutMs = 0)
                    handle.close()
                    null
                } catch (err: Throwable) {
                    err
                }
            }

            assertTrue(
                "Server must receive HTTP request before cancel",
                requestSeen.await(5, TimeUnit.SECONDS),
            )
            val startNanos = System.nanoTime()
            call.cancel()
            val thrown = openFuture.get(5, TimeUnit.SECONDS)
            val elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNanos)
            releaseServer.countDown()
            serverFuture.get(5, TimeUnit.SECONDS)
            executor.shutdownNow()

            assertNotNull("Cancelled openConnection must fail with IOException", thrown)
            assertTrue("Expected IOException, got $thrown", thrown is IOException)
            assertTrue(
                "openConnection must unblock within 500 ms after cancel(), took ${elapsedMs}ms",
                elapsedMs < 500,
            )
        }
    }

    @Test
    fun cancelUnblocksReadChunkOnIdleSseStream() {
        val executor = Executors.newFixedThreadPool(2)
        loopbackServer().use { server ->
            val releaseServer = CountDownLatch(1)
            val firstEvent = "data: hello\n\n"
            val serverFuture = executor.submit {
                server.accept().use { client ->
                    readHttpRequestHeaders(client)
                    val out = client.getOutputStream()
                    val head = buildString {
                        append("HTTP/1.1 200 OK\r\n")
                        append("Content-Type: text/event-stream\r\n")
                        append("Transfer-Encoding: chunked\r\n")
                        append("\r\n")
                        append(Integer.toHexString(firstEvent.length))
                        append("\r\n")
                        append(firstEvent)
                        append("\r\n")
                    }
                    out.write(head.toByteArray(StandardCharsets.US_ASCII))
                    out.flush()
                    releaseServer.await(5, TimeUnit.SECONDS)
                }
            }

            val call = AndroidHttpBridge.createCall()
            val handle = openLoopback(call, server.localPort, "/sse-idle", readTimeoutMs = 0)
            try {
                assertEquals(200, handle.statusCode)
                val chunk1 = handle.readChunk(16 * 1024)
                assertNotNull(chunk1)
                assertEquals(firstEvent, String(chunk1!!, StandardCharsets.UTF_8))

                val readingStarted = CountDownLatch(1)
                val readFuture = executor.submit<ByteArray?> {
                    readingStarted.countDown()
                    handle.readChunk(16 * 1024)
                }
                assertTrue(readingStarted.await(2, TimeUnit.SECONDS))
                // Give the reader thread a brief moment to enter InputStream.read().
                Thread.sleep(50)

                val startNanos = System.nanoTime()
                call.cancel()
                val chunk2 = readFuture.get(5, TimeUnit.SECONDS)
                val elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNanos)

                assertNull("Cancelled readChunk must return null", chunk2)
                assertTrue(
                    "readChunk must unblock within 500 ms after cancel(), took ${elapsedMs}ms",
                    elapsedMs < 500,
                )
            } finally {
                releaseServer.countDown()
                handle.close()
                serverFuture.get(5, TimeUnit.SECONDS)
                executor.shutdownNow()
            }
        }
    }

    @Test
    fun readChunkReturnsIncrementalSseChunksWithoutBuffering() {
        val executor = Executors.newSingleThreadExecutor()
        loopbackServer().use { server ->
            val allowSecondChunk = CountDownLatch(1)
            val event1 = "data: chunk-one\n\n"
            val event2 = "data: chunk-two\n\n"
            val serverFuture = executor.submit {
                server.accept().use { client ->
                    readHttpRequestHeaders(client)
                    val out = client.getOutputStream()
                    val firstFrame = buildString {
                        append("HTTP/1.1 200 OK\r\n")
                        append("Content-Type: text/event-stream\r\n")
                        append("Transfer-Encoding: chunked\r\n")
                        append("\r\n")
                        append(Integer.toHexString(event1.length))
                        append("\r\n")
                        append(event1)
                        append("\r\n")
                    }
                    out.write(firstFrame.toByteArray(StandardCharsets.US_ASCII))
                    out.flush()
                    assertTrue(allowSecondChunk.await(5, TimeUnit.SECONDS))
                    val secondFrame = buildString {
                        append(Integer.toHexString(event2.length))
                        append("\r\n")
                        append(event2)
                        append("\r\n0\r\n\r\n")
                    }
                    out.write(secondFrame.toByteArray(StandardCharsets.US_ASCII))
                    out.flush()
                }
            }

            val call = AndroidHttpBridge.createCall()
            val handle = openLoopback(call, server.localPort, "/sse-stream", readTimeoutMs = 5_000)
            try {
                assertEquals(200, handle.statusCode)
                val first = handle.readChunk(16 * 1024)
                assertNotNull("First small SSE chunk must arrive immediately", first)
                assertEquals(event1, String(first!!, StandardCharsets.UTF_8))

                allowSecondChunk.countDown()

                val second = handle.readChunk(16 * 1024)
                assertNotNull("Second small SSE chunk must arrive after release", second)
                assertEquals(event2, String(second!!, StandardCharsets.UTF_8))
                assertNull("EOF must return null", handle.readChunk(16 * 1024))
            } finally {
                allowSecondChunk.countDown()
                handle.close()
                serverFuture.get(5, TimeUnit.SECONDS)
                executor.shutdownNow()
            }
        }
    }

    @Test
    fun readTimeoutRaisesSocketTimeoutException() {
        val executor = Executors.newSingleThreadExecutor()
        loopbackServer().use { server ->
            val releaseServer = CountDownLatch(1)
            val serverFuture = executor.submit {
                server.accept().use { client ->
                    readHttpRequestHeaders(client)
                    releaseServer.await(5, TimeUnit.SECONDS)
                }
            }

            val call = AndroidHttpBridge.createCall()
            try {
                openLoopback(call, server.localPort, "/timeout", readTimeoutMs = 150)
                fail("Expected SocketTimeoutException on read timeout")
            } catch (_: SocketTimeoutException) {
                // Expected.
            } finally {
                releaseServer.countDown()
                serverFuture.get(5, TimeUnit.SECONDS)
                executor.shutdownNow()
            }
        }
    }

    @Test
    fun redirectsAreNotFollowedAndReturn3xxDirectly() {
        val executor = Executors.newSingleThreadExecutor()
        val requestCount = AtomicInteger(0)
        loopbackServer().use { server ->
            val serverFuture = executor.submit {
                server.accept().use { client ->
                    requestCount.incrementAndGet()
                    readHttpRequestHeaders(client)
                    val resp = buildString {
                        append("HTTP/1.1 302 Found\r\n")
                        append("Location: http://127.0.0.1:${server.localPort}/redirect-target\r\n")
                        append("Content-Length: 0\r\n")
                        append("\r\n")
                    }
                    client.getOutputStream().write(resp.toByteArray(StandardCharsets.US_ASCII))
                    client.getOutputStream().flush()
                }
            }

            val call = AndroidHttpBridge.createCall()
            val handle = openLoopback(call, server.localPort, "/redirect", readTimeoutMs = 5_000)
            try {
                assertEquals(302, handle.statusCode)
                val locationIdx = handle.headerNames.indexOfFirst { it.equals("Location", ignoreCase = true) }
                assertTrue("Location header must be preserved on 302", locationIdx >= 0)
                assertTrue(handle.headerValues[locationIdx].endsWith("/redirect-target"))
                assertEquals(1, requestCount.get())
            } finally {
                handle.close()
                serverFuture.get(5, TimeUnit.SECONDS)
                executor.shutdownNow()
            }
        }
    }

    @Test
    fun plainHttpTransportRejectsCrlfAndNulInjectionInRequestHead() {
        val badInputs = listOf(
            { PlainHttpTransport.serializePlainHttpHead("GET\r\nInjected", "/", "example.com", emptyArray(), emptyArray(), 0) },
            { PlainHttpTransport.serializePlainHttpHead("GET", "/path\r\nX-Evil: 1", "example.com", emptyArray(), emptyArray(), 0) },
            { PlainHttpTransport.serializePlainHttpHead("GET", "/path", "example.com\nEvil", emptyArray(), emptyArray(), 0) },
            { PlainHttpTransport.serializePlainHttpHead("GET", "/", "example.com", arrayOf("X-Bad\r\nName"), arrayOf("ok"), 0) },
            { PlainHttpTransport.serializePlainHttpHead("GET", "/", "example.com", arrayOf("X-Ok"), arrayOf("val\r\nX-Smuggled: 1"), 0) },
            { PlainHttpTransport.serializePlainHttpHead("GET", "/", "example.com", arrayOf("X-Ok"), arrayOf("val\u0000nul"), 0) },
        )
        for (attempt in badInputs) {
            try {
                attempt()
                fail("Expected IOException for injected HTTP head field")
            } catch (_: IOException) {
                // Expected fail-closed rejection.
            }
        }
    }

    @Test
    fun plainHttpTransportRejectsConflictingContentLengthAndMixedTransferEncoding() {
        val buf = java.io.BufferedInputStream(java.io.ByteArrayInputStream(ByteArray(0)))
        try {
            PlainHttpTransport.buildPlainBodyStream(
                method = "GET",
                status = 200,
                headerNames = listOf("Content-Length", "Content-Length"),
                headerValues = listOf("5", "12"),
                buffered = buf,
            )
            fail("Expected IOException for conflicting duplicate Content-Length")
        } catch (_: IOException) {
            // Expected.
        }

        try {
            PlainHttpTransport.buildPlainBodyStream(
                method = "GET",
                status = 200,
                headerNames = listOf("Transfer-Encoding", "Content-Length"),
                headerValues = listOf("chunked", "5"),
                buffered = buf,
            )
            fail("Expected IOException for simultaneous Transfer-Encoding and Content-Length")
        } catch (_: IOException) {
            // Expected.
        }

        // Identical repeated Content-Length values are accepted per RFC 9110.
        val ok = PlainHttpTransport.buildPlainBodyStream(
            method = "GET",
            status = 200,
            headerNames = listOf("Content-Length", "Content-Length"),
            headerValues = listOf("5", "5"),
            buffered = buf,
        )
        assertNotNull(ok)
    }

    @Test
    fun androidHttpBridgeRejectsSimultaneousProxyAndPinnedIpAndInvalidTlsTarget() {
        val call = AndroidHttpBridge.createCall()
        try {
            AndroidHttpBridge.openConnection(
                call = call,
                method = "GET",
                rawUrl = "https://example.com/",
                headerNames = emptyArray(),
                headerValues = emptyArray(),
                body = ByteArray(0),
                connectTimeoutMs = 1_000,
                readTimeoutMs = 1_000,
                proxyHost = "127.0.0.1",
                proxyPort = 8080,
                pinnedIp = "93.184.216.34",
            )
            fail("Expected IOException when proxy and pinnedIp are both set")
        } catch (_: IOException) {
            // Expected fail-closed rejection.
        }

        for (badCall in listOf(
            { AndroidHttpBridge.openTlsSocket("", 443, 1_000) },
            { AndroidHttpBridge.openTlsSocket("bad host\r\n", 443, 1_000) },
            { AndroidHttpBridge.openTlsSocket("example.com", 0, 1_000) },
            { AndroidHttpBridge.openTlsSocket("example.com", 70_000, 1_000) },
        )) {
            try {
                badCall()
                fail("Expected IOException for invalid openTlsSocket host/port")
            } catch (_: IOException) {
                // Expected.
            }
        }
    }
}
