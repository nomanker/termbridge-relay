package dev.termbridge.herdr.desktop

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.view.Surface
import dev.termbridge.herdr.data.AppDiagnostics
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Hardware-accelerated low-latency H.264 Annex-B decoder powered by Android
 * `MediaCodec("video/avc")` rendering directly to a `TextureView` [Surface].
 *
 * Uses a bounded single-consumer queue so decoding never blocks the Relay
 * WebSocket reader and stale P-frames never build latency on slow links.
 */
class H264TextureDecoder(
    private val onFirstFrameRendered: () -> Unit,
    private val onNeedKeyframe: () -> Unit,
) {
    private data class EncodedFrame(
        val isKey: Boolean,
        val ptsUs: Long,
        val annexB: ByteArray,
    )

    private val queue = ArrayBlockingQueue<EncodedFrame>(12)
    private val stopped = AtomicBoolean(false)
    private val codecLock = Any()

    @Volatile private var surface: Surface? = null
    @Volatile private var width: Int = 0
    @Volatile private var height: Int = 0
    @Volatile private var codec: MediaCodec? = null
    @Volatile private var awaitingKeyframe: Boolean = true
    @Volatile private var renderedAnyFrame: Boolean = false
    private var workerThread: Thread? = null

    fun start() {
        if (workerThread != null) return
        stopped.set(false)
        workerThread = Thread({ decodeLoop() }, "H264DesktopDecoder").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
    }

    fun attachSurface(newSurface: Surface) {
        synchronized(codecLock) {
            surface = newSurface
            if (width > 0 && height > 0) {
                reconfigureLocked(width, height, newSurface)
            }
        }
    }

    fun detachSurface() {
        synchronized(codecLock) {
            releaseCodecLocked()
            surface = null
        }
    }

    fun configureSize(newWidth: Int, newHeight: Int) {
        if (newWidth <= 0 || newHeight <= 0) return
        synchronized(codecLock) {
            val changed = newWidth != width || newHeight != height
            width = newWidth
            height = newHeight
            val s = surface
            if (s != null && (changed || codec == null)) {
                reconfigureLocked(newWidth, newHeight, s)
            }
        }
    }

    fun submitFrame(isKey: Boolean, tsMs: Long, annexB: ByteArray) {
        if (stopped.get() || annexB.isEmpty()) return
        val frame = EncodedFrame(isKey = isKey, ptsUs = tsMs * 1000L, annexB = annexB)
        if (!queue.offer(frame)) {
            if (isKey) {
                // Drop queued stale frames so the fresh IDR keyframe decodes immediately
                queue.clear()
                queue.offer(frame)
            } else {
                // Queue full on slow decode -> drop and request a fresh keyframe
                awaitingKeyframe = true
                queue.clear()
                onNeedKeyframe()
            }
        }
    }

    fun close() {
        if (!stopped.compareAndSet(false, true)) return
        queue.clear()
        workerThread?.interrupt()
        workerThread = null
        synchronized(codecLock) {
            releaseCodecLocked()
            surface = null
        }
    }

    private fun reconfigureLocked(w: Int, h: Int, targetSurface: Surface) {
        releaseCodecLocked()
        queue.clear()
        awaitingKeyframe = true
        try {
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h).apply {
                setInteger(MediaFormat.KEY_PRIORITY, 0)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                }
            }
            val dec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            dec.configure(format, targetSurface, null, 0)
            dec.start()
            codec = dec
            AppDiagnostics.info("H264", "MediaCodec configured ${w}x${h}")
            onNeedKeyframe()
        } catch (e: Exception) {
            AppDiagnostics.error("H264", "MediaCodec configure failed (${w}x${h})", e)
            codec = null
        }
    }

    private fun releaseCodecLocked() {
        val c = codec ?: return
        codec = null
        runCatching { c.stop() }
        runCatching { c.release() }
    }

    private fun decodeLoop() {
        val bufferInfo = MediaCodec.BufferInfo()
        while (!stopped.get()) {
            val frame = try {
                queue.poll(40L, TimeUnit.MILLISECONDS)
            } catch (_: InterruptedException) {
                break
            }

            synchronized(codecLock) {
                val dec = codec ?: return@synchronized
                try {
                    if (frame != null) {
                        if (awaitingKeyframe && !frame.isKey) {
                            return@synchronized
                        }
                        if (frame.isKey) {
                            awaitingKeyframe = false
                        }
                        val inIdx = dec.dequeueInputBuffer(15_000L)
                        if (inIdx >= 0) {
                            val inBuf = dec.getInputBuffer(inIdx)
                            if (inBuf != null) {
                                inBuf.clear()
                                if (frame.annexB.size <= inBuf.capacity()) {
                                    inBuf.put(frame.annexB)
                                    val flags = if (frame.isKey) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                                    dec.queueInputBuffer(inIdx, 0, frame.annexB.size, frame.ptsUs, flags)
                                } else {
                                    dec.queueInputBuffer(inIdx, 0, 0, 0L, 0)
                                    awaitingKeyframe = true
                                    onNeedKeyframe()
                                }
                            }
                        } else if (frame.isKey) {
                            // Re-queue keyframe if input buffer wasn't ready yet
                            awaitingKeyframe = true
                            onNeedKeyframe()
                        }
                    }

                    // Drain all decoded output buffers immediately to Surface for lowest latency
                    while (true) {
                        val outIdx = dec.dequeueOutputBuffer(bufferInfo, 0L)
                        when {
                            outIdx >= 0 -> {
                                dec.releaseOutputBuffer(outIdx, true)
                                if (!renderedAnyFrame) {
                                    renderedAnyFrame = true
                                    onFirstFrameRendered()
                                }
                            }
                            outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                                // Decoder picked up SPS/PPS resolution automatically
                            }
                            else -> break
                        }
                    }
                } catch (e: Exception) {
                    AppDiagnostics.warn("H264", "decode error, resetting codec: ${e.message}")
                    val s = surface
                    if (s != null && width > 0 && height > 0) {
                        reconfigureLocked(width, height, s)
                    }
                }
            }
        }
    }
}
