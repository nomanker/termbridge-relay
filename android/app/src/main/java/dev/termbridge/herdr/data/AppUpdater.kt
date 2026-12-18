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
    private const val REPO_BASE = "https://github.com/nomanker/termbridge-relay"
    private const val LATEST_RELEASE_WEB = "$REPO_BASE/releases/latest"
    private const val LATEST_RELEASE_API =
        "https://api.github.com/repos/nomanker/termbridge-relay/releases/latest"
    private const val APK_ASSET_NAME = "TermBridge-Herdr-android.apk"

    private val client = OkHttpClient.Builder()
        .connectTimeout(12, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()

    private val noRedirectClient = OkHttpClient.Builder()
        .connectTimeout(12, TimeUnit.SECONDS)
        .readTimeout(15, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .build()

    fun checkLatestRelease(): AndroidReleaseInfo? {
        // Primary path: GitHub web /releases/latest 302 redirect (NOT subject to api.github.com 60/hr IP rate limit!)
        val webResult = runCatching { checkViaWebRedirect() }
        if (webResult.isSuccess) {
            return webResult.getOrThrow()
        }
        // Fallback: REST API (with friendlier 403 message if rate-limited)
        return runCatching { checkViaRestApi() }.getOrElse { apiErr ->
            throw webResult.exceptionOrNull() ?: apiErr
        }
    }

    private fun checkViaWebRedirect(): AndroidReleaseInfo? {
        val req = Request.Builder()
            .url(LATEST_RELEASE_WEB)
            .head()
            .header("User-Agent", "TermBridgeHerdr-Android/${BuildConfig.VERSION_NAME}")
            .build()

        val tagName = noRedirectClient.newCall(req).execute().use { resp ->
            val location = resp.header("Location").orEmpty()
            extractTagFromReleaseUrl(location)
        } ?: fetchTagFromWebJson()
            ?: throw IllegalStateException("未找到有效 Release 标签")

        val remoteVersion = tagName.removePrefix("v").removePrefix("V")
        if (!isNewerVersion(remote = remoteVersion, current = BuildConfig.VERSION_NAME)) {
            return null
        }

        val downloadUrl = "$REPO_BASE/releases/download/$tagName/$APK_ASSET_NAME"
        val headReq = Request.Builder()
            .url(downloadUrl)
            .head()
            .header("User-Agent", "TermBridgeHerdr-Android/${BuildConfig.VERSION_NAME}")
            .build()

        val sizeBytes = client.newCall(headReq).execute().use { resp ->
            if (resp.code == 404) {
                throw IllegalStateException("Release $tagName 暂未构建完 APK，请 1 分钟后再试")
            }
            if (!resp.isSuccessful) {
                throw IllegalStateException("检查安装包失败 (HTTP ${resp.code})")
            }
            resp.header("Content-Length")?.toLongOrNull() ?: -1L
        }

        return AndroidReleaseInfo(
            version = remoteVersion,
            tagName = tagName,
            downloadUrl = downloadUrl,
            assetName = APK_ASSET_NAME,
            sizeBytes = sizeBytes,
        )
    }

    private fun fetchTagFromWebJson(): String? {
        val req = Request.Builder()
            .url(LATEST_RELEASE_WEB)
            .header("Accept", "application/json")
            .header("User-Agent", "TermBridgeHerdr-Android/${BuildConfig.VERSION_NAME}")
            .build()

        return client.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return@use null
            extractTagFromReleaseUrl(resp.request.url.toString())
                ?: runCatching { JSONObject(resp.body.string()).optString("tag_name").trim() }
                    .getOrNull()
                    ?.takeIf { it.isNotEmpty() }
        }
    }

    private fun checkViaRestApi(): AndroidReleaseInfo? {
        val req = Request.Builder()
            .url(LATEST_RELEASE_API)
            .header("Accept", "application/vnd.github+json")
            .header("User-Agent", "TermBridgeHerdr-Android/${BuildConfig.VERSION_NAME}")
            .build()

        client.newCall(req).execute().use { resp ->
            if (resp.code == 403) {
                throw IllegalStateException("GitHub API 限流 (HTTP 403)，请稍后重试或切换网络节点")
            }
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
                if (name == APK_ASSET_NAME) {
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

    internal fun extractTagFromReleaseUrl(url: String): String? {
        val marker = "/releases/tag/"
        val idx = url.indexOf(marker)
        if (idx < 0) return null
        val tail = url.substring(idx + marker.length)
            .substringBefore('?')
            .substringBefore('#')
            .trim('/')
        return tail.takeIf { it.isNotEmpty() }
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

        val startMs = System.currentTimeMillis()
        AppDiagnostics.info("UPDATE", "downloading ${info.tagName} (${info.sizeBytes}B) from GitHub")

        val req = Request.Builder()
            .url(info.downloadUrl)
            .header("User-Agent", "TermBridgeHerdr-Android/${BuildConfig.VERSION_NAME}")
            .build()

        client.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) {
                AppDiagnostics.error("UPDATE", "download failed HTTP ${resp.code}")
                throw IllegalStateException("下载 APK 失败 (HTTP ${resp.code})")
            }
            val body = resp.body
            val total = body.contentLength().takeIf { it > 0 } ?: info.sizeBytes
            var downloaded = 0L
            var nextLogPct = 25
            body.byteStream().use { input ->
                FileOutputStream(tmp).use { output ->
                    val buf = ByteArray(32 * 1024)
                    while (true) {
                        val read = input.read(buf)
                        if (read < 0) break
                        output.write(buf, 0, read)
                        downloaded += read
                        val progress = if (total > 0) (downloaded.toFloat() / total.toFloat()).coerceIn(0f, 1f) else null
                        if (progress != null) {
                            val pct = (progress * 100).toInt()
                            if (pct >= nextLogPct) {
                                val elapsedSec = maxOf(0.1, (System.currentTimeMillis() - startMs) / 1000.0)
                                val kbps = (downloaded / 1024.0 / elapsedSec).toInt()
                                AppDiagnostics.info("UPDATE", "download ${pct}% (${downloaded / 1024}KB, ${kbps}KB/s)")
                                nextLogPct += 25
                            }
                        }
                        onProgress(progress)
                    }
                    output.flush()
                }
            }
        }
        val totalSec = maxOf(0.1, (System.currentTimeMillis() - startMs) / 1000.0)
        AppDiagnostics.info("UPDATE", "download complete (${tmp.length() / 1024}KB in ${"%.1f".format(totalSec)}s)")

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
