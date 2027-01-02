package com.ytmrs.lossless.player

import com.ytmrs.lossless.data.FlowStage
import com.ytmrs.lossless.data.TrackItem
import kotlin.math.roundToInt

internal val popStage = FlowStage(enabled=true,bass=35,presence=55,width=30,crossfeed=65,room=0)
internal val electronicStage = FlowStage(enabled=true,bass=60,width=90,crossfeed=65,room=0)
internal val acousticStage = FlowStage(enabled=true,presence=50,width=50,room=20,space=1,crossfeed=65)

internal data class SongHint(val id:String, val style:String, val reason:String, val preset:FlowStage) {
    val description: String get() = buildList {
        if (preset.bass>0) add("Siêu trầm ${preset.bass}%")
        if (preset.presence>0) add("Rõ giọng ${preset.presence}%")
        add("Độ rộng ${preset.width}%")
        if (preset.crossfeed>0) add("Trộn chéo ${preset.crossfeed}%")
        if (preset.room>0) add(listOf("Live","Hòa nhạc","Rạp")[preset.space]+" ${preset.room}%")
    }.joinToString(" · ")
}

// Accumulate observations from distinct PCM windows, never polling or decoding another stream.
internal class SongCharacter {
    private var id: String? = null
    private var last = 0L
    private var windows = 0
    private var bass = 0L
    private var treble = 0L
    private var hint: SongHint? = null
    private var pending: SongHint? = null
    private var votes = 0

    fun observe(track: TrackItem?, stamp: Long, reading: Long, beat: BeatAnalysis?): SongHint? {
        if (id != track?.id) {
            id = track?.id
            last = 0L
            windows = 0
            bass = 0L
            treble = 0L
            hint = null
            pending = null
            votes = 0
        }
        if (track == null || stamp == last || reading == 0L) return hint
        last = stamp
        bass += (reading shr 8) and 255L
        treble += reading and 255L
        windows++
        if (windows < 12 || windows%4 != 0) return hint
        val b = (bass.toDouble()/windows).roundToInt()
        val h = (treble.toDouble()/windows).roundToInt()
        val m = 100-b-h
        val version = (track.title+" "+track.album.orEmpty()).lowercase()
        val tempo = beat?.bpm?.takeIf { it.isFinite() && beat.confidence >= .6f }?.roundToInt()
        val vocal = beat?.svdVocalMean ?: beat?.vocalActivityMean ?: 0f
        fun suggest(name:String, why:String, voice:Int, width:Int, room:Int, space:Int, boost:Int=0) =
            SongHint(track.id,name,why,FlowStage(enabled=true,presence=voice,width=width,room=room,
                space=space,bass=boost,smartTone=true))
        val next = when {
            "acoustic" in version || "unplugged" in version ->
                SongHint(track.id,"Acoustic","Tên phiên bản cho biết đây là bản mộc. Đẩy nhẹ giọng và mở rộng nhạc đệm.",acousticStage)
            "live at" in version || "(live" in version || "live session" in version ->
                suggest("Live","Tên phiên bản cho biết đây là bản biểu diễn. Mở rộng hai bên và thêm tiếng dội ngắn.",28,52,30,0)
            "remix" in version || (tempo!=null && tempo>=120 && b>=40) ->
                SongHint(track.id,"Điện tử",if("remix" in version) "Bản remix. Mở rộng hai bên và giữ nhịp trống gọn."
                    else "Nhịp nhanh khoảng $tempo BPM và nhiều âm trầm. Giữ tiếng trống gọn.",electronicStage)
            b>=46 -> suggest("Trầm","Bass nổi bật. Giữ nguyên siêu trầm và nâng độ rõ của lời.",38,32,8,0)
            h>=33 -> suggest("Sáng","Dải cao nổi bật. Thêm độ ấm và hạn chế tiếng vang.",12,25,6,0,23)
            tempo!=null && tempo<=95 && vocal>.45f ->
                suggest("Ballad","Nhịp chậm khoảng $tempo BPM và giọng hát nổi bật. Giữ giọng ở giữa.",45,28,18,1)
            tempo!=null && tempo in 96..135 && vocal>.35f && b in 18..45 ->
                SongHint(track.id,"Pop","Nhịp khoảng $tempo BPM, có nền trầm và giọng nổi bật. Cân bằng lời và trống.",popStage)
            m>=50 && h<22 && b in 12..35 && vocal>.28f ->
                SongHint(track.id,"Acoustic","Trung âm và giọng hát nổi bật, dải cao nhẹ. Thử độ vang của phòng hòa nhạc.",acousticStage)
            m>=55 -> suggest("Trung âm","Giọng và giai điệu chính nằm trong dải nổi bật. Mở nhẹ hai bên.",18,35,12,1,12)
            else -> suggest("Cân bằng","Chưa có dải nào lấn át rõ rệt. Giữ màu âm gần bản gốc.",10,22,8,0)
        }
        // Require three consistent decisions to change a previously displayed style.
        votes = if (pending?.style == next.style) votes+1 else 1
        pending = next
        if (hint == null || votes>=3) hint = next
        return hint
    }
}
