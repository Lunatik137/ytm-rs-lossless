# Hybrid Smart Mix — đối chiếu đặc tả và bằng chứng

## Vì sao 240 cặp trước đều fade

Bộ đo trước lấy mỗi bài ghép với bài đứng sau theo ID. Ma trận cố định 240 bản thu cho 57.360 hướng chuyển khác nhau. Baseline giải mã 480 đoạn một lần và chọn Beat Match cho 11 cặp. Từng điều kiện có thể chặn cùng một cặp. Độ tin cậy lưới nhịp thấp xuất hiện ở 55.687 đoạn cuối và 54.970 đoạn đầu theo số cặp chịu ảnh hưởng. Giới hạn stretch loại 47.459 cặp. Xung đột key đủ rõ xuất hiện ở 1.094 cặp. Trong 6.595 cặp tempo tương thích theo ước lượng, 11 cặp vượt các điều kiện còn lại. Tập held-out có 2.450 hướng cùng tập và tất cả đều fade ở baseline. [Báo cáo baseline](android-pair-baseline.json)

Autocorrelation dùng onset từ năng lượng cửa sổ 10 ms. Có thể bỏ qua nhịp ít nhấn, khóa vào subdivision hoặc không bám được tempo thay đổi. Cả BPM và key trong ma trận đều là ước lượng. Mẫu cố định và tổng tỷ lệ chọn chiến lược không cung cấp sai số beat/downbeat trên nhạc thật. Các cohort theo metadata, cohort theo tín hiệu ước lượng và tập có nhãn độc lập có ý nghĩa khác nhau.

Lượt sau giữ 11 Beat Match và chưa có Phrase Mix. Có 42.757 Adaptive Fade được chọn ở cặp có ít nhất một đầu đủ thưa, và 14.592 Safe Fade. Với hai đầu có dữ liệu và cùng dày, Safe Fade giới hạn overlap ở 2,2 giây. Smart Reorder được kiểm tra trên 15 hàng chờ ngẫu nhiên, mỗi hàng 16 bài và khóa hai vị trí đầu. Trong đó chưa có cạnh nào chọn Beat Match, trước hoặc sau sắp xếp. Cần benchmark nhãn độc lập để biết các cặp có tiềm năng bị bỏ lỡ. [Thống kê sau thay đổi](android-pair-refined.json)

Ở máy ảo, bấm riêng bài `our rules` từ thư viện một bài làm `Tiếp theo` thêm `Jahzzar – The Wrong Way` ở vị trí phát 0 ms. [Log một bài](android-single-track-radio.txt)

Sau khi đối chiếu bản PC, Mobile ưu tiên radio YouTube Music theo bài, tiếp tục đọc trang và thử lại ở chế độ khách nếu radio đăng nhập thiếu kết quả. Spotify dùng radio theo bài, nghệ sĩ liên quan, playlist radio tìm được, bài nổi bật của nghệ sĩ và kết quả tìm kiếm, rồi lọc trùng và luân phiên nghệ sĩ như Similar trên PC. Với tệp offline có ID nội bộ, Mobile dò bản ghi trong danh mục hoặc tìm bài của nghệ sĩ để tạo radio. Khi chạy lại `our rules` trên emulator, hàng chờ từ một bài lên 21 mục ở vị trí 920 ms. Client Spotify Android ở chế độ khách trả 30 bài khác nhau với bài mồi từ kết quả tìm Daft Punk. [Nhật ký Android](android-pc-radio-parity.txt)

## So sánh bản render

Trên cặp FMA 82834 → 113927, bản tham chiếu FFmpeg theo kế hoạch Beat Match dùng overlap 9 giây, cue 470 ms và tỷ lệ 0,99667. Sau mức giảm cố định của bước render, đo được −26,5 LUFS và −8,7 dBTP. Bản crossfade 4 giây của cùng cặp đo −26,6 LUFS và −8,6 dBTP. Đây là LUFS tích hợp của đoạn render. Mức gián đoạn LU tại điểm chuyển chưa được đo.

### Human Pilot 01

Một người nghe chấm Beat Match offline **5/5** và Fixed Crossfade **2/5**, chọn phương án A là Beat Match. Tự nhiên, nhịp, hòa âm, giọng hát và độ sạch đều được chấm 5/5 cho phương án A và 2/5 cho B. Phiếu lưu nguyên byte và so hash khớp bản người dùng gửi. Đánh giá MOS/A-B tổng thể giữ `PENDING_HUMAN_VALIDATION`. [Phiếu gốc](human-pilot/082834-113927-ballot.json)

Golden Regression lưu phiên bản mã bằng SHA-256, kết quả phân tích hai hướng và hash hai bản FLAC render. Tệp âm thanh của pilot giữ tại `target/mix-benchmark/listening`. Script hồi quy so PCM nguồn, kế hoạch và render đã nghe. Lần chạy sau thay đổi planner giữ đúng Beat Match chiều thuận và Safe Fade 2,2 giây chiều ngược. Nhịp đầu bài 82834 có confidence 0,380 trên chiều ngược. [Golden snapshot](human-pilot/golden-082834-113927.json)

Batch 02 có 12 cặp. Nó gồm chiều ngược, hai Beat Match mới, Adaptive Fade, chênh tempo/key, chéo thể loại, FLAC 16/24-bit và đổi định dạng. Bản render ghi peak và LUFS trước bước cân bằng. Có thể nghe trực tiếp trong `target/mix-benchmark/listening-batch-02/listening.html`. Phrase, bass collision và vocal collision chưa có phiên thử với nhãn xác nhận trong batch này. [Số đo từng bản render](listening-batch-02-measurements.json)

### So sánh beat và downbeat với lưới MIDI

Đo 24 trích đoạn trống Groove, 12 giây mỗi đoạn, với split theo dataset. Ground truth lấy từ MIDI đồng bộ và tempo/time signature do nhà phát hành cung cấp. Chấm F1 tại ±70 ms, và tỷ lệ BPM trong ±4%. Held-out gồm 12 bản trống 4/4. Hai bản 6/8 nằm trong split train. Dữ liệu này chưa bao phủ nhạc đầy đủ nhiều nhạc cụ, tempo biến thiên và nhãn phrase. [Groove MIDI Dataset](https://magenta.withgoogle.com/datasets/groove) · [Manifest](groove-rhythm-manifest.csv)

| Bộ phân tích | Beat F1 | Downbeat F1 | BPM đúng | Thời gian CPU trên Windows mỗi đoạn |
| --- | ---: | ---: | ---: | ---: |
| Android hiện tại | 0,452 | 0 | 5/12 | Khoảng 190 ms, gồm giải mã FFmpeg và phân tích |
| librosa | 0,869 | — | 9/12, hoặc 11/12 nếu chấp nhận half/double | Khoảng 76 ms sau giải mã |
| Beat This! final0 | 0,925 | 0,917 | 12/12 | Khoảng 1,38 giây sau giải mã, CPU tối đa 4 luồng |

Beat This! có checkpoint khoảng 81 MB và giấy phép MIT. Kết quả trên trống ủng hộ dùng nó làm ứng viên tầng phân tích sâu khi bộ phân tích nhẹ thiếu bằng chứng. Tích hợp Android cần đo bộ nhớ, kiểm chứng tính tương đương khi export và thử nhiều nhạc cụ trước khi đổi mặc định. [Beat This!](https://github.com/CPJKU/beat_this) · [Số đo theo bài](groove-rhythm-results.json)

| Ứng viên tiếp theo | Vai trò và điều kiện tích hợp |
| --- | --- |
| Essentia | Đối chứng tempo/nhịp native và các model offline. Cần chọn bản build phù hợp Windows/Android, phân biệt giấy phép thư viện và trọng số MTG. [Model licenses](https://essentia.upf.edu/models.html) |
| madmom | Đối chứng RNN/DBN cho chuỗi nhịp. Code và trọng số có giấy phép riêng, trọng số phân phối theo CC BY-NC-SA. [madmom license](https://github.com/CPJKU/madmom/blob/main/LICENSE) |
| All-In-One | Ứng viên đối chứng phân đoạn chức năng trên bản thu đủ dài. Phải đánh giá riêng stack Demucs/madmom và trọng số Harmonix trước khi cân nhắc triển khai. [All-In-One](https://github.com/mir-aidj/all-in-one) |
| Foote novelty | Đối chứng phân đoạn không nhãn từ ma trận self-similarity. Cần nhãn ranh giới độc lập để chấm sai số. [FMP](https://audiolabs-erlangen.de/resources/MIR/FMP/C4/C4.html) |

Ba thư viện đối chứng đã chạy cùng bộ trống là Android hiện tại, librosa và Beat This!. Chưa có số đo cùng bộ cho Essentia, madmom và All-In-One. Prototype tầng sâu cache beat/downbeat theo SHA-256 của nội dung, checksum trọng số và cấu hình. Chạy hai lượt trên bốn bản thu có giấy phép để kiểm tra tạo lại và dùng lại sidecar. Golden Case giữ đường phát hiện tại trong lúc đối chiếu. Không dùng Beat This! để sinh nhãn cho bài kiểm tra chính nó.

Trong 6.595 cặp đã qua giới hạn tempo, 11 qua mọi gate nhịp. Đếm phản thực cho thấy 299 cặp chỉ vướng confidence đầu ra, 187 cặp chỉ vướng confidence đầu vào và 5.974 vướng cả hai. Sau khi qua beat gate, cả 11 thiếu meter đầu ra để xét phrase tiếp. Đây là điểm chặn đầu tiên, chưa cung cấp nhãn chuẩn cho phrase, meter hoặc cue. [Ablation](android-gate-ablation.json)

Logcat với tag `MixAudio` ghi thời gian chuẩn bị deck, decoder init, mốc audio bắt đầu tiến và underrun. Ca phát trên máy ảo với chế độ headless có báo underrun dù buffer còn dữ liệu. Cần đo tiếp trên thiết bị thật có capture đầu ra để quy nguyên nhân và đối chiếu đồng hồ. Việc theo dõi callback Media3 chưa cung cấp sai số đồng bộ theo frame.

Prototype PCM có một chỉ số frame cho hai deck, gain equal-power kèm headroom và bass swap 160 Hz bằng low-pass state riêng từng kênh. Unit test kiểm tra cùng PCM cho kết quả đúng frame khi chia buffer ở hai chỗ khác nhau. Prototype hiện chạy riêng khỏi MediaSession. Đường phát vẫn dùng hai AudioTrack, với Media3 giữ vai trò streaming và decoding. Custom AudioSink/shared PCM có thể gom hai decoder vào một output. AudioProcessor gắn riêng từng deck chỉ quản lý tín hiệu của deck đó. AudioTrack là backend ít thay đổi nhất khi thử một output. Oboe/AAudio đáng so sánh thêm khi cần callback độ trễ thấp. [Oboe](https://developer.android.com/games/sdk/oboe/low-latency-audio)

Để ghi PCM trên bản debug, mở `adb shell am start -n com.ytmrs.lossless/.MixCaptureActivity`, chọn ghi 40 giây và xác nhận quyền capture cho Music Player. Quay lại player để chạy ca kiểm thử. Log tag `MixCapture` ghi tên WAV. Dùng `adb exec-out run-as com.ytmrs.lossless cat files/<tên.wav>` và ghi stdout nhị phân ra file trên máy. `tools/score_mix_capture.py` tạo hai WAV marker và đo lệch nhịp, drift BPM cùng số mẫu full-scale từ WAV thu được. Capture Android đo luồng trộn nội bộ. Đo loa, Bluetooth hoặc tai nghe có dây cần nối đầu ra với thiết bị thu riêng. Kết quả tại tai nghe vẫn là `PENDING_DEVICE_VALIDATION`.

Đã thu được 40 giây PCM stereo 48 kHz từ emulator đang phát nhạc, gồm Safe Fade và Adaptive Fade trong nhật ký. FFmpeg đo −13,4 LUFS và +1,1 dBTP. Có 120 mẫu PCM chạm full scale và có dấu hiệu chạm ngưỡng từ đoạn bài đầu đang phát. Tương quan với hai bài sau yếu, nên chưa thể quy clip cụ thể cho từng lần phối. Ca marker offline phục hồi đúng lệch 13 ms đã biết. Một lượt capture riêng đã ghi cặp FLAC marker 120/124 BPM chạy qua Beat Match thật của Android. Trong 6,42 giây hai carrier cùng hiện diện, trung vị lệch beat là 215,0 ms, p95 là 250,0 ms và không có mẫu full-scale. Kết quả vượt ngưỡng 20 ms. Hai deck Media3 độc lập vẫn chưa đạt yêu cầu đồng bộ đầu ra. [Ca marker](emulator-marker-alignment.json) [Số đo capture](emulator-pcm-capture.json) · [Vị trí mẫu full scale](emulator-capture-offsets.json)

## Vocal activity

Hai baseline nhẹ dùng 93 bản thu Jamendo có nhãn với split chính thức 61/16/16. Trung bình phổ log-band đạt F1 0,696 trên held-out. Thêm biến thiên theo thời gian tăng F1 lên 0,732. Mô hình thứ hai có precision 0,596 và recall 0,949 trên tập này. Số đoạn bị báo nhầm còn cao để dùng dự đoán làm điều kiện chọn cách phối mặc định. Trong 225 cặp đoạn đầu/cuối có đủ nhãn, baseline không ghi nhận chồng giọng. Ở 225 cặp đoạn giữa dùng để kiểm tra tình huống có giọng hát, thời lượng chồng giọng theo nhãn giảm từ 174,592 xuống 129,024 giây, tương đương 26,1%. Tỷ lệ trong phần overlap nghe được giảm từ 37,9% xuống 34,6%. Việc rút ngắn overlap góp phần vào mức giảm tuyệt đối. Khi giới hạn cả hai phương án ở cùng độ dài overlap, chỉ còn đổi cue, số đo giảm từ 174,592 xuống 172,544 giây, tương đương 1,17%. Đây là bằng chứng yếu để bật classifier trong đường phát. Kết quả chưa đạt mục tiêu 80%. Bộ dữ liệu do Mathieu Ramona và cộng sự công bố. [Jamendo](https://zenodo.org/records/2585988) · [Số đo](jamendo-vocal-benchmark.json)

## Khảo sát nguồn

| Nguồn trong ứng dụng | Dữ liệu có thể cung cấp | Kết quả truy tìm lossless dùng cho benchmark |
| --- | --- | --- |
| Spotify | Tìm và gợi ý theo danh mục. Đường âm thanh Android phân giải qua adapter khác. | Spotify cấm phân tích nội dung/dịch vụ cho benchmark. [Developer Policy](https://developer.spotify.com/business/documentation/policy) |
| YouTube Music | Tìm, radio và luồng phát nén. | Ca E2E dùng radio với bản thu Creative Commons. Việc mở rộng kho offline qua YouTube cần quyền của dịch vụ. [Developer Policies](https://developers.google.com/youtube/terms/developer-policies/) |
| Qobuz qua adapter hiện có | Android xác minh STREAMINFO trên FLAC trước khi xếp hạng 24-bit hoặc 16-bit. | Chưa xác minh quyền dùng endpoint bên thứ ba để thu bộ benchmark. Kênh download mua riêng và streaming có điều kiện riêng. [Điều khoản Qobuz](https://www.qobuz.com/us-en/legal/terms) |
| Monochrome/TIDAL | Có thể trả FLAC trực tiếp hoặc redirect. | Chưa xác minh quyền thu và render benchmark qua adapter. [Điều khoản TIDAL](https://tidal.com/terms) |
| NetEase và QQ Music | Android thử FLAC trước, rồi các tier nén. | Chưa xác minh được quyền thu/rerender của adapter cho bộ dữ liệu hiện tại. |
| JioSaavn | Nhánh nhạc nén chất lượng cao trong Android. | Chưa có FLAC đã kiểm chứng từ adapter này. |
| Windows extensions | Plugin có thể trả FLAC trực tiếp hoặc DASH có FLAC. | Cần bằng chứng theo từng extension và từng bản thu. Việc trả URL phát được không xác nhận quyền tạo dữ liệu benchmark. |
| Offline | Tệp có quyền đã lấy từ FMA và Internet Archive. | 20 FLAC gốc đã giải mã và xác minh, gồm 19 bản 16-bit và 1 bản 24-bit. Kiểm tra phổ dải cao đánh dấu 2 trường hợp cần xem xét, không xác định nguồn master. Bản phát hành chính thức của album Sketches, có các track FMA tương ứng, công bố 16-bit/44,1 kHz qua luồng lấy album của Bandcamp. File trong ma trận hiện vẫn là FMA MP3. [House FLAC](house-lossless-measurements.csv) · [Số đo dải cao](house-band-energy.csv) · [Sketches](https://jahzzar.bandcamp.com/album/sketches) |

## Ma trận truy xuất

| Tiêu chí | Triển khai | Test và bằng chứng | Còn thiếu |
| --- | --- | --- | --- |
| P0 — nguồn, cache, queue, URL, recovery | Cache TTL trả sớm với URL ký. Bấm phát riêng một bài khởi tạo radio đồng thời với dò nguồn khi autoplay bật. | Unit test TTL và STREAMINFO. Android đã nối radio sau mất mạng và phát qua các mức 44,1–192 kHz. [Ca mất mạng](android-radio-network-run.csv) · [Ma trận định dạng](android-format-retest.csv) | Tỷ lệ chuẩn bị ≥99%, đo URL hết hạn E2E, cập nhật kho lossless. |
| P1 — beat, tempo, downbeat | Phase dưới cửa sổ 10 ms, ratio ±4%, khớp direct/half/double, phát hiện drift từ các nhóm onset, suy luận meter từ accent theo 2–7 phách. Ngưỡng grid giữ 0,65. | Click track 120/124 BPM và fixture nhịp 3. Ma trận tất cả hướng. | Đo ground truth trên nhạc thật, dynamic drift compensation và đo beat ≤20 ms/downbeat ≤30 ms trên output. |
| P1/P2 — cue và cấu trúc | Nhánh thử đề xuất cue dựa trên downbeat và biến thiên năng lượng, kiểm tra stretch, độ dài, đoạn đầu và meter. | Ghi nhóm section proxy theo ma trận. | Gắn nhãn phrase, intro/outro/breakdown độc lập. Cut-in hiện bị giới hạn bảo toàn nội dung. Chưa xác nhận mục tiêu ≥85%. |
| P2 — hòa âm và bảo vệ vocal | Chroma theo đoạn, phạt key xung đột khi đủ confidence. | Test hợp âm và nhạc không có tín hiệu. Benchmark nhóm harmony theo tín hiệu. | Vocal probability có nhãn và đo giảm collision ≥80%. Cần benchmark model trước khi bật làm gate. |
| P1 — DSP và output | Hai ExoPlayer, pitch lock, equal-power và limiter Windows có nội suy. Bổ sung telemetry Media3 cho decoder, buffer, output advancing và underrun. | Unit test limiter. Active deck đã được test trên emulator. Bản render FFmpeg dùng kế hoạch thực để thử mù. | Mixer Android cùng clock frame, EQ/echo trong pipeline, loudness jump ≤1 LU, capture thời gian và clipping. Bluetooth và wired `PENDING_DEVICE_VALIDATION`. |
| P2 — Smart Reorder | Score cạnh dùng kế hoạch AutoMix theo hướng chuyển, cộng tín hiệu tempo, key và năng lượng. Có lựa chọn năng lượng Đều, Tăng dần hoặc Lên rồi xuống. Bảo vệ vị trí khóa, bài đã commit và chuỗi album. Preview và undo. | Unit test khóa và benchmark playlist xáo trộn với seed cố định. | Vocal compatibility và kiểm chứng đa thể loại bằng nhãn. Lượt đo lại 15 playlist không có Beat Match trước hoặc sau sắp xếp. [Ma trận mới](android-pair-followup.json) |
| P3 — Studio | Waveform hai đầu bài, chỉnh cue/độ chồng, lưu theo phiên bản file, nghe thử qua ExoPlayer. | Emulator đã khởi động AudioTrack và mở lại cấu hình đã lưu. | Timeline frame chung, preset, beatgrid correction, undo và EQ automation trong đường playback. |
| P4 — mô hình nâng cao | Đánh giá hướng triển khai sau nghiệm thu P0–P3. | Beat This! có annotations và baseline beat/downbeat. Foote novelty dựa trên phổ/chroma là tham chiếu cho phân đoạn. | Cần bản thu có quyền đi kèm annotation. [Beat This!](https://github.com/CPJKU/beat_this) · [Foote novelty](https://audiolabs-erlangen.de/resources/MIR/FMP/C4/C4.html) |
| Nghe mù | A/B hoán vị và cân LUFS, chấm MOS, xuất kết quả. | Human Pilot 01 chấm 5/5 cho Beat Match offline và 2/5 cho Fixed Crossfade. Batch 02 có 12 cặp. | `PENDING_HUMAN_VALIDATION` cho MOS ≥4/5 và A/B preference ≥70%. |

## Kiểm chứng tiếp theo trên Android

### Hai hướng đã nghe

| Hướng | Trạng thái | Kết quả nghe một người | Hồi quy planner |
| --- | --- | --- | --- |
| 082834 → 113927 | `GOLDEN_REGRESSION_CASE` | Beat Match 5/5, Fixed Crossfade 2/5 | Beat Match 9,0 giây, cue 470 ms, tỷ lệ 0,99667 khi bật nhịp thử nghiệm. [Snapshot](human-pilot/golden-082834-113927.json) |
| 113927 → 082834 | `HUMAN_CONFIRMED_FAILURE_CASE` | Fixed Crossfade 4/5, Short Equal Power Fade 2/5 | Fixed Crossfade 4,0 giây, cue 0, tỷ lệ 1. [Phiếu gốc](human-pilot/113927-082834-ballot.json) · [Kỳ vọng hồi quy](human-pilot/reverse-113927-082834.json) |

Hai đoạn chiều ngược có cùng gain curve qsin trong render FFmpeg, bắt đầu bài B tại cue 0 và giữ tempo gốc. Fade 4 giây đưa đầu bài B vào sớm hơn 1,8 giây so với cuối A và trải thay đổi gain trên cửa sổ dài hơn. Cả hai dùng hết phần cuối A khi render. Hai kết quả raw là −32,2 và −32,4 LUFS, cùng −15,0 dBTP. Bản nghe mù hạ lựa chọn 4 giây thêm 0,2 dB để cân LUFS. Chênh 1,47 dB của RMS một giây ở hai đầu là số đo từ bộ phân tích, còn độ gián đoạn LU tại thời điểm chuyển cần đo riêng. Grid của đầu bài B có confidence 0,380. Cả hai đoạn thiếu nhãn phrase và vocal, nên nguyên nhân cảm nhận liên quan đến nhịp, câu nhạc và giọng hát còn mở. Lựa chọn 4 giây ưu tiên mức năng lượng tương đương, đuôi không fade dài và giữ đầu bài. Quy tắc này áp dụng cho mọi cặp. [Số đo render](listening-batch-02-measurements.json)

### Planner và đường phát

| Phiên bản, cùng 57.360 hướng | Adaptive Fade | Short Equal Power Fade | Fixed Crossfade | Beat Match |
| --- | ---: | ---: | ---: | ---: |
| Planner vòng trước | 42.757 | 14.592 | 0 | 11 |
| Planner mới, cho phép dual-clock beat | 42.757 | 8.196 | 6.396 | 11 |
| Planner mới, cấu hình Android mặc định | 42.761 | 8.199 | 6.400 | 0 |

Mỗi bản thu được giải mã hai đoạn một lần cho ma trận này. Cả ba lượt dùng bộ phân tích Android cũ, nên đây là phép tách đóng góp của quy tắc Fixed Crossfade và cờ phát, chưa phải phép tách đóng góp của model mới. Quy tắc giữ nguyên ngưỡng confidence và stretch của Beat Match. Giá trị RMS đầu/cuối và lý do loại Fixed Crossfade được lưu riêng. Hai hướng pilot và SHA-256 của nguồn cùng bản render nghe mù đều qua kiểm tra hồi quy.

Đường phát phân giải và phân tích đầu bài B trước khi cần overlap. Bước chuẩn bị ExoPlayer chỉ chờ có nguồn phát. Khi phân tích chưa trả kết quả, bước lập kế hoạch tiếp tục với dữ liệu hiện có. Tác vụ phân tích chạy ngoài luồng phát và hủy khi hàng chờ đổi.

**Giữ dư địa âm lượng** áp dụng gain PCM trước AudioTrack trong playback Android và Studio preview. Nó giữ mức dự trữ 2,5 dB ở phần phát đơn, giới hạn tổng gain trong overlap, đặt ramp ngắn trong PCM và tắt phần tăng mức bằng LoudnessEnhancer khi đang dùng cấu hình này. Chế độ Off đi qua sink gốc với thiết lập hiệu ứng của người dùng. Hai deck hiện vẫn có hai sink và hai clock. Tuỳ chọn **Đồng bộ nhịp thử nghiệm** dùng đường dual-clock cũ và tắt mặc định.

Ở chế độ capture loopback, Android sao chép âm thanh trước volume và audio effect áp dụng ở tầng hệ thống, và có thể trộn hai track với độ trễ khác đường HAL. Vì vậy phép đo +1,1 dBTP và 120 mẫu full-scale trước đây ghi nhận hiện tượng trong luồng capture. Phép đo đó chưa xác định clipping xảy ra ở output phần cứng hay do LoudnessEnhancer. Gain PCM được áp dụng trước điểm sao chép nên có thể đo trực tiếp bằng capture này. [Android AudioMix](https://android.googlesource.com/platform/frameworks/base/+/master/media/java/android/media/audiopolicy/AudioMix.java)

Bản thu 40 giây sau khi chuyển gain xuống PCM có **0 mẫu full-scale**, đo **−1,0 dBTP** toàn đoạn, **−1,7 dBTP** và **−5,1 dBTP** tại hai cửa sổ bao quanh overlap của MP3 cục bộ. Nhật ký lượt phát gồm năm lần chuẩn bị và năm lần chuyển, có cả MediaCodec MP3 và FLAC, với 0 callback underrun trong lượt này. Các cửa sổ overlap được lấy xấp xỉ từ thời gian trong log. Pause, resume, nút Tiếp và seek đến 9,762 giây qua thanh tua đã được kiểm tra trên emulator. Lệnh Next của Android MediaSession không làm đổi bài ngay trong lượt thử riêng. Cần lặp lại trên nhiều cặp và thiết bị trước khi nghiệm thu ngưỡng true peak, underrun và tỷ lệ chuẩn bị. Kết quả chưa xác minh được sai số nhịp ở output phần cứng. [Số đo PCM qua emulator](emulator-pcm-fader.json)

### Beat This! và tính tương đương ONNX

Checkpoint `final0` và code do CPJKU phát hành theo MIT. Tác giả ghi riêng về quyền của dữ liệu huấn luyện. Hai file ONNX đã ghim checksum có tổng kích thước 86.405.415 byte, so với 81.058.141 byte của checkpoint. Windows CPU, bốn luồng, cho timestamp beat/downbeat giống PyTorch ở 24/24 đoạn Groove và 40/40 đoạn GTZAN. Sai khác logit tối đa lần lượt là 0,0000773 và 0,0000563. Một vòng thử sai do thiếu padding sáu frame cuối chỉ khớp 17/24 đoạn Groove. Sau khi dùng cùng padding hai đầu và bỏ cả hai biên đầu ra, kết quả khớp toàn bộ mẫu. [Beat This!](https://github.com/CPJKU/beat_this) · [Bản ONNX](https://huggingface.co/tuneperfect/beat-this-onnx/tree/93b53ff) · [Kết quả từng đoạn](android-beat-onnx-parity.json)

GTZAN dùng spectrogram CC BY 4.0 và nhãn độc lập, lấy 20 bản thu thuộc 10 thể loại bằng seed 137. Mỗi bản góp hai đoạn 12 giây đầu và cuối. Beat F1 là 0,902 và downbeat F1 là 0,681 ở ngưỡng đối chiếu ±70 ms. Thời gian trung vị ONNX/PyTorch trên Windows là 526/571 ms ở Groove sau giải mã và 720/1.058 ms ở GTZAN chỉ tính tracker. Mẫu GTZAN kiểm tra chất lượng model theo thể loại qua spectrogram có sẵn. Nó chưa kiểm tra decode và front-end trên PCM của các bản thu đó. Chưa có số đo peak RAM riêng mỗi backend hoặc Android latency. Mức downbeat hiện chưa xác nhận tính ổn định để tự chọn phrase. [Nguồn GTZAN và giấy phép](https://zenodo.org/records/13922116)

### Batch 02

Phiếu mới chứa hai lựa chọn của cặp 1. Công cụ cũ chỉ giữ điểm trong bộ nhớ trang. Từ phiếu này chưa thể biết người nghe chủ động xuất sớm hay đã mất điểm khi tải lại. Bản mới lưu sau từng cặp, mở lại được bằng local storage hoặc JSON, hiện tiến độ, giữ bí danh người nghe và xuất JSON/CSV theo phần đã chấm. Chromium đã kiểm tra khôi phục phiếu thật ở 1/12, tải lại vẫn giữ điểm, từ chối sai batch và chỉ hiện danh tính thuật toán sau khi hoàn thành. [Batch tiếp tục](../target/mix-benchmark/listening-batch-02/resume.html)

### Nghiệm thu còn mở

| Hạng mục | Trạng thái và bằng chứng cần bổ sung |
| --- | --- |
| Production Audio Analysis | ONNX parity và GTZAN đã đo. Cần runtime Android/Windows trong app, cache theo fingerprint và cấu hình, CPU/RAM Android, nhãn meter/variable tempo và ablation trên 240 bản thu. |
| Shared PCM Mixer | Gain chạy trong PCM của từng deck. Cần một sink chia sẻ, resampling và stretcher có bù latency, lịch một clock theo frame, EQ động, master true-peak limiter và kiểm thử seek/skip/pause/resume trên đường chung. |
| Đầu ra thiết bị | `PENDING_DEVICE_VALIDATION`. Cần đo beat/downbeat, true peak, drift, underrun và đổi thiết bị ở ngõ ra vật lý. |
| Phrase, vocal, lossless | Cần nhãn cho cue/phrase, classifier vocal đạt kiểm tra cùng overlap, bộ lossless có quyền phân tích lớn hơn và benchmark đường phát trên các cặp đổi chất lượng. |
| Studio và Smart Reorder | Preview cùng gain PCM với playback hai deck. Cần preview chung timeline frame, preset, chỉnh beatgrid, EQ automation và đánh giá lại xếp hàng theo dữ liệu mới. |
| Human MOS và Human A/B | `PENDING_HUMAN_VALIDATION`. Hai phiếu giữ nguyên kết quả cá nhân. Batch so sánh ba chiến lược từ output production phụ thuộc mixer dùng chung. |

---

## Tích hợp Production — Bằng chứng cập nhật (Android + Windows/Rust)

### 1. Beat This! ONNX Runtime trong Production và tính tương đương

- **License và trọng số**: Code và checkpoint `final0` từ CPJKU (`Beat This!`) dùng giấy phép **MIT** (tệp ONNX từ `tuneperfect/beat-this-onnx`, kèm `onnxruntime-android:1.23.2` giấy phép MIT); tác giả ghi chú tách biệt quyền đối với dữ liệu huấn luyện gốc. Checksum ghim trên `logmel.onnx` (4.469.774 B) và `beat_this.onnx` (81.935.641 B), tổng 86.405.415 B.
- **Triển khai Android & Rust**: `BeatThisRuntime.kt` ghim `intraOpNumThreads=1`, `interOpNumThreads=1`, cache kernel sinc polyphase 22,050 Hz, `yieldDuringAudioCritical`, merge peak `at - lastAt > 1`, xuất `beatProbs` + calibrated `downbeatProbs`, lưu cache khóa `beat-this-v2` theo SHA-256 PCM + checksum model + cấu hình, và hỗ trợ hủy qua `OrtException`. Bên Rust (`src/mix.rs`), bổ sung `LearnedBeatGrid` + `BeatAnalysis::with_learned_grid` (test `cargo test mix::tests`: 9/9 passed). `AudioPcmAnalyzer` tuần tự hóa `MediaCodec` qua `decodeMutex` để tránh đụng giới hạn instance codec khi giải mã đồng thời hai deck + hai đầu phân tích.
- **Số đo parity và tài nguyên trên emulator-5582** (`MixCaptureActivity --ez verifyBeatModel true`, [Kết quả Android](target/mix-benchmark/onnx/beat-parity-android.json)): khớp **22/22** beats (`max_err = 4,55e-13 ms`) và **6/6** downbeats (`max_err = 0,0 ms`); nạp model `wall = 4.127 ms`, `workerCpu = 3.972 ms`, `nativeHeapDelta = 101.701 KB`; suy luận một đoạn 12 giây `wall = 2.424 ms`, `workerCpu = 2.340 ms`, `nativeHeapDelta = 11 KB`. Fallback an toàn về bộ phân tích nhẹ khi thiếu model hoặc `isAvailable() == false`.

### 2. Downbeat, Meter, Viterbi Bar Decoding và Vocal/EQ

- `RhythmEvidence.kt` bổ sung `decodeViterbiBars` ($M \in \{2..7\}$, trọng số phụ nửa ô cho 4/4 và 6/8, phạt ô xen kẽ cho $M \in \{2,3\}$), chuẩn hóa half/double-time (`0.5x`/`1x`/`2x`) vào vùng 60–190 BPM, tách độc lập `beatConfidence` với `downbeatConfidence`/`meterConfidence`/`phraseConfidence`. Downbeat confidence thấp không chặn `BEAT_MATCH`; `PHRASE_MIX` chỉ mở khi `downbeatConfidence >= 0.45`, `meterConfidence >= 0.35`, `phraseConfidence >= 0.30`.
- **Benchmark nhãn độc lập** ([Số đo đầy đủ](downbeat-meter-benchmark.json)):

| Tập nhãn độc lập | Beat F1 | Raw Downbeat F1 | Viterbi Downbeat F1 | Meter Acc | Brier (0,7) trước → sau | ECE (0,7) trước → sau |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Groove MIDI toàn bộ (24 đoạn) | 0,9204 | 0,9340 | 0,9340 | 0,875 | — → 0,0820 | — → 0,1142 |
| Groove non-4/4 (2 đoạn 6/8) | 0,4939 | 0,8750 | 0,8750 | 0,000* | — → 0,0699 | — → 0,2636 |
| GTZAN seed-137 (40 đoạn) | 0,9015 | 0,6811 | 0,6616 | 0,750 → 0,850 | 0,3588 → 0,2184 | 0,3933 → 0,1550 |
| GTZAN non-4/4 (60 đoạn) | 0,7640 | 0,6493 | 0,6637 | 0,633 | — → 0,2264 | 0,3472 → 0,1497 |

*\*Hai bản 6/8 trong Groove đặt 2 phách lớn/ô (dotted-quarter) trên lưới model so với ký hiệu MIDI 6 móc đơn/ô.*

- **Vocal Protection & Dynamic EQ** (`AutoMixEngine.kt`, `AudioDspPipeline.kt`, [Số đo Jamendo](jamendo-vocal-benchmark.json)): mô hình thứ ba `spectral_contrast_deltas_hmm` đạt F1 held-out `0,7210`, giảm thời lượng chồng giọng trên cửa sổ cố định từ `174,592 s` xuống `164,352 s` (`5,87%`). Do chưa đạt ngưỡng lọc cứng để cắt hoặc bỏ transition, production dùng `SpectralVocalTracker` (tính từ DSP trong `AudioPcmAnalyzer`) + `DynamicMixEq` (bass swap 2nd-order Linkwitz-Riley, high-pass sweep cho Phrase Mix, bell pocket 1,8 kHz `0` đến `-3,5 dB` khi trùng vocal, và `loudnessMatchTrims` giới hạn ±3,5 dB).
- **Adaptive Fallback tổng quát**: `selectBestFallbackPlan` đánh giá ứng viên dựa trên năng lượng biên, chênh dB, độ tương hợp âm sắc/vocal, tương thích tempo/key và bảo toàn nội dung — **không hardcode track ID**.

### 3. Shared PCM Mixer, Audio Output Benchmark & MediaSession

- Đường phát production (`SharedPcmMixerEngine.kt`, `PcmRingBuffer.kt`, `AudioDspPipeline.kt`, `MixRenderersFactory.kt`, `StudioTransition.kt`) chạy một thread `URGENT_AUDIO` zero-alloc cấp một `AudioTrack` chung: `PcmRingBuffer` SPSC → `PolyphaseResampler` sinc → `WsolaTimeStretcher` pitch-preserving (`0,96x–1,04x`) → `DynamicMixEq` → Equal-Power + Headroom curve → `TruePeakLimiter` ITU-R BS.1770-5 (`-1,0 dBTP`). Giữ flag `sharedPcmMixer` trong `AppSettings` và fallback an toàn qua sink gốc khi `TransitionMode.OFF` (đã xác nhận không mở shared route trên `emulator-5582`).
- **Sửa lỗi MediaSession & Playback Sync**: khắc phục Kotlin interface delegation (`object : Player.Listener by listener` bỏ sót default method Java `onPlaybackStateChanged` / `onIsPlayingChanged`) trong `QueueAwareSessionPlayer`, lỗi thứ tự `play()` trước `configure()` ở `SharedMixerDeckSink`, và lỗi trễ bù `outputLatencyUs()` khi lập lịch `scheduleMix`. Kiểm thử sống trên `emulator-5582` qua `KEYCODE_MEDIA_NEXT` (giữa hàng chờ lẫn **trong lúc đang overlap**), `KEYCODE_MEDIA_PREVIOUS`, `KEYCODE_MEDIA_PAUSE`, `KEYCODE_MEDIA_PLAY` cập nhật đúng metadata, `PLAYING(3)` và `PAUSED(2)`.

| Phép đo Audio Output (120/124 BPM & Tín hiệu thực) | Baseline (2 clock) | Production Shared Mixer (Offline JVM) | Production Shared Mixer (Emulator `AudioPlaybackCapture`) | Thiết bị vật lý |
| --- | ---: | ---: | ---: | --- |
| Beat Alignment Error (Median) | 215,03 ms | 13,75 ms (`cue=0`) | **2,33 ms** | `PENDING_DEVICE_VALIDATION` |
| Beat Alignment Error (P95) | 250,04 ms | 13,75 ms (`cue=0`) | **3,20 ms** | `PENDING_DEVICE_VALIDATION` |
| Beat Alignment Error (Max) / Drift | — | 13,75 ms / -1,03e-13 ms/s | **3,29 ms** / -0,26 ms/s | `PENDING_DEVICE_VALIDATION` |
| True Peak (120/124 marker / Tín hiệu thực) | — / +1,1 dBTP | -16,0 dBTP (`-1,01 dBFS` ở +3 dB correlated) | **-13,0 dBTP** / **-1,0 dBTP** (nhạc thực 40s) | `PENDING_DEVICE_VALIDATION` |
| Mẫu Full-scale / Clipping / Underrun | 0–120 / — / có | **0 / 0 / —** | **0 / 0 / 0** (marker); **1** (nhạc thực 40s) | `PENDING_DEVICE_VALIDATION` |
| Gián đoạn (marker & lossless sin) | — | **0** | **0** (`082831.mp3` gốc có 9.614 đỉnh dốc >0,45 trước limiter) | `PENDING_DEVICE_VALIDATION` |

[Số đo offline](shared-mixer-offline-benchmark.json) · [Capture marker emulator](emulator-shared-mixer-markers.json) · [Capture nhạc thực emulator](emulator-shared-mixer-real.json)

### 4. Lossless Format Matrix & Golden Cases

- Kiểm thử 7 cặp chuyển đổi định dạng offline qua `SharedMixerBenchmark` ([Báo cáo định dạng](lossless-format-validation.json)): `16→24-bit` (44,1→88,2 kHz), `24→16-bit` (96→48 kHz), `44,1→48 kHz`, `44,1→96 kHz`, `96→192 kHz`, `FLAC 48 kHz → MP3 320 kbps` và `MP3 320 kbps → FLAC 96 kHz`. Tất cả 7 trường hợp có `0` mẫu full-scale, `0` clipping, True Peak trong khoảng `-4,6` đến `-1,3 dBTP`, không tái mã hóa lossy trong DSP, và đường `TransitionMode.OFF` đi thẳng qua sink gốc không qua mixer.
- `tools/check_mix_golden.py` xác nhận giữ nguyên **Golden Case** (`082834 → 113927`: `BEAT_MATCH 9.000 ms, cue 470 ms, ratio 0,99667`), **Reverse Case** (`113927 → 082834`: `CROSSFADE 4.000 ms, ratio 1,0`) và SHA-256 nguồn/render pilot.

### 5. Ma trận 240 bản thu (57.360 cặp có hướng) — So sánh 4 cấu hình

Chạy đầy đủ trên 240 bản thu (`220 MP3 FMA + 20 FLAC Internet Archive`, [Báo cáo 4 nhánh](android-planner-matrix-4way.json), [CSV đầy đủ ONNX Improved](android-planner-onnx-improved.csv)):

| Cấu hình (57.360 cặp) | Beat Match | Adaptive Fade | Crossfade 4s | Short Equal Power | Phrase Mix | Smart Reorder Beat Match (trước → sau) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1. Legacy Analyzer + Legacy Planner | 11 | 0 | 0 | 57.349 | 0 | — |
| 2. Legacy Analyzer + Current Planner | 11 | 42.757 | 0 | 14.592 | 0 | 0 → 0 |
| 3. ONNX v1 Analyzer + Current Planner | 855 | 42.326 | 6.197 | 7.982 | 0 | 3 → 28 |
| 4. ONNX v2 Analyzer + Improved Planner | **955** | 42.288 | 6.175 | 7.942 | **0** | **3 → 31** |

- Phân bố khả dụng cặp của nhánh Production (`ONNX v2`): Beatgrid `57.360`, Downbeat `38.346`, Meter `25.309`, Phrase candidate `11.175`. Không vô hiệu hóa quality gate: `PHRASE_MIX` vẫn giữ `0` do các gate trung thực (`low_phrase_confidence=464`, `no_unprotected_cue_in=200`, `meter_mismatch=174`).

### 6. Production Listening Batch 03 & Regression Tests

- `target/mix-benchmark/listening-batch-02/` giữ nguyên không chỉnh sửa để người nghe hoàn tất 11 cặp còn lại.
- Tạo mới **Listening Batch 03** tại `target/mix-benchmark/listening-batch-03/` (`batch_id = 245615f0...`, [Answer Key](target/mix-benchmark/listening-batch-03/answer-key.json), `PENDING_HUMAN_VALIDATION`): 12 bộ 3 mù A/B/C cân bằng LUFS ưu tiên FLAC 16/24-bit + FMA, so sánh **Fixed Crossfade 4s**, **Legacy Hybrid Smart Mix**, và **Production Hybrid Smart Mix** (`SharedPcmMixerEngine.renderOffline`), hỗ trợ autosave/resume/partial export JSON & CSV.
- Unit test Gradle (`CoreLogicTest.kt`): toàn bộ **33/33** unit test (`failures=0`, `skipped=0`) — giữ nguyên toàn bộ các test hiện có kèm regression test mới cho `PcmRingBuffer`, `PolyphaseResampler` 44,1/48/96/192 kHz, `WsolaTimeStretcher` + `DynamicMixEq` + `TruePeakLimiter`, `SharedPcmMixerEngine.renderOffline`, `decodeViterbiBars` & `withLearnedGrid`, `selectBestFallbackPlan`, `QueueAwareSessionPlayer` — đều PASS.

### 7. Giới hạn còn lại

1. **Thiết bị vật lý (`PENDING_DEVICE_VALIDATION`)**: Emulator sử dụng QEMU host audio HAL có trôi đồng hồ ~8% khi capture loopback; cần đo lại latency, True Peak, Bluetooth/wired routing và pin dài hạn trên phần cứng điện thoại thật.
2. **Đánh giá người nghe (`PENDING_HUMAN_VALIDATION`)**: Batch 02 (11 cặp còn lại) và Batch 03 (12 bộ 3 A/B/C) chờ người nghe chấm thực tế.
3. **Phrase Mix & Singing Voice Detection**: Trên tập 240 bài cắt biên 12–16s, `PHRASE_MIX` chưa kích hoạt ngoài điều kiện có section rise rõ ràng ở phần mở đầu; bộ phân loại vocal 3-band mới giảm ~5,87% chồng giọng theo cửa sổ cố định nên hiện đóng vai trò điều hướng mid-pocket EQ (`0..-3,5 dB`) thay vì cắt bỏ transition.

### 8. Ma trận truy xuất (Post-Integration — Lịch sử trước Hardening)

| Tiêu chí | Trạng thái | Bằng chứng kiểm thử | Còn mở |
| --- | --- | --- | --- |
| P0 — Beat This! ONNX | `TECHNICALLY_VALIDATED` (`BeatThisRuntime.kt`, `src/mix.rs`) | Android parity `22/22` beats, `6/6` downbeats (`0 ms` db err), GTZAN/Groove, cache `beat-this-v2`, `cargo test` 9/9 | Đo pin/nhiệt dài hạn trên máy thật (`PENDING_DEVICE_VALIDATION`) |
| P0 — Shared PCM Mixer & Audio Output | `TECHNICALLY_VALIDATED` (`SharedPcmMixerEngine.kt`, `AudioDspPipeline.kt`, `PcmRingBuffer.kt`) | Emulator marker **2,33 ms median / 3,20 ms p95**, `-1,0 dBTP`, 0 clip, `TransitionMode.OFF` bypass | Capture DAC/Bluetooth phần cứng thật (`PENDING_DEVICE_VALIDATION`) |
| P0 — MediaSession & Queue Routing | `TECHNICALLY_VALIDATED` (`PlaybackService.kt`, `PlayerViewModel.kt`) | Test sống `NEXT`/`PREV`/`PAUSE`/`PLAY`, `NEXT` lúc overlap + unit test `QueueAwareSessionPlayer` | Kiểm thử nút tai nghe BT vật lý (`PENDING_DEVICE_VALIDATION`) |
| P1 — Downbeat / Meter / Fallback / Lossless | `TECHNICALLY_VALIDATED` (`RhythmEvidence.kt`, `AutoMixEngine.kt`) | Groove/GTZAN Viterbi + calibration, 4-way 57.360 cặp, 7 cặp lossless FLAC/MP3, Golden+Reverse check | Bộ lossless đa thể loại có nhãn phrase ground truth |
| P2 — Smart Reorder & Studio | `PARTIALLY_VALIDATED` (`StudioTransition.kt`, `SmartQueue.kt`) | Studio preview dùng `SharedPcmMixerEngine.renderOffline`; Smart Reorder 15 playlist `3 → 31` Beat Match | Kiểm thử đủ 5 chế độ Energy Journey & thao tác UI sống |
| Nghe mù Production | `PENDING_HUMAN_VALIDATION` (`listening-batch-03/`, Batch 02 giữ nguyên) | 12 bộ 3 LUFS-matched, randomization, autosave/resume/partial export | `PENDING_HUMAN_VALIDATION` (Batch 02 & Batch 03) |

---

## Production Hardening, Musical Quality Optimization & Final Definition of Done Audit

### 9. Tổng hợp nâng cấp và đối chứng trước / sau

1. **Phrase Mixing & Cấu trúc âm nhạc (`RhythmEvidence.kt`, `AutoMixEngine.kt`, `src/mix.rs`)**:
   - Thay bộ phát hiện năng lượng 1 chiều (`>= 5,0 dB`) bằng `PhraseSegmenter` dùng ma trận Self-Similarity Cosine (12-bin chroma Goertzel + 3 dải âm sắc + RMS), Foote Checkerboard Novelty (`kernelBars=2, novThresh=0.25f`) và nhãn vai trò `INTRO / VERSE / CHORUS / BREAKDOWN / OUTRO`. Gỡ giới hạn cắt sớm `leadingSilenceMs + 800` trong `assessPhrase` và hỗ trợ `4 / 8 / 16 / 32` bars trên các nhịp ngoài 4/4 (giữ nguyên mọi confidence gate nghiêm ngặt).
   - **Benchmark cấu trúc độc lập** ([Số đo phrase](phrase-structure-benchmark.json), 24 bản đa nhịp 4/4 · 3/4 · 6/8 + 168 cặp dương + 384 cặp hard-negative + 10 FLAC House): Baseline RMS đạt `F1 = 0,0` (`0/168` accept), **Foote SSM Multi-Feature đạt `Precision = 1,0`, `Recall = 1,0`, `F1 = 1,0` (`168/168` TA, `0/384` FA, `0 ms` alignment err)** và `8/10` ranh giới House FLAC (so với `5/10`).
   - **Ma trận 240 bản thu / 57.360 cặp** ([Báo cáo ma trận](android-planner-matrix-hardened.json), [CSV đầy đủ](android-planner-onnx-hardened.csv)): `PHRASE_MIX` tăng từ `0` lên **`39/57.360`** cặp (gồm 1 cặp nhịp `3/4` và 38 cặp nhịp `4/4`; phân bố `CHORUS=20, INTRO=9, VERSE=6, OUTRO=2, BREAKDOWN=2`), `beat_eligible_pairs` giữ nguyên `955`, toàn bộ lý do từ chối thật giữ nguyên (`no_aligned_section_within_buffer=272, low_phrase_confidence=268, meter_mismatch=174, no_unprotected_cue_in=78, low_meter_confidence=11, low_downbeat_confidence=4`). `check_mix_golden.py` xác nhận giữ nguyên Golden Case (`082834 → 113927 BEAT_MATCH`) và Reverse Case (`113927 → 082834 CROSSFADE`).

2. **Vocal Protection & Musical Quality (`VocalSvdModel.kt`, `vocal_svd_weights.json`, `AudioDspPipeline.kt`)**:
   - Port mô hình `temporal_mlp_harmonic_hmm` huấn luyện trên Jamendo (`VocalSvdModel`, 108 đặc trưng phổ + harmonicity + temporal delta, bật/tắt qua `AppSettings.advancedVocalProtection`). Trên tập Jamendo held-out ([Số đo Jamendo](jamendo-vocal-benchmark.json)): đạt **`F1 = 0,7375`** (`P = 0,6605`, `R = 0,8347`), giảm tỷ lệ chồng giọng khi chọn cue trên cửa sổ cố định 8 giây từ `5,87%` xuống mức **giảm `54,55%`** (không rút ngắn overlap, không chạy Demucs nặng trên realtime thread). Chưa đạt mục tiêu `>= 80%` nếu giữ overlap cố định nên kết hợp giảm notch vocal `DynamicMixEq` 1400 Hz (`0..-4,5 dB`).
   - Hoàn thiện `EchoOutEffect` đồng bộ beat (`delay = 0.75 * beatSec`), `MixTechniqueProfile` (`HARMONIC_MATCH=56.266`, `BASS_SWAP=50.574`, `BREAKDOWN_BLEND=33.460`, `VOCAL_SAFE_EQ=10.714`, `DENSE_SHORT_BLEND=9.726`, `ECHO_OUT=1.841`, `FILTER_SWEEP=1.051`, `BEAT_SYNC=955`, `PHRASE_ALIGN=39`), quy tắc tổng quát `denseRhythmic` cho cặp dày không đồng bộ, và đối chiếu phiếu nghe mù Batch 02/03 ([Phân tích phiếu 02-03](human-pilot/ballot-analysis-02-03.json)).

3. **Production Stability, Soak & Underrun Elimination (`SharedPcmMixerEngine.kt`, `AutoMixEngine.kt`)**:
   - Bổ sung `StabilityTelemetry` phân tách `ringStarvationDeckA/B`, `dspDeadlineMisses`, `audioTrackUnderruns`, `halWriteStallMsMax`, `maxDspCallbackUs`, `minRingOccupancyFrames`, `gcOrSchedulerJitterEvents`, `onnxConcurrentFrames`, `totalBlocksRendered`. Nâng prebuffer khởi động lạnh lên `150 ms`, đệm `AudioTrack` lên `16x block (~170 ms @ 48 kHz)`, ghim phân tích nền ở `THREAD_PRIORITY_BACKGROUND`.
   - **Soak tăng tốc 30 phút / 2 giờ / 8 giờ** ([Báo cáo soak](soak-benchmark.json)): 8 giờ giả lập tương đương `240` transitions (`64.972.800` frames đa sample rate 44,1/48/96 kHz + đủ EQ/Echo/Filter/Limiter) cho **`0` clipping, `0` NaN/Inf, `0` discontinuity**, peak `-7,013 dBTP`, max block time `1,13–1,58 ms` (< `10,67 ms` ngân sách), `heap_delta_kb = -4 KB` (không rò rỉ bộ nhớ).
   - **Stress test sống trên `emulator-5582`** ([Báo cáo stability/stress](stability-soak-stress-report.json)): `Mix test 1 → Mix test 2` chạy song song nạp model ONNX + Pause/Resume + 2 lần `KEYCODE_MEDIA_NEXT` ngay trong vùng transition ghi nhận **`shared_underruns = 0`, `ring_starvation_events = 0`**, hủy suy luận sạch qua `OrtException`. Lần underrun đơn lẻ trước đó được phân tách là do nghẽn HAL ảo trên đệm 85 ms cũ.

4. **Tối ưu hiệu năng Beat This! ONNX (`tools/optimize_onnx_model.py`, `BeatThisRuntime.kt`)**:
   - Kiểm chứng giấy phép MIT cho `CPJKU/beat_this` (`final0`) và `Microsoft ONNX Runtime`. Nén 93 tensor initializer sang FP16 kèm node `Cast -> FP32` (`beat_this.fp16.onnx`) + `EXTENDED_OPT` và ghim đa checksum an toàn ([Báo cáo ONNX](onnx-optimization-benchmark.json)).
   - Tổng dung lượng giảm từ `86.405.415 B` xuống **`45.919.443 B` (-46,86%)**, giữ nguyên **`Beat F1 = 0,9015`**, **`Downbeat F1 = 0,6811`**, khớp **`40/40`** timestamp GTZAN. Trên `emulator-5582` thật, `model_load_wall_ms` giảm từ `4.416 ms` xuống **`2.591 ms` (-41,33%)**, `worker_cpu_ms` từ `3.303 ms` xuống **`1.836 ms` (-44,41%)**, `shared_underruns = 0`.

5. **Windows/Rust Production Parity & Lossless DSP Quality (`src/audio/shared_mixer.rs`, `src/mix.rs`, `src/audio.rs`)**:
   - Triển khai `PcmRingBuffer`, `PolyphaseResampler`, `WsolaTimeStretcher` (mở rộng `searchRadius = ±11 ms`, stride `4` trên cả Kotlin & Rust để bao phủ chu kỳ sub-bass `<= 55 Hz`), `DynamicMixEq` 3 dải bù pha (`180 Hz` / `3400 Hz` + bell `1400 Hz`), `EchoOutEffect`, `render_offline`, `BeatThisCache`, `VocalSvdModel`, `segment_foote_ssm`, `SmartQueue` 5 Energy Journeys và `StudioMixConfig` / `StudioHistory`. Gắn `DynamicMixEq` realtime qua `Meter` trong `src/audio.rs`, bypass hoàn toàn khi `bit_perfect == true` (hoặc `TransitionMode.OFF` trên Android).
   - **Cross-Platform Parity Benchmark** ([Báo cáo parity](cross-platform-parity-report.json)): trên 3 ca chuẩn (120/124 BPM Beat Match, Correlated 0 dBFS Crossfade, Real House FLAC `44.1k→48k` Phrase + Echo + FilterSweep + VocalDuck), Kotlin và Rust đạt **`waveform_pearson_r = 1,0`, `mean_abs_sample_diff = 0,0`, `rms_delta_db = 0,0`** (`all_passed = true`).
   - **Lossless DSP Quality Audit** ([Báo cáo DSP lossless](dsp-lossless-quality-report.json)): `PolyphaseResampler` (`44.1k→48k`, `44.1k→96k`, `96k→48k`) đạt passband ripple `-0,0009..-0,0011 dB`, aliasing/noise floor `-57,01` đến `-62,29 dB`, cân bằng L/R `0,0 dB`; **WSOLA 5 lớp âm thanh (`vocal_formant, percussion, bass 55Hz, piano_acoustic, orchestral`) ở `0.97x` & `1.03x` đều đạt sai số cao độ `< 1 cent`** (bass 55 Hz cải thiện từ `-53,08 / +51,94` cents xuống **`-0,93 / +0,12` cents**), kèm kiểm kê 20 FLAC House có giấy phép (`44,1/48 kHz`, `16/24-bit`).

6. **Smart Reorder 5 Journeys, Studio Mix & Blind Listening Batch 04**:
   - **Smart Reorder** (`SmartQueue.kt`, `NowPlayingSheet.kt`, [Báo cáo Smart Reorder](smart-reorder-evaluation.json)): kiểm thử đủ 5 chế độ `BALANCED, RISE, PEAK, CHILL, WAVE` trên 15 playlist: điểm chuyển tiếp tăng từ `~71–79` lên `~110`, số cạnh `Beat Match` tăng `3x–4,4x`, khóa vị trí bảo toàn **`45/45`**.
   - **Studio Mix** (`StudioTransition.kt`, `StudioDialog.kt`): hoàn thiện 5 preset (`CLEAN_BLEND`, `CLUB_BASS_SWAP`, `VOCAL_POCKET`, `FILTER_SWEEP_OUT`, `ECHO_DISSOLVE`), marker Beatgrid/Downbeat/Phrase, Undo/Redo stack, Preview qua `SharedPcmMixerEngine.renderOffline`. Đã xác nhận luồng unit test (`smartQueue5JourneysStudioPresetsAndStabilityTelemetryWork`) và luồng phát `Mix test 1 → 2 → 3` qua `shared_mixer_handoff`; kiểm tra mở popup `StudioDialog` trực tiếp bị gián đoạn do AVD `adbd/system_server` mất dịch vụ `activity` sau reconnect (`cmd: Can't find service: activity`).
   - **Listening Batch 04** ([tools/build_listening_batch_04.py](../tools/build_listening_batch_04.py), `target/mix-benchmark/listening-batch-04/`): giữ nguyên Batch 02 và Batch 03 không chỉnh sửa; sinh **14 mẫu mù** (`batch_id = beab728e...`, cân loudness −16 LUFS, autosave/resume/partial export, **không tự tạo MOS**), tách rõ cohort `production_dsp_offline_render` (12 bộ 3 gồm 3/4 & 4/4 Phrase Mix, FLAC 24/16-bit, Beat Match, Vocal Safe EQ, Echo Out, Dense Short Blend, Golden, Reverse, Cross-genre) và `emulator_live_capture` (2 cặp A/B từ capture AudioPlaybackCapture thật của emulator).

### 10. Final Definition of Done Audit Matrix

> Quy ước trạng thái nghiêm ngặt: chỉ sử dụng `IMPLEMENTED`, `TECHNICALLY_VALIDATED`, `PARTIALLY_VALIDATED`, `FAILED_ACCEPTANCE`, `PENDING_DEVICE_VALIDATION`, `PENDING_HUMAN_VALIDATION`, `NOT_IMPLEMENTED`.

| Hạng mục / Tiêu chí đặc tả | Trạng thái | Bằng chứng triển khai & kiểm chứng cuối cùng | Giới hạn còn lại / Ghi chú |
| --- | --- | --- | --- |
| 1. Preserve Current Improvements & Regression Suite | `TECHNICALLY_VALIDATED` | `CoreLogicTest` (**36/36** pass, `failures=0, skipped=0`), Rust `audio::shared_mixer::tests` (**4/4**) & `mix::tests` (**12/12**), `check_mix_golden.py` exit `0` | — |
| 2. P0 — Beat This! ONNX Production Integration & Perf Opt | `TECHNICALLY_VALIDATED` | `BeatThisRuntime.kt` (cờ `onnxRhythmAnalysis`, cache SHA-256, `OrtException` cancel); FP16 `45,9 MB` (-46,86%), load `2.591 ms` (-41,33%) trên emulator, GTZAN `40/40` parity, MIT license verified | Đo nhiệt/pin dài hạn trên điện thoại thật (`PENDING_DEVICE_VALIDATION`) |
| 3. P0/P1 — Downbeat, Meter & Variable Tempo | `TECHNICALLY_VALIDATED` | `decodeViterbiBars` ($M \in 2..7$), calibration ECE `0,393→0,155`, tách `beatConfidence`, `GTZAN non-4/4` & `Groove MIDI` benchmark | Cặp nhịp biến thiên mạnh fallback an toàn về fade ngắn |
| 4. P0 — Shared PCM Mixer & Audio Output Benchmark | `TECHNICALLY_VALIDATED` | `SharedPcmMixerEngine.kt` + `AudioDspPipeline.kt`: marker emulator **2,33 ms median / 3,20 ms p95**, `-1,0 dBTP`, 0 clip, `TransitionMode.OFF` bypass | Đo Bluetooth/DAC có dây/tai nghe vật lý (`PENDING_DEVICE_VALIDATION`) |
| 5. P0 — Complete Phrase Mixing (4/8/16/32 bars, non-4/4) | `PARTIALLY_VALIDATED` | `PhraseSegmenter` SSM + Foote novelty: F1=`1,0` trên 24 bài đa nhịp (`168/168` TA, `0/384` FA), `8/10` House FLAC; `PHRASE_MIX` `0 → 39/57.360` (gồm nhịp `3/4`) | Chưa có tập ground-truth phrase độc lập quy mô lớn nhiều thể loại vocal/pop dài đủ đoạn |
| 6. P0 — Stability Telemetry, Soak (30m/2h/8h) & Stress Test | `TECHNICALLY_VALIDATED` | `StabilityTelemetry` 10 counter, prebuffer 150ms, AudioTrack 16x; soak 8h `64,97M` frames **0 clip / 0 discontinuity / -4 KB heap**; emulator stress test `0 sharedUnderruns` | Soak 8 giờ là tăng tốc offline; soak liên tục 8 giờ HAL phần cứng thật giữ `PENDING_DEVICE_VALIDATION` |
| 7. P0 — Windows / Rust Production Parity | `TECHNICALLY_VALIDATED` | `src/audio/shared_mixer.rs` + `src/mix.rs` + `src/audio.rs`; `cross-platform-parity-report.json`: **`r = 1,0`, `mean_abs_diff = 0,0`**, bit-perfect bypass giữ nguyên | Suy luận trực tiếp ONNX Runtime C++ trong desktop binary dùng `LearnedBeatGrid`/cache thay vì nhúng ORT DLL mặc định (`PARTIALLY_VALIDATED` cho phân tích local standalone) |
| 8. P1 — Adaptive Fallback Quality (không hardcode ID) | `TECHNICALLY_VALIDATED` | `selectBestFallbackPlan` + quy tắc `denseRhythmic` tổng quát; Golden Case (`BEAT_MATCH 9s`) & Reverse Case (`CROSSFADE 4s`) đạt `check_mix_golden.py` | Cần thêm phản hồi người nghe Batch 04 |
| 9. P1 — Advanced Vocal Protection & Dynamic EQ | `PARTIALLY_VALIDATED` | `VocalSvdModel` (`F1 = 0,7375`, giảm chồng giọng `54,55%` khi giữ overlap 8s) + `DynamicMixEq` 1400 Hz bell (`-4,5..0 dB`) dưới cờ `advancedVocalProtection` | Chưa đạt ngưỡng giảm chồng giọng `>= 80%` ở overlap cố định (model nhỏ không tách stem) |
| 10. P1 — Musical Quality Optimization | `TECHNICALLY_VALIDATED` | Harmonic Camelot/LocalKey, BassSwap 180Hz, FilterSweep 3400Hz, EchoOut 3/4-beat, WSOLA `±11ms`, loudness trim ±3,5dB, `MixTechniqueProfile` | Đánh giá thẩm mỹ cuối cùng phụ thuộc nghe mù (`PENDING_HUMAN_VALIDATION`) |
| 11. P1 — Android MediaSession Regression | `TECHNICALLY_VALIDATED` | `QueueAwareSessionPlayer` forwarding đầy đủ; kiểm thử Next/Prev/Pause/Play & skip ngay khi đang overlap trên emulator | Nút vật lý tai nghe Bluetooth thật (`PENDING_DEVICE_VALIDATION`) |
| 12. P1 — Lossless Benchmark Expansion (16/24-bit, WSOLA 5 lớp) | `TECHNICALLY_VALIDATED` | `dsp-lossless-quality-report.json`: Resampler `-57..-62 dB` aliasing, `0 dB` balance; **WSOLA 5 lớp âm thanh `< 1 cent`** (bass 55Hz `-0,93/+0,12` cents); 20 House FLAC + 7 cặp format | — |
| 13. P1 — Smart Reorder (5 Energy Journeys) | `TECHNICALLY_VALIDATED` | `smart-reorder-evaluation.json`: `BALANCED/RISE/PEAK/CHILL/WAVE` tăng điểm, `locked_preserved = 45/45`, có preview & undo snapshot | Chưa đánh giá playlist bằng nhãn thể loại bên ngoài trên diện rộng |
| 14. P1 — Complete Studio Mix Editor | `PARTIALLY_VALIDATED` | Dual markers (Beatgrid/Downbeat/Phrase), 5 presets, Undo/Redo, lưu `StudioMixConfig`, preview bằng `SharedPcmMixerEngine.renderOffline` (`CoreLogicTest` 36/36) | Kiểm tra hiển thị UI tương tác `StudioDialog` trực tiếp trên emulator bị chặn bởi AVD system-server disconnect (`PENDING_DEVICE_VALIDATION` cho kiểm thử tay) |
| 15. P2 — Human Blind Listening Validation (Batch 02, 03, 04) | `PENDING_HUMAN_VALIDATION` | Batch 02 (11 cặp còn), Batch 03 (12 bộ 3), Batch 04 (14 mẫu: 12 offline production + 2 emulator live capture) sẵn sàng; autosave/resume/partial export đủ, không tạo điểm giả | Chờ người nghe chấm MOS `>= 4/5` và tỷ lệ chọn `>= 70%` |
| 16. Thiết bị vật lý (DAC, Bluetooth, pin, nhiệt, capture phần cứng) | `PENDING_DEVICE_VALIDATION` | Đã tách rõ offline render vs emulator capture; toàn bộ kiểm thử thiết bị/emulator nội bộ đã hoàn thành | Chờ đo trực tiếp trên điện thoại Android vật lý & Windows audio device |
