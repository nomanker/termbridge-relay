package dev.termbridge.herdr.data

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileInputStream

data class SavedRemoteFile(
    val cacheFile: File,
    val fileName: String,
    val mime: String,
    val savedLocationLabel: String,
)

object FileDownloader {
    /**
     * Copies a downloaded temp file into Android's public Downloads/TermBridgeHerdr/
     * directory (so it shows up in Files / Gallery / WeChat) while keeping a
     * FileProvider-readable copy in cache for instant one-tap opening.
     */
    fun publishToDownloads(
        context: Context,
        tempFile: File,
        fileName: String,
        mime: String,
    ): SavedRemoteFile {
        val safeName = fileName.replace(Regex("""[/\\:*?"<>|]"""), "_").ifBlank { "download.bin" }
        val cacheDir = File(context.cacheDir, "downloads").apply { mkdirs() }
        val cacheCopy = File(cacheDir, safeName)
        if (tempFile.absolutePath != cacheCopy.absolutePath) {
            tempFile.copyTo(cacheCopy, overwrite = true)
            tempFile.delete()
        }

        val label = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            runCatching {
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                    put(MediaStore.Downloads.MIME_TYPE, mime)
                    put(
                        MediaStore.Downloads.RELATIVE_PATH,
                        "${Environment.DIRECTORY_DOWNLOADS}/TermBridgeHerdr",
                    )
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val resolver = context.contentResolver
                val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                if (uri != null) {
                    resolver.openOutputStream(uri)?.use { out ->
                        FileInputStream(cacheCopy).use { input ->
                            input.copyTo(out)
                        }
                    }
                    values.clear()
                    values.put(MediaStore.Downloads.IS_PENDING, 0)
                    resolver.update(uri, values, null, null)
                    "Download/TermBridgeHerdr/$safeName"
                } else {
                    "应用缓存/$safeName"
                }
            }.getOrElse { "应用缓存/$safeName" }
        } else {
            "应用缓存/$safeName"
        }

        return SavedRemoteFile(
            cacheFile = cacheCopy,
            fileName = safeName,
            mime = mime,
            savedLocationLabel = label,
        )
    }

    fun openFile(context: Context, saved: SavedRemoteFile): Boolean {
        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            saved.cacheFile,
        )
        val effectiveMime = if (saved.mime == "application/octet-stream" && isLikelyTextFile(saved.fileName)) {
            "text/plain"
        } else {
            saved.mime
        }
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, effectiveMime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return runCatching {
            context.startActivity(Intent.createChooser(intent, "打开 ${saved.fileName}").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            true
        }.getOrDefault(false)
    }

    private fun isLikelyTextFile(name: String): Boolean {
        val ext = name.substringAfterLast('.', "").lowercase()
        return ext in setOf(
            "kt", "kts", "java", "swift", "ex", "exs", "ts", "tsx", "js", "jsx",
            "py", "rb", "go", "rs", "c", "cpp", "h", "sh", "zsh", "bash",
            "md", "txt", "log", "json", "yaml", "yml", "toml", "xml", "csv", "html", "css",
        )
    }
}
