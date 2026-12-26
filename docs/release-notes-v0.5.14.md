## Spotube v0.5.14 (Windows / Android / iOS)

### Windows
- Tích hợp **NCT Flow · Lossless 1.2.0** với màn hình đăng nhập NCT mới đặt cạnh YouTube Music và Spotify trong Cài đặt → Tài khoản; tự động ưu tiên nguồn lossless NCT số 1 khi khả dụng.
- Nâng cấp ảnh bìa Spotify lên độ phân giải **HD 640 × 640** và **Master 1500 × 1500**, tự động nhúng ảnh bìa chất lượng cao vào tệp tải xuống.
- Đồng bộ các nhóm kết quả tìm kiếm YouTube Music và Spotify (Kết quả hàng đầu, Bài hát, Nghệ sĩ, Album, Video nhạc, Bài hát khác, Playlist, Podcast / Tập podcast).
- Tự động đồng bộ danh mục và dọn cache extension, giữ nguyên cả 5 extension (`Lossless FLAC`, `FLAC Bridge Multi`, `Aura Eclipse · Nuvola`, `Mornye Integration`, `NCT Flow · Lossless`) và tự đồng bộ phiên bản bộ cài Windows từ `Cargo.toml`.
- **Lời bài hát chính thức từ Spotify** (`color-lyrics/v2/track/<id>`), thử lại NetEase top-3 + tìm theo tiêu đề, fallback LRCLIB không album/tiêu đề & YouTube Music fallback cho bài từ Spotify.
- Giảm độ trễ gợi ý tìm kiếm xuống **`0.14s`**.
- **Playlist cá nhân** & định dạng chia sẻ **`.spotubeplaylist`** tương thích schema iOS (tạo/sửa/ảnh bìa 512×512, ghim, gợi ý 5 bài xoay vòng, sắp xếp, xuất/nhập tệp và mở trực tiếp từ dòng lệnh).

### Android
- Mã phiên bản **55** (`0.5.14`), có thể cập nhật trực tiếp từ `v0.4.12`.
- Tích hợp **NCT Flow · Lossless**, màn hình đăng nhập NCT theo giao diện mới, tự động ưu tiên lossless NCT số 1 và đọc thông tin bit depth / sample rate từ tiêu đề FLAC.
- Hỗ trợ ảnh bìa Spotify HD/Master (640 × 640 và 1500 × 1500) và đồng bộ danh mục extension.
- Đồng bộ đầy đủ các nhóm kết quả tìm kiếm YouTube Music và Spotify; chạm vào thẻ nhạc hệ thống để quay về màn hình Đang phát.
- **Lời bài hát chính thức từ Spotify**, lọc dòng credit NetEase (`作词/作曲`), fallback LRCLIB & YouTube Music cho bài Spotify.
- **Tìm kiếm 1 ký tự** (debounce `120ms`), **ấn giữ `350ms` ở bất kỳ vị trí nào trên thẻ hàng chờ** để rung nhẹ và kéo đổi vị trí, **vuốt dọc mượt để thu gọn trình phát**, và hiệu ứng **Karaoke mờ sâu liên tục**.
- **Playlist cá nhân** & định dạng **`.spotubeplaylist`** tương thích schema iOS (tạo/sửa/ảnh bìa 512×512, ghim, gợi ý 5 bài xoay vòng, xuất/nhập qua SAF & `ACTION_VIEW`, và chia sẻ thẻ ảnh PNG `1080×1080` / `1080×1920` qua `FileProvider`).

### iOS
- Bản dựng **65** (`0.5.14`), tích hợp **NCT Flow · Lossless**, màn hình đăng nhập NCT và ưu tiên lossless NCT số 1.
- Hỗ trợ ảnh bìa Spotify HD/Master và tự động nhúng ảnh bìa vào tệp FLAC/MP3 khi tải xuống.
- Sửa lỗi bỏ sót `videoId` trong liên kết tiêu đề khi tìm kiếm YouTube Music và đồng bộ các nhóm kết quả tìm kiếm với Windows và Android.
- Bao gồm các cải tiến đồng bộ podcast, ảnh bìa màn hình khóa, lời bài hát, tìm kiếm 1 ký tự và cử chỉ từ nhánh iOS `0.5.13`.
- Tệp IPA cho thiết bị `arm64` chưa ký; cần ký lại trước khi cài đặt lên thiết bị.

### Kiểm tra tệp
- Đối chiếu mã SHA-256 của các tệp đã tải với `SHA256SUMS.txt`.
