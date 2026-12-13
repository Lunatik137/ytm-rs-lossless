package com.ytmrs.lossless.update

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import com.ytmrs.lossless.BuildConfig
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.BufferedInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.security.MessageDigest

data class ReleaseInfo(
    val version: String,
    val tagName: String,
    val releaseNotes: String,
    val htmlUrl: String,
    val apkName: String,
    val apkUrl: String,
    val apkSizeBytes: Long,
    val expectedSha256: String?,
    val sha256SumsUrl: String?
)

sealed interface AppUpdateState {
    data object Idle : AppUpdateState
    data object Checking : AppUpdateState
    data class UpToDate(val checkedAtMs: Long) : AppUpdateState
    data class Available(val release: ReleaseInfo, val dismissed: Boolean = false) : AppUpdateState
    data class Downloading(val release: ReleaseInfo, val percent: Int) : AppUpdateState
    data class Verifying(val release: ReleaseInfo) : AppUpdateState
    data class NeedsPermission(val release: ReleaseInfo, val apkPath: String) : AppUpdateState
    data class Installing(val release: ReleaseInfo, val awaitingSystemConfirm: Boolean = false) : AppUpdateState
    data class Error(val message: String, val release: ReleaseInfo? = null) : AppUpdateState
}

object AppUpdater {
    const val GITHUB_RELEASES_API = "https://api.github.com/repos/Lunatik137/ytm-rs-lossless/releases?per_page=20"
    const val AUTO_CHECK_INTERVAL_MS = 6L * 60L * 60L * 1000L

    private val json = Json { ignoreUnknownKeys = true; isLenient = true }
    private val hexChars = Regex("^[0-9a-f]{64}$")

    fun shouldAutoCheck(
        nowMs: Long,
        lastCheckMs: Long,
        enabled: Boolean,
        intervalMs: Long = AUTO_CHECK_INTERVAL_MS
    ): Boolean {
        if (!enabled) return false
        if (lastCheckMs <= 0L) return true
        return (nowMs - lastCheckMs) >= intervalMs
    }

    fun isNewerVersion(remote: String, current: String): Boolean {
        val rClean = remote.trim().removePrefix("v")
        val cClean = current.trim().removePrefix("v")
        if (rClean.isEmpty() || cClean.isEmpty()) return false
        if (rClean.contains("-nightly.")) return false
        val rNums = rClean.substringBefore('-').split('.').map { it.toLongOrNull() ?: 0L }
        val cNums = cClean.substringBefore('-').split('.').map { it.toLongOrNull() ?: 0L }
        val maxLen = maxOf(rNums.size, cNums.size)
        for (i in 0 until maxLen) {
            val rv = rNums.getOrElse(i) { 0L }
            val cv = cNums.getOrElse(i) { 0L }
            if (rv != cv) return rv > cv
        }
        return false
    }

    fun parseSha256Sums(text: String, fileName: String): String? {
        val targetBase = File(fileName).name
        for (rawLine in text.lineSequence()) {
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith('#')) continue
            val parts = line.split(Regex("\\s+"), limit = 2)
            if (parts.size < 2) continue
            val hash = parts[0].trim().lowercase()
            if (!hexChars.matches(hash)) continue
            val listed = parts[1].trim().removePrefix("*")
            if (File(listed).name == targetBase) {
                return hash
            }
        }
        return null
    }

    fun selectLatestStableRelease(
        releasesJson: String,
        currentVersion: String,
        expectedAssetPrefix: String = "Spotube-",
        expectedAssetSuffix: String = "-android.apk"
    ): ReleaseInfo? {
        val root = runCatching { json.parseToJsonElement(releasesJson) }.getOrNull() ?: return null
        val list: List<JsonObject> = when (root) {
            is JsonArray -> root.mapNotNull { it as? JsonObject }
            is JsonObject -> listOf(root)
            else -> return null
        }

        var best: ReleaseInfo? = null
        for (rel in list) {
            val isDraft = rel["draft"]?.jsonPrimitive?.booleanOrNull ?: false
            val isPre = rel["prerelease"]?.jsonPrimitive?.booleanOrNull ?: false
            if (isDraft || isPre) continue

            val tag = rel["tag_name"]?.jsonPrimitive?.content?.trim().orEmpty()
            val version = tag.removePrefix("v")
            if (!isNewerVersion(version, currentVersion)) continue

            val assets = runCatching { rel["assets"]?.jsonArray }.getOrNull() ?: continue
            val wantApkName = "$expectedAssetPrefix$version$expectedAssetSuffix"
            val apkAsset = assets.mapNotNull { it as? JsonObject }.firstOrNull {
                it["name"]?.jsonPrimitive?.content == wantApkName
            } ?: continue

            val apkUrl = apkAsset["browser_download_url"]?.jsonPrimitive?.content?.trim().orEmpty()
            if (apkUrl.isBlank()) continue
            val size = apkAsset["size"]?.jsonPrimitive?.longOrNull ?: 0L
            val rawDigest = apkAsset["digest"]?.jsonPrimitive?.content
                ?.removePrefix("sha256:")
                ?.trim()
                ?.lowercase()
                ?.takeIf { hexChars.matches(it) }

            val sumsUrl = assets.mapNotNull { it as? JsonObject }
                .firstOrNull { it["name"]?.jsonPrimitive?.content == "SHA256SUMS.txt" }
                ?.get("browser_download_url")?.jsonPrimitive?.content?.trim()
                ?.takeIf { it.isNotBlank() }

            val candidate = ReleaseInfo(
                version = version,
                tagName = tag,
                releaseNotes = rel["body"]?.jsonPrimitive?.content.orEmpty(),
                htmlUrl = rel["html_url"]?.jsonPrimitive?.content.orEmpty(),
                apkName = wantApkName,
                apkUrl = apkUrl,
                apkSizeBytes = size,
                expectedSha256 = rawDigest,
                sha256SumsUrl = sumsUrl
            )
            if (best == null || isNewerVersion(candidate.version, best.version)) {
                best = candidate
            }
        }
        return best
    }

    fun verifyApkMetadata(
        apkPackageId: String?,
        expectedPackageId: String,
        apkVersionCode: Long,
        currentVersionCode: Long,
        apkCertSha256s: Set<String>,
        installedCertSha256s: Set<String>
    ): Result<Unit> {
        if (apkPackageId.isNullOrBlank() || apkPackageId != expectedPackageId) {
            return Result.failure(
                IllegalStateException("Package ID không khớp: '${apkPackageId.orEmpty()}' != '$expectedPackageId'")
            )
        }
        if (apkVersionCode <= currentVersionCode) {
            return Result.failure(
                IllegalStateException("versionCode bản tải về ($apkVersionCode) không lớn hơn bản hiện tại ($currentVersionCode)")
            )
        }
        if (apkCertSha256s.isEmpty() || installedCertSha256s.isEmpty() || apkCertSha256s != installedCertSha256s) {
            return Result.failure(
                IllegalStateException("Chữ ký APK không khớp với ứng dụng đang cài (không thể cài đè giữ dữ liệu)")
            )
        }
        return Result.success(Unit)
    }

    fun computeSha256(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(16_384)
        BufferedInputStream(FileInputStream(file)).use { input ->
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    suspend fun fetchLatestRelease(
        http: OkHttpClient,
        feedUrl: String = GITHUB_RELEASES_API,
        currentVersion: String = BuildConfig.VERSION_NAME
    ): ReleaseInfo? {
        val req = Request.Builder()
            .url(feedUrl)
            .header("Accept", "application/vnd.github+json")
            .header("User-Agent", "Spotube-Android/${BuildConfig.VERSION_NAME}")
            .build()
        repeat(2) { attempt ->
            currentCoroutineContext().ensureActive()
            try {
                http.newCall(req).execute().use { response ->
                    if (response.isSuccessful) {
                        val body = response.body?.string()
                            ?: throw IOException("Phản hồi kiểm tra cập nhật rỗng")
                        return selectLatestStableRelease(body, currentVersion)
                    }
                    val retryable = response.code in setOf(408, 500, 502, 503, 504) &&
                        response.header("Retry-After") == null
                    if (attempt != 0 || !retryable) {
                        throw IOException("HTTP ${response.code} khi kiểm tra bản cập nhật")
                    }
                }
            } catch (e: IOException) {
                val transient = e is SocketTimeoutException || e is SocketException || e is UnknownHostException
                if (attempt != 0 || !transient) throw e
            }
            delay(750L)
        }
        error("Update feed retry ended without a response")
    }

    suspend fun resolveExpectedSha256(
        http: OkHttpClient,
        release: ReleaseInfo
    ): String {
        val apiDigest = release.expectedSha256?.takeIf { hexChars.matches(it) }
        val sumsUrl = release.sha256SumsUrl
        if (!sumsUrl.isNullOrBlank()) {
            val req = Request.Builder()
                .url(sumsUrl)
                .header("User-Agent", "Spotube-Android/${BuildConfig.VERSION_NAME}")
                .build()
            val sumsText = runCatching {
                http.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) throw IOException("HTTP ${resp.code} tải SHA256SUMS.txt")
                    resp.body?.string().orEmpty()
                }
            }
            val parsed = sumsText.getOrNull()?.let { parseSha256Sums(it, release.apkName) }
            if (parsed != null) {
                if (apiDigest != null && apiDigest != parsed) {
                    throw SecurityException("Checksum API ($apiDigest) không khớp SHA256SUMS.txt ($parsed)")
                }
                return parsed
            }
            if (apiDigest == null && sumsText.isFailure) {
                throw IOException("Không tải được SHA256SUMS.txt để xác minh APK", sumsText.exceptionOrNull())
            }
        }
        return apiDigest ?: throw SecurityException("Release không có SHA-256 hợp lệ cho ${release.apkName}")
    }

    suspend fun downloadAndVerifyFile(
        http: OkHttpClient,
        release: ReleaseInfo,
        destDir: File,
        onProgress: (Int) -> Unit,
        onCallCreated: ((Call) -> Unit)? = null
    ): File {
        if (!destDir.exists()) destDir.mkdirs()
        // Remove stale APK/part files from previous updates.
        val outFile = File(destDir, release.apkName)
        val partFile = File(destDir, "${release.apkName}.part")
        destDir.listFiles()?.forEach { f ->
            if (f != outFile && f != partFile) f.delete()
        }

        val expectedSha = resolveExpectedSha256(http, release)
        if (outFile.exists() && (release.apkSizeBytes <= 0L || outFile.length() == release.apkSizeBytes)) {
            if (computeSha256(outFile) == expectedSha) {
                onProgress(100)
                return outFile
            }
            outFile.delete()
        }

        if (partFile.exists()) partFile.delete()
        val req = Request.Builder()
            .url(release.apkUrl)
            .header("User-Agent", "Spotube-Android/${BuildConfig.VERSION_NAME}")
            .build()
        val call = http.newCall(req)
        onCallCreated?.invoke(call)

        try {
            call.execute().use { resp ->
                if (!resp.isSuccessful) {
                    throw IOException("HTTP ${resp.code} khi tải ${release.apkName}")
                }
                val body = resp.body ?: throw IOException("Tệp tải về rỗng")
                val total = if (body.contentLength() > 0L) body.contentLength() else release.apkSizeBytes
                var downloaded = 0L
                var lastPct = -1
                val buf = ByteArray(32_768)
                body.byteStream().use { input ->
                    FileOutputStream(partFile).use { output ->
                        while (true) {
                            currentCoroutineContext().ensureActive()
                            val n = input.read(buf)
                            if (n < 0) break
                            if (n > 0) {
                                output.write(buf, 0, n)
                                downloaded += n
                                if (total > 0L) {
                                    val pct = ((downloaded * 100L) / total).toInt().coerceIn(0, 100)
                                    if (pct != lastPct) {
                                        lastPct = pct
                                        onProgress(pct)
                                    }
                                }
                            }
                        }
                    }
                }
                if (release.apkSizeBytes > 0L && downloaded != release.apkSizeBytes) {
                    throw IOException("Tải thiếu dữ liệu ($downloaded / ${release.apkSizeBytes} bytes)")
                }
            }
            if (outFile.exists()) outFile.delete()
            if (!partFile.renameTo(outFile)) {
                throw IOException("Không thể lưu tệp APK đã tải")
            }
            val gotSha = computeSha256(outFile)
            if (gotSha != expectedSha) {
                outFile.delete()
                throw SecurityException("SHA-256 APK sai ($gotSha != $expectedSha)")
            }
            onProgress(100)
            return outFile
        } catch (t: Throwable) {
            partFile.delete()
            if (t is CancellationException) throw t
            throw t
        }
    }

    fun verifyDownloadedApk(context: Context, apkFile: File): Result<Unit> {
        val pm = context.packageManager
        val sigFlag = if (Build.VERSION.SDK_INT >= 28) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            @Suppress("DEPRECATION")
            PackageManager.GET_SIGNATURES
        }
        val archiveInfo = pm.getPackageArchiveInfo(apkFile.absolutePath, sigFlag)
            ?: return Result.failure(IllegalStateException("Không đọc được metadata APK đã tải"))
        val installedInfo = runCatching { pm.getPackageInfo(context.packageName, sigFlag) }.getOrElse {
            return Result.failure(IllegalStateException("Không đọc được thông tin chữ ký bản đang cài", it))
        }
        val apkVerCode = if (Build.VERSION.SDK_INT >= 28) {
            archiveInfo.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            archiveInfo.versionCode.toLong()
        }
        val installedVerCode = if (Build.VERSION.SDK_INT >= 28) {
            installedInfo.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            installedInfo.versionCode.toLong()
        }
        return verifyApkMetadata(
            apkPackageId = archiveInfo.packageName,
            expectedPackageId = context.packageName,
            apkVersionCode = apkVerCode,
            currentVersionCode = installedVerCode,
            apkCertSha256s = extractCertSha256s(archiveInfo),
            installedCertSha256s = extractCertSha256s(installedInfo)
        )
    }

    private fun extractCertSha256s(info: PackageInfo): Set<String> {
        val md = MessageDigest.getInstance("SHA-256")
        val rawSigs = if (Build.VERSION.SDK_INT >= 28) {
            val signingInfo = info.signingInfo
            if (signingInfo == null) emptyArray()
            else if (signingInfo.hasMultipleSigners()) signingInfo.apkContentsSigners
            else signingInfo.signingCertificateHistory
        } else {
            @Suppress("DEPRECATION")
            info.signatures ?: emptyArray()
        }
        return rawSigs.map { sig ->
            md.digest(sig.toByteArray()).joinToString("") { "%02x".format(it) }
        }.toSet()
    }

    fun canRequestPackageInstalls(context: Context): Boolean =
        context.packageManager.canRequestPackageInstalls()

    fun createInstallPermissionIntent(context: Context): Intent =
        Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
            data = Uri.parse("package:${context.packageName}")
        }

    fun commitPackageInstallerSession(context: Context, apkFile: File, autoInstall: Boolean): Int {
        // Validate again after any trip through Android's install-permission settings.
        verifyDownloadedApk(context, apkFile).getOrThrow()
        val installer = context.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(context.packageName)
            setSize(apkFile.length())
            if (Build.VERSION.SDK_INT >= 31 && autoInstall) {
                setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
            }
        }
        val sessionId = installer.createSession(params)
        val session = installer.openSession(sessionId)
        try {
            FileInputStream(apkFile).use { input ->
                session.openWrite("base.apk", 0, apkFile.length()).use { output ->
                    val buf = ByteArray(32_768)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        output.write(buf, 0, n)
                    }
                    session.fsync(output)
                }
            }
            val intent = Intent(context, UpdateInstallReceiver::class.java)
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
            val pendingIntent = PendingIntent.getBroadcast(context, sessionId, intent, flags)
            session.commit(pendingIntent.intentSender)
        } catch (t: Throwable) {
            runCatching { session.abandon() }
            throw t
        } finally {
            runCatching { session.close() }
        }
        return sessionId
    }
}
