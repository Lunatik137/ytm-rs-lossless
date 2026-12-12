## Spotube v0.4.7 (Windows / Android)

### Điểm mới

- AutoMix tự khớp nhịp và chọn cue theo cấu trúc bài hát khi có đủ dữ liệu. Phrase Blend phối theo câu nhạc, với gain và bass EQ thay đổi theo từng giai đoạn.
- Tempo được khớp có giữ cao độ, rồi trở về tốc độ bình thường sau khi chuyển bài.
- Ứng dụng chuẩn bị bài kế tiếp sớm hơn, tái dùng phân tích đã lưu và dùng Safe Fade khi dữ liệu nhịp hoặc cue chưa sẵn sàng.
- Cải thiện độ ổn định khi chuyển bài. Tắt AutoMix để giữ đường phát lossless và gapless gốc.

### Cập nhật và quay lại đường phát trước

- Windows Phrase Blend vẫn là tùy chọn và cần dữ liệu nhịp phù hợp. Bỏ biến môi trường `YTM_AUTOMIX_V3_LIVE_GAIN` rồi mở lại ứng dụng để quay về AutoMix V2.
- Android giữ application ID và chứng chỉ ký của v0.4.6, với versionCode 47. Tắt Shared PCM Mixer để dùng đường phát trước, hoặc tắt AutoMix để phát native.

- Gói Windows không cài sẵn extension bên thứ ba. Bản cập nhật giữ dữ liệu extension hiện có. Người dùng cài mới có thể chọn extension trong kho tích hợp.
