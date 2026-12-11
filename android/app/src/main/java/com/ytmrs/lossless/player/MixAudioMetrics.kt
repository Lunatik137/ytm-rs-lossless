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
internal class MixAudioMetrics(private val deck: String) : AnalyticsListener {
    override fun onAudioDecoderInitialized(eventTime: AnalyticsListener.EventTime, decoderName: String,
                                           initializedTimestampMs: Long, initializationDurationMs: Long) {
        log("decoder", eventTime, JSONObject().put("decoder", decoderName).put("initializationMs", initializationDurationMs))
    }

    override fun onAudioUnderrun(eventTime: AnalyticsListener.EventTime, bufferSize: Int,
                                 bufferSizeMs: Long, elapsedSinceLastFeedMs: Long) {
        log("underrun", eventTime, JSONObject().put("bufferBytes", bufferSize).put("bufferMs", bufferSizeMs)
            .put("elapsedSinceFeedMs", elapsedSinceLastFeedMs))
    }

    override fun onAudioPositionAdvancing(eventTime: AnalyticsListener.EventTime, playoutStartSystemTimeMs: Long) {
        log("output_advancing", eventTime, JSONObject().put("systemPlayoutStartMs", playoutStartSystemTimeMs))
    }

    private fun log(event: String, time: AnalyticsListener.EventTime, details: JSONObject) {
        details.put("event", event).put("deck", deck).put("elapsedRealtimeMs", time.realtimeMs)
            .put("positionMs", time.currentPlaybackPositionMs).put("bufferedMs", time.totalBufferedDurationMs)
        Log.d("MixAudio", details.toString())
    }
}
