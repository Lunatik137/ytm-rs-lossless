package com.ytmrs.lossless

import android.Manifest
import com.ytmrs.lossless.player.BeatThisRuntime
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.Dispatchers
import kotlinx.serialization.json.Json
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Process
import android.util.Log
import android.widget.Button
import android.widget.LinearLayout
import android.widget.Toast
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder

private const val CAPTURE_SECONDS = "captureSeconds"
private const val DEFAULT_CAPTURE_SECONDS = 40
private const val MAX_CAPTURE_SECONDS = 240

class MixCaptureActivity : Activity() {
    private val tasks = MainScope()
    private val captureSeconds by lazy {
        intent.getIntExtra(CAPTURE_SECONDS, DEFAULT_CAPTURE_SECONDS).coerceIn(1, MAX_CAPTURE_SECONDS)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (intent.getBooleanExtra("verifyBeatModel", false)) {
            tasks.launch {
                try {
                    val pcm = withContext(Dispatchers.IO) {
                        val path = File(filesDir, "beat-parity-input.f32")
                        require(path.length() in 4L..(22_050 * 16 * 4).toLong() && path.length() % 4 == 0L)
                        val raw = ByteBuffer.wrap(path.readBytes()).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
                        FloatArray(raw.remaining()).also(raw::get)
                    }
                    val runtime = BeatThisRuntime(applicationContext)
                    val grid = runtime.analyze(pcm, pcm.size, 22_050)
                    if (grid != null) withContext(Dispatchers.IO) {
                        File(filesDir, "beat-parity-android.json").writeText(Json.encodeToString(BeatThisRuntime.Grid.serializer(), grid))
                        val diag = runtime.diagnostics
                        Log.i("BeatThis", "android_parity_diag modelLoadWallMs=${diag.modelLoadWallMs} modelLoadCpuMs=${diag.modelLoadCpuMs} modelLoadHeapKb=${diag.modelLoadNativeHeapKb} inferWallMs=${diag.lastInferenceWallMs} inferCpuMs=${diag.lastInferenceCpuMs} inferHeapKb=${diag.lastInferenceNativeHeapKb}")
                    }
                    Log.i("BeatThis", "android_parity_written=${grid != null}")
                } catch (error: Exception) {
                    Log.e("BeatThis", "Android parity harness failed", error)
                } finally {
                    finish()
                }
            }
            return
        }
        val layout = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        layout.addView(Button(this).apply {
            text = "Ghi đầu ra ứng dụng trong $captureSeconds giây"
            isEnabled = Build.VERSION.SDK_INT >= 29
            setOnClickListener {
                if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                    requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1)
                } else askProjection()
            }
        })
        layout.addView(Button(this).apply {
            text = "Dừng ghi"
            setOnClickListener { stopService(Intent(this@MixCaptureActivity, MixCaptureService::class.java)) }
        })
        setContentView(layout)
    }

    override fun onDestroy() {
        tasks.cancel()
        super.onDestroy()
    }

    private fun askProjection() {
        val manager = getSystemService(MediaProjectionManager::class.java)
        val request = if (Build.VERSION.SDK_INT >= 34) {
            manager.createScreenCaptureIntent(android.media.projection.MediaProjectionConfig.createConfigForDefaultDisplay())
        } else manager.createScreenCaptureIntent()
        startActivityForResult(request, 2)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, results)
        if (requestCode == 1 && results.firstOrNull() == PackageManager.PERMISSION_GRANTED) askProjection()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != 2 || resultCode != RESULT_OK || data == null) return
        startForegroundService(Intent(this, MixCaptureService::class.java)
            .putExtra("projection", data).putExtra(CAPTURE_SECONDS, captureSeconds))
        Toast.makeText(this, "Đang ghi. Quay lại trình phát để chạy ca kiểm thử.", Toast.LENGTH_LONG).show()
        finish()
    }
}

class MixCaptureService : Service() {
    private var projection: MediaProjection? = null
    @Volatile private var running = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (running) return START_NOT_STICKY
        @Suppress("DEPRECATION")
        val data = intent?.getParcelableExtra<Intent>("projection")
        if (data == null || Build.VERSION.SDK_INT < 29) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        val notifications = getSystemService(NotificationManager::class.java)
        notifications.createNotificationChannel(NotificationChannel("mix_capture", "Mix capture", NotificationManager.IMPORTANCE_LOW))
        startForeground(870, Notification.Builder(this, "mix_capture")
            .setSmallIcon(android.R.drawable.ic_btn_speak_now).setContentTitle("Đang ghi đầu ra Music Player").build())
        val mediaProjection = getSystemService(MediaProjectionManager::class.java).getMediaProjection(Activity.RESULT_OK, data)
        if (mediaProjection == null) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        projection = mediaProjection
        projection?.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() { running = false }
        }, Handler(Looper.getMainLooper()))
        val captureSeconds = (intent?.getIntExtra(CAPTURE_SECONDS, DEFAULT_CAPTURE_SECONDS) ?: DEFAULT_CAPTURE_SECONDS)
            .coerceIn(1, MAX_CAPTURE_SECONDS)
        running = true
        Thread({
            try { record(mediaProjection, captureSeconds) }
            catch (error: Exception) { Log.e("MixCapture", "Capture failed", error) }
            finally { running = false; stopSelf(startId) }
        }, "mix-capture").start()
        return START_NOT_STICKY
    }

    private fun record(projection: MediaProjection, captureSeconds: Int) {
        if (Build.VERSION.SDK_INT < 29 ||
            checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED
        ) return
        val sampleRate = 48000
        val layout = AudioFormat.CHANNEL_IN_STEREO
        val encoding = AudioFormat.ENCODING_PCM_16BIT
        val config = AudioPlaybackCaptureConfiguration.Builder(projection)
            .addMatchingUid(Process.myUid()).addMatchingUsage(AudioAttributes.USAGE_MEDIA).build()
        val block = ByteArray(8192)
        val bufferBytes = AudioRecord.getMinBufferSize(sampleRate, layout, encoding).coerceAtLeast(block.size * 2)
        val recorder = AudioRecord.Builder().setAudioPlaybackCaptureConfig(config).setBufferSizeInBytes(bufferBytes)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(sampleRate).setChannelMask(layout).setEncoding(encoding).build()).build()
        val output = File(filesDir, "mix-capture-${System.currentTimeMillis()}.wav")
        val maxBytes = sampleRate * 4 * captureSeconds
        try {
            RandomAccessFile(output, "rw").use { file ->
                file.write(ByteArray(44))
                var size = 0
                recorder.startRecording()
                Log.i("MixCapture", "Capture started maxSeconds=$captureSeconds")
                while (running && size < maxBytes) {
                    val count = recorder.read(block, 0, minOf(block.size, maxBytes - size))
                    if (count < 0) break
                    file.write(block, 0, count)
                    size += count
                }
                val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
                header.put("RIFF".toByteArray()).putInt(size + 36).put("WAVEfmt ".toByteArray())
                    .putInt(16).putShort(1).putShort(2).putInt(sampleRate).putInt(sampleRate * 4)
                    .putShort(4).putShort(16).put("data".toByteArray()).putInt(size)
                file.seek(0)
                file.write(header.array())
                Log.i("MixCapture", "${output.name} stereoFrames=${size / 4}")
            }
        } finally {
            recorder.release()
        }
    }

    override fun onDestroy() {
        running = false
        projection?.stop()
        projection = null
        super.onDestroy()
    }
}
