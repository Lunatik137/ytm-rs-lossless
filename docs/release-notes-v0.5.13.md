## Spotube v0.5.13 (Windows / Android / iOS)

### Windows
- Tích hợp **NCT Flow · Lossless 1.2.0** với màn hình đăng nhập NCT mới đặt cạnh YouTube Music và Spotify trong Cài đặt → Tài khoản; tự động ưu tiên nguồn lossless NCT số 1 khi khả dụng.
- Nâng cấp ảnh bìa Spotify lên độ phân giải **HD 640 × 640** và **Master 1500 × 1500**, tự động nhúng ảnh bìa chất lượng cao vào tệp tải xuống.
- Đồng bộ các nhóm kết quả tìm kiếm YouTube Music và Spotify (Kết quả hàng đầu, Bài hát, Nghệ sĩ, Album, Video nhạc, Bài hát khác, Playlist, Podcast / Tập podcast).
- Tự động đồng bộ danh mục và dọn cache extension, giữ nguyên cả 5 extension (`Lossless FLAC`, `FLAC Bridge Multi`, `Aura Eclipse · Nuvola`, `Mornye Integration`, `NCT Flow · Lossless`) và tự đồng bộ phiên bản bộ cài Windows từ `Cargo.toml`.

### Android
- Mã phiên bản **54** (`0.5.13`), có thể cập nhật trực tiếp từ `v0.4.12`.
- Tích hợp **NCT Flow · Lossless**, màn hình đăng nhập NCT theo giao diện mới, tự động ưu tiên lossless NCT số 1 và đọc thông tin bit depth / sample rate từ tiêu đề FLAC.
- Hỗ trợ ảnh bìa Spotify HD/Master (640 × 640 và 1500 × 1500) và đồng bộ danh mục extension.
- Đồng bộ đầy đủ các nhóm kết quả tìm kiếm YouTube Music (Kết quả hàng đầu, Bài hát, Nghệ sĩ, Album, Video nhạc, Bài hát khác, Playlist, Playlist cộng đồng) và Spotify (kèm Podcast / Tập podcast).
- Chạm vào thẻ nhạc hệ thống để quay về màn hình Đang phát.

### iOS
- Bản dựng **64** (`0.5.13`), tích hợp **NCT Flow · Lossless**, màn hình đăng nhập NCT và ưu tiên lossless NCT số 1.
- Hỗ trợ ảnh bìa Spotify HD/Master và tự động nhúng ảnh bìa vào tệp FLAC/MP3 khi tải xuống.
- Sửa lỗi bỏ sót `videoId` trong liên kết tiêu đề khi tìm kiếm YouTube Music và đồng bộ các nhóm kết quả tìm kiếm với Windows và Android.
- Bao gồm các cải tiến đồng bộ podcast, ảnh bìa màn hình khóa, lời bài hát, tìm kiếm 1 ký tự và cử chỉ từ nhánh iOS `0.5.13`.
- Tệp IPA cho thiết bị `arm64` chưa ký; cần ký lại trước khi cài đặt lên thiết bị.

### Kiểm tra tệp
- Đối chiếu mã SHA-256 của các tệp đã tải với `SHA256SUMS.txt`.
