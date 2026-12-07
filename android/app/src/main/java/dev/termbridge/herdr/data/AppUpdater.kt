package dev.termbridge.herdr.data

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import dev.termbridge.herdr.BuildConfig
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.TimeUnit

data class AndroidReleaseInfo(
    val version: String,
    val tagName: String,
    val downloadUrl: String,
    val assetName: String,
    val sizeBytes: Long,
)

sealed class AndroidUpdateState {
    data object Idle : AndroidUpdateState()
    data object Checking : AndroidUpdateState()
    data object UpToDate : AndroidUpdateState()
    data class Available(val info: AndroidReleaseInfo) : AndroidUpdateState()
    data class Downloading(val info: AndroidReleaseInfo, val progress: Float?) : AndroidUpdateState()
    data class Error(val message: String) : AndroidUpdateState()
}

object AppUpdater {
    private const val LATEST_RELEASE_API =
        "https://api.github.com/repos/nomanker/termbridge-relay/releases/latest"

    private val client = OkHttpClient.Builder()
        .connectTimeout(12, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()

    fun checkLatestRelease(): AndroidReleaseInfo? {
        val req = Request.Builder()
            .url(LATEST_RELEASE_API)
            .header("Accept", "application/vnd.github+json")
            .header("User-Agent", "TermBridgeHerdr-Android/${BuildConfig.VERSION_NAME}")
            .build()

        client.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) {
                throw IllegalStateException("GitHub 接口返回 HTTP ${resp.code}")
            }
            val body = resp.body.string()
            val json = JSONObject(body)
            val tagName = json.optString("tag_name").trim()
            if (tagName.isEmpty()) throw IllegalStateException("未找到有效 Release 标签")

            val remoteVersion = tagName.removePrefix("v").removePrefix("V")
            if (!isNewerVersion(remote = remoteVersion, current = BuildConfig.VERSION_NAME)) {
                return null
            }

            val assets = json.optJSONArray("assets")
                ?: throw IllegalStateException("Release $tagName 暂无附件")

            var chosen: JSONObject? = null
            for (i in 0 until assets.length()) {
                val item = assets.optJSONObject(i) ?: continue
                val name = item.optString("name")
                if (name == "TermBridge-Herdr-android.apk") {
                    chosen = item
                    break
                }
                if (chosen == null && name.endsWith(".apk", ignoreCase = true)) {
                    chosen = item
                }
            }

            val asset = chosen
                ?: throw IllegalStateException("Release $tagName 暂未构建完 APK，请 1 分钟后再试")
            val downloadUrl = asset.optString("browser_download_url")
            if (downloadUrl.isBlank()) throw IllegalStateException("APK 下载地址为空")

            return AndroidReleaseInfo(
                version = remoteVersion,
                tagName = tagName,
                downloadUrl = downloadUrl,
                assetName = asset.optString("name"),
                sizeBytes = asset.optLong("size", -1L),
            )
        }
    }

    fun downloadApk(
        context: Context,
        info: AndroidReleaseInfo,
        onProgress: (Float?) -> Unit,
    ): File {
        val dir = File(context.cacheDir, "updates").apply { mkdirs() }
        val target = File(dir, "termbridge-herdr-update.apk")
        val tmp = File(dir, "termbridge-herdr-update.apk.part")
        if (tmp.exists()) tmp.delete()

        val req = Request.Builder()
            .url(info.downloadUrl)
            .header("User-Agent", "TermBridgeHerdr-Android/${BuildConfig.VERSION_NAME}")
            .build()

        client.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) {
                throw IllegalStateException("下载 APK 失败 (HTTP ${resp.code})")
            }
            val body = resp.body
            val total = body.contentLength().takeIf { it > 0 } ?: info.sizeBytes
            var downloaded = 0L
            body.byteStream().use { input ->
                FileOutputStream(tmp).use { output ->
                    val buf = ByteArray(32 * 1024)
                    while (true) {
                        val read = input.read(buf)
                        if (read < 0) break
                        output.write(buf, 0, read)
                        downloaded += read
                        val progress = if (total > 0) (downloaded.toFloat() / total.toFloat()).coerceIn(0f, 1f) else null
                        onProgress(progress)
                    }
                    output.flush()
                }
            }
        }

        if (target.exists()) target.delete()
        if (!tmp.renameTo(target)) {
            tmp.copyTo(target, overwrite = true)
            tmp.delete()
        }
        return target
    }

    /**
     * Launches the Android system package installer for the downloaded APK.
     * Returns `false` if the user first needs to grant "Install unknown apps"
     * permission (and opens that exact settings page for them).
     */
    fun launchInstall(context: Context, apkFile: File): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
        ) {
            val settingsIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}"),
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(settingsIntent)
            return false
        }

        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            apkFile,
        )
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(installIntent)
        return true
    }

    internal fun isNewerVersion(remote: String, current: String): Boolean {
        val rParts = remote.split('.').map { it.toIntOrNull() ?: 0 }
        val cParts = current.split('.').map { it.toIntOrNull() ?: 0 }
        val count = maxOf(rParts.size, cParts.size)
        for (i in 0 until count) {
            val rv = rParts.getOrElse(i) { 0 }
            val cv = cParts.getOrElse(i) { 0 }
            if (rv != cv) return rv > cv
        }
        return false
    }
}
