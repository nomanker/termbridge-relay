package dev.termbridge.herdr.data

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.OpenableColumns
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import java.io.ByteArrayOutputStream
import kotlin.math.max
import kotlin.math.roundToInt

data class EncodedImage(
    val bytes: ByteArray,
    val mime: String,
    val displayName: String,
    val thumbnail: ImageBitmap?,
) {
    override fun equals(other: Any?): Boolean =
        other is EncodedImage &&
            mime == other.mime &&
            displayName == other.displayName &&
            bytes.contentEquals(other.bytes)

    override fun hashCode(): Int = 31 * (31 * bytes.contentHashCode() + mime.hashCode()) + displayName.hashCode()
}

object ImageEncoder {
    private const val MAX_DIMENSION = 2048
    private const val THUMB_DIMENSION = 160
    private const val MAX_RAW_PASSTHROUGH = 1_500_000 // 1.5 MB PNG/WebP/JPEG passthrough if small

    fun encode(resolver: ContentResolver, uri: Uri): EncodedImage {
        val rawBytes = resolver.openInputStream(uri)?.use { it.readBytes() }
            ?: throw IllegalStateException("无法读取所选图片")
        if (rawBytes.isEmpty()) throw IllegalStateException("图片文件为空")

        val displayName = queryDisplayName(resolver, uri) ?: "image.jpg"
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, bounds)
        val origW = bounds.outWidth
        val origH = bounds.outHeight
        if (origW <= 0 || origH <= 0) {
            throw IllegalStateException("不支持的图片格式")
        }

        // Fast sample decode for thumbnail + optional resize
        val sampleSize = computeInSampleSize(origW, origH, MAX_DIMENSION)
        val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
        val decoded = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, decodeOpts)
            ?: throw IllegalStateException("无法解码图片")

        val thumb = createThumbnail(decoded)

        val detectedMime = detectMime(rawBytes)
        val needsResize = max(origW, origH) > MAX_DIMENSION
        if (!needsResize && detectedMime != null && rawBytes.size <= MAX_RAW_PASSTHROUGH) {
            decoded.recycle()
            return EncodedImage(
                bytes = rawBytes,
                mime = detectedMime,
                displayName = displayName,
                thumbnail = thumb,
            )
        }

        val scaled = scaleDownIfNeeded(decoded, MAX_DIMENSION)
        if (scaled !== decoded) decoded.recycle()

        val out = ByteArrayOutputStream()
        val isPng = detectedMime == "image/png" && scaled.hasAlpha()
        val finalMime = if (isPng) {
            scaled.compress(Bitmap.CompressFormat.PNG, 100, out)
            "image/png"
        } else {
            scaled.compress(Bitmap.CompressFormat.JPEG, 88, out)
            "image/jpeg"
        }
        scaled.recycle()

        return EncodedImage(
            bytes = out.toByteArray(),
            mime = finalMime,
            displayName = displayName,
            thumbnail = thumb,
        )
    }

    private fun createThumbnail(source: Bitmap): ImageBitmap? = runCatching {
        val scaled = scaleDownIfNeeded(source, THUMB_DIMENSION)
        val copy = if (scaled === source) source.copy(Bitmap.Config.ARGB_8888, false) else scaled
        copy.asImageBitmap()
    }.getOrNull()

    private fun scaleDownIfNeeded(bitmap: Bitmap, maxDim: Int): Bitmap {
        val longest = max(bitmap.width, bitmap.height)
        if (longest <= maxDim) return bitmap
        val ratio = maxDim.toFloat() / longest.toFloat()
        val targetW = max(1, (bitmap.width * ratio).roundToInt())
        val targetH = max(1, (bitmap.height * ratio).roundToInt())
        return Bitmap.createScaledBitmap(bitmap, targetW, targetH, true)
    }

    private fun computeInSampleSize(width: Int, height: Int, maxDim: Int): Int {
        var sample = 1
        val longest = max(width, height)
        while (longest / (sample * 2) >= maxDim) {
            sample *= 2
        }
        return sample
    }

    private fun detectMime(bytes: ByteArray): String? = when {
        bytes.size >= 8 &&
            bytes[0] == 0x89.toByte() &&
            bytes[1] == 0x50.toByte() &&
            bytes[2] == 0x4E.toByte() &&
            bytes[3] == 0x47.toByte() -> "image/png"
        bytes.size >= 3 &&
            bytes[0] == 0xFF.toByte() &&
            bytes[1] == 0xD8.toByte() &&
            bytes[2] == 0xFF.toByte() -> "image/jpeg"
        bytes.size >= 12 &&
            bytes[0] == 'R'.code.toByte() &&
            bytes[1] == 'I'.code.toByte() &&
            bytes[2] == 'F'.code.toByte() &&
            bytes[3] == 'F'.code.toByte() &&
            bytes[8] == 'W'.code.toByte() &&
            bytes[9] == 'E'.code.toByte() &&
            bytes[10] == 'B'.code.toByte() &&
            bytes[11] == 'P'.code.toByte() -> "image/webp"
        else -> null
    }

    private fun queryDisplayName(resolver: ContentResolver, uri: Uri): String? = runCatching {
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        }
    }.getOrNull()
}
