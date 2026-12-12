## Spotube v0.4.8 cho Android

- Siết kiểm tra bản thu trước khi chọn nguồn phát. Nếu cả hai catalog có ISRC, ứng dụng đối chiếu mã bản thu. Khi thiếu mã, ứng dụng kiểm tra tên bài, nghệ sĩ và thời lượng nếu có dữ liệu.
- Loại kết quả trùng tên khác nghệ sĩ, bản live hoặc remix khác bản được chọn và ứng viên có chênh lệch thời lượng lớn. YouTube Music chỉ được dùng làm nguồn thay thế khi tìm được bản thu phù hợp.
- Kiểm tra thời lượng từ header FLAC khi luồng có số mẫu. Cache nguồn phát gắn với metadata của bài hát.
- Thử lại một lần khi gặp lỗi mạng tạm thời lúc kiểm tra cập nhật. APK giữ ID ứng dụng, khóa ký và dữ liệu khi cài đè.
- Cải thiện tương thích khi đổi thứ tự bài trong playlist Spotify.
