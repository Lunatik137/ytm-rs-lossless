package com.ytmrs.lossless.player

import android.util.Log
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.analytics.AnalyticsListener
import com.ytmrs.lossless.BuildConfig
import org.json.JSONObject

internal fun playbackMetric(event: String, metric: String, value: Long) {
    if (BuildConfig.DEBUG) Log.d("MixAudio", JSONObject().put("event", event).put(metric, value).toString())
}

@UnstableApi
internal class MixAudioMetrics(
    private val deck: String,
    private val slotIndex: Int = -1,
    private val tracerProvider: () -> PcmLifecycleTracer? = { null }
) : AnalyticsListener {
    override fun onAudioEnabled(eventTime: AnalyticsListener.EventTime, decoderCounters: androidx.media3.exoplayer.DecoderCounters) {
        syncCounters(decoderCounters)
        log("audio_enabled", eventTime, JSONObject())
    }

    override fun onAudioDisabled(eventTime: AnalyticsListener.EventTime, decoderCounters: androidx.media3.exoplayer.DecoderCounters) {
        syncCounters(decoderCounters)
        log("audio_disabled", eventTime, JSONObject()
            .put("renderedOut", decoderCounters.renderedOutputBufferCount)
            .put("skippedOut", decoderCounters.skippedOutputBufferCount)
            .put("dropped", decoderCounters.droppedBufferCount))
    }

    override fun onAudioDecoderInitialized(eventTime: AnalyticsListener.EventTime, decoderName: String,
                                           initializedTimestampMs: Long, initializationDurationMs: Long) {
        log("decoder", eventTime, JSONObject().put("decoder", decoderName).put("initializationMs", initializationDurationMs))
    }

    override fun onAudioInputFormatChanged(
        eventTime: AnalyticsListener.EventTime,
        format: androidx.media3.common.Format,
        decoderReuseEvaluation: androidx.media3.exoplayer.DecoderReuseEvaluation?
    ) {
        log("audio_format", eventTime, JSONObject()
            .put("rate", format.sampleRate)
            .put("ch", format.channelCount)
            .put("mime", format.sampleMimeType))
    }

    override fun onAudioSinkError(eventTime: AnalyticsListener.EventTime, audioSinkError: Exception) {
        log("audio_sink_error", eventTime, JSONObject().put("error", audioSinkError.toString()))
    }

    override fun onAudioUnderrun(eventTime: AnalyticsListener.EventTime, bufferSize: Int,
                                 bufferSizeMs: Long, elapsedSinceLastFeedMs: Long) {
        log("underrun", eventTime, JSONObject().put("bufferBytes", bufferSize).put("bufferMs", bufferSizeMs)
            .put("elapsedSinceFeedMs", elapsedSinceLastFeedMs))
    }

    override fun onAudioPositionAdvancing(eventTime: AnalyticsListener.EventTime, playoutStartSystemTimeMs: Long) {
        log("output_advancing", eventTime, JSONObject().put("systemPlayoutStartMs", playoutStartSystemTimeMs))
    }

    private fun syncCounters(counters: androidx.media3.exoplayer.DecoderCounters) {
        val tr = tracerProvider() ?: return
        if (slotIndex !in 0..1) return
        val d = tr.deck(slotIndex)
        d.decoderInputBuffers.set(counters.queuedInputBufferCount.toLong())
        d.decoderOutputBuffers.set(counters.renderedOutputBufferCount.toLong())
        d.decoderSkippedBuffers.set(counters.skippedOutputBufferCount.toLong())
        d.decoderDroppedBuffers.set(counters.droppedBufferCount.toLong())
    }

    private fun log(event: String, time: AnalyticsListener.EventTime, details: JSONObject) {
        details.put("event", event).put("deck", deck).put("elapsedRealtimeMs", time.realtimeMs)
            .put("positionMs", time.currentPlaybackPositionMs).put("bufferedMs", time.totalBufferedDurationMs)
        Log.d("MixAudio", details.toString())
    }
}
