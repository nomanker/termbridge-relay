package dev.termbridge.herdr.desktop

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Build
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Low-latency native Android AAC-LC audio decoder + AudioTrack player for
 * remote desktop audio (`MSG_AUDIO = 0x06`, 48 kHz mono/stereo @ 32 kbps).
 */
class AacAudioPlayer {
    private val queue = LinkedBlockingQueue<ByteArray>(8)
    private val running = AtomicBoolean(false)
    private var worker: Thread? = null
    @Volatile private var configuredRate = 48_000
    @Volatile private var configuredChannels = 1

    @Synchronized
    fun start(sampleRate: Int = 48_000, channels: Int = 1) {
        val rate = sampleRate.coerceIn(8_000, 96_000)
        val ch = channels.coerceIn(1, 2)
        if (running.get() && configuredRate == rate && configuredChannels == ch) {
            return
        }
        stop()
        configuredRate = rate
        configuredChannels = ch
        queue.clear()
        running.set(true)
        worker = Thread({ runLoop(rate, ch) }, "TetherAacAudio").apply {
            isDaemon = true
            start()
        }
    }

    fun submit(aacFrame: ByteArray) {
        if (!running.get() || aacFrame.isEmpty()) return
        if (!queue.offer(aacFrame)) {
            queue.poll()
            queue.offer(aacFrame)
        }
    }

    @Synchronized
    fun stop() {
        running.set(false)
        queue.clear()
        val t = worker
        worker = null
        t?.interrupt()
        if (t != null && t != Thread.currentThread()) {
            runCatching { t.join(350) }
        }
    }

    private fun runLoop(sampleRate: Int, channels: Int) {
        var codec: MediaCodec? = null
        var track: AudioTrack? = null
        try {
            val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channels).apply {
                setInteger(MediaFormat.KEY_IS_ADTS, 0)
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setByteBuffer("csd-0", ByteBuffer.wrap(buildAudioSpecificConfig(sampleRate, channels)))
            }
            codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            codec.configure(format, null, null, 0)
            codec.start()

            val channelMask = if (channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
            val minBuf = AudioTrack.getMinBufferSize(sampleRate, channelMask, AudioFormat.ENCODING_PCM_16BIT)
                .coerceAtLeast(4096)
            val audioAttrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                .build()
            val audioFmt = AudioFormat.Builder()
                .setSampleRate(sampleRate)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(channelMask)
                .build()

            val builder = AudioTrack.Builder()
                .setAudioAttributes(audioAttrs)
                .setAudioFormat(audioFmt)
                .setBufferSizeInBytes(minBuf * 2)
                .setTransferMode(AudioTrack.MODE_STREAM)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            }
            track = builder.build()
            track.play()

            val info = MediaCodec.BufferInfo()
            var ptsUs = 0L

            while (running.get()) {
                val frame = try {
                    queue.poll(40, TimeUnit.MILLISECONDS)
                } catch (_: InterruptedException) {
                    break
                } ?: continue

                val inIdx = codec.dequeueInputBuffer(10_000)
                if (inIdx >= 0) {
                    val inBuf = codec.getInputBuffer(inIdx)
                    if (inBuf != null) {
                        inBuf.clear()
                        if (frame.size <= inBuf.capacity()) {
                            inBuf.put(frame)
                            codec.queueInputBuffer(inIdx, 0, frame.size, ptsUs, 0)
                            ptsUs += 21_333L
                        } else {
                            codec.queueInputBuffer(inIdx, 0, 0, ptsUs, 0)
                        }
                    }
                }

                while (running.get()) {
                    val outIdx = codec.dequeueOutputBuffer(info, 0)
                    when {
                        outIdx >= 0 -> {
                            val outBuf = codec.getOutputBuffer(outIdx)
                            if (outBuf != null && info.size > 0) {
                                val pcm = ByteArray(info.size)
                                outBuf.position(info.offset)
                                outBuf.limit(info.offset + info.size)
                                outBuf.get(pcm)
                                track.write(pcm, 0, pcm.size)
                            }
                            codec.releaseOutputBuffer(outIdx, false)
                        }
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> continue
                        else -> break
                    }
                }
            }
        } catch (_: Throwable) {
            // Audio failure never tears down video stream
        } finally {
            runCatching {
                track?.pause()
                track?.flush()
                track?.stop()
                track?.release()
            }
            runCatching {
                codec?.stop()
                codec?.release()
            }
        }
    }

    companion object {
        private val SAMPLE_RATES = intArrayOf(
            96000, 88200, 64000, 48000, 44100, 32000,
            24000, 22050, 16000, 12000, 11025, 8000, 7350,
        )

        /**
         * Builds the 2-byte ISO 14496-3 AudioSpecificConfig for AAC-LC (objectType=2).
         * For 48 kHz mono -> 0x11 0x88; for 48 kHz stereo -> 0x11 0x90.
         */
        fun buildAudioSpecificConfig(sampleRate: Int, channels: Int): ByteArray {
            val srIdx = SAMPLE_RATES.indexOf(sampleRate).let { if (it >= 0) it else 3 }
            val chCfg = channels.coerceIn(1, 2)
            val bits = (2 shl 11) or (srIdx shl 7) or (chCfg shl 3)
            return byteArrayOf(((bits ushr 8) and 0xFF).toByte(), (bits and 0xFF).toByte())
        }
    }
}
