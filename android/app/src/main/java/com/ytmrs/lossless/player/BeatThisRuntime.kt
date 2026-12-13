package com.ytmrs.lossless.player

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.app.ActivityManager
import android.content.Context
import android.os.Debug
import android.os.SystemClock
import android.util.AtomicFile
import android.util.Log
import com.ytmrs.lossless.BuildConfig
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlin.coroutines.resume
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** CPU analysis worker. The player and decoder never run ONNX inference on their own threads. */
internal class BeatThisRuntime(
    private val context: Context,
    private val isAudioCritical: () -> Boolean = { false }
) {
    @Serializable
    data class Grid(
        val beats: List<Float>,
        val downbeats: List<Float>,
        val beatProbs: List<Float> = emptyList(),
        val downbeatProbs: List<Float> = emptyList(),
        val rawDownbeatProbs: List<Float> = emptyList()
    )

    data class Diagnostics(
        val modelLoadWallMs: Long = 0L,
        val modelLoadCpuMs: Long = 0L,
        val modelLoadNativeHeapKb: Long = 0L,
        val lastInferenceWallMs: Long = 0L,
        val lastInferenceCpuMs: Long = 0L,
        val lastInferenceNativeHeapKb: Long = 0L,
        val cacheHits: Int = 0,
        val inferenceCount: Int = 0,
        val fallbacks: Int = 0
    )

    private data class Models(val mel: OrtSession, val tracker: OrtSession)

    private val executor = Executors.newSingleThreadExecutor { task ->
        Thread({
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_BACKGROUND)
            task.run()
        }, "BeatThis analysis")
    }
    @Volatile private var loaded: Models? = null
    @Volatile private var retryAfterMs = 0L
    @Volatile var diagnostics: Diagnostics = Diagnostics()
        private set
    private val modelDirectory = File(context.filesDir, "beat-this")
    private val analysisCache = File(context.cacheDir, "beat-this-v2")
    private val memory = context.getSystemService(ActivityManager::class.java)

    fun isAvailable(): Boolean = !memory.isLowRamDevice && memory.memoryClass >= 192 &&
        MODEL_HASHES.keys.all { name ->
            File(modelDirectory, name).isFile ||
                runCatching { context.assets.open("beat-this/$name").close() }.isSuccess
        }

    private fun yieldDuringAudioCritical(maxWaitMs: Long, isActive: () -> Boolean): Boolean {
        if (!isAudioCritical()) return true
        val deadline = SystemClock.elapsedRealtime() + maxWaitMs
        while (isAudioCritical() && isActive()) {
            if (SystemClock.elapsedRealtime() >= deadline) return false
            try {
                Thread.sleep(50L)
            } catch (_: InterruptedException) {
                return false
            }
        }
        return isActive()
    }

    suspend fun analyze(pcm: FloatArray, count: Int, rate: Int): Grid? = suspendCancellableCoroutine { continuation ->
        val guard = Any()
        var activeRun: OrtSession.RunOptions? = null
        continuation.invokeOnCancellation {
            synchronized(guard) { activeRun?.let { runCatching { it.setTerminate(true) } } }
        }
        executor.execute {
            if (!continuation.isActive) return@execute
            val start = SystemClock.elapsedRealtime()
            val cpu = Debug.threadCpuTimeNanos()
            try {
                val input = resampleMono(pcm, count, rate)
                if (!continuation.isActive) return@execute
                val cache = File(analysisCache, cacheName(input))
                if (cache.isFile) {
                    val hit = runCatching { Json.decodeFromString<Grid>(AtomicFile(cache).readFully().decodeToString()) }.getOrNull()
                    if (hit != null) {
                        diagnostics = diagnostics.copy(cacheHits = diagnostics.cacheHits + 1)
                        metric("cache_hit", start, cpu, hit)
                        continuation.resume(hit)
                        return@execute
                    }
                }
                val available = ActivityManager.MemoryInfo().also(memory::getMemoryInfo)
                if (available.lowMemory || SystemClock.elapsedRealtime() < retryAfterMs) {
                    diagnostics = diagnostics.copy(fallbacks = diagnostics.fallbacks + 1)
                    if (BuildConfig.DEBUG) Log.d("BeatThis", "event=fallback reason=${if (available.lowMemory) "low_memory" else "cooldown"}")
                    continuation.resume(null)
                    return@execute
                }
                if (!yieldDuringAudioCritical(3000L) { continuation.isActive }) {
                    diagnostics = diagnostics.copy(fallbacks = diagnostics.fallbacks + 1)
                    if (BuildConfig.DEBUG) Log.d("BeatThis", "event=fallback reason=${if (continuation.isActive) "audio_critical_busy" else "cancelled"}")
                    if (continuation.isActive) continuation.resume(null)
                    return@execute
                }
                val models = loaded ?: openModels()?.also { loaded = it }
                if (models == null) {
                    diagnostics = diagnostics.copy(fallbacks = diagnostics.fallbacks + 1)
                    if (BuildConfig.DEBUG) Log.d("BeatThis", "event=fallback reason=models_unavailable")
                    continuation.resume(null)
                    return@execute
                }
                if (!yieldDuringAudioCritical(3000L) { continuation.isActive }) {
                    diagnostics = diagnostics.copy(fallbacks = diagnostics.fallbacks + 1)
                    if (continuation.isActive) continuation.resume(null)
                    return@execute
                }
                val heapBefore = Debug.getNativeHeapAllocatedSize()
                val inferStart = SystemClock.elapsedRealtime()
                val inferCpu = Debug.threadCpuTimeNanos()
                val preempted = java.util.concurrent.atomic.AtomicBoolean(false)
                val grid = OrtSession.RunOptions().use { options ->
                    synchronized(guard) {
                        if (!continuation.isActive) return@execute
                        activeRun = options
                    }
                    val monitorStop = java.util.concurrent.atomic.AtomicBoolean(false)
                    val monitor = Thread({
                        while (!monitorStop.get()) {
                            if (!continuation.isActive || isAudioCritical()) {
                                if (isAudioCritical()) preempted.set(true)
                                runCatching { options.setTerminate(true) }
                                break
                            }
                            try { Thread.sleep(80L) } catch (_: InterruptedException) { break }
                        }
                    }, "BeatThisWatchdog").apply { isDaemon = true; start() }
                    try {
                        infer(models, input, options)
                    } finally {
                        monitorStop.set(true)
                        monitor.interrupt()
                        synchronized(guard) { activeRun = null }
                    }
                }
                if (preempted.get()) {
                    retryAfterMs = SystemClock.elapsedRealtime() + 1_500L
                    diagnostics = diagnostics.copy(fallbacks = diagnostics.fallbacks + 1)
                    if (BuildConfig.DEBUG) Log.d("BeatThis", "event=fallback reason=audio_critical_preempt")
                    if (continuation.isActive) continuation.resume(null)
                    return@execute
                }
                if (!continuation.isActive) {
                    if (BuildConfig.DEBUG) Log.d("BeatThis", "event=cancelled elapsedMs=${SystemClock.elapsedRealtime() - start}")
                    return@execute
                }
                val inferWall = SystemClock.elapsedRealtime() - inferStart
                val inferCpuMs = (Debug.threadCpuTimeNanos() - inferCpu) / 1_000_000
                val heapDeltaKb = ((Debug.getNativeHeapAllocatedSize() - heapBefore) / 1024L).coerceAtLeast(0L)
                diagnostics = diagnostics.copy(
                    lastInferenceWallMs = inferWall,
                    lastInferenceCpuMs = inferCpuMs,
                    lastInferenceNativeHeapKb = heapDeltaKb,
                    inferenceCount = diagnostics.inferenceCount + 1
                )
                runCatching {
                    analysisCache.mkdirs()
                    val atomic = AtomicFile(cache)
                    val output = atomic.startWrite()
                    try {
                        output.write(Json.encodeToString(Grid.serializer(), grid).encodeToByteArray())
                        atomic.finishWrite(output)
                    } catch (ex: Exception) {
                        atomic.failWrite(output)
                        throw ex
                    }
                    analysisCache.listFiles { file -> file.extension == "json" }?.sortedByDescending(File::lastModified)
                        ?.drop(256)?.forEach(File::delete)
                }
                metric("inference", inferStart, inferCpu, grid, heapDeltaKb)
                continuation.resume(grid)
            } catch (error: Exception) {
                if (continuation.isActive) {
                    val msg = error.message.orEmpty()
                    val wasTerminated = isAudioCritical() || msg.contains("terminate", ignoreCase = true)
                    retryAfterMs = SystemClock.elapsedRealtime() + if (wasTerminated) 1_500L else 30_000L
                    diagnostics = diagnostics.copy(fallbacks = diagnostics.fallbacks + 1)
                    if (BuildConfig.DEBUG) Log.d("BeatThis", "event=fallback reason=${if (wasTerminated) "audio_critical_preempt" else error.javaClass.simpleName}")
                    continuation.resume(null)
                } else {
                    if (BuildConfig.DEBUG) Log.d("BeatThis", "event=cancelled reason=${error.javaClass.simpleName}")
                }
            } catch (error: LinkageError) {
                retryAfterMs = Long.MAX_VALUE
                diagnostics = diagnostics.copy(fallbacks = diagnostics.fallbacks + 1)
                if (continuation.isActive) continuation.resume(null)
            }
        }
    }

    private fun openModels(): Models? {
        if (!isAvailable()) return null
        val start = SystemClock.elapsedRealtime()
        val cpu = Debug.threadCpuTimeNanos()
        val heapBefore = Debug.getNativeHeapAllocatedSize()
        val melPath = verifiedModel("logmel.onnx")
        val trackerPath = verifiedModel("beat_this.onnx")
        val models = OrtSession.SessionOptions().use { opts ->
            // Pin ONNX Runtime to 1 intra/inter thread on the background worker so it never
            // spawns extra normal-priority worker threads that contend with audio playback.
            opts.setIntraOpNumThreads(1)
            opts.setInterOpNumThreads(1)
            opts.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.EXTENDED_OPT)
            opts.setMemoryPatternOptimization(false)
            opts.setCPUArenaAllocator(false)
            val env = OrtEnvironment.getEnvironment()
            val mel = env.createSession(melPath.path, opts)
            try {
                Models(mel, env.createSession(trackerPath.path, opts))
            } catch (failure: Throwable) {
                mel.close()
                throw failure
            }
        }
        val wallMs = SystemClock.elapsedRealtime() - start
        val cpuMs = (Debug.threadCpuTimeNanos() - cpu) / 1_000_000
        val heapDeltaKb = ((Debug.getNativeHeapAllocatedSize() - heapBefore) / 1024L).coerceAtLeast(0L)
        val modelBytes = melPath.length() + trackerPath.length()
        diagnostics = diagnostics.copy(
            modelLoadWallMs = wallMs,
            modelLoadCpuMs = cpuMs,
            modelLoadNativeHeapKb = heapDeltaKb
        )
        if (BuildConfig.DEBUG) {
            Log.d("BeatThis", "event=model_load elapsedMs=$wallMs workerCpuMs=$cpuMs nativeHeapDeltaKb=$heapDeltaKb modelBytes=$modelBytes")
        }
        return models
    }

    private fun verifiedModel(name: String): File {
        val file = File(modelDirectory, name)
        val allowed = MODEL_HASHES.getValue(name)
        fun sha256Hex(target: File): String {
            val digest = MessageDigest.getInstance("SHA-256")
            target.inputStream().use { input ->
                val block = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(block)
                    if (read == -1) break
                    digest.update(block, 0, read)
                }
            }
            return digest.digest().hex()
        }
        if (!file.isFile || sha256Hex(file) !in allowed) {
            modelDirectory.mkdirs()
            val atomic = AtomicFile(file)
            val output = atomic.startWrite()
            try {
                context.assets.open("beat-this/$name").use { asset -> asset.copyTo(output) }
                atomic.finishWrite(output)
            } catch (error: Exception) {
                atomic.failWrite(output)
                if (!file.isFile || sha256Hex(file) !in allowed) throw error
            }
        }
        require(sha256Hex(file) in allowed) { "Model checksum mismatch" }
        return file
    }

    @Suppress("UNCHECKED_CAST")
    private fun infer(models: Models, input: FloatArray, options: OrtSession.RunOptions): Grid {
        val env = OrtEnvironment.getEnvironment()
        val spectrogram = OnnxTensor.createTensor(env, FloatBuffer.wrap(input), longArrayOf(input.size.toLong())).use { tensor ->
            models.mel.run(mapOf("audio" to tensor), options).use { result -> result[0].value as Array<FloatArray> }
        }
        // Short analysis excerpts use one chunk with six zero frames at each edge.
        require(spectrogram.size in 1..1488 && spectrogram.all { it.size == 128 })
        val padded = FloatArray((spectrogram.size + 12) * 128)
        spectrogram.forEachIndexed { at, row -> row.copyInto(padded, (at + 6) * 128) }
        val shape = longArrayOf(1, (spectrogram.size + 12).toLong(), 128)
        return OnnxTensor.createTensor(env, FloatBuffer.wrap(padded), shape).use { tensor ->
            models.tracker.run(mapOf("spect" to tensor), options).use { result ->
                val beats = (result.get("beat").orElseThrow().value as Array<FloatArray>).single()
                val downbeats = (result.get("downbeat").orElseThrow().value as Array<FloatArray>).single()
                postprocess(beatLogits = beats.copyOfRange(6, beats.size - 6),
                    downbeatLogits = downbeats.copyOfRange(6, downbeats.size - 6))
            }
        }
    }

    private fun metric(event: String, start: Long, cpu: Long, grid: Grid, nativeHeapKb: Long = -1L) {
        if (BuildConfig.DEBUG) {
            val heapPart = if (nativeHeapKb >= 0L) " nativeHeapDeltaKb=$nativeHeapKb" else ""
            Log.d("BeatThis",
                "event=$event elapsedMs=${SystemClock.elapsedRealtime() - start} workerCpuMs=${(Debug.threadCpuTimeNanos() - cpu) / 1_000_000}$heapPart " +
                    "beats=${grid.beats.size} downbeats=${grid.downbeats.size}")
        }
    }

    private fun cacheName(input: FloatArray): String {
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update("final0|sinc-blackman-v1-22050|mel-ort|peak-v2|${MODEL_HASHES.entries.sortedBy { it.key }.joinToString(",") { "${it.key}=${it.value}" }}|".encodeToByteArray())
        val block = ByteBuffer.allocate(8192).order(ByteOrder.LITTLE_ENDIAN)
        for (sample in input) {
            if (!block.hasRemaining()) {
                digest.update(block.array())
                block.clear()
            }
            block.putFloat(sample)
        }
        digest.update(block.array(), 0, block.position())
        return digest.digest().hex() + ".json"
    }

    companion object {
        private const val SAMPLE_RATE = 22_050
        private val MODEL_HASHES = mapOf(
            "beat_this.onnx" to setOf(
                "72f91e45fbfccb9166aa66646d1337e8cec1861664cacb23156a247243c53051",
                "926847099887de0d577509824846c89797b02fb28e35fc004c3add149c465891"
            ),
            "logmel.onnx" to setOf(
                "161bf43d3c258a3f5e98c609721dca6d259b8c75404a56c4c135ddd36dcdd8ad"
            )
        )
        private val RESAMPLE_KERNELS = ConcurrentHashMap<Int, Array<FloatArray>>()
        private fun ByteArray.hex() = joinToString("") { "%02x".format(it.toInt() and 255) }
        private fun sigmoid(x: Float): Float = (1.0 / (1.0 + exp(-x.coerceIn(-40f, 40f).toDouble()))).toFloat()

        private fun kernelForRate(rate: Int): Array<FloatArray> = RESAMPLE_KERNELS.getOrPut(rate) {
            val radius = 16
            val phases = 256
            val step = rate.toDouble() / SAMPLE_RATE
            val cutoff = minOf(1.0, 1 / step) * 0.94
            Array(phases) { phase ->
                FloatArray(radius * 2) { tap ->
                    val x = tap - radius + 1 - phase.toDouble() / phases
                    val angle = PI * cutoff * x
                    val sinc = if (abs(angle) < 1e-9) cutoff else cutoff * sin(angle) / angle
                    val window = .42 + .5 * cos(PI * x / radius) + .08 * cos(2 * PI * x / radius)
                    (window * sinc).toFloat()
                }.also { weights ->
                    val sum = weights.sum()
                    for (i in weights.indices) weights[i] /= sum
                }
            }
        }

        // Band-limited downsampling for analysis. Exact-rate input bypasses resampling.
        internal fun resampleMono(pcm: FloatArray, count: Int, rate: Int): FloatArray {
            if (rate == SAMPLE_RATE) return pcm.copyOf(count)
            val radius = 16
            val phases = 256
            val step = rate.toDouble() / SAMPLE_RATE
            val kernel = kernelForRate(rate)
            return FloatArray((count / step).toInt()) { out ->
                val point = out * step
                val center = point.toInt()
                val weights = kernel[((point - center) * phases).toInt()]
                var sample = 0f
                for (tap in weights.indices) {
                    val i = center - radius + 1 + tap
                    if (i in 0 until count) sample += pcm[i] * weights[tap]
                }
                sample
            }
        }

        // CPJKU's minimal postprocessor, expressed in model frames (20 ms), plus calibrated beat-sync probabilities.
        internal fun postprocess(beatLogits: FloatArray, downbeatLogits: FloatArray): Grid {
            fun peaks(logits: FloatArray): List<Float> {
                val merged = mutableListOf<Float>()
                var mean = 0f
                var count = 0
                var lastAt = Int.MIN_VALUE
                for (at in logits.indices) {
                    if (logits[at] <= 0f || !logits[at].isFinite() ||
                        (maxOf(0, at - 3)..minOf(logits.lastIndex, at + 3)).any { logits[it] > logits[at] }) continue
                    if (count > 0 && at - lastAt > 1) {
                        merged.add(mean)
                        count = 0
                    }
                    lastAt = at
                    if (count++ == 0) mean = at.toFloat() else mean += (at - mean) / count
                }
                if (count > 0) merged.add(mean)
                return merged
            }
            val beats = peaks(beatLogits)
            val downbeatPeaks = peaks(downbeatLogits)
            val downbeats = downbeatPeaks.map { down ->
                beats.minByOrNull { abs(it - down) } ?: down
            }.distinct()
            val beatProbs = beats.map { frame ->
                val idx = frame.roundToInt().coerceIn(0, beatLogits.lastIndex)
                val lo = maxOf(0, idx - 1)
                val hi = minOf(beatLogits.lastIndex, idx + 1)
                var maxLogit = beatLogits[idx]
                for (k in lo..hi) if (beatLogits[k] > maxLogit) maxLogit = beatLogits[k]
                sigmoid(maxLogit)
            }
            val downbeatProbs = beats.map { frame ->
                val idx = frame.roundToInt().coerceIn(0, downbeatLogits.lastIndex)
                val lo = maxOf(0, idx - 1)
                val hi = minOf(downbeatLogits.lastIndex, idx + 1)
                var maxLogit = downbeatLogits[idx]
                for (k in lo..hi) if (downbeatLogits[k] > maxLogit) maxLogit = downbeatLogits[k]
                sigmoid(maxLogit)
            }
            val rawDownbeatProbs = downbeatPeaks.map { frame ->
                val idx = frame.roundToInt().coerceIn(0, downbeatLogits.lastIndex)
                sigmoid(downbeatLogits[idx])
            }
            return Grid(
                beats = beats.map { it * 20 },
                downbeats = downbeats.map { it * 20 },
                beatProbs = beatProbs,
                downbeatProbs = downbeatProbs,
                rawDownbeatProbs = rawDownbeatProbs
            )
        }
    }
}
