package com.ytmrs.lossless.data

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteOrder

/** Feed decoded PCM to a mono LC-AAC encoder in bounded chunks, draining it between writes. */
internal object PodcastAac {
    fun compress(input: File, output: File, sampleAtMs: Long? = null, cancelled: () -> Boolean): Boolean {
        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        var encoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        return try {
            extractor.setDataSource(input.absolutePath)
            val index = (0 until extractor.trackCount).first {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            }
            extractor.selectTrack(index)
            if (sampleAtMs != null) extractor.seekTo(sampleAtMs * 1000L, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
            val stopAtUs = sampleAtMs?.let { extractor.sampleTime.coerceAtLeast(0) + 20000000L }
            val source = extractor.getTrackFormat(index)
            val rate = source.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            val dec = MediaCodec.createDecoderByType(requireNotNull(source.getString(MediaFormat.KEY_MIME)))
            decoder = dec
            dec.configure(source, null, null, 0)
            dec.start()
            val target = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, rate, 1).apply {
                setInteger(MediaFormat.KEY_BIT_RATE, 48000)
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            }
            val enc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            encoder = enc
            enc.configure(target, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            enc.start()
            val writer = MediaMuxer(output.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxer = writer
            val raw = MediaCodec.BufferInfo()
            val coded = MediaCodec.BufferInfo()
            var track = -1
            var frames = 0L
            var eof = false
            var complete = false
            var channels = source.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            val eos = MediaCodec.BUFFER_FLAG_END_OF_STREAM
            fun drain(wait: Long) {
                var timeout = wait
                while (!complete) {
                    val i = enc.dequeueOutputBuffer(coded, timeout)
                    timeout = 0
                    when {
                        i == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            track = writer.addTrack(enc.outputFormat)
                            writer.start()
                        }
                        i >= 0 -> {
                            if (coded.size > 0 && coded.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                                writer.writeSampleData(track, requireNotNull(enc.getOutputBuffer(i)), coded)
                            }
                            complete = coded.flags and eos != 0
                            enc.releaseOutputBuffer(i, false)
                        }
                        else -> break
                    }
                }
            }
            fun nextInput(): Int {
                repeat(500) {
                    check(!cancelled())
                    drain(0)
                    val i = enc.dequeueInputBuffer(10000)
                    if (i >= 0) return i
                }
                error("AAC timeout")
            }
            var idle = 0
            while (!cancelled()) {
                if (!eof) {
                    val i = dec.dequeueInputBuffer(5000)
                    if (i >= 0) {
                        val buf = requireNotNull(dec.getInputBuffer(i))
                        buf.clear()
                        val n = if (stopAtUs != null && extractor.sampleTime >= stopAtUs) -1 else extractor.readSampleData(buf, 0)
                        eof = n < 0
                        dec.queueInputBuffer(i, 0, n.coerceAtLeast(0), extractor.sampleTime.coerceAtLeast(0), if (eof) eos else 0)
                        if (!eof) extractor.advance()
                    }
                }
                val i = dec.dequeueOutputBuffer(raw, 10000)
                if (i == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val format = dec.outputFormat
                    channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                    check(channels in 1..8 && rate == format.getInteger(MediaFormat.KEY_SAMPLE_RATE))
                    check(!format.containsKey(MediaFormat.KEY_PCM_ENCODING) ||
                        format.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_16BIT)
                }
                if (i < 0) { check(++idle < 500); continue }
                idle = 0
                if (raw.size > 0) {
                    val pcm = requireNotNull(dec.getOutputBuffer(i)).order(ByteOrder.nativeOrder())
                    pcm.position(raw.offset)
                    pcm.limit(raw.offset + raw.size)
                    while (pcm.remaining() >= channels * 2) {
                        val slot = nextInput()
                        val dst = requireNotNull(enc.getInputBuffer(slot)).order(ByteOrder.nativeOrder())
                        dst.clear()
                        val count = minOf(pcm.remaining() / (channels * 2), dst.remaining() / 2)
                        check(count > 0)
                        repeat(count) {
                            var sample = 0
                            repeat(channels) { sample += pcm.short.toInt() }
                            dst.putShort((sample / channels).toShort())
                        }
                        enc.queueInputBuffer(slot, 0, count * 2, frames * 1000000 / rate, 0)
                        frames += count
                    }
                }
                dec.releaseOutputBuffer(i, false)
                if (raw.flags and eos != 0) break
            }
            check(!cancelled() && frames > 0)
            enc.queueInputBuffer(nextInput(), 0, 0, frames * 1000000 / rate, eos)
            idle = 0
            while (!complete) { check(++idle < 500 && !cancelled()); drain(10000) }
            writer.stop()
            output.length() > 1024L && (sampleAtMs != null || output.length() < input.length())
        } catch (_: Exception) {
            false
        } finally {
            runCatching { decoder?.release() }
            runCatching { encoder?.release() }
            runCatching { muxer?.release() }
            extractor.release()
        }
    }
}
