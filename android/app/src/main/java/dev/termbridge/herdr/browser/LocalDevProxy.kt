package dev.termbridge.herdr.browser

import java.io.Closeable
import java.io.DataInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** SOCKS5 preserves HTTP, HTTPS, WebSocket upgrades and original secure localhost origins. */
class LocalDevProxy(
    private val connect: (String, DevStreamListener) -> DevStream,
    private val onError: (String) -> Unit,
) : Closeable {
    private val server = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
    val port: Int get() = server.localPort
    private val stopped = AtomicBoolean(false)
    private val sockets = ConcurrentHashMap.newKeySet<Socket>()
    private val streams = ConcurrentHashMap.newKeySet<DevStream>()
    private val slots = Semaphore(16)
    private val workers = Executors.newCachedThreadPool { Thread(it, "dev-preview").apply { isDaemon = true } }

    init {
        workers.execute {
            while (!stopped.get()) {
                val socket = runCatching { server.accept() }.getOrNull() ?: break
                if (stopped.get() || !slots.tryAcquire()) { socket.close(); continue }
                sockets.add(socket)
                workers.execute { bridge(socket) }
            }
        }
    }

    private fun bridge(socket: Socket) {
        var stream: DevStream? = null
        try {
            socket.tcpNoDelay = true
            socket.soTimeout = 15_000
            val input = DataInputStream(socket.getInputStream())
            val output = socket.getOutputStream()
            if (input.readUnsignedByte() != 5) return
            val methods = ByteArray(input.readUnsignedByte()).also { input.readFully(it) }
            if (0.toByte() !in methods) { output.write(byteArrayOf(5, -1)); return }
            output.write(byteArrayOf(5, 0))
            if (input.readUnsignedByte() != 5 || input.readUnsignedByte() != 1 || input.readUnsignedByte() != 0) {
                reply(socket, 7); return
            }
            val host = when (input.readUnsignedByte()) {
                1 -> InetAddress.getByAddress(ByteArray(4).also { input.readFully(it) }).hostAddress
                3 -> String(ByteArray(input.readUnsignedByte()).also { input.readFully(it) }, Charsets.US_ASCII)
                4 -> InetAddress.getByAddress(ByteArray(16).also { input.readFully(it) }).hostAddress
                else -> { reply(socket, 8); return }
            }
            val target = DevUrlPolicy.target(host.orEmpty(), input.readUnsignedShort())
            if (target == null) { reply(socket, 2); return }
            val ready = CountDownLatch(1)
            val finished = CountDownLatch(1)
            val accepted = AtomicBoolean(false)
            val forwarding = AtomicBoolean(false)
            stream = connect(target, object : DevStreamListener {
                override fun opened() { accepted.set(true); ready.countDown() }
                override fun data(bytes: ByteArray) { output.write(bytes) }
                override fun eof() {
                    runCatching { socket.shutdownOutput() }
                    finished.countDown()
                }
                override fun failed(reason: String) {
                    if (!forwarding.get()) onError(reason)
                    ready.countDown()
                    finished.countDown()
                    if (forwarding.get()) runCatching { socket.close() }
                }
            })
            streams.add(stream)
            if (stopped.get()) return
            stream.start()
            if (!ready.await(20, TimeUnit.SECONDS) || !accepted.get()) {
                reply(socket, 5); return
            }
            reply(socket, 0)
            forwarding.set(true)
            socket.soTimeout = 0
            val buffer = ByteArray(64 * 1024)
            while (!stopped.get()) {
                val n = input.read(buffer)
                if (n == -1) {
                    stream.halfClose()
                    finished.await(30, TimeUnit.SECONDS)
                    break
                }
                if (!stream.send(buffer.copyOf(n))) break
            }
        } catch (_: Exception) {
            // Browser cancellation and remote EOF both close this one connection.
        } finally {
            stream?.let { streams.remove(it); it.close() }
            sockets.remove(socket)
            runCatching { socket.close() }
            slots.release()
        }
    }

    private fun reply(socket: Socket, result: Int) {
        socket.getOutputStream().write(byteArrayOf(5, result.toByte(), 0, 1, 0, 0, 0, 0, 0, 0))
    }

    override fun close() {
        if (!stopped.compareAndSet(false, true)) return
        server.close()
        sockets.forEach { runCatching { it.close() } }
        streams.forEach { it.close() }
        workers.shutdownNow()
    }
}
