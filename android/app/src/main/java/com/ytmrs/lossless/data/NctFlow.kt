package com.ytmrs.lossless.data

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import org.mozilla.javascript.BaseFunction
import org.mozilla.javascript.Context as JsContext
import org.mozilla.javascript.Script
import org.mozilla.javascript.Scriptable
import org.mozilla.javascript.ScriptableObject
import java.io.File
import java.security.KeyStore
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

// Only the reviewed NCT provider runs here. Never load arbitrary repository scripts.
class NctFlow(private val app: Context) {
    private val lock = Mutex()
    private val session = AtomicFile(File(app.noBackupFilesDir, "nct-session"))
    private val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
        .connectTimeout(8, TimeUnit.SECONDS).callTimeout(15, TimeUnit.SECONDS).build()
    val connected get() = session.baseFile.isFile

    private fun key(): SecretKey {
        val alias = "spotube.nct.session"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        return store.getKey(alias, null) as? SecretKey ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            generateKey()
        }
    }

    private fun save(state: JSONObject) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        val bytes = cipher.iv + cipher.doFinal(state.toString().toByteArray())
        val stream = session.startWrite()
        try {
            stream.write(bytes)
            session.finishWrite(stream)
        } catch (e: Exception) {
            session.failWrite(stream)
            throw e
        }
    }

    private fun restore(): JSONObject {
        val bytes = session.readFully()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes, 0, 12))
        return JSONObject(String(cipher.doFinal(bytes, 12, bytes.size - 12), Charsets.UTF_8))
    }

    private val catalog by lazy {
        JSONObject(app.assets.open("builtin_store.json").bufferedReader().use { it.readText() })
            .getJSONArray("extensions")
    }

    private val cachedScript = File(app.codeCacheDir, "nct-provider/provider.js")
    @Volatile private var cachedScriptText: String? = null
    private var cachedState: JSONObject? = null

    // This cache contains code only. Never remove the account or the user's settings on upgrade.
    @Synchronized
    internal fun reconcileCache() {
        if (!cachedScript.isFile) return
        val supported = (0 until catalog.length()).any {
            val entry = catalog.getJSONObject(it)
            entry.getString("id") == AudioSourceId.NCT.key && entry.getString("version") == "1.2.0"
        }
        if (!supported || !validNctProvider(cachedScript.readBytes())) {
            cachedScriptText = null
            cachedScript.delete()
        }
    }

    @Synchronized
    private fun script(): String {
        cachedScriptText?.let { return it }
        val entries = catalog
        val item = (0 until entries.length()).map { entries.getJSONObject(it) }
            .single { it.getString("id") == AudioSourceId.NCT.key }
        check(item.getString("version") == "1.2.0")
        val file = cachedScript
        file.parentFile?.mkdirs()
        if (file.isFile) file.readBytes().takeIf(::validNctProvider)?.let {
            val loaded = String(it, Charsets.UTF_8)
            cachedScriptText = loaded
            return loaded
        }
        val url = item.getJSONObject("files").getString("main.js")
            .replace("/main/", "/976d9c30530fccbe21903e5b73853710b728b5ac/")
        val bytes = client.newCall(Request.Builder().url(url).build()).execute().use {
            check(it.isSuccessful)
            it.body!!.bytes()
        }
        check(validNctProvider(bytes))
        file.writeBytes(bytes)
        val loaded = String(bytes, Charsets.UTF_8)
        cachedScriptText = loaded
        return loaded
    }

    private fun request(args: JSONObject): String {
        val url = args.getString("url").toHttpUrl()
        require(url.isHttps && url.host in setOf("graph.nct.vn", "flow-api.nct.vn"))
        val request = Request.Builder().url(url)
        val headers = args.optJSONObject("headers")
        var contentType: String? = null
        if (headers != null) {
            for (name in headers.keys()) {
                val value = headers.getString(name)
                request.header(name, value)
                if (name.equals("Content-Type", ignoreCase = true)) {
                    contentType = value
                }
            }
        }
        if (args.has("body")) {
            val bodyText = if (args.isNull("body")) "" else args.getString("body")
            request.post(bodyText.toRequestBody(contentType?.toMediaTypeOrNull()))
        }
        val call = client.newCall(request.build())
        return call.execute().use {
            JSONObject().put("ok", it.isSuccessful).put("status", it.code)
                .put("body", it.body?.string().orEmpty()).toString()
        }
    }

    private fun run(input: JSONObject, state: JSONObject): JSONObject {
        val source = script()
        return invokeNctScript(source, input, state, ::request)
    }

    private fun loadStateLocked(): JSONObject {
        cachedState?.let { return JSONObject(it.toString()) }
        val restored = restore()
        cachedState = JSONObject(restored.toString())
        return restored
    }

    suspend fun warmUp() {
        if (!connected) return
        lock.withLock {
            runInterruptible(Dispatchers.IO) {
                val src = script()
                precompileNctScript(src)
                loadStateLocked()
            }
        }
    }

    suspend fun loginWithError(account: String, password: String): String? = lock.withLock {
        runInterruptible(Dispatchers.IO) {
            try {
                val state = JSONObject()
                val result = run(JSONObject().put("kind", "nct_page_login")
                    .put("account", account.trim()).put("pwd", password), state)
                if (!result.optBoolean("ok") || !state.has("nctflow_session_v1")) {
                    return@runInterruptible result.optString("error").takeIf { it.isNotBlank() }
                        ?: "Không thể đăng nhập. Kiểm tra kết nối và tài khoản NCT."
                }
                save(state)
                cachedState = JSONObject(state.toString())
                null
            } catch (e: Exception) {
                runCatching { android.util.Log.w("NctFlow", "login failed: ${e.javaClass.simpleName}: ${e.message}") }
                "Không thể đăng nhập (${e.javaClass.simpleName}). Kiểm tra kết nối và thử lại."
            }
        }
    }

    suspend fun login(account: String, password: String): Boolean = loginWithError(account, password) == null

    suspend fun logout() = lock.withLock {
        runInterruptible(Dispatchers.IO) {
            cachedState = null
            session.delete()
        }
    }

    internal suspend fun probeFlacFormat(rawUrl: String): FlacFormat? = runInterruptible(Dispatchers.IO) {
        val url = rawUrl.toHttpUrl()
        if (!url.isHttps || !url.host.endsWith(".nct.vn")) return@runInterruptible null
        runCatching {
            val request = Request.Builder().url(url).header("Range", "bytes=0-41").build()
            val call = client.newCall(nctMediaRequest(request))
            call.timeout().timeout(800, TimeUnit.MILLISECONDS)
            call.execute().use { response ->
                if (response.isSuccessful) flacStreamInfo(response.peekBody(42).bytes()) else null
            }
        }.getOrNull()
    }

    suspend fun resolve(track: TrackItem): ResolvedAudio? = lock.withLock {
        if (!connected) return@withLock null
        runInterruptible(Dispatchers.IO) {
            val state = loadStateLocked()
            val beforeSession = state.optString("nctflow_session_v1")
            val beforeDevice = state.optString("nctflow_device_v1")
            val stream = run(JSONObject().put("title", track.title).put("artist", track.artist)
                .put("durationMs", track.effectiveDurationSec * 1000L).put("allowLossyFallback", true), state)
            cachedState = JSONObject(state.toString())
            if (state.optString("nctflow_session_v1") != beforeSession ||
                state.optString("nctflow_device_v1") != beforeDevice
            ) {
                save(state)
            }
            val url = stream.optString("url").takeIf { it.isNotEmpty() }?.toHttpUrl() ?: return@runInterruptible null
            require(url.isHttps && url.host.endsWith(".nct.vn"))
            val flac = stream.optString("mimeType") == "audio/flac"
            ResolvedAudio(bitDepth = null, sampleRate = null, channels = null,
                url = url.toString(), codec = if (flac) "FLAC" else "MP3", lossless = flac,
                bitrateKbps = if (flac) null else if ("320" in stream.optString("source")) 320 else 128,
                sourceLabel = "NCT Flow", sourceId = AudioSourceId.NCT, streamHost = url.host,
                durationMs = stream.optLong("durationMs", track.effectiveDurationSec * 1000L))
        }
    }
}

internal fun nctPhoneLogin(raw: String): String? {
    val digits = raw.filterNot { it.isWhitespace() || it in "-()." }
    val number = when {
        digits.startsWith("+84") -> digits.drop(3)
        digits.length >= 11 && digits.startsWith("84") -> digits.drop(2)
        else -> digits
    }
    val local = if (number.length == 10) number.removePrefix("0") else number
    return if (local.length == 9 && local.all { it in '0'..'9' }) "+84$local" else null
}

internal fun nctMediaRequest(request: Request): Request {
    if (!request.url.isHttps || !request.url.host.endsWith(".nct.vn")) return request
    return request.newBuilder().header("User-Agent", "okhttp/4.12.0")
        .header("Referer", "https://www.nhaccuatui.com/").build()
}

internal fun validNctProvider(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).hex() ==
    "d0bc33ffa5b335b1451d179f5d653eb82c27191a52267374f3ff8d393b67b918"

private fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

private class CompiledNctScripts(
    val source: String,
    val bridge: Script,
    val provider: Script,
    val dispatch: Script
)

private val compiledNctCache = AtomicReference<CompiledNctScripts?>(null)
private const val NCT_DISPATCH_EXPR = "JSON.stringify({result: dispatch(JSON.parse(payload)), state: values})"

private fun getCompiledNctScripts(context: JsContext, source: String): CompiledNctScripts {
    compiledNctCache.get()?.takeIf { it.source == source }?.let { return it }
    val compiled = CompiledNctScripts(
        source = source,
        bridge = context.compileString(NCT_BRIDGE, "bridge", 1, null),
        provider = context.compileString(source, "NCT", 1, null),
        dispatch = context.compileString(NCT_DISPATCH_EXPR, "resolve", 1, null)
    )
    compiledNctCache.set(compiled)
    return compiled
}

internal fun precompileNctScript(source: String) {
    val context = JsContext.enter()
    try {
        context.optimizationLevel = -1
        context.languageVersion = JsContext.VERSION_ES6
        getCompiledNctScripts(context, source)
    } finally {
        JsContext.exit()
    }
}

internal fun invokeNctScript(source: String, input: JSONObject, state: JSONObject, http: (JSONObject) -> String): JSONObject {
    val context = JsContext.enter()
    try {
        context.optimizationLevel = -1
        context.languageVersion = JsContext.VERSION_ES6
        context.setClassShutter { false }
        val scope = context.initSafeStandardObjects()
        val host = object : BaseFunction() {
            override fun call(cx: JsContext, scope: Scriptable, self: Scriptable, args: Array<out Any?>): Any {
                val value = JsContext.toString(args[1])
                return when (args[0].toString()) {
                    "hash" -> MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).hex()
                    "mac" -> Mac.getInstance("HmacSHA256").apply {
                        init(SecretKeySpec(value.toByteArray(), "HmacSHA256"))
                    }.doFinal(JsContext.toString(args[2]).toByteArray()).hex()
                    "request" -> {
                        check(!Thread.currentThread().isInterrupted)
                        http(JSONObject(value))
                    }
                    else -> error("Unsupported NCT operation")
                }
            }
        }
        ScriptableObject.putProperty(scope, "host", host)
        ScriptableObject.putProperty(scope, "payload", input.toString())
        ScriptableObject.putProperty(scope, "store", state.toString())
        val scripts = getCompiledNctScripts(context, source)
        scripts.bridge.exec(context, scope)
        scripts.provider.exec(context, scope)
        val output = JSONObject(JsContext.toString(scripts.dispatch.exec(context, scope)))
        val values = output.getJSONObject("state")
        for (key in values.keys()) state.put(key, values.get(key))
        return output.optJSONObject("result") ?: JSONObject()
    } finally {
        JsContext.exit()
    }
}

private const val NCT_BRIDGE = """
var values = JSON.parse(store), hooks = {};
function noop() {}
function dispatch(input) { return hooks[input.kind ? 'message' : 'audio-source'](input); }
var myspoti = {
    provide: function(k,f){ hooks[k]=f; }, on:noop, log:noop, notify:noop,
    settings: {get:noop,set:noop}, status:{set:noop}, features:['audio.quality'],
    storage: {get:function(k){return values[k];},set:function(k,v){values[k]=v;},remove:function(k){delete values[k];}},
    util: {sha256:function(s){return host('hash',s);},hmacSha256:function(k,s){return host('mac',k,s);}},
    http: {
        get:function(u,o){return JSON.parse(host('request',JSON.stringify({url:u,headers:o.headers})));},
        post:function(u,b,o){return JSON.parse(host('request',JSON.stringify({url:u,body:b,headers:o.headers})));}
    }
};
"""
