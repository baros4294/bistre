package dev.bistre.bistre_app

import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import javax.net.ssl.SSLSocketFactory

/**
 * Cancellable [SSLSocketFactory] that binds every created socket to [AndroidHttpCall] and
 * supports SSRF IP pinning while preserving original-host SNI and certificate verification.
 */
internal class CancellableSslSocketFactory(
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
            throw IOException(
                "HTTP request cancelled: The call was cancelled before opening the TLS socket. " +
                    "Retry the request if it is still needed.",
            )
        }
        return socket
    }

    private fun openPinned(): Socket {
        val raw = attachOrCancel(Socket())
        try {
            raw.connect(
                InetSocketAddress(InetAddress.getByName(pinnedIp), pinnedPort),
                connectTimeoutMs,
            )
            raw.soTimeout = connectTimeoutMs
            return attachOrCancel(delegate.createSocket(raw, originalHost, pinnedPort, true))
        } catch (err: Throwable) {
            runCatching { raw.close() }
            throw err
        }
    }

    override fun createSocket(s: Socket?, host: String?, port: Int, autoClose: Boolean): Socket =
        if (pinnedIp.isNotEmpty()) {
            openPinned()
        } else {
            attachOrCancel(delegate.createSocket(s, host, port, autoClose))
        }

    override fun createSocket(host: String?, port: Int): Socket =
        if (pinnedIp.isNotEmpty()) {
            openPinned()
        } else {
            attachOrCancel(delegate.createSocket(host, port))
        }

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
        if (pinnedIp.isNotEmpty()) {
            openPinned()
        } else {
            attachOrCancel(delegate.createSocket(host, port))
        }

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
